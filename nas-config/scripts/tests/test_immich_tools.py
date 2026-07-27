import importlib.util
import json
import sqlite3
import tempfile
import unittest
from pathlib import Path


SCRIPTS = Path(__file__).resolve().parents[1]


def load_script(name):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


detect = load_script("immich-detect-moves")
externalize = load_script("immich-externalize")


class DetectMovesTests(unittest.TestCase):
    def test_sha1_path_matches_immich_convention(self):
        self.assertEqual(
            detect.sha1_path_hex("/external/a.jpg"),
            "8ae31e87a82379d61c4e7ecd5d970f7c563829c1",
        )

    def test_old_single_library_index_is_migrated(self):
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / "index.sqlite"
            db = sqlite3.connect(path)
            db.execute("create table files(path text primary key, sha256 text not null, "
                       "size integer not null, mtime real not null)")
            db.execute("insert into files values('/old','abc',3,1.5)")
            db.commit()
            db.close()

            migrated = detect.open_index(str(path), "00000000-0000-0000-0000-000000000001")
            row = migrated.execute(
                "select library_id,path,sha256,size,mtime_ns,ctime_ns from files"
            ).fetchone()
            self.assertEqual(row, (
                "00000000-0000-0000-0000-000000000001",
                "/old", "abc", 3, 1_500_000_000, 0,
            ))

    def test_unresolved_moves_are_not_consumed(self):
        meta = ("hash", 1, 2, 3)
        prior = {"/old-ok": meta, "/old-refused": meta, "/old-ambiguous": meta}
        current = {"/new-ok": meta, "/new-refused": meta, "/new-ambiguous": meta}
        moves = [
            ("/old-ok", "/new-ok", "hash"),
            ("/old-refused", "/new-refused", "hash"),
        ]
        ambiguous = [("hash", ["/old-ambiguous"], ["/new-ambiguous"], "ambiguous")]
        actions = [("repath", "id", None, "/old-ok", "/new-ok", "/external/new-ok", "ck")]

        result = detect.index_after_results(current, prior, moves, ambiguous, actions)
        self.assertIn("/new-ok", result)
        self.assertNotIn("/old-ok", result)
        self.assertIn("/old-refused", result)
        self.assertNotIn("/new-refused", result)
        self.assertIn("/old-ambiguous", result)
        self.assertNotIn("/new-ambiguous", result)

    def test_auto_faces_and_family_album_do_not_block_fresh_duplicate(self):
        library_id = "00000000-0000-0000-0000-000000000001"
        mounts = [("/host/photos", "/external")]
        old_h, new_h = "/host/photos/old.jpg", "/host/photos/new.jpg"
        checksum = detect.sha1_path_hex("/external/new.jpg")
        base = {
            "ownerId": "00000000-0000-0000-0000-000000000002",
            "libraryId": library_id,
            "isExternal": True,
            "isOffline": False,
            "deletedAt": None,
            "status": "active",
            "checksumAlgorithm": "sha1-path",
            "isStackPrimary": False,
            "curation": [],
        }
        source = dict(base, id="00000000-0000-0000-0000-000000000003",
                      originalPath="/external/old.jpg", checksum="old")
        destination = dict(base, id="00000000-0000-0000-0000-000000000004",
                           originalPath="/external/new.jpg", checksum=checksum)
        captured = {}

        def fake_psql(sql):
            captured["sql"] = sql
            return "\n".join((json.dumps(source), json.dumps(destination)))

        original = detect.psql
        detect.psql = fake_psql
        try:
            actions, notes = detect.classify([(old_h, new_h, "content")], mounts, library_id)
        finally:
            detect.psql = original

        self.assertEqual(len(actions), 1)
        self.assertFalse(notes)
        self.assertIn("c3e845fd-8bbd-4c9d-968f-c6535e73e477", captured["sql"])
        self.assertIn('af."sourceType"=\'manual\'', captured["sql"])

    def test_explicit_curation_refuses_duplicate_and_logs_reason(self):
        library_id = "00000000-0000-0000-0000-000000000001"
        mounts = [("/host/photos", "/external")]
        checksum = detect.sha1_path_hex("/external/new.jpg")
        source = {
            "originalPath": "/external/old.jpg", "id": "source", "ownerId": "owner",
            "libraryId": library_id, "isExternal": True, "isOffline": True,
            "deletedAt": "2026-01-01", "status": "active", "checksum": "old",
            "checksumAlgorithm": "sha1-path", "isStackPrimary": False, "curation": [],
        }
        destination = {
            "originalPath": "/external/new.jpg", "id": "destination", "ownerId": "owner",
            "libraryId": library_id, "isExternal": True, "isOffline": False,
            "deletedAt": None, "status": "active", "checksum": checksum,
            "checksumAlgorithm": "sha1-path", "isStackPrimary": False,
            "curation": ["favorite", "non-automatic album"],
        }
        original = detect.psql
        detect.psql = lambda _sql: "\n".join((json.dumps(source), json.dumps(destination)))
        try:
            actions, notes = detect.classify(
                [("/host/photos/old.jpg", "/host/photos/new.jpg", "content")],
                mounts, library_id,
            )
        finally:
            detect.psql = original

        self.assertFalse(actions)
        self.assertIn("favorite, non-automatic album", notes[0])

    def test_intentionally_trashed_source_is_refused(self):
        library_id = "00000000-0000-0000-0000-000000000001"
        source = {
            "originalPath": "/external/old.jpg", "id": "source", "ownerId": "owner",
            "libraryId": library_id, "isExternal": True, "isOffline": True,
            "deletedAt": "2026-01-01", "status": "trashed", "checksum": "old",
            "checksumAlgorithm": "sha1-path", "isStackPrimary": False, "curation": [],
        }
        original = detect.psql
        detect.psql = lambda _sql: json.dumps(source)
        try:
            actions, notes = detect.classify(
                [("/host/photos/old.jpg", "/host/photos/new.jpg", "content")],
                [("/host/photos", "/external")], library_id,
            )
        finally:
            detect.psql = original
        self.assertFalse(actions)
        self.assertIn("possibly intentionally trashed", notes[0])


class ExternalizeTests(unittest.TestCase):
    def test_rollback_includes_current_successfully_moved_file(self):
        with tempfile.TemporaryDirectory() as td:
            old = Path(td) / "old.jpg"
            new = Path(td) / "new.jpg"
            new.write_bytes(b"moved")
            errors = externalize.rollback_moves([(str(old), str(new))])
            self.assertFalse(errors)
            self.assertEqual(old.read_bytes(), b"moved")
            self.assertFalse(new.exists())

    def test_rollback_removes_partial_cross_filesystem_copy(self):
        with tempfile.TemporaryDirectory() as td:
            old = Path(td) / "old.jpg"
            new = Path(td) / "new.jpg"
            old.write_bytes(b"complete source")
            new.write_bytes(b"partial")
            errors = externalize.rollback_moves([(str(old), str(new))])
            self.assertFalse(errors)
            self.assertEqual(old.read_bytes(), b"complete source")
            self.assertFalse(new.exists())

    def test_csv_transport_preserves_commas_quotes_and_backslashes(self):
        rendered = externalize.copy_csv([
            (r'/external/a,b "quote" \\ photo.jpg', "/external/new.jpg")
        ])
        self.assertIn('"/external/a,b ""quote""', rendered)
        self.assertIn("\\\\ photo.jpg", rendered)


if __name__ == "__main__":
    unittest.main()
