#!/usr/bin/env python3
"""Detect files that were *moved/renamed in place* inside an Immich external
library and repath the existing asset row — preserving its id and therefore its
albums, faces/people, favorites, descriptions, tags, and stacks — instead of
letting the nightly scan orphan the old asset and re-import a bare new one.

WHY THIS EXISTS
  External-library asset identity in Immich is the *path*, not the content:
  the scan stores a SYNTHETIC checksum, sha1("path:"+originalPath)
  (checksumAlgorithm=sha1Path), and never content-hashes external files. So when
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
  - Reads the filesystem (hashes only new/changed files, by size+mtime).
  - Reads + writes Postgres directly via `podman exec immich-database psql`
    (no API key needed): repaths the source asset and, when the scan already
    created a duplicate at the destination, deletes that duplicate first.
  - Optionally relocates a left-behind .xmp sidecar next to the moved file.
  - Does NOT move, rename, or delete any of your photo/video originals — you
    already did the move in Finder; this only reconciles Immich to it.

SAFETY
  Dry-run by default. On --execute, before any DB write it takes a zfs snapshot
  and a gzipped pg_dump, wraps the delete+repath in ONE transaction with
  row-count guards (rolls back on mismatch), and writes an undo log. The
  content-hash index is only advanced on --execute, so a dry-run preview does
  not consume the detected moves.

Written/verified against Immich v3.0.3 (asset.originalPath/checksum/
checksumAlgorithm/isOffline/deletedAt/libraryId, unique(ownerId,libraryId,
checksum) WHERE libraryId IS NOT NULL, library.importPaths). Refuses to run
against an untested server version unless --skip-version-check.
"""

import argparse
import datetime
import hashlib
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import urllib.request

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
SIDECAR_SUFFIX = ".xmp"


def psql(sql: str, input_data: str | None = None) -> str:
    data = (sql if input_data is None else sql + "\n" + input_data)
    r = subprocess.run(PSQL, input=data.encode(), capture_output=True)
    if r.returncode != 0:
        sys.exit(f"psql failed:\n{r.stderr.decode()}")
    return r.stdout.decode()


def _map(prefixes, src_i, dst_i, path):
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
    return c


def to_host(container_path, mounts):
    h = _map(mounts, 1, 0, container_path)
    if h is None:
        sys.exit(f"{container_path}: not under any known container mount "
                 f"({', '.join(c for _, c in mounts)})")
    return h


def sha256_of(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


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
def open_index(path: str) -> sqlite3.Connection:
    db = sqlite3.connect(path)
    db.execute("create table if not exists files("
               "path text primary key, sha256 text not null, "
               "size integer not null, mtime real not null)")
    return db


def scan_disk(host_roots, index: sqlite3.Connection):
    """Return {host_path: sha256} for every asset file under host_roots,
    reusing the indexed hash when size+mtime are unchanged (only new/changed
    files are hashed)."""
    prior = {p: (h, sz, mt) for p, h, sz, mt
             in index.execute("select path, sha256, size, mtime from files")}
    current = {}
    hashed = 0
    for root in host_roots:
        for dirpath, _dirs, names in os.walk(root):
            for name in names:
                if name.startswith(".") or name.endswith(SIDECAR_SUFFIX):
                    continue
                fp = os.path.join(dirpath, name)
                try:
                    st = os.stat(fp)
                except FileNotFoundError:
                    continue
                p = prior.get(fp)
                if p and p[1] == st.st_size and p[2] == st.st_mtime:
                    current[fp] = p[0]
                else:
                    current[fp] = sha256_of(fp)
                    hashed += 1
    return current, prior, hashed


def write_index(index: sqlite3.Connection, current):
    index.execute("delete from files")
    index.executemany(
        "insert into files(path, sha256, size, mtime) values(?,?,?,?)",
        [(p, h, os.stat(p).st_size, os.stat(p).st_mtime)
         for p, h in current.items() if os.path.exists(p)])
    index.commit()


# ---------------------------------------------------------------------------
def detect_moves(current, prior):
    """Match now-missing indexed paths to freshly-appeared paths by sha256.
    Returns (moves, ambiguous) where moves=[(old_host,new_host,sha)]."""
    prior_by_path = {p: h for p, (h, _sz, _mt) in prior.items()}
    cur_paths = set(current)
    missing = {p: h for p, h in prior_by_path.items() if p not in cur_paths}
    appeared = {p: h for p, h in current.items() if p not in prior_by_path}

    # index missing/appeared by hash
    def by_hash(d):
        m = {}
        for p, h in d.items():
            m.setdefault(h, []).append(p)
        return m

    miss_h, app_h = by_hash(missing), by_hash(appeared)
    # a hash still present somewhere in current (besides the appeared spot) means
    # the file was COPIED, not moved -> don't touch.
    cur_h = by_hash(current)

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
        tsv = "\n".join(paths)
        out = psql(
            "create temp table want(p text);\n"
            "copy want from stdin;\n" + tsv + "\n\\.\n"
            'select a."originalPath", a.id, a."libraryId", a."isOffline", '
            'a."deletedAt" is not null, '
            'exists (select 1 from stack s where s."primaryAssetId" = a.id) '
            'from asset a join want w on a."originalPath" = w.p;')
        for line in out.strip().splitlines():
            if not line:
                continue
            opath, aid, lib, off, trashed, stackprim = line.split("\t")
            rows[opath] = (aid, lib, off == "t", trashed == "t", stackprim == "t")

    actions, notes = [], []
    seen_targets = set()
    for old_h, new_h, sha in moves:
        old_c, new_c = to_container(old_h, mounts), to_container(new_h, mounts)
        if new_c in seen_targets:
            notes.append(f"SKIP {new_h}: two moves target the same path")
            continue
        seen_targets.add(new_c)
        src = rows.get(old_c)
        dst = rows.get(new_c)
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
        src_id, src_lib, _src_off, _src_trashed, _src_stack = src
        if src_lib != library_id:
            notes.append(f"SKIP {old_h}: source asset is in a different library")
            continue
        cksum = sha1_path_hex(new_c)
        if dst is None:
            actions.append(("repath", src_id, None, old_h, new_h, new_c, cksum))
        else:
            dst_id, dst_lib, _o, _t, dst_stack = dst
            if dst_lib != library_id:
                notes.append(f"SKIP {new_h}: destination occupied by an asset in a "
                             f"different library")
                continue
            if dst_stack:
                # Deleting a stack's primary asset would hit the NO ACTION FK on
                # stack.primaryAssetId. Rare for a fresh dup; skip to be safe.
                notes.append(f"SKIP {new_h}: duplicate asset is a stack primary; "
                             f"resolve the stack in Immich, then re-run")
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
    ap.add_argument("--skip-version-check", action="store_true")
    args = ap.parse_args()

    if os.geteuid() != 0:
        sys.exit("run as root (podman/zfs/file access)")

    mounts = ([tuple(m.split("=", 1)) for m in args.mount] if args.mount
              else DEFAULT_MOUNTS)
    check_version(args.skip_version_check)

    # library exists + its import paths
    row = psql("select \"importPaths\" from library where id = "
               f"'{args.library_id}';").strip()
    if not row:
        sys.exit(f"library {args.library_id} not found (select id, name from library;)")
    # importPaths is a Postgres text[] rendered as {\"/external/google\",...}
    import_containers = [s.strip().strip('"') for s in row.strip("{}").split(",") if s.strip()]
    if not import_containers:
        sys.exit(f"library {args.library_id} has no import paths configured")
    host_roots = [to_host(c, mounts) for c in import_containers]
    for r in host_roots:
        if not os.path.isdir(r):
            sys.exit(f"import path host dir missing: {r}")

    index = open_index(args.index)
    current, prior, hashed = scan_disk(host_roots, index)
    moves, ambiguous = detect_moves(current, prior)
    print(f"index: {len(prior)} known -> {len(current)} on disk "
          f"({hashed} hashed this run); detected {len(moves)} move(s), "
          f"{len(ambiguous)} ambiguous")
    for h, olds, news, why in ambiguous:
        print(f"  ? {why}: {olds} -> {news}")

    if not prior:
        if args.execute:
            write_index(index, current)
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

    actions, notes = classify(moves, mounts, args.library_id)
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
        # nothing to repath, but still advance the index to current disk state
        write_index(index, current)
        print("no repaths needed; index advanced")
        return

    # --- snapshot + dump before any DB write --------------------------------
    ts = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    subprocess.run(["zfs", "snapshot", f"{ZFS_DATASET}@immich-detect-moves-{ts}"],
                   check=True)
    dump = f"/firstpool/family/immich/immich-db-pre-detect-moves-{ts}.sql.gz"
    with open(dump, "wb") as f:
        p1 = subprocess.Popen(["podman", "exec", "immich-database", "pg_dump",
                               "-U", "postgres", "immich"], stdout=subprocess.PIPE)
        subprocess.run(["gzip"], stdin=p1.stdout, stdout=f, check=True)
        if p1.wait() != 0:
            sys.exit("pg_dump failed")
    print(f"snapshot {ZFS_DATASET}@immich-detect-moves-{ts}; db dump {dump}")

    # --- one transaction: delete dups, then repath sources ------------------
    dup_ids = [a[2] for a in actions if a[0] == "repath_del_dup"]
    moves_tsv = "\n".join(f"{src_id}\t{new_c}\t{ck}"
                          for _k, src_id, _d, _oh, _nh, new_c, ck in actions)
    dups_tsv = "\n".join(dup_ids)
    sql = "begin;\n"
    if dup_ids:
        sql += ("create temp table dups(id uuid);\n"
                "copy dups from stdin;\n" + dups_tsv + "\n\\.\n"
                "delete from asset where id in (select id from dups);\n")
    sql += ("create temp table moves(id uuid, p text, ckhex text);\n"
            "copy moves from stdin;\n" + moves_tsv + "\n\\.\n"
            + f"""do $$
declare n integer;
begin
  update asset a set "originalPath" = m.p,
                     checksum = decode(m.ckhex, 'hex'),
                     "checksumAlgorithm" = 'sha1Path',
                     "isOffline" = false,
                     "deletedAt" = null
  from moves m where a.id = m.id;
  get diagnostics n = row_count;
  if n <> {len(actions)} then
    raise exception 'repathed % rows, expected {len(actions)}', n;
  end if;
end $$;
commit;\n""")
    psql(sql)
    print(f"repathed {len(actions)} asset(s); deleted {len(dup_ids)} duplicate(s)")

    # --- best-effort: move left-behind sidecars, write undo log -------------
    undo = f"/firstpool/family/immich/immich-detect-moves-undo-{ts}.tsv"
    with open(undo, "w") as u:
        for _k, src_id, dst_id, old_h, new_h, new_c, _ck in actions:
            u.write(f"{src_id}\t{to_container(old_h, mounts)}\t{new_c}\t{dst_id or ''}\n")
            if move_sidecar(old_h, new_h):
                print(f"  moved sidecar {os.path.relpath(old_h)}{SIDECAR_SUFFIX}")
    print(f"undo log: {undo}")

    write_index(index, current)
    print("index advanced to current disk state")


if __name__ == "__main__":
    main()
