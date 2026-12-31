"""Durable seller/partner support, not an ONDC IGM wire implementation.

Local tickets and partner-reported network references are distinct. A case
never changes stock, refunds, payout or order state. Only an assigned partner
can respond; seller explicitly accepts a proposed resolution. No time limit is
invented from general consumer guidance.
"""

from __future__ import annotations

import sqlite3
from contextlib import closing
from pathlib import Path
from uuid import uuid4

from app.commerce import CommerceError, CommerceStore, _digest, _json, _now

CATEGORIES = {
    "listing",
    "stock",
    "pickup",
    "return",
    "settlement",
    "technical",
    "other",
}
SCHEMA = """
CREATE TABLE IF NOT EXISTS support_cases(
 seller_id TEXT NOT NULL, case_id TEXT NOT NULL, partner_id TEXT NOT NULL,
 category TEXT NOT NULL, summary TEXT NOT NULL, order_id TEXT, catalog_id TEXT,
 state TEXT NOT NULL CHECK(state IN ('OPEN','IN_REVIEW','WAITING_SELLER','PROPOSED','CLOSED')),
 escalation_requested INTEGER NOT NULL DEFAULT 0 CHECK(escalation_requested IN (0,1)),
 partner_reported_reference TEXT, revision INTEGER NOT NULL DEFAULT 1,
 created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
 PRIMARY KEY(seller_id,case_id)
);
CREATE TABLE IF NOT EXISTS support_actions(
 action_id TEXT PRIMARY KEY, seller_id TEXT NOT NULL, case_id TEXT NOT NULL,
 actor TEXT NOT NULL CHECK(actor IN ('seller','partner')), action TEXT NOT NULL,
 note TEXT, revision INTEGER NOT NULL, created_at TEXT NOT NULL,
 FOREIGN KEY(seller_id,case_id) REFERENCES support_cases(seller_id,case_id),
 UNIQUE(seller_id,case_id,revision)
);
CREATE TABLE IF NOT EXISTS support_commands(
 seller_id TEXT NOT NULL, actor TEXT NOT NULL, command_id TEXT NOT NULL,
 fingerprint TEXT NOT NULL, response_json TEXT NOT NULL,
 PRIMARY KEY(seller_id,actor,command_id)
);
"""


class SupportCases:
    """An independent local support ledger; commerce records are read-only evidence."""

    def __init__(self, path: Path, commerce: CommerceStore):
        self.path = path
        self.commerce = commerce
        with closing(self._connect()) as db:
            db.executescript("BEGIN IMMEDIATE;" + SCHEMA + "COMMIT;")

    def _connect(self):
        """Each command gets a durable SQLite transaction."""
        db = sqlite3.connect(self.path, timeout=10, isolation_level=None)
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA foreign_keys=ON")
        return db

    def _case(self, db, seller, case_id):
        """Read scoped current case, including immutable response history."""
        row = db.execute(
            "SELECT * FROM support_cases WHERE seller_id=? AND case_id=?",
            (seller, case_id),
        ).fetchone()
        if not row or row["partner_id"] != self.commerce._partner(seller):
            raise CommerceError("SUPPORT_CASE_NOT_FOUND", 404)
        result = dict(row)
        result["escalation_requested"] = bool(result["escalation_requested"])
        result["actions"] = [
            dict(x)
            for x in db.execute(
                "SELECT actor,action,note,revision,created_at FROM support_actions WHERE seller_id=? AND case_id=? ORDER BY revision",
                (seller, case_id),
            )
        ]
        return result

    def read(self, seller, case_id, partner=None):
        """Read one owner or assigned partner case."""
        self.commerce._partner(seller, partner)
        with closing(self._connect()) as db:
            db.execute("BEGIN")
            return self._case(db, seller, case_id)

    def list_cases(self, seller, partner=None):
        """Bounded first support page, current status ordered by update time."""
        self.commerce._partner(seller, partner)
        with closing(self._connect()) as db:
            rows = db.execute(
                "SELECT * FROM support_cases WHERE seller_id=? AND partner_id=? ORDER BY updated_at DESC,case_id LIMIT 100",
                (seller, self.commerce._partner(seller)),
            ).fetchall()
            return [
                {**dict(row), "escalation_requested": bool(row["escalation_requested"])}
                for row in rows
            ]

    def _command(self, seller, actor, key, payload, apply):
        """Replay identical commands, rejecting same-key different content."""
        import json

        fingerprint = _digest(payload)
        with closing(self._connect()) as db:
            db.execute("BEGIN IMMEDIATE")
            try:
                row = db.execute(
                    "SELECT * FROM support_commands WHERE seller_id=? AND actor=? AND command_id=?",
                    (seller, actor, key),
                ).fetchone()
                if row:
                    if row["fingerprint"] != fingerprint:
                        raise CommerceError("IDEMPOTENCY_CONFLICT")
                    result = json.loads(row["response_json"])
                else:
                    result = apply(db)
                    db.execute(
                        "INSERT INTO support_commands VALUES(?,?,?,?,?)",
                        (seller, actor, key, fingerprint, _json(result)),
                    )
                db.commit()
                return result
            except Exception:
                db.rollback()
                raise

    @staticmethod
    def _append(db, seller, case, actor, action, note, revision):
        """Preserve every action without changing or erasing prior actor evidence."""
        db.execute(
            "INSERT INTO support_actions VALUES(?,?,?,?,?,?,?,?)",
            (str(uuid4()), seller, case, actor, action, note, revision, _now()),
        )

    def create(self, seller, category, summary, key, *, order_id=None, catalog_id=None):
        """Create a local seller support request; never label it network-submitted."""
        partner = self.commerce._partner(seller)
        if (
            category not in CATEGORIES
            or not isinstance(summary, str)
            or not 1 <= len(summary) <= 500
            or (order_id and catalog_id)
        ):
            raise CommerceError("INVALID_SUPPORT_REQUEST", 422)
        if order_id:
            self.commerce.get_order(seller, order_id)
        if catalog_id:
            self.commerce.get_product(seller, catalog_id)

        def apply(db):
            case_id = str(uuid4())
            now = _now()
            db.execute(
                "INSERT INTO support_cases(seller_id,case_id,partner_id,category,summary,order_id,catalog_id,state,created_at,updated_at) VALUES(?,?,?,?,?,?,?,?,?,?)",
                (
                    seller,
                    case_id,
                    partner,
                    category,
                    summary,
                    order_id,
                    catalog_id,
                    "OPEN",
                    now,
                    now,
                ),
            )
            self._append(db, seller, case_id, "seller", "opened", None, 1)
            return self._case(db, seller, case_id)

        return self._command(
            seller,
            "seller",
            key,
            {
                "op": "open",
                "category": category,
                "summary": summary,
                "order": order_id,
                "catalog": catalog_id,
            },
            apply,
        )

    def action(
        self,
        seller,
        case_id,
        expected,
        action,
        key,
        *,
        partner=None,
        note=None,
        reference=None,
    ):
        """Apply an authorized dialogue step; resolution proposal is not closure."""
        self.commerce._partner(seller, partner)
        actor = "partner" if partner else "seller"
        if note is not None and (
            not isinstance(note, str) or not 1 <= len(note) <= 1000
        ):
            raise CommerceError("INVALID_SUPPORT_NOTE", 422)
        if reference is not None and (
            action != "link_partner_reference"
            or not isinstance(reference, str)
            or not 1 <= len(reference) <= 128
        ):
            raise CommerceError("INVALID_SUPPORT_REFERENCE", 422)

        def apply(db):
            case = self._case(db, seller, case_id)
            if case["revision"] != expected:
                raise CommerceError("STALE_REVISION")
            state = case["state"]
            escalated = case["escalation_requested"]
            network_ref = case["partner_reported_reference"]
            if state == "CLOSED":
                raise CommerceError("SUPPORT_CASE_CLOSED")
            if actor == "partner":
                if action == "acknowledge" and state == "OPEN":
                    state = "IN_REVIEW"
                elif (
                    action == "request_info"
                    and state in {"OPEN", "IN_REVIEW", "PROPOSED"}
                    and note
                ):
                    state = "WAITING_SELLER"
                elif (
                    action == "propose_resolution"
                    and state in {"OPEN", "IN_REVIEW", "WAITING_SELLER"}
                    and note
                ):
                    state = "PROPOSED"
                elif action == "respond" and note:
                    state = "IN_REVIEW"
                elif (
                    action == "link_partner_reference"
                    and reference
                    and (case["order_id"] or case["catalog_id"])
                    and network_ref in {None, reference}
                ):
                    network_ref = reference
                else:
                    raise CommerceError("INVALID_SUPPORT_TRANSITION")
            elif action == "provide_info" and note:
                state = "IN_REVIEW"
            elif action == "accept_resolution" and state == "PROPOSED":
                state = "CLOSED"
            elif action == "reject_resolution" and state == "PROPOSED" and note:
                state = "IN_REVIEW"
            elif action == "request_escalation" and note:
                escalated = True
                state = "IN_REVIEW"
            else:
                raise CommerceError("INVALID_SUPPORT_TRANSITION")
            new_revision = expected + 1
            db.execute(
                "UPDATE support_cases SET state=?,escalation_requested=?,partner_reported_reference=?,revision=?,updated_at=? WHERE seller_id=? AND case_id=?",
                (
                    state,
                    int(escalated),
                    network_ref,
                    new_revision,
                    _now(),
                    seller,
                    case_id,
                ),
            )
            self._append(db, seller, case_id, actor, action, note, new_revision)
            return self._case(db, seller, case_id)

        return self._command(
            seller,
            actor,
            key,
            {
                "op": action,
                "case": case_id,
                "expected": expected,
                "note": note,
                "reference": reference,
            },
            apply,
        )
