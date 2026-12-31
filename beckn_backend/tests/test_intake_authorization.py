"""Minimal audit durability; no raw data or real seller identifiers."""

import sqlite3
import tempfile
import unittest
from pathlib import Path
from uuid import uuid4

from app.commerce import CommerceError
from app.intake_authorization import NOTICE_VERSION, IntakeAuthorization


class IntakeAuditTests(unittest.TestCase):
    def test_attempts_persist_and_missing_notice_does_not_record(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "audit.sqlite"
            audit = IntakeAuthorization(path)
            session = str(uuid4())
            with self.assertRaises(CommerceError):
                audit.record("s1", session, "wrong", "mr", 1, True, False)
            first = audit.record("s1", session, NOTICE_VERSION, "mr", 1, True, False)
            second = IntakeAuthorization(path).record(
                "s1", session, NOTICE_VERSION, "mr", 1, True, False
            )
            self.assertNotEqual(first, second)
            with sqlite3.connect(path) as db:
                records = db.execute(
                    "SELECT seller_id,session_id,notice_version,language,photo_count,includes_story,includes_voice FROM intake_authorizations"
                ).fetchall()
                columns = {
                    r[1] for r in db.execute("PRAGMA table_info(intake_authorizations)")
                }
            self.assertEqual(
                records, [("s1", session, NOTICE_VERSION, "mr", 1, 1, 0)] * 2
            )
            self.assertFalse(
                columns
                & {"audio", "photo", "transcript", "story", "token", "ip_address"}
            )

    def test_unavailable_audit_fails_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            audit = IntakeAuthorization(Path(tmp) / "audit.sqlite")
            audit.path.unlink()
            # An unavailable storage path must not silently permit media upload.
            audit.path.mkdir()
            with self.assertRaises(CommerceError) as caught:
                audit.record("s1", str(uuid4()), NOTICE_VERSION, "en", 1, False, True)
            self.assertEqual(caught.exception.status, 503)


if __name__ == "__main__":
    unittest.main()
