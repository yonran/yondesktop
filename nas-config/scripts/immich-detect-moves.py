#!/usr/bin/env python3
"""Detect files that were *moved/renamed in place* inside an Immich external
library and repath the existing asset row — preserving its id and therefore its
albums, faces/people, favorites, descriptions, tags, and stacks — instead of
letting the nightly scan orphan the old asset and re-import a bare new one.

WHY THIS EXISTS
  External-library asset identity in Immich is the *path*, not the content:
  the scan stores a SYNTHETIC checksum, sha1("path:"+originalPath)
  (ChecksumAlgorithm.sha1Path, stored as `sha1-path`), and never content-hashes
  external files. So when
  you rearrange files in Finder, the next scan marks the old path
  isOffline+deletedAt (trashed) and imports the new path as a brand-new asset —
  losing all curation on the original. Immich has no way to know they are the
  same bytes.

  Because the pre-move file no longer exists at the old path, no tool can match
  old->new at detection time from Immich's data alone. This script therefore
  maintains its OWN content-hash (sha256) index over time: each run records
  path->sha256, and a move is "a hash that was at a now-missing path P_old has
  appeared at a new path P_new". The FIRST run just establishes the baseline
  (no moves detectable); later runs detect and repath.

WHEN IT RUNS
  As a systemd timer a little BEFORE the nightly library scan (see immich.nix,
  OnCalendar ~23:30 vs the scan's 00:00). Running before the scan means most
  nights we win the race and hit the clean "no duplicate yet" path. Even if a
  scan already created the duplicate, this still repairs it AS LONG AS the run
  happens within the trash-retention window (default 30 days) before the
  original offline asset is permanently purged. Miss that window and the
  original row (with its curation) is gone; only the bare new asset remains.

WHAT IT TOUCHES
  - Reads the filesystem (hashes only new/changed files, by size+mtime+ctime).
  - Reads + writes Postgres directly via `podman exec immich-database psql`
    (no API key needed): repaths the source asset and, when the scan already
    created a duplicate at the destination, deletes that duplicate first.
  - With --move-sidecars, relocates a left-behind .xmp sidecar next to the moved file.
  - Does NOT move, rename, or delete any of your photo/video originals — you
    already did the move in Finder; this only reconciles Immich to it.

SAFETY
  Dry-run by default. On --execute, before any DB write it takes a zfs snapshot
  and a gzipped pg_dump, wraps the delete+repath in ONE transaction with
  row-count guards (rolls back on mismatch), and writes an undo log. The
  content-hash index is only advanced on --execute, so a dry-run preview does
  not consume detected moves. Refused/ambiguous moves are retained and logged
  again on later runs. Execute mode should use --stop-server; after stopping it
  rechecks every row and refuses to delete a destination duplicate with explicit
  user curation: favorite/locked/archive state, edits, non-automatic albums or
  covers, tags, shared links, manual faces, locked metadata, or a stack without
  Immich's auto-stack marker. Generated ML faces and the auto-managed
  Family/Lakewood album state do not count.

Written/verified against Immich v3.0.3 (asset.originalPath/checksum/
checksumAlgorithm/isOffline/deletedAt/libraryId, unique(ownerId,libraryId,
checksum) WHERE libraryId IS NOT NULL, library.importPaths). Refuses to run
against an untested server version unless --skip-version-check.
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
import sqlite3
import subprocess
import sys
import urllib.request
import uuid

TESTED_VERSIONS = {(3, 0)}  # (major, minor)
PSQL = ["podman", "exec", "-i", "immich-database", "psql", "-U", "postgres",
        "-d", "immich", "-v", "ON_ERROR_STOP=1", "--no-psqlrc", "-qAt", "-F", "\t"]
# host prefix <-> container prefix, longest-first so /firstpool/family/immich/photos
# is matched before /firstpool/family/photos.
DEFAULT_MOUNTS = [
    ("/firstpool/family/immich/photos", "/data"),
    ("/firstpool/family/photos", "/external"),
]
ZFS_DATASET = "firstpool/family"
DEFAULT_INDEX = "/firstpool/family/immich/detect-moves-index.sqlite"
VERSION_URL = "http://localhost:2283/api/server/version"
SERVER_UNIT = "podman-immich-server.service"
# immich-server is socket-activated (immich-proxy.socket, see modules/
# immich.nix). Stopping the container alone is not enough for --stop-server:
# the socket stays armed, so the next request from a phone or a browser tab
# would start Immich again in the middle of the guarded transaction. Disarm the
# socket for the duration and re-arm it afterwards -- re-arming is what brings
# Immich back, on the next request rather than immediately.
PROXY_SOCKET = "immich-proxy.socket"
SIDECAR_SUFFIX = ".xmp"
# Inserted automatically by immich-triggers/yon_auto_add_to_family.sql. These
# memberships are generated state, not evidence that a user curated a newly
# scanned duplicate.
AUTO_ALBUM_IDS = {
    "c3e845fd-8bbd-4c9d-968f-c6535e73e477",  # Family
    "6ee340e1-7830-425f-9a29-7140aa8f737c",  # Lakewood Bumblebees (WhatsApp)
}
# Albums whose *archived* state is generated, not user curation. This is
# deliberately just Lakewood, NOT the ~37 albums listed in
# yon_exclusive_archiving_albums.sql. That trigger archives assets in many
# user-curated albums too, but for those the album membership itself is the
# curation signal (caught by the "non-automatic album" check), so their archive
# state never needs excusing. Lakewood is the one album that is BOTH
# auto-populated (yon_auto_add_to_family.sql) AND auto-archived, so a Lakewood
# duplicate can be archived with zero user involvement — hence the only case
# where "archived" must be discounted. Erring here only ever over-refuses (keeps
# a duplicate we could have deleted), never over-deletes.
AUTO_ARCHIVE_ALBUM_IDS = {"6ee340e1-7830-425f-9a29-7140aa8f737c"}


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


def _map(prefixes, src_i, dst_i, path):
    path = os.path.normpath(path) if src_i == 0 else posixpath.normpath(path)
    for pair in sorted(prefixes, key=lambda p: len(p[src_i]), reverse=True):
        s, d = pair[src_i], pair[dst_i]
        if path == s or path.startswith(s + "/"):
            return d + path[len(s):]
    return None


def to_container(host_path, mounts):
    c = _map(mounts, 0, 1, host_path)
    if c is None:
        sys.exit(f"{host_path}: not under any known host mount "
                 f"({', '.join(h for h, _ in mounts)})")
    return posixpath.normpath(c)


def to_host(container_path, mounts):
    matched = None
    for host, container in sorted(mounts, key=lambda pair: len(pair[1]), reverse=True):
        if is_within(container_path, container):
            matched = (host, container)
            break
    if matched is None:
        sys.exit(f"{container_path}: not under any known container mount "
                 f"({', '.join(c for _, c in mounts)})")
    host, container = matched
    h = host + container_path[len(container):]
    real_h = os.path.realpath(h)
    real_root = os.path.realpath(host)
    if not is_within(real_h, real_root):
        sys.exit(f"mapped path escapes host mount: {container_path} -> {h}")
    return os.path.normpath(h)


def sha256_of(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


def stable_sha256(path: str):
    """Return (hash,size,mtime_ns,ctime_ns), rejecting files changed mid-read."""
    for _attempt in range(2):
        before = os.stat(path)
        digest = sha256_of(path)
        after = os.stat(path)
        before_key = (before.st_dev, before.st_ino, before.st_size,
                      before.st_mtime_ns, before.st_ctime_ns)
        after_key = (after.st_dev, after.st_ino, after.st_size,
                     after.st_mtime_ns, after.st_ctime_ns)
        if before_key == after_key:
            return digest, after.st_size, after.st_mtime_ns, after.st_ctime_ns
    raise RuntimeError(f"file changed while hashing: {path}")


def sha1_path_hex(container_path: str) -> str:
    """The synthetic external checksum Immich would store for this path."""
    return hashlib.sha1(("path:" + container_path).encode()).hexdigest()


def check_version(skip: bool):
    try:
        with urllib.request.urlopen(VERSION_URL, timeout=10) as r:
            v = json.load(r)
    except Exception as e:
        if skip:
            return
        sys.exit(f"cannot read server version from {VERSION_URL} ({e}); "
                 "start the server or use --skip-version-check")
    if (v["major"], v["minor"]) not in TESTED_VERSIONS:
        msg = (f"server is v{v['major']}.{v['minor']}.{v['patch']}, tested only on "
               f"{sorted(TESTED_VERSIONS)}. Re-verify the asset schema "
               "(originalPath/checksum/isOffline/deletedAt) before proceeding.")
        if skip:
            print(f"WARNING: {msg}")
        else:
            sys.exit(msg)


# ---------------------------------------------------------------------------
# content-hash index (our own; Immich's checksum is synthetic and useless here)
# ---------------------------------------------------------------------------
def open_index(path: str, library_id: str) -> sqlite3.Connection:
    db = sqlite3.connect(path)
    columns = {row[1] for row in db.execute("pragma table_info(files)")}
    if columns and "library_id" not in columns:
        # Preserve the existing baseline and assign it to the library for which
        # the old single-library index was created. ctime_ns=0 forces one safe
        # rehash after migration.
        db.execute("alter table files rename to files_v1")
        db.execute("create table files("
                   "library_id text not null, path text not null, sha256 text not null, "
                   "size integer not null, mtime_ns integer not null, ctime_ns integer not null, "
                   "primary key(library_id,path))")
        db.execute(
            "insert into files(library_id,path,sha256,size,mtime_ns,ctime_ns) "
            "select ?,path,sha256,size,cast(mtime*1000000000 as integer),0 from files_v1",
            (library_id,))
        db.execute("drop table files_v1")
        db.commit()
    else:
        db.execute("create table if not exists files("
                   "library_id text not null, path text not null, sha256 text not null, "
                   "size integer not null, mtime_ns integer not null, ctime_ns integer not null, "
                   "primary key(library_id,path))")
    return db


def scan_disk(host_roots, index: sqlite3.Connection, library_id: str,
              mounts, exclusion_patterns):
    """Return {host_path: (sha256,size,mtime_ns,ctime_ns)} under host_roots,
    reusing the indexed hash when size+mtime are unchanged (only new/changed
    files are hashed)."""
    prior = {p: (h, sz, mt, ct) for p, h, sz, mt, ct in index.execute(
        "select path,sha256,size,mtime_ns,ctime_ns from files where library_id=?",
        (library_id,))}
    current = {}
    hashed = 0
    for root in host_roots:
        for dirpath, dirs, names in os.walk(root):
            dirs[:] = [d for d in dirs if not d.startswith(".")]
            for name in names:
                if name.startswith(".") or name.lower().endswith(SIDECAR_SUFFIX):
                    continue
                fp = os.path.join(dirpath, name)
                container_path = to_container(fp, mounts)
                if any(fnmatch.fnmatchcase(container_path, pattern)
                       for pattern in exclusion_patterns):
                    continue
                try:
                    st = os.stat(fp)
                except FileNotFoundError:
                    continue
                p = prior.get(fp)
                if (p and p[1] == st.st_size and p[2] == st.st_mtime_ns
                        and p[3] == st.st_ctime_ns):
                    current[fp] = p
                else:
                    current[fp] = stable_sha256(fp)
                    hashed += 1
    return current, prior, hashed


def write_index(index: sqlite3.Connection, library_id: str, current):
    index.execute("delete from files where library_id=?", (library_id,))
    index.executemany(
        "insert into files(library_id,path,sha256,size,mtime_ns,ctime_ns) "
        "values(?,?,?,?,?,?)",
        [(library_id, p, h, size, mtime_ns, ctime_ns)
         for p, (h, size, mtime_ns, ctime_ns) in current.items()])
    index.commit()


def index_after_results(current, prior, moves, ambiguous, actions):
    """Advance resolved paths while retaining unresolved move evidence."""
    result = dict(current)
    resolved = {(a[3], a[4]) for a in actions}
    unresolved = [(old_h, new_h) for old_h, new_h, _sha in moves
                  if (old_h, new_h) not in resolved]
    for _hash, old_paths, new_paths, _why in ambiguous:
        unresolved.extend((old_h, new_h) for old_h in old_paths for new_h in new_paths)
    for old_h, new_h in unresolved:
        result.pop(new_h, None)
        if old_h in prior:
            result[old_h] = prior[old_h]
    return result


# ---------------------------------------------------------------------------
def detect_moves(current, prior):
    """Match now-missing indexed paths to freshly-appeared paths by sha256.
    Returns (moves, ambiguous) where moves=[(old_host,new_host,sha)]."""
    prior_by_path = {p: values[0] for p, values in prior.items()}
    current_hashes = {p: values[0] for p, values in current.items()}
    cur_paths = set(current)
    missing = {p: h for p, h in prior_by_path.items() if p not in cur_paths}
    appeared = {p: h for p, h in current_hashes.items() if p not in prior_by_path}

    # index missing/appeared by hash
    def by_hash(d):
        m = {}
        for p, h in d.items():
            m.setdefault(h, []).append(p)
        return m

    miss_h, app_h = by_hash(missing), by_hash(appeared)
    # a hash still present somewhere in current (besides the appeared spot) means
    # the file was COPIED, not moved -> don't touch.
    cur_h = by_hash(current_hashes)

    moves, ambiguous = [], []
    for h, new_paths in app_h.items():
        old_paths = miss_h.get(h, [])
        if not old_paths:
            continue  # genuinely new file, not a move
        # copy guard: content still exists at a path that is NOT one of the new spots
        remaining = [p for p in cur_h.get(h, []) if p not in new_paths]
        if remaining:
            ambiguous.append((h, old_paths, new_paths, "content still present elsewhere (copy?)"))
            continue
        if len(old_paths) != 1 or len(new_paths) != 1:
            ambiguous.append((h, old_paths, new_paths, "ambiguous many-to-many"))
            continue
        moves.append((old_paths[0], new_paths[0], h))
    return moves, ambiguous


def classify(moves, mounts, library_id):
    """Query Immich for each move's source (old path) and destination (new path)
    asset and decide the action. Returns (actions, notes).
    action kinds: 'repath' (src exists), 'repath_del_dup' (also delete dup at dst),
                  'lost' (src purged), 'skip'."""
    # Fetch all relevant asset rows in one query.
    paths = []
    for old_h, new_h, _ in moves:
        paths.append(to_container(old_h, mounts))
        paths.append(to_container(new_h, mounts))
    rows = {}
    if paths:
        paths_csv = copy_csv((p,) for p in paths)
        auto_albums = ",".join(f"'{aid}'::uuid" for aid in sorted(AUTO_ALBUM_IDS))
        auto_archive_albums = ",".join(
            f"'{aid}'::uuid" for aid in sorted(AUTO_ARCHIVE_ALBUM_IDS))
        out = psql(
            "create temp table want(p text);\n"
            "copy want from stdin with (format csv);\n" + paths_csv + "\\.\n"
            + f'''select json_build_object(
              'originalPath',a."originalPath", 'id',a.id, 'ownerId',a."ownerId",
              'libraryId',a."libraryId", 'isExternal',a."isExternal",
              'isOffline',a."isOffline", 'deletedAt',a."deletedAt",
              'status',a.status, 'checksum',encode(a.checksum,'hex'),
              'checksumAlgorithm',a."checksumAlgorithm",
              'isStackPrimary',exists (select 1 from stack s where s."primaryAssetId"=a.id),
              'curation',array_remove(array[
                case when a."isFavorite" then 'favorite' end,
                case when a.visibility='locked' then 'locked visibility' end,
                case when a.visibility='archive' and not exists (
                  select 1 from album_asset aa where aa."assetId"=a.id
                  and aa."albumId" in ({auto_archive_albums})
                ) then 'archived' end,
                case when a."isEdited" or exists (
                  select 1 from asset_edit ae where ae."assetId"=a.id
                ) then 'asset edit' end,
                case when exists (
                  select 1 from album_asset aa where aa."assetId"=a.id
                  and aa."albumId" not in ({auto_albums})
                ) then 'non-automatic album' end,
                case when exists (
                  select 1 from tag_asset ta where ta."assetId"=a.id
                ) then 'tag' end,
                case when exists (
                  select 1 from shared_link_asset sla where sla."assetId"=a.id
                ) then 'shared link' end,
                case when exists (
                  select 1 from asset_face af where af."assetId"=a.id
                  and af."sourceType"='manual' and af."deletedAt" is null
                ) then 'manual face' end,
                case when exists (
                  select 1 from asset_exif e where e."assetId"=a.id
                  and coalesce(cardinality(e."lockedProperties"),0)>0
                ) then 'locked metadata' end,
                case when a."stackId" is not null and not exists (
                  select 1 from asset_exif e where e."assetId"=a.id
                  and nullif(e."autoStackId",'') is not null
                ) then 'manual or unknown stack' end,
                case when exists (
                  select 1 from album al where al."albumThumbnailAssetId"=a.id
                  and al.id not in ({auto_albums})
                ) then 'non-automatic album cover' end
              ],null)
            )::text
            from asset a join want w on a."originalPath"=w.p
            where a."libraryId"='{library_id}';''')
        for line in out.strip().splitlines():
            if not line:
                continue
            record = json.loads(line)
            rows.setdefault(record["originalPath"], []).append(record)

    actions, notes = [], []
    seen_targets = set()
    for old_h, new_h, sha in moves:
        old_c, new_c = to_container(old_h, mounts), to_container(new_h, mounts)
        if new_c in seen_targets:
            notes.append(f"SKIP {new_h}: two moves target the same path")
            continue
        seen_targets.add(new_c)
        src_rows = rows.get(old_c, [])
        dst_rows = rows.get(new_c, [])
        if len(src_rows) > 1 or len(dst_rows) > 1:
            notes.append(f"REFUSE {old_h} -> {new_h}: duplicate DB path rows "
                         f"(source={len(src_rows)}, destination={len(dst_rows)})")
            continue
        src = src_rows[0] if src_rows else None
        dst = dst_rows[0] if dst_rows else None
        if src is None:
            # No asset at the old path. Either it was already purged from trash
            # (>retention) or never existed. Nothing to preserve.
            if dst is not None:
                notes.append(f"LOST {old_h}: source asset gone (purged from trash?); "
                             f"new asset at {new_h} stands, curation lost")
            else:
                notes.append(f"LOST {old_h}: source asset gone and new path not yet "
                             f"imported; next scan will import it fresh")
            continue
        src_id = src["id"]
        if (not src["isExternal"]
                or src["checksumAlgorithm"] not in ("sha1", "sha1-path")):
            notes.append(f"REFUSE {old_h}: source is not a normal external asset")
            continue
        if src["status"] != "active":
            notes.append(f"REFUSE {old_h}: source status is {src['status']} "
                         "(possibly intentionally trashed)")
            continue
        if src["deletedAt"] is not None and not src["isOffline"]:
            notes.append(f"REFUSE {old_h}: source appears intentionally trashed")
            continue
        cksum = sha1_path_hex(new_c)
        if dst is None:
            actions.append(("repath", src_id, None, old_h, new_h, new_c, cksum))
        else:
            dst_id = dst["id"]
            if (not dst["isExternal"] or dst["ownerId"] != src["ownerId"]
                    or dst["checksumAlgorithm"] != "sha1-path"
                    or dst["checksum"] != cksum or dst["status"] != "active"
                    or dst["deletedAt"] is not None):
                notes.append(f"REFUSE {new_h}: destination is not the expected "
                             "fresh external-library import")
                continue
            if dst["curation"]:
                notes.append(f"REFUSE {new_h}: destination duplicate has curation: "
                             + ", ".join(dst["curation"]))
                continue
            if dst["isStackPrimary"]:
                # Deleting a stack's primary asset would hit the NO ACTION FK on
                # stack.primaryAssetId. Stack provenance is not recorded, so log
                # and refuse rather than guessing whether it was automatic.
                notes.append(f"REFUSE {new_h}: duplicate is a stack primary; "
                             "resolve or unstack it in Immich, then re-run")
                continue
            # dst is the scan-created duplicate of the same bytes now at new_c.
            actions.append(("repath_del_dup", src_id, dst_id, old_h, new_h, new_c, cksum))
    return actions, notes


def move_sidecar(old_h, new_h):
    """If the .xmp sidecar was left behind at the old path, move it to the new one."""
    old_x, new_x = old_h + SIDECAR_SUFFIX, new_h + SIDECAR_SUFFIX
    if os.path.isfile(old_x) and not os.path.exists(new_x):
        os.makedirs(os.path.dirname(new_x), exist_ok=True)
        shutil.move(old_x, new_x)
        return True
    return False


def main():
    ap = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--library-id", required=True,
                    help="UUID of the external library to reconcile")
    ap.add_argument("--index", default=DEFAULT_INDEX,
                    help=f"content-hash index sqlite path (default {DEFAULT_INDEX})")
    ap.add_argument("--mount", action="append", metavar="HOST=CONTAINER",
                    help="host=container mapping (repeatable); default: "
                         + ", ".join(f"{h}={c}" for h, c in DEFAULT_MOUNTS))
    ap.add_argument("--execute", action="store_true",
                    help="apply repaths + advance the index (default: dry run)")
    ap.add_argument("--stop-server", action="store_true",
                    help=f"stop/start {SERVER_UNIT} around execute-time DB changes")
    ap.add_argument("--allow-running", action="store_true",
                    help="execute while Immich runs (unsafe; scans can race DB writes)")
    ap.add_argument("--move-sidecars", action="store_true",
                    help="move a left-behind FILE.xmp after a successful repath")
    ap.add_argument("--skip-version-check", action="store_true")
    args = ap.parse_args()

    if os.geteuid() != 0:
        sys.exit("run as root (podman/zfs/file access)")

    try:
        library_id = str(uuid.UUID(args.library_id))
    except ValueError:
        sys.exit(f"invalid --library-id UUID: {args.library_id}")
    mounts = parse_mounts(args.mount)
    check_version(args.skip_version_check)

    # Active library + JSON arrays (do not parse PostgreSQL array text by comma).
    row = psql(
        "select json_build_object('ownerId',\"ownerId\",'importPaths',\"importPaths\","
        "'exclusionPatterns',\"exclusionPatterns\",'deletedAt',\"deletedAt\")::text "
        f"from library where id='{library_id}';").strip()
    if not row:
        sys.exit(f"library {library_id} not found")
    library = json.loads(row)
    if library["deletedAt"] is not None:
        sys.exit(f"library {library_id} is deleted")
    import_containers = [posixpath.normpath(p) for p in library["importPaths"]]
    if not import_containers:
        sys.exit(f"library {library_id} has no import paths configured")
    host_roots = [to_host(c, mounts) for c in import_containers]
    for r in host_roots:
        if not os.path.isdir(r):
            sys.exit(f"import path host dir missing: {r}")

    index = open_index(args.index, library_id)
    current, prior, hashed = scan_disk(
        host_roots, index, library_id, mounts, library["exclusionPatterns"])
    moves, ambiguous = detect_moves(current, prior)
    print(f"index: {len(prior)} known -> {len(current)} on disk "
          f"({hashed} hashed this run); detected {len(moves)} move(s), "
          f"{len(ambiguous)} ambiguous")
    for h, olds, news, why in ambiguous:
        print(f"  ? {why}: {olds} -> {news}")

    if not prior:
        if args.execute:
            write_index(index, library_id, current)
            print("first run: baseline recorded; re-run after moves to detect them")
        else:
            print("first run: index is empty and dry-run does not write it, so no "
                  "baseline exists yet. Run once with --execute to record the "
                  "baseline (writes only the local sqlite index, not Immich).")
        return

    def disp(p):
        for r in sorted(host_roots, key=len, reverse=True):
            if p == r or p.startswith(r + "/"):
                return p[len(r) + 1:]
        return p

    actions, notes = classify(moves, mounts, library_id)
    for n in notes:
        print("  !", n)
    for kind, src_id, dst_id, old_h, new_h, _new_c, _ck in actions:
        tag = "repath" if kind == "repath" else "repath+del-dup"
        print(f"  {tag} {disp(old_h)} -> {disp(new_h)}"
              + (f"  (delete dup {dst_id})" if dst_id else ""))

    if not args.execute:
        # advance nothing on dry run, so --execute still sees these moves
        print("dry run; re-run with --execute to apply + advance the index")
        return
    if not actions:
        # Advance ordinary additions/deletions, but retain unresolved old/new
        # evidence so REFUSE/ambiguous cases are logged again next run.
        write_index(index, library_id,
                    index_after_results(current, prior, moves, ambiguous, actions))
        print("no repaths applied; index advanced without consuming unresolved moves")
        return

    unit_was_active = subprocess.run(
        ["systemctl", "is-active", "--quiet", SERVER_UNIT]).returncode == 0
    if unit_was_active and not args.stop_server and not args.allow_running:
        sys.exit(f"{SERVER_UNIT} is running; use --stop-server (recommended) "
                 "or --allow-running")
    stopped_here = False
    try:
        if unit_was_active and args.stop_server:
            # Order matters: disarm the socket first so nothing can race in
            # between. Stopping the container also stops immich-proxy.service,
            # which Requires= it.
            subprocess.run(["systemctl", "stop", PROXY_SOCKET, SERVER_UNIT],
                           check=True)
            stopped_here = True

        # Close the scan/user-edit race: after stopping Immich, re-read every
        # source and destination and repeat all curation checks.
        if stopped_here:
            rechecked_actions, rechecked_notes = classify(moves, mounts, library_id)
            for note in rechecked_notes:
                print("  ! recheck:", note)
            if rechecked_actions != actions:
                print(f"execute-time recheck changed actions: {len(actions)} -> "
                      f"{len(rechecked_actions)}")
            actions = rechecked_actions
        if not actions:
            write_index(index, library_id,
                        index_after_results(current, prior, moves, ambiguous, actions))
            print("no safe repaths remain after execute-time recheck")
            return

        # --- snapshot + dump before any DB write ----------------------------
        ts = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
        subprocess.run(["zfs", "snapshot", f"{ZFS_DATASET}@immich-detect-moves-{ts}"],
                       check=True)
        dump = f"/firstpool/family/immich/immich-db-pre-detect-moves-{ts}.sql.gz"
        with open(dump, "wb") as f:
            p1 = subprocess.Popen(["podman", "exec", "immich-database", "pg_dump",
                                   "-U", "postgres", "immich"], stdout=subprocess.PIPE)
            subprocess.run(["gzip"], stdin=p1.stdout, stdout=f, check=True)
            if p1.wait() != 0:
                raise RuntimeError("pg_dump failed")
        print(f"snapshot {ZFS_DATASET}@immich-detect-moves-{ts}; db dump {dump}")

        # Persist the recovery plan before committing anything.
        undo = f"/firstpool/family/immich/immich-detect-moves-undo-{ts}.tsv"
        with open(undo, "w") as u:
            for _k, src_id, dst_id, old_h, _new_h, new_c, _ck in actions:
                u.write(f"{src_id}\t{to_container(old_h, mounts)}\t{new_c}\t{dst_id or ''}\n")
            u.flush()
            os.fsync(u.fileno())

        # --- one guarded transaction: delete dups, repath sources -----------
        dup_ids = [a[2] for a in actions if a[0] == "repath_del_dup"]
        dups_csv = copy_csv((dup_id,) for dup_id in dup_ids)
        moves_csv = copy_csv((src_id, to_container(old_h, mounts), new_c, ck)
                             for _k, src_id, _d, old_h, _nh, new_c, ck in actions)
        sql = (
            "begin;\n"
            "create temp table dups(id uuid primary key);\n"
            "copy dups from stdin with (format csv);\n" + dups_csv + "\\.\n"
            "create temp table moves(id uuid primary key, oldp text, newp text, ckhex text);\n"
            "copy moves from stdin with (format csv);\n" + moves_csv + "\\.\n"
            + f"""do $$
declare n integer;
begin
  delete from asset a using dups d
  where a.id=d.id and a."libraryId"='{library_id}' and a."isExternal"=true;
  get diagnostics n = row_count;
  if n <> {len(dup_ids)} then
    raise exception 'deleted % duplicates, expected {len(dup_ids)}', n;
  end if;

  update asset a set "originalPath"=m.newp,
                     checksum=decode(m.ckhex,'hex'),
                     "checksumAlgorithm"='sha1-path',
                     "isOffline"=false,
                     "deletedAt"=null
  from moves m
  where a.id=m.id and a."originalPath"=m.oldp
    and a."libraryId"='{library_id}' and a."isExternal"=true;
  get diagnostics n = row_count;
  if n <> {len(actions)} then
    raise exception 'repathed % rows, expected {len(actions)}', n;
  end if;
end $$;
commit;\n""")
        psql(sql)
        print(f"repathed {len(actions)} asset(s); deleted {len(dup_ids)} duplicate(s)")

        if args.move_sidecars:
            for _k, _src_id, _dst_id, old_h, new_h, _new_c, _ck in actions:
                if move_sidecar(old_h, new_h):
                    print(f"  moved sidecar {disp(old_h)}{SIDECAR_SUFFIX}")
        print(f"undo log: {undo}")

        write_index(index, library_id,
                    index_after_results(current, prior, moves, ambiguous, actions))
        print("index advanced; unresolved moves retained for future runs")
    finally:
        if stopped_here:
            subprocess.run(["systemctl", "start", PROXY_SOCKET], check=True)
            print(f"re-armed {PROXY_SOCKET}; Immich starts on the next request")


if __name__ == "__main__":
    try:
        main()
    except PsqlError as e:
        sys.exit(str(e))
