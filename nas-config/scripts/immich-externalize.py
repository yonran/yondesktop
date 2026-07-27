#!/usr/bin/env python3
"""Convert Immich *managed* assets (uploads) into *external-library* assets,
preserving albums, faces, descriptions, favorites, tags, and stacks —
by moving the file on disk and updating the asset row in place.

Written against Immich v2.7.5 (asset.libraryId/isExternal/originalPath).
Managed inputs use checksumAlgorithm=sha1; converted external rows use Immich's
sha1("path:"+originalPath) checksum and checksumAlgorithm=sha1-path. Refuses to
run against any other server version
unless --skip-version-check.

Schema re-verified against Immich v3.0.3 on 2026-07-20: every table/column this
script touches (library.id/name, asset.originalPath/checksum/libraryId/deletedAt/
isExternal/isOffline, asset_file.type/assetId) still exists, so (3,0) is added to
TESTED_VERSIONS. NOT yet run live against v3 — on the first --execute, spot-check
that an externalized asset shows isExternal/libraryId set as expected.

ONE-TIME SETUP (before first use)
  1. Mount the destination tree into the immich-server container READ-ONLY,
     e.g. in nas-config immich.nix:  /firstpool/family/photos:/external:ro
     and restart the stack.
  2. Create an external library (owner = target user) and add /external as an
     import path:  web UI -> Administration -> External Libraries, or API.
     Note its UUID (visible in the URL, or: select id, name from library).
  3. Run this script ON THE NAS as root.

PER-RUN WORKFLOW
  1. Write a plan file, tab-separated, one asset per line:
         <current host path>\t<destination host path>
     e.g. /firstpool/family/immich/photos/upload/ab/cd/xxx.jpg\t/firstpool/family/photos/2025/2025-08 kavi first bike/xxx.jpg
     (Live photos are two assets: still + motion video. List both lines if you
     want both externalized; leaving the motion part managed also works.)
  2. Dry run (default):   ./immich-externalize.py --library-id UUID plan.tsv
  3. Execute:             ./immich-externalize.py --library-id UUID plan.tsv \
                              --execute --stop-server
     This will: stop immich-server, zfs-snapshot the dataset, pg_dump the DB,
     verify every file's SHA-1 against the DB checksum, move the files,
     update all rows in ONE transaction (rolls back on any count mismatch),
     restart immich-server, and write an undo log.
  4. In the web UI, run a scan of the external library and spot-check an
     album that contained moved assets.

UNDO: the undo log (immich-externalize-undo-<ts>.tsv: assetId, old, new) plus
the zfs snapshot and pg_dump make reversal mechanical.
"""

import argparse
import csv
import datetime
import fnmatch
import hashlib
import io
import json
import os
import posixpath
import shutil
import subprocess
import sys
import urllib.request
import uuid

TESTED_VERSIONS = {(2, 7), (3, 0)}  # (major, minor); v3.0.3 schema re-verified 2026-07-20
PSQL = ["podman", "exec", "-i", "immich-database", "psql", "-U", "postgres",
        "-d", "immich", "-v", "ON_ERROR_STOP=1", "--no-psqlrc", "-qAt"]
DEFAULT_MOUNTS = [
    ("/firstpool/family/immich/photos", "/data"),
    ("/firstpool/family/photos", "/external"),
]
ZFS_DATASET = "firstpool/family"
SERVER_UNIT = "podman-immich-server.service"
VERSION_URL = "http://localhost:2283/api/server/version"


class PsqlError(RuntimeError):
    pass


def psql(sql: str, input_data: str | None = None) -> str:
    data = (sql if input_data is None else sql + "\n" + input_data)
    r = subprocess.run(PSQL, input=data.encode(), capture_output=True)
    if r.returncode != 0:
        raise PsqlError(f"psql failed:\n{r.stderr.decode()}")
    return r.stdout.decode()


def copy_csv(rows) -> str:
    out = io.StringIO(newline="")
    csv.writer(out, lineterminator="\n").writerows(rows)
    return out.getvalue()


def parse_mounts(values):
    mounts = []
    for value in values or []:
        if "=" not in value:
            sys.exit(f"invalid --mount {value!r}; expected HOST=CONTAINER")
        host, container = value.split("=", 1)
        if not os.path.isabs(host) or not posixpath.isabs(container):
            sys.exit(f"invalid --mount {value!r}; both paths must be absolute")
        mounts.append((os.path.normpath(host), posixpath.normpath(container)))
    return mounts or DEFAULT_MOUNTS


def is_within(path: str, root: str) -> bool:
    return path == root or path.startswith(root.rstrip("/") + "/")


def normalize_host_path(path: str, mounts, *, label: str) -> str:
    if not os.path.isabs(path):
        sys.exit(f"{label} path must be absolute: {path}")
    normalized = os.path.normpath(path)
    if normalized != path:
        sys.exit(f"{label} path is not normalized: {path} (use {normalized})")
    for root, _ in mounts:
        real_root = os.path.realpath(root)
        real_path = os.path.realpath(path)
        if is_within(real_path, real_root):
            return normalized
    sys.exit(f"{label} path escapes the configured host mounts: {path}")


def to_container(host_path: str, mounts) -> str:
    for h, c in mounts:
        if host_path == h or host_path.startswith(h + "/"):
            return c + host_path[len(h):]
    sys.exit(f"{host_path}: not under any known container mount "
             f"({', '.join(h for h, _ in mounts)})")


def library_contains(library, container_path: str) -> bool:
    in_import = any(is_within(container_path, posixpath.normpath(p))
                    for p in library["importPaths"])
    excluded = any(fnmatch.fnmatchcase(container_path, pattern)
                   for pattern in library["exclusionPatterns"])
    return in_import and not excluded


def rollback_moves(moved) -> list[str]:
    errors = []
    for old_h, new_h in reversed(moved):
        try:
            old_exists = os.path.lexists(old_h)
            new_exists = os.path.lexists(new_h)
            if new_exists and not old_exists:
                os.makedirs(os.path.dirname(old_h), exist_ok=True)
                shutil.move(new_h, old_h)
            elif new_exists and old_exists:
                # Destination was verified absent before execution. If a
                # cross-filesystem shutil.move failed mid-copy, this is its
                # partial copy and the intact source remains authoritative.
                if os.path.isfile(new_h) or os.path.islink(new_h):
                    os.unlink(new_h)
                else:
                    errors.append(f"unexpected destination directory: {new_h}")
            elif not old_exists:
                errors.append(f"neither source nor destination exists: {old_h}, {new_h}")
        except Exception as e:
            errors.append(f"{new_h} -> {old_h}: {e}")
    return errors


def sha1_of(path: str) -> str:
    h = hashlib.sha1()
    with open(path, "rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


def check_version(skip: bool):
    try:
        with urllib.request.urlopen(VERSION_URL, timeout=10) as r:
            v = json.load(r)
    except Exception as e:
        if skip:
            return
        sys.exit(f"cannot read server version from {VERSION_URL} ({e}); "
                 "start the server for the version check or use --skip-version-check")
    if (v["major"], v["minor"]) not in TESTED_VERSIONS:
        msg = (f"server is v{v['major']}.{v['minor']}.{v['patch']}, but this script "
               f"was only tested on {sorted(TESTED_VERSIONS)}. Re-verify the schema "
               "(asset.originalPath/libraryId/isExternal) before proceeding.")
        if skip:
            print(f"WARNING: {msg}")
        else:
            sys.exit(msg)


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("plan", help="TSV: <current host path>\\t<dest host path>")
    ap.add_argument("--library-id", required=True, help="UUID of the external library")
    ap.add_argument("--mount", action="append", metavar="HOST=CONTAINER",
                    help="host=container path mapping (repeatable); "
                         f"default: {', '.join(f'{h}={c}' for h, c in DEFAULT_MOUNTS)}")
    ap.add_argument("--execute", action="store_true", help="actually do it (default: dry run)")
    ap.add_argument("--stop-server", action="store_true",
                    help=f"systemctl stop/start {SERVER_UNIT} around the run")
    ap.add_argument("--allow-running", action="store_true",
                    help="proceed even if immich-server is running (risky: the app "
                         "may read files mid-move)")
    ap.add_argument("--skip-version-check", action="store_true")
    args = ap.parse_args()

    if os.geteuid() != 0:
        sys.exit('run as root (podman/zfs/file access), e.g.:\n'
                 '  sudo "$(command -v python3)" immich-externalize.py ...')

    try:
        library_id = str(uuid.UUID(args.library_id))
    except ValueError:
        sys.exit(f"invalid --library-id UUID: {args.library_id}")
    mounts = parse_mounts(args.mount)

    # --- read plan ---------------------------------------------------------
    rows = []  # (old_host, new_host, old_cont, new_cont)
    seen_src, seen_dst = set(), set()
    with open(args.plan) as f:
        for ln, line in enumerate(f, 1):
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            try:
                old_h, new_h = line.split("\t")
            except ValueError:
                sys.exit(f"{args.plan}:{ln}: expected exactly one tab")
            old_h = normalize_host_path(old_h, mounts, label="source")
            new_h = normalize_host_path(new_h, mounts, label="destination")
            if old_h in seen_src:
                sys.exit(f"{args.plan}:{ln}: duplicate source {old_h}")
            if new_h in seen_dst:
                sys.exit(f"{args.plan}:{ln}: duplicate destination {new_h}")
            seen_src.add(old_h)
            seen_dst.add(new_h)
            old_c = posixpath.normpath(to_container(old_h, mounts))
            new_c = posixpath.normpath(to_container(new_h, mounts))
            rows.append((old_h, new_h, old_c, new_c))
    if not rows:
        sys.exit("plan file is empty")

    check_version(args.skip_version_check)

    # --- sanity: active library, owner, import paths -----------------------
    lib_out = psql(
        "select json_build_object("
        "'id', id, 'name', name, 'ownerId', \"ownerId\", "
        "'importPaths', \"importPaths\", 'exclusionPatterns', \"exclusionPatterns\", "
        "'deletedAt', \"deletedAt\")::text "
        f"from library where id = '{library_id}';").strip()
    if not lib_out:
        sys.exit(f"library {library_id} not found in DB")
    library = json.loads(lib_out)
    if library["deletedAt"] is not None:
        sys.exit(f"library {library_id} is deleted; refusing to attach assets to it")

    # --- fetch matching assets in one query --------------------------------
    plan_csv = copy_csv((old_c, new_c) for _, _, old_c, new_c in rows)
    out = psql(
        "create temp table want(oldp text, newp text);\n"
        "copy want from stdin with (format csv);\n"
        + plan_csv + "\\.\n"
        + "select json_build_object("
          "'role','source','requestedPath',w.oldp,'id',a.id,"
          "'originalPath',a.\"originalPath\",'ownerId',a.\"ownerId\","
          "'checksum',encode(a.checksum,'hex'),'checksumAlgorithm',a.\"checksumAlgorithm\","
          "'libraryId',a.\"libraryId\",'isExternal',a.\"isExternal\","
          "'status',a.status,'deletedAt',a.\"deletedAt\","
          "'hasSidecar',exists (select 1 from asset_file f where f.\"assetId\"=a.id "
          "and f.type='sidecar'))::text "
          "from want w join asset a on a.\"originalPath\"=w.oldp "
          "union all "
          "select json_build_object('role','target','requestedPath',w.newp,"
          "'id',a.id,'originalPath',a.\"originalPath\",'ownerId',a.\"ownerId\","
          "'checksum',encode(a.checksum,'hex'),'checksumAlgorithm',a.\"checksumAlgorithm\","
          "'libraryId',a.\"libraryId\",'isExternal',a.\"isExternal\","
          "'status',a.status,'deletedAt',a.\"deletedAt\",'hasSidecar',false)::text "
          f"from want w join asset a on a.\"originalPath\"=w.newp "
          f"where a.\"libraryId\"='{library_id}';")
    by_path, occupied = {}, {}
    for line in out.strip().splitlines():
        if not line:
            continue
        record = json.loads(line)
        dest = by_path if record["role"] == "source" else occupied
        dest.setdefault(record["requestedPath"], []).append(record)

    # --- verify every row ---------------------------------------------------
    updates, problems = [], []
    for old_h, new_h, old_c, new_c in rows:
        recs = by_path.get(old_c, [])
        if len(recs) != 1:
            if not recs:
                problems.append(f"NO DB ROW      {old_c}")
            else:
                problems.append(f"MULTIPLE DB ROWS {old_c} ({len(recs)})")
            continue
        rec = recs[0]
        if occupied.get(new_c):
            problems.append(f"DEST DB ROW    {new_c} ({len(occupied[new_c])} existing)")
            continue
        if not is_within(old_c, "/data"):
            problems.append(f"NOT MANAGED PATH {old_c} (expected under /data)")
            continue
        if not library_contains(library, new_c):
            problems.append(f"OUTSIDE LIBRARY {new_c} (not imported or is excluded)")
            continue
        if rec["ownerId"] != library["ownerId"]:
            problems.append(f"OWNER MISMATCH {old_c}: asset={rec['ownerId']} "
                            f"library={library['ownerId']}")
            continue
        if rec["libraryId"] is not None or rec["isExternal"]:
            problems.append(f"ALREADY EXTERNAL {old_c}")
            continue
        if rec["status"] != "active" or rec["deletedAt"] is not None:
            problems.append(f"IN TRASH       {old_c} (restore or omit)")
            continue
        if rec["checksumAlgorithm"] != "sha1":
            problems.append(f"UNEXPECTED CHECKSUM {old_c}: {rec['checksumAlgorithm']}")
            continue
        if rec["hasSidecar"]:
            problems.append(f"HAS SIDECAR    {old_c} (sidecar moves not implemented; omit)")
            continue
        if os.path.lexists(new_h):
            problems.append(f"DEST EXISTS    {new_h}")
            continue
        if not os.path.isfile(old_h):
            problems.append(f"MISSING FILE   {old_h}")
            continue
        actual = sha1_of(old_h)
        if actual != rec["checksum"]:
            problems.append(f"CHECKSUM MISMATCH {old_h} db={rec['checksum']} file={actual}")
            continue
        path_cksum = hashlib.sha1(("path:" + new_c).encode()).hexdigest()
        updates.append((rec["id"], rec["ownerId"], old_h, new_h,
                        old_c, new_c, actual, path_cksum))

    print(f"plan: {len(rows)} lines -> {len(updates)} verified, {len(problems)} problems")
    for p in problems:
        print("  !", p)
    if problems:
        sys.exit("fix the problems (or remove those lines) and re-run")
    if not args.execute:
        for aid, _owner, old_h, new_h, *_ in updates[:10]:
            print(f"  ok {aid} {old_h} -> {new_h}")
        if len(updates) > 10:
            print(f"  ... and {len(updates) - 10} more")
        print("dry run complete; re-run with --execute")
        return

    # --- execute ------------------------------------------------------------
    unit_was_active = subprocess.run(
        ["systemctl", "is-active", "--quiet", SERVER_UNIT]).returncode == 0
    if unit_was_active:
        if args.stop_server:
            subprocess.run(["systemctl", "stop", SERVER_UNIT], check=True)
        elif not args.allow_running:
            sys.exit(f"{SERVER_UNIT} is running; use --stop-server (recommended) "
                     "or --allow-running")

    ts = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    dump = f"/firstpool/family/immich/immich-db-pre-externalize-{ts}.sql.gz"
    undo = f"immich-externalize-undo-{ts}.tsv"
    moved, db_attempted, db_committed, consistency_known = [], False, False, True
    stopped_here = unit_was_active and args.stop_server
    try:
        subprocess.run(["zfs", "snapshot", f"{ZFS_DATASET}@immich-externalize-{ts}"],
                       check=True)
        with open(dump, "wb") as f:
            p1 = subprocess.Popen(["podman", "exec", "immich-database", "pg_dump",
                                   "-U", "postgres", "immich"], stdout=subprocess.PIPE)
            subprocess.run(["gzip"], stdin=p1.stdout, stdout=f, check=True)
            if p1.wait() != 0:
                raise RuntimeError("pg_dump failed")
        print(f"snapshot {ZFS_DATASET}@immich-externalize-{ts}; db dump {dump}")

        # Write and fsync the complete recovery plan before moving anything.
        with open(undo, "w") as u:
            for aid, _owner, old_h, new_h, *_ in updates:
                u.write(f"{aid}\t{old_h}\t{new_h}\n")
            u.flush()
            os.fsync(u.fileno())

        for _aid, _owner, old_h, new_h, _old_c, _new_c, expected, _path_ck in updates:
            os.makedirs(os.path.dirname(new_h), exist_ok=True)
            moved.append((old_h, new_h))  # shutil.move can fail after a partial copy
            shutil.move(old_h, new_h)
            if sha1_of(new_h) != expected:
                raise RuntimeError(f"post-move checksum mismatch: {new_h}")

        moves_csv = copy_csv((aid, owner, old_c, new_c, path_ck)
                             for aid, owner, _oh, _nh, old_c, new_c, _actual, path_ck
                             in updates)
        db_sql = (
            "begin;\n"
            "create temp table moves(id uuid, owner_id uuid, oldp text, newp text, ckhex text);\n"
            "copy moves from stdin with (format csv);\n"
            + moves_csv + "\\.\n"
            + f"""
do $$
declare n integer;
begin
  if not exists (select 1 from library where id='{library_id}' and "deletedAt" is null) then
    raise exception 'target library is missing or deleted';
  end if;
  if exists (select 1 from moves m join asset x on x."originalPath"=m.newp
             where x."libraryId"='{library_id}') then
    raise exception 'destination path became occupied';
  end if;
  update asset a set "originalPath" = m.newp,
                     "libraryId" = '{library_id}',
                     "isExternal" = true,
                     "isOffline" = false,
                     checksum = decode(m.ckhex, 'hex'),
                     "checksumAlgorithm" = 'sha1-path'
  from moves m
  where a.id=m.id and a."ownerId"=m.owner_id and a."originalPath"=m.oldp
    and a."libraryId" is null and a."isExternal"=false
    and exists (select 1 from library l where l.id='{library_id}'
                and l."deletedAt" is null and l."ownerId"=a."ownerId");
  get diagnostics n = row_count;
  if n <> {len(updates)} then
    raise exception 'updated % rows, expected {len(updates)}', n;
  end if;
end $$;
commit;\n""")
        db_attempted = True
        psql(db_sql)
        db_committed = True
        print(f"updated {len(updates)} asset rows; undo log: {undo}")
    except BaseException as operation_error:
        if db_attempted and not db_committed:
            # A connection can fail after COMMIT reached PostgreSQL. Determine
            # which side of the atomic transaction won before touching files.
            try:
                ids_csv = copy_csv((aid,) for aid, *_ in updates)
                committed = int(psql(
                    "create temp table check_ids(id uuid);\n"
                    "copy check_ids from stdin with (format csv);\n"
                    + ids_csv + "\\.\n"
                    + f"select count(*) from asset a join check_ids c on c.id=a.id "
                      f"where a.\"libraryId\"='{library_id}' and a.\"isExternal\"=true;").strip())
            except Exception as verify_error:
                consistency_known = False
                print(f"could not determine whether DB transaction committed: {verify_error}")
            else:
                if committed == len(updates):
                    db_committed = True
                    print("DB transaction did commit; keeping files at destination")
                elif committed != 0:
                    consistency_known = False
                    print(f"unexpected partial DB state: {committed}/{len(updates)} rows converted")
        if not db_committed and moved:
            if consistency_known:
                print(f"operation failed; moving {len(moved)} files back")
                errors = rollback_moves(moved)
                consistency_known = not errors
                if errors:
                    for error in errors:
                        print("  ! rollback failed:", error)
                else:
                    print("all moved files restored; no DB changes were made")
            if not consistency_known:
                print(f"FILES MAY NOT MATCH THE DB; leaving {SERVER_UNIT} stopped")
        raise operation_error
    finally:
        if stopped_here and (db_committed or consistency_known):
            subprocess.run(["systemctl", "start", SERVER_UNIT], check=True)
            print(f"restarted {SERVER_UNIT}")
    print("next: run an external-library scan in the web UI and spot-check "
          "an album containing moved assets")


if __name__ == "__main__":
    try:
        main()
    except PsqlError as e:
        sys.exit(str(e))
