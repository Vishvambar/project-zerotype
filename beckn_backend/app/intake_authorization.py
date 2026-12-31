"""Minimal append-only audit of media upload acknowledgments.

This records the authenticated seller's affirmative API request before the
private AI service receives media. It does not prove legal consent, certify
a privacy policy, or implement withdrawal/erasure. Never store raw media,
story content, phone numbers, access tokens or IP addresses here.
"""

from __future__ import annotations

import sqlite3
from contextlib import closing
from datetime import UTC, datetime
from pathlib import Path
from uuid import UUID, uuid4

from app.commerce import CommerceError

NOTICE_VERSION = "artisan-intake-v1"


class IntakeAuthorization:
    """Dedicated durable intake authorization audit, separate from commerce state."""

    def __init__(self, path: Path):
        self.path = path
        try:
            with closing(sqlite3.connect(path, timeout=5)) as db, db:
                db.execute("""CREATE TABLE IF NOT EXISTS intake_authorizations(
                    attempt_id TEXT PRIMARY KEY, seller_id TEXT NOT NULL,
                    session_id TEXT NOT NULL, notice_version TEXT NOT NULL,
                    language TEXT NOT NULL, photo_count INTEGER NOT NULL,
                    includes_story INTEGER NOT NULL, includes_voice INTEGER NOT NULL,
                    authorized_at TEXT NOT NULL)""")
        except sqlite3.Error as exc:
            raise CommerceError("INTAKE_AUDIT_UNAVAILABLE", 503) from exc

    def record(
        self,
        seller,
        session,
        version,
        language,
        photo_count,
        includes_story,
        includes_voice,
    ):
        """Persist an upload attempt before forwarding; fail closed if unavailable."""
        if version != NOTICE_VERSION:
            raise CommerceError("INTAKE_NOTICE_REQUIRED", 422)
        try:
            if str(UUID(session)) != session:
                raise ValueError
        except (ValueError, TypeError, AttributeError) as exc:
            raise CommerceError("INVALID_LISTING_SCOPE", 422) from exc
        attempt = str(uuid4())
        try:
            with closing(sqlite3.connect(self.path, timeout=5)) as db, db:
                db.execute(
                    "INSERT INTO intake_authorizations VALUES (?,?,?,?,?,?,?,?,?)",
                    (
                        attempt,
                        seller,
                        session,
                        version,
                        language,
                        photo_count,
                        int(includes_story),
                        int(includes_voice),
                        datetime.now(UTC).isoformat(),
                    ),
                )
        except sqlite3.Error as exc:
            raise CommerceError("INTAKE_AUDIT_UNAVAILABLE", 503) from exc
        return attempt
