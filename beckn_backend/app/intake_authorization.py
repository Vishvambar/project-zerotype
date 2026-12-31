"""Minimal append-only audit of media upload acknowledgments.

This records the authenticated seller's affirmative API request before the
private AI service receives media. It does not prove legal consent, certify
a privacy policy, or implement withdrawal/erasure. Never store raw media,
story content, phone numbers, access tokens or IP addresses here.
"""

from __future__ import annotations

import sqlite3
import time
from collections.abc import Callable
from contextlib import closing
from datetime import UTC, datetime
from pathlib import Path
from uuid import UUID, uuid4

from app.commerce import CommerceError

NOTICE_VERSION = "artisan-intake-v1"
WINDOW_SECONDS = 60


class IntakeAuthorization:
    """Dedicated durable intake authorization audit, separate from commerce state."""

    def __init__(
        self,
        path: Path,
        seller_limit: int = 4,
        global_limit: int = 20,
        clock: Callable[[], float] = time.time,
    ):
        if (
            type(seller_limit) is not int
            or type(global_limit) is not int
            or not 1 <= seller_limit <= global_limit <= 1000
        ):
            raise ValueError("Invalid AI intake attempt limits")
        self.path = path
        self.seller_limit = seller_limit
        self.global_limit = global_limit
        self.clock = clock
        try:
            with closing(sqlite3.connect(path, timeout=5)) as db, db:
                db.execute("""CREATE TABLE IF NOT EXISTS intake_authorizations(
                    attempt_id TEXT PRIMARY KEY, seller_id TEXT NOT NULL,
                    session_id TEXT NOT NULL, notice_version TEXT NOT NULL,
                    language TEXT NOT NULL, photo_count INTEGER NOT NULL,
                    includes_story INTEGER NOT NULL, includes_voice INTEGER NOT NULL,
                    authorized_at TEXT NOT NULL)""")
                db.execute("""CREATE TABLE IF NOT EXISTS ai_admission_attempts(
                    attempt_id TEXT PRIMARY KEY, seller_id TEXT NOT NULL,
                    kind TEXT NOT NULL CHECK(kind IN ('create','retry')),
                    created_epoch INTEGER NOT NULL)""")
                db.execute(
                    "CREATE INDEX IF NOT EXISTS ai_admissions_window ON ai_admission_attempts(created_epoch,seller_id)"
                )
        except sqlite3.Error as exc:
            raise CommerceError("INTAKE_AUDIT_UNAVAILABLE", 503) from exc

    @staticmethod
    def _session_id(session):
        try:
            if str(UUID(session)) != session:
                raise ValueError
        except (ValueError, TypeError, AttributeError) as exc:
            raise CommerceError("INVALID_LISTING_SCOPE", 422) from exc

    def _admit(self, db, seller, kind, now):
        """Durable shared rolling-window admission, not a GPU concurrency claim.

        Each admitted create/retry costs one slot even if the response is lost or
        the private worker rejects it. No raw media, session key or token here.
        All callers hold BEGIN IMMEDIATE in the same audit database.
        """
        cutoff = now - WINDOW_SECONDS
        # These transient counters are not the permanent consent-attempt ledger.
        db.execute(
            "DELETE FROM ai_admission_attempts WHERE created_epoch<=?", (cutoff,)
        )
        total, own = db.execute(
            "SELECT COUNT(*),COALESCE(SUM(CASE WHEN seller_id=? THEN 1 ELSE 0 END),0) FROM ai_admission_attempts",
            (seller,),
        ).fetchone()
        if total >= self.global_limit or own >= self.seller_limit:
            raise CommerceError("AI_ADMISSION_LIMIT", 429)
        db.execute(
            "INSERT INTO ai_admission_attempts VALUES(?,?,?,?)",
            (str(uuid4()), seller, kind, now),
        )

    def record_retry(self, seller, session):
        """Gate a retry before sending any expensive command to the AI worker."""
        self._session_id(session)
        try:
            with closing(sqlite3.connect(self.path, timeout=5)) as db, db:
                db.execute("BEGIN IMMEDIATE")
                self._admit(db, seller, "retry", int(self.clock()))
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
        self._session_id(session)
        attempt = str(uuid4())
        try:
            with closing(sqlite3.connect(self.path, timeout=5)) as db, db:
                db.execute("BEGIN IMMEDIATE")
                self._admit(db, seller, "create", int(self.clock()))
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
