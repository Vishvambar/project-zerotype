"""Recovery drills on synthetic data only; no external calls or credentials."""

from __future__ import annotations

import json
import sqlite3
import tempfile
import unittest
from contextlib import closing
from pathlib import Path
from uuid import uuid4

from test_commerce import line, prepared_png, receipt

from app.commerce import CommerceStore
from app.intake_authorization import NOTICE_VERSION, IntakeAuthorization
from app.support_cases import SupportCases
from scripts.merchant_recovery import NAMES, backup, restore, verify


class MerchantRecoveryTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.db = self.root / "source.sqlite"
        self.bundle = self.root / "snapshot"
        self.recovered = self.root / "recovered"
        self.store = CommerceStore(self.db, {"s1": "p1", "s2": "p2"})
        self.support = SupportCases(Path(str(self.db) + ".support.sqlite"), self.store)
        self.intake = IntakeAuthorization(Path(str(self.db) + ".intake-audit.sqlite"))
        r = self.store.import_receipt(
            "s1", receipt(), "import", session_id="session-fixture"
        )
        self.media = prepared_png()
        r = self.store.stage_prepared_media(
            "s1", "pot", r["revision"], r["receipt_hash"], self.media, "stage"
        )
        q = self.store.request_visibility("s1", "pot", r["revision"], True, "publish")
        self.store.visibility_result(
            "s1", "p1", "pot", q["event_id"], True, "VISIBLE", "ext1", "visible"
        )
        self.order = self.store.reserve_order(
            "s1", "p1", "order1", [line(quantity=2)], "reserve"
        )
        self.ticket = self.support.create(
            "s1", "pickup", "Fixture question", "support", order_id="order1"
        )
        self.intake.record("s1", str(uuid4()), NOTICE_VERSION, "en", 1, True, False)

    def snapshot(self):
        return backup(self.db, self.bundle, writers_stopped=True)

    def test_restore_preserves_stock_commands_media_support_and_consent(self):
        # Keep a WAL connection open; the backup includes committed pages.
        with closing(sqlite3.connect(self.db)) as watcher:
            watcher.execute("PRAGMA wal_autocheckpoint=0")
            watcher.execute("BEGIN")
            watcher.execute("SELECT COUNT(*) FROM commerce_products").fetchone()
            self.store.reserve_order(
                "s1", "p1", "order2", [line(quantity=1)], "reserve2"
            )
            self.assertTrue(Path(str(self.db) + "-wal").is_file())
            self.snapshot()
        self.assertEqual(verify(self.bundle)["schema_version"], 3)
        path = restore(self.bundle, self.recovered)
        recovered = CommerceStore(path, {"s1": "p1", "s2": "p2"})
        self.assertEqual(recovered.get_product("s1", "pot")["reserved"], 3)
        self.assertEqual(recovered.get_order("s1", "order1"), self.order)
        self.assertEqual(
            recovered.reserve_order(
                "s1", "p1", "order1", [line(quantity=2)], "reserve"
            ),
            self.order,
        )
        self.assertEqual(recovered.get_product("s1", "pot")["reserved"], 3)
        self.assertEqual(recovered.list_products("s2"), [])
        asset_id = recovered.get_product("s1", "pot")["prepared_asset"]["asset_id"]
        self.assertEqual(recovered.partner_asset("s1", "p1", asset_id)[0], self.media)
        support = SupportCases(Path(str(path) + ".support.sqlite"), recovered)
        self.assertEqual(support.read("s1", self.ticket["case_id"]), self.ticket)
        self.assertEqual(support.list_cases("s2"), [])
        with closing(sqlite3.connect(str(path) + ".intake-audit.sqlite")) as conn:
            self.assertEqual(
                conn.execute("SELECT COUNT(*) FROM intake_authorizations").fetchone()[
                    0
                ],
                1,
            )
        # Existing source and restored directory cannot be overwritten.
        with self.assertRaises(FileExistsError):
            restore(self.bundle, self.recovered)
        self.assertEqual(self.store.get_product("s1", "pot")["reserved"], 3)

    def test_refuses_unconfirmed_or_existing_destination(self):
        with self.assertRaises(ValueError):
            backup(self.db, self.bundle, writers_stopped=False)
        self.assertFalse(self.bundle.exists())
        self.bundle.mkdir(mode=0o700)
        marker = self.bundle / "existing.txt"
        marker.write_text("do not overwrite")
        with self.assertRaises(FileExistsError):
            self.snapshot()
        self.assertEqual(marker.read_text(), "do not overwrite")

    def test_hash_tamper_missing_file_and_incomplete_bundle(self):
        self.snapshot()
        target = self.bundle / NAMES[0]
        with target.open("ab") as f:
            f.write(b"corruption")
        with self.assertRaises(ValueError):
            verify(self.bundle)
        with self.assertRaises(ValueError):
            restore(self.bundle, self.recovered)
        self.assertFalse(self.recovered.exists())
        (self.bundle / NAMES[1]).unlink()
        with self.assertRaises(ValueError):
            verify(self.bundle)

    def test_rejects_invalid_cross_db_reference_and_asset_hash_even_with_valid_sqlite(
        self,
    ):
        with closing(sqlite3.connect(str(self.db) + ".support.sqlite")) as conn, conn:
            conn.execute("UPDATE support_cases SET order_id='missing'")
        with self.assertRaisesRegex(ValueError, "Support order"):
            self.snapshot()
        self.assertFalse(self.bundle.exists())
        with closing(sqlite3.connect(str(self.db) + ".support.sqlite")) as conn, conn:
            conn.execute("UPDATE support_cases SET order_id='order1'")
        with closing(sqlite3.connect(str(self.db))) as conn, conn:
            conn.execute("UPDATE commerce_assets SET data=?", (b"invalid",))
        with self.assertRaisesRegex(ValueError, "asset integrity"):
            self.snapshot()
        self.assertFalse(self.bundle.exists())

    def test_invalid_manifest_and_permissions(self):
        self.snapshot()
        manifest_path = self.bundle / "manifest.json"
        manifest = json.loads(manifest_path.read_text())
        manifest["files"]["extra"] = {}
        manifest_path.write_text(json.dumps(manifest))
        with self.assertRaises(ValueError):
            verify(self.bundle)
        manifest["files"].pop("extra")
        manifest_path.write_text(json.dumps(manifest))
        (self.bundle / NAMES[0]).chmod(0o644)
        with self.assertRaisesRegex(ValueError, "private"):
            verify(self.bundle)


if __name__ == "__main__":
    unittest.main()
