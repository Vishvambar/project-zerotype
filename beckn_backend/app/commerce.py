"""Durable, tenant-scoped commerce domain for the artisan workspace.

This is not an ONDC wire adapter. Only trusted authenticated principals and
server-verified listing receipts may reach these commands. The existing legacy
BPP routes are deliberately not mounted on this store yet. A partner adapter
must translate its documented contract into these internal events.
"""

from __future__ import annotations

import hashlib
import io
import json
import sqlite3
from collections.abc import Callable
from contextlib import contextmanager
from datetime import UTC, datetime, timedelta
from decimal import Decimal, InvalidOperation
from pathlib import Path
from typing import Annotated, Literal
from uuid import uuid4

from PIL import Image, UnidentifiedImageError
from pydantic import BaseModel, ConfigDict, Field, StringConstraints, ValidationError

ID = Annotated[
    str, StringConstraints(min_length=1, max_length=128, pattern=r"^[A-Za-z0-9_.:-]+$")
]
Qty = Annotated[int, Field(strict=True, ge=0, le=1_000_000)]
PositiveQty = Annotated[int, Field(strict=True, gt=0, le=1_000_000)]
Paise = Annotated[int, Field(strict=True, gt=0, le=10**10)]
Revision = Annotated[int, Field(strict=True, ge=0, le=10**12)]
SignedPaise = Annotated[int, Field(strict=True, ge=-(10**12), le=10**12)]
Text = Annotated[
    str, StringConstraints(strip_whitespace=True, min_length=1, max_length=1000)
]
Reason = Annotated[
    str, StringConstraints(strip_whitespace=True, min_length=1, max_length=300)
]


class StrictModel(BaseModel):
    """Reject unexpected mutation input, especially caller-supplied ownership."""

    model_config = ConfigDict(extra="forbid", strict=True)


class ApprovedReceipt(BaseModel):
    """Known fields from the private AI server's LocalListingRecord receipt."""

    model_config = ConfigDict(extra="ignore", strict=True)
    catalog_id: ID
    seller_id: ID
    session_revision: Revision
    draft_version: Revision
    status: Literal["LOCAL_LISTING_SAVED"]
    external_marketplace_status: Literal["NOT_SUBMITTED"]
    product_name: Text
    description_en: Text
    category: Text
    domain_code: Annotated[str, StringConstraints(pattern=r"^ONDC:RET[0-9]{2}$")]
    final_price_inr: int | float
    stock_count: PositiveQty
    studio_image_url: (
        Annotated[str, StringConstraints(min_length=1, max_length=2048)] | None
    ) = None
    materials: Annotated[list[Text], Field(max_length=20)] = Field(default_factory=list)
    dimensions: Annotated[str, StringConstraints(max_length=500)] | None = None
    primary_color: Annotated[str, StringConstraints(max_length=200)] | None = None


class OrderLine(StrictModel):
    """A quote line with exact expected price and quantity, not buyer payment."""

    catalog_id: ID
    quantity: PositiveQty
    unit_price_paise: Paise


class StatementLine(StrictModel):
    """Partner-reported credit/debit with an independently traceable line reference."""

    reference: ID
    kind: Literal[
        "MERCHANDISE",
        "FEE",
        "TAX",
        "LOGISTICS",
        "REFUND",
        "REVERSAL",
        "ADJUSTMENT",
        "CREDIT",
    ]
    amount_paise: SignedPaise


class CommerceError(Exception):
    """Safe error code/status returned by the application API."""

    def __init__(self, code: str, status: int = 409):
        super().__init__(code)
        self.code = code
        self.status = status


def _json(value: object) -> str:
    """Canonical JSON for fingerprints and stable retry responses."""
    return json.dumps(
        value,
        sort_keys=True,
        separators=(",", ":"),
        ensure_ascii=False,
        allow_nan=False,
    )


def _digest(value: object) -> str:
    """Hash a canonical command or receipt without exposing raw evidence."""
    return hashlib.sha256(_json(value).encode()).hexdigest()


def _now() -> str:
    """UTC timestamp for audit records; never used as an authorization claim."""
    return datetime.now(UTC).isoformat()


def price_to_paise(value: float) -> int:
    """Convert a positive INR amount exactly; reject rounding and non-finite values."""
    if isinstance(value, bool):
        raise CommerceError("INVALID_PRICE", 422)
    try:
        amount = Decimal(str(value)) * 100
        if (
            not amount.is_finite()
            or amount <= 0
            or amount > 10**10
            or amount != amount.to_integral_value()
        ):
            raise CommerceError("INVALID_PRICE", 422)
    except (InvalidOperation, ValueError) as exc:
        raise CommerceError("INVALID_PRICE", 422) from exc
    return int(amount)


SCHEMA_VERSION = 3
BASE_SCHEMA_V1 = """
CREATE TABLE IF NOT EXISTS commerce_metadata(schema_version INTEGER NOT NULL CHECK(schema_version=1));
CREATE TABLE IF NOT EXISTS commerce_enrollments(seller_id TEXT PRIMARY KEY, partner_id TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS commerce_products(
 seller_id TEXT NOT NULL, catalog_id TEXT NOT NULL, partner_id TEXT NOT NULL,
 receipt_json TEXT NOT NULL, receipt_hash TEXT NOT NULL, source_session_id TEXT NOT NULL, source_revision INTEGER NOT NULL,
 draft_version INTEGER NOT NULL, name TEXT NOT NULL, description TEXT NOT NULL,
 category TEXT NOT NULL, domain_code TEXT NOT NULL, unit_price_paise INTEGER NOT NULL CHECK(unit_price_paise>0),
 on_hand INTEGER NOT NULL CHECK(on_hand>=0), reserved INTEGER NOT NULL DEFAULT 0 CHECK(reserved>=0 AND reserved<=on_hand),
 status TEXT NOT NULL CHECK(status IN ('LOCAL_APPROVED','SUBMISSION_PENDING','SUBMISSION_ACCEPTED','VISIBLE','REJECTED','UNLIST_PENDING','UNLISTED')),
 external_id TEXT, revision INTEGER NOT NULL DEFAULT 1,
 PRIMARY KEY(seller_id,catalog_id), UNIQUE(partner_id,seller_id,external_id)
);
CREATE TABLE IF NOT EXISTS commerce_assets(
 seller_id TEXT NOT NULL, catalog_id TEXT NOT NULL, asset_id TEXT NOT NULL UNIQUE,
 sha256 TEXT NOT NULL, mime_type TEXT NOT NULL, width INTEGER NOT NULL, height INTEGER NOT NULL,
 data BLOB NOT NULL, receipt_hash TEXT NOT NULL,
 PRIMARY KEY(seller_id,catalog_id),
 FOREIGN KEY(seller_id,catalog_id) REFERENCES commerce_products(seller_id,catalog_id)
);
CREATE TABLE IF NOT EXISTS commerce_orders(
 seller_id TEXT NOT NULL, order_id TEXT NOT NULL, partner_id TEXT NOT NULL,
 state TEXT NOT NULL CHECK(state IN ('RESERVED','ACCEPTED','PACKED','HANDED_OVER','DELIVERED','CANCELLED','RETURN_REQUESTED','RETURNED','RETURN_REJECTED')),
 cancel_requested INTEGER NOT NULL DEFAULT 0 CHECK(cancel_requested IN (0,1)),
 revision INTEGER NOT NULL DEFAULT 1, merchandise_total_paise INTEGER NOT NULL CHECK(merchandise_total_paise>0),
 reason TEXT, created_at TEXT NOT NULL,
 PRIMARY KEY(seller_id,order_id)
);
CREATE TABLE IF NOT EXISTS commerce_order_lines(
 seller_id TEXT NOT NULL, order_id TEXT NOT NULL, catalog_id TEXT NOT NULL,
 quantity INTEGER NOT NULL CHECK(quantity>0), unit_price_paise INTEGER NOT NULL CHECK(unit_price_paise>0),
 PRIMARY KEY(seller_id,order_id,catalog_id),
 FOREIGN KEY(seller_id,order_id) REFERENCES commerce_orders(seller_id,order_id),
 FOREIGN KEY(seller_id,catalog_id) REFERENCES commerce_products(seller_id,catalog_id)
);
CREATE TABLE IF NOT EXISTS commerce_commands(
 seller_id TEXT NOT NULL, actor TEXT NOT NULL, command_id TEXT NOT NULL,
 fingerprint TEXT NOT NULL, operation_json TEXT NOT NULL, response_json TEXT NOT NULL, created_at TEXT NOT NULL,
 PRIMARY KEY(seller_id,actor,command_id)
);
CREATE TABLE IF NOT EXISTS commerce_outbox(
 event_id TEXT PRIMARY KEY, seller_id TEXT NOT NULL, partner_id TEXT NOT NULL,
 kind TEXT NOT NULL, entity_id TEXT NOT NULL, payload_json TEXT NOT NULL,
 state TEXT NOT NULL DEFAULT 'PENDING' CHECK(state IN ('PENDING','ACKNOWLEDGED','REJECTED')),
 created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS commerce_outbox_scope ON commerce_outbox(partner_id,seller_id,state);
CREATE TABLE IF NOT EXISTS commerce_statements(
 seller_id TEXT NOT NULL, order_id TEXT NOT NULL, partner_id TEXT NOT NULL,
 statement_revision INTEGER NOT NULL, statement_ref TEXT NOT NULL, lines_json TEXT NOT NULL,
 order_revision_at_report INTEGER NOT NULL, order_state_at_report TEXT NOT NULL,
 expected_net_paise INTEGER NOT NULL, reported_payout_paise INTEGER, payout_ref TEXT,
 status TEXT NOT NULL CHECK(status IN ('AWAITING_PARTNER_PAYOUT','PARTNER_REPORTED_MATCH','PARTNER_REPORTED_MISMATCH')),
 created_at TEXT NOT NULL,
 PRIMARY KEY(seller_id,order_id,statement_revision), UNIQUE(seller_id,order_id,statement_ref),
 FOREIGN KEY(seller_id,order_id) REFERENCES commerce_orders(seller_id,order_id)
);
"""


RETURN_SCHEMA = """
CREATE TABLE IF NOT EXISTS commerce_return_cases(
 seller_id TEXT NOT NULL, order_id TEXT NOT NULL, case_id TEXT NOT NULL, partner_id TEXT NOT NULL,
 state TEXT NOT NULL CHECK(state IN ('REQUESTED','RECEIVED','INSPECTED','COMPLETED','REJECTED')),
 reason TEXT NOT NULL, resolution_reason TEXT, revision INTEGER NOT NULL DEFAULT 1,
 created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
 PRIMARY KEY(seller_id,order_id,case_id),
 FOREIGN KEY(seller_id,order_id) REFERENCES commerce_orders(seller_id,order_id)
);
CREATE TABLE IF NOT EXISTS commerce_return_lines(
 seller_id TEXT NOT NULL, order_id TEXT NOT NULL, case_id TEXT NOT NULL, catalog_id TEXT NOT NULL,
 quantity INTEGER NOT NULL CHECK(quantity>0),
 sellable_quantity INTEGER CHECK(sellable_quantity>=0 AND sellable_quantity<=quantity),
 PRIMARY KEY(seller_id,order_id,case_id,catalog_id),
 FOREIGN KEY(seller_id,order_id,case_id) REFERENCES commerce_return_cases(seller_id,order_id,case_id),
 FOREIGN KEY(seller_id,order_id,catalog_id) REFERENCES commerce_order_lines(seller_id,order_id,catalog_id)
);
"""
CANCEL_SCHEMA = """
CREATE TABLE IF NOT EXISTS commerce_cancel_cases(
 seller_id TEXT NOT NULL, order_id TEXT NOT NULL, case_id TEXT NOT NULL, partner_id TEXT NOT NULL,
 initiator TEXT NOT NULL CHECK(initiator IN ('seller','partner')),
 state TEXT NOT NULL CHECK(state IN ('REQUESTED','CONFIRMED','REJECTED')),
 reason TEXT NOT NULL, resolution_reason TEXT, revision INTEGER NOT NULL DEFAULT 1,
 created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
 PRIMARY KEY(seller_id,order_id,case_id),
 FOREIGN KEY(seller_id,order_id) REFERENCES commerce_orders(seller_id,order_id)
);
CREATE TABLE IF NOT EXISTS commerce_cancel_lines(
 seller_id TEXT NOT NULL, order_id TEXT NOT NULL, case_id TEXT NOT NULL, catalog_id TEXT NOT NULL,
 quantity INTEGER NOT NULL CHECK(quantity>0),
 PRIMARY KEY(seller_id,order_id,case_id,catalog_id),
 FOREIGN KEY(seller_id,order_id,case_id) REFERENCES commerce_cancel_cases(seller_id,order_id,case_id),
 FOREIGN KEY(seller_id,order_id,catalog_id) REFERENCES commerce_order_lines(seller_id,order_id,catalog_id)
);
"""
SCHEMA = (
    BASE_SCHEMA_V1.replace("CHECK(schema_version=1)", "CHECK(schema_version=3)")
    + RETURN_SCHEMA
    + CANCEL_SCHEMA
)


class CancelLine(StrictModel):
    """Pre-handoff item quantity, not a refund or an invented stock count."""

    catalog_id: ID
    quantity: PositiveQty


class ReturnLine(StrictModel):
    """Quantity from an immutable delivered order line, not a refund amount."""

    catalog_id: ID
    quantity: PositiveQty


class InspectionLine(StrictModel):
    """Seller inspected physically received units; stock has not yet changed."""

    catalog_id: ID
    sellable_quantity: Qty


class CommerceStore:
    """SQLite single-service transactional implementation of the commerce contract.

    No memory fallback. The caller supplies an authenticated seller or partner
    identity. Partner assignment is configuration from verified onboarding, not
    a field accepted from a phone. The store uses one DB transaction per command.
    """

    def __init__(self, path: str | Path, seller_partners: dict[str, str]):
        self.path = str(path)
        if self.path in ("", ":memory:"):
            raise ValueError("A durable SQLite file is required")
        self.seller_partners = dict(seller_partners)
        db = self._connect()
        try:
            tables = {
                row[0]
                for row in db.execute(
                    "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'"
                )
            }
            if any(not table.startswith("commerce_") for table in tables):
                raise CommerceError("COMMERCE_DEDICATED_DATABASE_REQUIRED")
            if tables:
                if "commerce_metadata" not in tables:
                    raise CommerceError("COMMERCE_SCHEMA_MIGRATION_REQUIRED")
                versions = [
                    row[0]
                    for row in db.execute(
                        "SELECT schema_version FROM commerce_metadata"
                    )
                ]
                if versions in ([1], [2]):
                    self._migrate_to_current(db)
                elif versions != [SCHEMA_VERSION]:
                    raise CommerceError("COMMERCE_SCHEMA_MIGRATION_REQUIRED")
            db.execute("PRAGMA journal_mode=WAL")
            if not tables:
                # Create schema and version atomically; do not touch legacy tables.
                db.executescript(
                    "BEGIN IMMEDIATE;"
                    + SCHEMA
                    + "INSERT INTO commerce_metadata SELECT 3 WHERE NOT EXISTS(SELECT 1 FROM commerce_metadata);COMMIT;"
                )
        finally:
            db.close()
        with self._transaction() as db:
            for seller, partner in self.seller_partners.items():
                bound = db.execute(
                    "SELECT partner_id FROM commerce_enrollments WHERE seller_id=?",
                    (seller,),
                ).fetchone()
                if bound and bound["partner_id"] != partner:
                    raise CommerceError("PARTNER_REASSIGNMENT_REQUIRED")
                db.execute(
                    "INSERT OR IGNORE INTO commerce_enrollments VALUES(?,?)",
                    (seller, partner),
                )

    @staticmethod
    def _migrate_to_current(db: sqlite3.Connection):
        """Atomically add missing case tables and reject older writers after migration."""
        db.execute("BEGIN IMMEDIATE")
        try:
            versions = [
                r[0] for r in db.execute("SELECT schema_version FROM commerce_metadata")
            ]
            if versions in ([1], [2]):
                migration = (
                    RETURN_SCHEMA + CANCEL_SCHEMA if versions == [1] else CANCEL_SCHEMA
                )
                for statement in migration.split(";"):
                    if statement.strip():
                        db.execute(statement)
                db.execute(
                    "ALTER TABLE commerce_metadata RENAME TO commerce_metadata_v1"
                )
                db.execute(
                    "CREATE TABLE commerce_metadata(schema_version INTEGER NOT NULL CHECK(schema_version=3))"
                )
                db.execute("INSERT INTO commerce_metadata VALUES(3)")
                db.execute("DROP TABLE commerce_metadata_v1")
            elif versions != [SCHEMA_VERSION]:
                raise CommerceError("COMMERCE_SCHEMA_MIGRATION_REQUIRED")
            db.commit()
        except Exception:
            db.rollback()
            raise

    def _connect(self) -> sqlite3.Connection:
        """Open a bounded writer/reader connection with referential checks."""
        db = sqlite3.connect(self.path, timeout=10, isolation_level=None)
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA foreign_keys=ON")
        return db

    @contextmanager
    def _transaction(self):
        """Serialize inventory changes across threads/processes on one DB file."""
        db = self._connect()
        try:
            db.execute("BEGIN IMMEDIATE")
            yield db
            db.commit()
        except BaseException:
            db.rollback()
            raise
        finally:
            db.close()

    def _partner(self, seller: str, partner: str | None = None) -> str:
        """Check a seller is enrolled and a partner is assigned to that seller."""
        bound = self.seller_partners.get(seller)
        if not bound or (partner is not None and bound != partner):
            raise CommerceError("NOT_FOUND_OR_NOT_AUTHORIZED", 404)
        return bound

    def _command(
        self,
        seller: str,
        actor: str,
        key: str,
        payload: dict,
        operation: Callable[[sqlite3.Connection], dict],
    ) -> dict:
        """Store effects and replay result atomically; changed payloads conflict."""
        self._partner(seller)
        fingerprint = _digest(payload)
        with self._transaction() as db:
            row = db.execute(
                "SELECT fingerprint,response_json FROM commerce_commands WHERE seller_id=? AND actor=? AND command_id=?",
                (seller, actor, key),
            ).fetchone()
            if row:
                if row["fingerprint"] != fingerprint:
                    raise CommerceError("IDEMPOTENCY_CONFLICT")
                return json.loads(row["response_json"])
            result = operation(db)
            db.execute(
                "INSERT INTO commerce_commands VALUES(?,?,?,?,?,?,?)",
                (
                    seller,
                    actor,
                    key,
                    fingerprint,
                    _json(payload),
                    _json(result),
                    _now(),
                ),
            )
            return result

    def _product(self, db, seller, catalog_id) -> dict:
        """Return a public projection; raw receipt remains internal evidence."""
        row = db.execute(
            "SELECT * FROM commerce_products WHERE seller_id=? AND catalog_id=?",
            (seller, catalog_id),
        ).fetchone()
        if not row:
            raise CommerceError("PRODUCT_NOT_FOUND", 404)
        result = dict(row)
        if result["partner_id"] != self._partner(seller):
            raise CommerceError("PARTNER_REASSIGNMENT_REQUIRED")
        approved = json.loads(result.pop("receipt_json"))
        result["original_approved_price_paise"] = price_to_paise(
            approved["final_price_inr"]
        )
        result["price_differs_from_original"] = (
            result["unit_price_paise"] != result["original_approved_price_paise"]
        )
        for field in ("materials", "dimensions", "primary_color"):
            result[field] = approved.get(field)
        asset = db.execute(
            "SELECT asset_id,sha256,mime_type,width,height FROM commerce_assets WHERE seller_id=? AND catalog_id=?",
            (seller, catalog_id),
        ).fetchone()
        result["prepared_asset"] = dict(asset) if asset else None
        result["available"] = result["on_hand"] - result["reserved"]
        return result

    def _order(self, db, seller, order_id) -> dict:
        """Read the immutable order line prices and current state under seller scope."""
        row = db.execute(
            "SELECT * FROM commerce_orders WHERE seller_id=? AND order_id=?",
            (seller, order_id),
        ).fetchone()
        if not row:
            raise CommerceError("ORDER_NOT_FOUND", 404)
        result = dict(row)
        if result["partner_id"] != self._partner(seller):
            raise CommerceError("PARTNER_REASSIGNMENT_REQUIRED")
        result["cancel_requested"] = bool(result["cancel_requested"])
        result["lines"] = [
            dict(x)
            for x in db.execute(
                "SELECT catalog_id,quantity,unit_price_paise FROM commerce_order_lines WHERE seller_id=? AND order_id=? ORDER BY catalog_id",
                (seller, order_id),
            )
        ]
        cancel_rows = db.execute(
            """
            SELECT l.catalog_id,
              SUM(CASE WHEN c.state='CONFIRMED' THEN l.quantity ELSE 0 END) AS cancelled,
              SUM(CASE WHEN c.state='REQUESTED' THEN l.quantity ELSE 0 END) AS pending
            FROM commerce_cancel_cases c JOIN commerce_cancel_lines l
              ON c.seller_id=l.seller_id AND c.order_id=l.order_id AND c.case_id=l.case_id
            WHERE c.seller_id=? AND c.order_id=? GROUP BY l.catalog_id
        """,
            (seller, order_id),
        ).fetchall()
        if cancel_rows:
            by_id = {r["catalog_id"]: r for r in cancel_rows}
            for line in result["lines"]:
                values = by_id.get(line["catalog_id"])
                line["cancelled_quantity"] = values["cancelled"] if values else 0
                line["pending_cancel_quantity"] = values["pending"] if values else 0
                line["active_quantity"] = line["quantity"] - line["cancelled_quantity"]
                if result["state"] == "CANCELLED":
                    # Whole-order cancellation may follow a confirmed item cancellation.
                    # Original ordered quantities remain untouched; no units remain active.
                    line["cancelled_quantity"] = line["quantity"]
                    line["pending_cancel_quantity"] = 0
                    line["active_quantity"] = 0

            result["cancellation_summary"] = {
                "cancelled_units": sum(
                    line["cancelled_quantity"] for line in result["lines"]
                ),
                "pending_units": sum(
                    line["pending_cancel_quantity"] for line in result["lines"]
                ),
                "active_units": sum(
                    line["active_quantity"] for line in result["lines"]
                ),
                "active_merchandise_total_paise": sum(
                    line["active_quantity"] * line["unit_price_paise"]
                    for line in result["lines"]
                ),
            }
        cases = db.execute(
            """
            SELECT COUNT(DISTINCT c.case_id) AS case_count,
              COALESCE(SUM(CASE WHEN c.state='COMPLETED' THEN l.quantity ELSE 0 END),0) AS returned_units,
              COALESCE(SUM(CASE WHEN c.state='COMPLETED' THEN l.sellable_quantity ELSE 0 END),0) AS restocked_units,
              COALESCE(SUM(CASE WHEN c.state IN ('REQUESTED','RECEIVED','INSPECTED') THEN l.quantity ELSE 0 END),0) AS pending_units
            FROM commerce_return_cases c JOIN commerce_return_lines l
             ON c.seller_id=l.seller_id AND c.order_id=l.order_id AND c.case_id=l.case_id
            WHERE c.seller_id=? AND c.order_id=?
        """,
            (seller, order_id),
        ).fetchone()
        if cases["case_count"]:
            result["return_summary"] = dict(cases)
            result["return_summary"]["ordered_units"] = sum(
                line["quantity"] for line in result["lines"]
            )
            if cancel_rows:
                result["return_summary"]["eligible_units"] = sum(
                    line["active_quantity"] for line in result["lines"]
                )

        return result

    def _enqueue(self, db, seller, kind, entity, payload) -> str:
        """Append a durable pending event; no network call occurs here."""
        event_id = uuid4().hex
        db.execute(
            "INSERT INTO commerce_outbox VALUES(?,?,?,?,?,?,?,?)",
            (
                event_id,
                seller,
                self._partner(seller),
                kind,
                entity,
                _json(payload),
                "PENDING",
                _now(),
            ),
        )
        return event_id

    def _pending(self, db, seller, partner, event_id, kind, entity):
        """Bind a partner acknowledgement to a previously queued exact event."""
        row = db.execute(
            "SELECT * FROM commerce_outbox WHERE event_id=? AND seller_id=? AND partner_id=? AND kind=? AND entity_id=?",
            (event_id, seller, partner, kind, entity),
        ).fetchone()
        if not row or row["state"] != "PENDING":
            raise CommerceError("EVENT_NOT_PENDING")
        return json.loads(row["payload_json"])

    @staticmethod
    def _revision(row, expected):
        """Reject commands based on an older seller or order view."""
        if row["revision"] != expected:
            raise CommerceError("STALE_REVISION")

    def import_receipt(
        self, seller: str, receipt: dict, key: str, *, session_id: str
    ) -> dict:
        """Accept a trusted server receipt once; never reset stock on replay."""
        partner = self._partner(seller)
        try:
            approved = ApprovedReceipt.model_validate(receipt)
        except ValidationError as exc:
            raise CommerceError("INVALID_APPROVED_RECEIPT", 422) from exc
        if approved.seller_id != seller:
            raise CommerceError("RECEIPT_NOT_AUTHORIZED", 404)
        paise = price_to_paise(approved.final_price_inr)
        try:
            serialized = _json(receipt)
        except (TypeError, ValueError) as exc:
            raise CommerceError("INVALID_APPROVED_RECEIPT", 422) from exc
        if len(serialized.encode()) > 65_536:
            raise CommerceError("RECEIPT_TOO_LARGE", 422)
        receipt_hash = hashlib.sha256(serialized.encode()).hexdigest()

        def apply(db):
            existing = db.execute(
                "SELECT receipt_hash,source_session_id FROM commerce_products WHERE seller_id=? AND catalog_id=?",
                (seller, approved.catalog_id),
            ).fetchone()
            if existing:
                if (
                    existing["receipt_hash"] != receipt_hash
                    or existing["source_session_id"] != session_id
                ):
                    raise CommerceError("RECEIPT_ALREADY_IMPORTED_EDIT_REQUIRED")
                return self._product(db, seller, approved.catalog_id)
            db.execute(
                """
                INSERT INTO commerce_products
                (seller_id,catalog_id,partner_id,receipt_json,receipt_hash,source_session_id,source_revision,draft_version,
                 name,description,category,domain_code,unit_price_paise,on_hand,status)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """,
                (
                    seller,
                    approved.catalog_id,
                    partner,
                    _json(approved.model_dump()),
                    receipt_hash,
                    session_id,
                    approved.session_revision,
                    approved.draft_version,
                    approved.product_name,
                    approved.description_en,
                    approved.category,
                    approved.domain_code,
                    paise,
                    approved.stock_count,
                    "LOCAL_APPROVED",
                ),
            )
            return self._product(db, seller, approved.catalog_id)

        return self._command(
            seller,
            f"seller:{seller}",
            key,
            {"op": "import", "session_id": session_id, "digest": receipt_hash},
            apply,
        )

    def list_products(self, seller: str) -> list[dict]:
        """List only a verified seller's catalogue, not a global memory cache."""
        self._partner(seller)
        db = self._connect()
        try:
            db.execute("BEGIN")
            ids = db.execute(
                "SELECT catalog_id FROM commerce_products WHERE seller_id=? ORDER BY catalog_id",
                (seller,),
            )
            return [self._product(db, seller, r["catalog_id"]) for r in ids]
        finally:
            db.close()

    def get_product(self, seller: str, catalog_id: str) -> dict:
        """Read one current seller-owned catalogue record, not replayed command data."""
        self._partner(seller)
        db = self._connect()
        try:
            db.execute("BEGIN")
            return self._product(db, seller, catalog_id)
        finally:
            db.close()

    def get_order(self, seller: str, order_id: str) -> dict:
        """Read one current owner-scoped order for support or reconciliation."""
        self._partner(seller)
        db = self._connect()
        try:
            db.execute("BEGIN")
            return self._order(db, seller, order_id)
        finally:
            db.close()

    def list_orders(self, seller: str) -> list[dict]:
        """Read the seller's own orders and immutable merchandise line totals."""
        self._partner(seller)
        db = self._connect()
        try:
            db.execute("BEGIN")
            ids = db.execute(
                "SELECT order_id FROM commerce_orders WHERE seller_id=? ORDER BY created_at,order_id",
                (seller,),
            )
            return [self._order(db, seller, r["order_id"]) for r in ids]
        finally:
            db.close()

    def prepared_media_source(self, seller: str, catalog_id: str) -> dict:
        """Internal trusted resolver locator; never publish the private source URL."""
        self._partner(seller)
        db = self._connect()
        try:
            db.execute("BEGIN")
            product = self._product(db, seller, catalog_id)
            row = db.execute(
                "SELECT receipt_json FROM commerce_products WHERE seller_id=? AND catalog_id=?",
                (seller, catalog_id),
            ).fetchone()
            ref = json.loads(row["receipt_json"]).get("studio_image_url")
            if not ref:
                raise CommerceError("APPROVED_STUDIO_IMAGE_MISSING")
            return {
                "session_id": product["source_session_id"],
                "source_revision": product["source_revision"],
                "receipt_hash": product["receipt_hash"],
                "source_ref": ref,
            }
        finally:
            db.close()

    def stage_prepared_media(
        self,
        seller: str,
        catalog_id: str,
        expected: int,
        receipt_hash: str,
        data: bytes,
        key: str,
    ) -> dict:
        """Stage actual approved image bytes from an authoritative private resolver.

        The storage implementation is transactional SQLite BLOBs for this
        bounded pilot. A production object-storage adapter must preserve these
        authorization and evidence semantics.
        """
        self._partner(seller)
        if not isinstance(data, bytes) or not 1 <= len(data) <= 8 * 1024 * 1024:
            raise CommerceError("INVALID_PREPARED_IMAGE_SIZE", 422)
        try:
            with Image.open(io.BytesIO(data)) as image:
                width, height = image.size
                if not (
                    1 <= width <= 6000
                    and 1 <= height <= 6000
                    and width * height <= 12_000_000
                ):
                    raise CommerceError("INVALID_PREPARED_IMAGE_DIMENSIONS", 422)
                mime = {
                    "JPEG": "image/jpeg",
                    "PNG": "image/png",
                    "WEBP": "image/webp",
                }.get(image.format)
                if not mime or getattr(image, "n_frames", 1) != 1:
                    raise CommerceError("INVALID_PREPARED_IMAGE_FORMAT", 422)
                image.verify()
            # Verify then decode pixels: reject truncated/corrupt payloads that
            # a header-only check may let through.
            with Image.open(io.BytesIO(data)) as image:
                image.load()
                # Preserve exact reviewed image bytes and color profiles, but
                # fail closed on EXIF/XMP/comments or arbitrary text metadata.
                safe_info = {
                    "icc_profile",
                    "dpi",
                    "transparency",
                    "gamma",
                    "srgb",
                    "chromaticity",
                    "jfif",
                    "jfif_version",
                    "jfif_unit",
                    "jfif_density",
                    "adobe",
                    "adobe_transform",
                    "lossless",
                    "background",
                    "duration",
                    "loop",
                }
                # Pillow adds a decoder-generated frame timestamp on WebP
                # load, including static images. This is not capture metadata.
                if image.format == "WEBP" and type(image.info.get("timestamp")) is int:
                    safe_info.add("timestamp")
                if (
                    image.getexif()
                    or getattr(image, "text", {})
                    or set(image.info) - safe_info
                ):
                    raise CommerceError("PREPARED_IMAGE_METADATA_REQUIRES_REVIEW", 422)
        except (
            UnidentifiedImageError,
            Image.DecompressionBombError,
            OSError,
            ValueError,
            SyntaxError,
        ) as exc:
            raise CommerceError("INVALID_PREPARED_IMAGE", 422) from exc
        sha = hashlib.sha256(data).hexdigest()

        def apply(db):
            product = self._product(db, seller, catalog_id)
            if product["receipt_hash"] != receipt_hash:
                raise CommerceError("MEDIA_RECEIPT_MISMATCH")
            row = db.execute(
                "SELECT receipt_json FROM commerce_products WHERE seller_id=? AND catalog_id=?",
                (seller, catalog_id),
            ).fetchone()
            if not json.loads(row["receipt_json"]).get("studio_image_url"):
                raise CommerceError("APPROVED_STUDIO_IMAGE_MISSING")
            if product["prepared_asset"]:
                if product["prepared_asset"]["sha256"] != sha:
                    raise CommerceError("PREPARED_IMAGE_ALREADY_BOUND")
                return product
            self._revision(product, expected)
            if product["status"] not in ("LOCAL_APPROVED", "REJECTED", "UNLISTED"):
                raise CommerceError("MEDIA_STATE_CONFLICT")
            db.execute(
                "INSERT INTO commerce_assets VALUES(?,?,?,?,?,?,?,?,?)",
                (
                    seller,
                    catalog_id,
                    uuid4().hex,
                    sha,
                    mime,
                    width,
                    height,
                    data,
                    receipt_hash,
                ),
            )
            db.execute(
                "UPDATE commerce_products SET revision=revision+1 WHERE seller_id=? AND catalog_id=?",
                (seller, catalog_id),
            )
            return self._product(db, seller, catalog_id)

        return self._command(
            seller,
            f"seller:{seller}",
            key,
            {
                "op": "stage_media",
                "catalog": catalog_id,
                "expected": expected,
                "receipt_hash": receipt_hash,
                "sha256": sha,
            },
            apply,
        )

    @staticmethod
    def _partner_projection(product):
        """Only fields in an authorized publication; no source/private receipt."""
        return {
            name: product[name]
            for name in (
                "seller_id",
                "catalog_id",
                "name",
                "description",
                "category",
                "domain_code",
                "materials",
                "dimensions",
                "primary_color",
                "unit_price_paise",
                "available",
                "reserved",
                "status",
                "revision",
                "external_id",
                "prepared_asset",
            )
        }

    def partner_product(self, seller: str, partner: str, catalog_id: str) -> dict:
        """Read current data only while seller-authorized publication is active."""
        self._partner(seller, partner)
        db = self._connect()
        try:
            db.execute("BEGIN")
            product = self._product(db, seller, catalog_id)
            if product["status"] not in (
                "SUBMISSION_PENDING",
                "SUBMISSION_ACCEPTED",
                "VISIBLE",
                "UNLIST_PENDING",
            ):
                raise CommerceError("PRODUCT_NOT_AUTHORIZED", 404)
            return self._partner_projection(product)
        finally:
            db.close()

    def partner_order(self, seller: str, partner: str, order_id: str) -> dict:
        """Read latest order revision for an assigned partner's own workflow."""
        self._partner(seller, partner)
        return self.get_order(seller, order_id)

    def partner_statement_history(
        self, seller: str, partner: str, order_id: str
    ) -> list[dict]:
        self._partner(seller, partner)
        return self.statement_history(seller, order_id)

    def partner_records_page(
        self,
        seller: str,
        partner: str,
        kind: str,
        after: str | None = None,
        limit: int = 50,
    ) -> dict:
        """Bounded browsing; this is not an outbox cursor or event checkpoint."""
        self._partner(seller, partner)
        if type(limit) is not int or not 1 <= limit <= 100:
            raise CommerceError("INVALID_PAGE_LIMIT", 422)
        db = self._connect()
        try:
            db.execute("BEGIN")
            if kind == "catalogue":
                found = db.execute(
                    "SELECT catalog_id FROM commerce_products WHERE seller_id=? AND partner_id=? "
                    "AND catalog_id>? AND status IN ('SUBMISSION_PENDING','SUBMISSION_ACCEPTED','VISIBLE','UNLIST_PENDING') "
                    "ORDER BY catalog_id LIMIT ?",
                    (seller, partner, after or "", limit + 1),
                ).fetchall()
                ids = [r["catalog_id"] for r in found]
                records = [
                    self._partner_projection(self._product(db, seller, i))
                    for i in ids[:limit]
                ]
            elif kind == "orders":
                found = db.execute(
                    "SELECT order_id FROM commerce_orders WHERE seller_id=? AND partner_id=? "
                    "AND order_id>? ORDER BY order_id LIMIT ?",
                    (seller, partner, after or "", limit + 1),
                ).fetchall()
                ids = [r["order_id"] for r in found]
                records = [self._order(db, seller, i) for i in ids[:limit]]
            else:
                raise CommerceError("INVALID_PARTNER_RECORD_KIND", 422)
            return {
                "seller_id": seller,
                "records": records,
                "next_after": ids[limit - 1] if len(ids) > limit else None,
            }
        finally:
            db.close()

    def partner_asset(
        self, seller: str, partner: str, asset_id: str
    ) -> tuple[bytes, str]:
        """Serve only the prepared asset authorized by a seller publication request."""
        self._partner(seller, partner)
        db = self._connect()
        try:
            db.execute("BEGIN")
            row = db.execute(
                "SELECT catalog_id,data,mime_type FROM commerce_assets WHERE seller_id=? AND asset_id=?",
                (seller, asset_id),
            ).fetchone()
            if not row:
                raise CommerceError("ASSET_NOT_FOUND", 404)
            product = self._product(db, seller, row["catalog_id"])
            if product["status"] not in (
                "SUBMISSION_PENDING",
                "SUBMISSION_ACCEPTED",
                "VISIBLE",
                "UNLIST_PENDING",
            ):
                raise CommerceError("ASSET_NOT_AUTHORIZED", 404)
            return bytes(row["data"]), row["mime_type"]
        finally:
            db.close()

    def request_visibility(
        self, seller: str, catalog_id: str, expected: int, visible: bool, key: str
    ) -> dict:
        """Request publication or withdrawal; only the assigned partner confirms."""
        self._partner(seller)

        def apply(db):
            product = self._product(db, seller, catalog_id)
            self._revision(product, expected)
            if visible:
                if (
                    product["status"] not in ("LOCAL_APPROVED", "REJECTED", "UNLISTED")
                    or product["available"] <= 0
                ):
                    raise CommerceError("NOT_PUBLISHABLE")
                if not product["prepared_asset"]:
                    raise CommerceError("PREPARED_MEDIA_REQUIRED")
                state, kind = "SUBMISSION_PENDING", "PUBLISH"
            else:
                if product["status"] != "VISIBLE":
                    raise CommerceError("NOT_VISIBLE")
                state, kind = "UNLIST_PENDING", "UNLIST"
            db.execute(
                "UPDATE commerce_products SET status=?,revision=revision+1 WHERE seller_id=? AND catalog_id=?",
                (state, seller, catalog_id),
            )
            updated = self._product(db, seller, catalog_id)
            # No private receipt/session or raw-media references cross this boundary.
            scoped = {
                name: updated[name]
                for name in (
                    "catalog_id",
                    "name",
                    "description",
                    "category",
                    "domain_code",
                    "materials",
                    "dimensions",
                    "primary_color",
                    "unit_price_paise",
                    "available",
                    "status",
                    "revision",
                    "external_id",
                    "prepared_asset",
                )
            }
            event_id = self._enqueue(db, seller, kind, catalog_id, scoped)
            return {"product": updated, "event_id": event_id}

        return self._command(
            seller,
            f"seller:{seller}",
            key,
            {
                "op": "visibility",
                "catalog": catalog_id,
                "expected": expected,
                "visible": visible,
            },
            apply,
        )

    def visibility_result(
        self,
        seller: str,
        partner: str,
        catalog_id: str,
        event_id: str,
        visible: bool,
        outcome: str,
        external_id: str | None,
        key: str,
    ) -> dict:
        """Apply verified partner progress or a definitive visibility result.

        ACCEPTED alone is not evidence of discoverability. Keep its publication
        event pending until the partner explicitly confirms VISIBLE or REJECTED.
        """
        self._partner(seller, partner)

        def apply(db):
            product = self._product(db, seller, catalog_id)
            kind = "PUBLISH" if visible else "UNLIST"
            self._pending(db, seller, partner, event_id, kind, catalog_id)
            valid_states = (
                ("SUBMISSION_PENDING", "SUBMISSION_ACCEPTED")
                if visible
                else ("UNLIST_PENDING",)
            )
            if product["status"] not in valid_states:
                raise CommerceError("PUBLICATION_STATE_CONFLICT")
            if visible:
                if outcome not in ("ACCEPTED", "VISIBLE", "REJECTED"):
                    raise CommerceError("INVALID_VISIBILITY_OUTCOME", 422)
                if outcome in ("ACCEPTED", "VISIBLE") and not external_id:
                    raise CommerceError("EXTERNAL_ID_REQUIRED", 422)
                if outcome == "REJECTED" and external_id is not None:
                    raise CommerceError("UNEXPECTED_EXTERNAL_ID", 422)
                if (
                    product["external_id"] is not None
                    and external_id is not None
                    and external_id != product["external_id"]
                ):
                    raise CommerceError("EXTERNAL_ID_CONFLICT")
                if outcome == "ACCEPTED" and product["status"] == "SUBMISSION_ACCEPTED":
                    raise CommerceError("PUBLICATION_ALREADY_ACCEPTED")
                next_state = "SUBMISSION_ACCEPTED" if outcome == "ACCEPTED" else outcome
                ref = external_id or product["external_id"]
            else:
                if outcome not in ("UNLISTED", "REJECTED") or external_id is not None:
                    raise CommerceError("INVALID_VISIBILITY_OUTCOME", 422)
                next_state = "UNLISTED" if outcome == "UNLISTED" else "VISIBLE"
                ref = product["external_id"]
            try:
                db.execute(
                    "UPDATE commerce_products SET status=?,external_id=?,revision=revision+1 WHERE seller_id=? AND catalog_id=?",
                    (next_state, ref, seller, catalog_id),
                )
            except sqlite3.IntegrityError as exc:
                raise CommerceError("EXTERNAL_ID_CONFLICT") from exc
            if outcome != "ACCEPTED":
                db.execute(
                    "UPDATE commerce_outbox SET state=? WHERE event_id=?",
                    ("REJECTED" if outcome == "REJECTED" else "ACKNOWLEDGED", event_id),
                )
            return self._product(db, seller, catalog_id)

        return self._command(
            seller,
            f"partner:{partner}",
            key,
            {
                "op": "visibility_result",
                "catalog": catalog_id,
                "event": event_id,
                "visible": visible,
                "outcome": outcome,
                "external": external_id,
            },
            apply,
        )

    def _stock_changed(self, db, seller, catalog_id):
        """Notify partner of authoritative stock without claiming remote sync."""
        product = self._product(db, seller, catalog_id)
        if product["status"] in ("VISIBLE", "UNLIST_PENDING"):
            self._enqueue(
                db,
                seller,
                "INVENTORY",
                catalog_id,
                {
                    "available": product["available"],
                    "revision": product["revision"],
                    "external_id": product["external_id"],
                },
            )

    def adjust_stock(
        self, seller: str, catalog_id: str, expected: int, on_hand: int, key: str
    ) -> dict:
        """Set physical stock without consuming units allocated to open orders."""
        self._partner(seller)
        if type(on_hand) is not int or not 0 <= on_hand <= 1_000_000:
            raise CommerceError("INVALID_STOCK", 422)

        def apply(db):
            product = self._product(db, seller, catalog_id)
            self._revision(product, expected)
            if product["status"] in ("SUBMISSION_PENDING", "SUBMISSION_ACCEPTED"):
                raise CommerceError("PUBLICATION_PENDING")
            if on_hand < product["reserved"]:
                raise CommerceError("STOCK_BELOW_RESERVED")
            db.execute(
                "UPDATE commerce_products SET on_hand=?,revision=revision+1 WHERE seller_id=? AND catalog_id=?",
                (on_hand, seller, catalog_id),
            )
            self._stock_changed(db, seller, catalog_id)
            return self._product(db, seller, catalog_id)

        return self._command(
            seller,
            f"seller:{seller}",
            key,
            {
                "op": "stock",
                "catalog": catalog_id,
                "expected": expected,
                "on_hand": on_hand,
            },
            apply,
        )

    def adjust_price(
        self, seller: str, catalog_id: str, expected: int, price_paise: int, key: str
    ) -> dict:
        """Record an explicit seller-confirmed local price, retaining source evidence."""
        self._partner(seller)
        if type(price_paise) is not int or not 0 < price_paise <= 10**10:
            raise CommerceError("INVALID_PRICE", 422)

        def apply(db):
            product = self._product(db, seller, catalog_id)
            self._revision(product, expected)
            if product["status"] not in ("LOCAL_APPROVED", "UNLISTED", "REJECTED"):
                raise CommerceError("PRICE_REQUIRES_CONFIRMED_UNLISTING")
            if product["reserved"]:
                raise CommerceError("PRICE_REQUIRES_NO_RESERVATIONS")
            if product["unit_price_paise"] == price_paise:
                return product
            db.execute(
                "UPDATE commerce_products SET unit_price_paise=?,revision=revision+1 WHERE seller_id=? AND catalog_id=?",
                (price_paise, seller, catalog_id),
            )
            # No update is sent to the marketplace until a new seller publication
            # request and the partner's explicit confirmation. Orders keep their
            # immutable quoted price; source receipt and media are untouched.
            return self._product(db, seller, catalog_id)

        return self._command(
            seller,
            f"seller:{seller}",
            key,
            {
                "op": "seller_confirmed_price",
                "catalog": catalog_id,
                "expected": expected,
                "price_paise": price_paise,
            },
            apply,
        )

    def reserve_order(
        self, seller: str, partner: str, order_id: str, lines: list[OrderLine], key: str
    ) -> dict:
        """Reserve all order lines atomically for a verified partner order event."""
        self._partner(seller, partner)
        if not 1 <= len(lines) <= 100 or len(
            {line.catalog_id for line in lines}
        ) != len(lines):
            raise CommerceError("INVALID_ORDER_LINES", 422)
        ordered = sorted(lines, key=lambda line: line.catalog_id)
        line_payload = [line.model_dump() for line in ordered]

        def apply(db):
            if db.execute(
                "SELECT 1 FROM commerce_orders WHERE seller_id=? AND order_id=?",
                (seller, order_id),
            ).fetchone():
                raise CommerceError("ORDER_ALREADY_EXISTS")
            total = 0
            for line in ordered:
                product = self._product(db, seller, line.catalog_id)
                if product["status"] != "VISIBLE":
                    raise CommerceError("PRODUCT_NOT_VISIBLE")
                if product["unit_price_paise"] != line.unit_price_paise:
                    raise CommerceError("QUOTE_PRICE_CHANGED")
                if product["available"] < line.quantity:
                    raise CommerceError("INSUFFICIENT_STOCK")
                total += line.quantity * line.unit_price_paise
            if total > 10**12:
                raise CommerceError("ORDER_TOTAL_TOO_LARGE", 422)
            db.execute(
                """
                INSERT INTO commerce_orders(seller_id,order_id,partner_id,state,merchandise_total_paise,created_at)
                VALUES(?,?,?,?,?,?)
            """,
                (seller, order_id, partner, "RESERVED", total, _now()),
            )
            for line in ordered:
                db.execute(
                    "INSERT INTO commerce_order_lines VALUES(?,?,?,?,?)",
                    (
                        seller,
                        order_id,
                        line.catalog_id,
                        line.quantity,
                        line.unit_price_paise,
                    ),
                )
                db.execute(
                    "UPDATE commerce_products SET reserved=reserved+?,revision=revision+1 WHERE seller_id=? AND catalog_id=?",
                    (line.quantity, seller, line.catalog_id),
                )
                self._stock_changed(db, seller, line.catalog_id)
            return self._order(db, seller, order_id)

        return self._command(
            seller,
            f"partner:{partner}",
            key,
            {"op": "reserve", "order": order_id, "lines": line_payload},
            apply,
        )

    def seller_order_action(
        self,
        seller: str,
        order_id: str,
        expected: int,
        action: str,
        key: str,
        reason: str | None = None,
    ) -> dict:
        """Seller records readiness or requests cancellation; partner confirms it."""
        self._partner(seller)

        def apply(db):
            order = self._order(db, seller, order_id)
            self._revision(order, expected)
            state, requested = order["state"], order["cancel_requested"]
            if requested or order.get("cancellation_summary", {}).get(
                "pending_units", 0
            ):
                raise CommerceError("CANCELLATION_PENDING")
            if action == "accept" and state == "RESERVED":
                state, kind = "ACCEPTED", "ORDER_ACCEPTED"
            elif action == "pack" and state == "ACCEPTED":
                state, kind = "PACKED", "ORDER_PACKED"
            elif (
                action == "request_cancel"
                and state in ("RESERVED", "ACCEPTED", "PACKED")
                and reason
            ):
                requested, kind = True, "ORDER_CANCEL_REQUEST"
            else:
                raise CommerceError("INVALID_ORDER_TRANSITION")
            db.execute(
                "UPDATE commerce_orders SET state=?,cancel_requested=?,reason=?,revision=revision+1 WHERE seller_id=? AND order_id=?",
                (state, int(requested), reason, seller, order_id),
            )
            updated = self._order(db, seller, order_id)
            self._enqueue(db, seller, kind, order_id, updated)
            return updated

        return self._command(
            seller,
            f"seller:{seller}",
            key,
            {"op": action, "order": order_id, "expected": expected, "reason": reason},
            apply,
        )

    def partner_order_event(
        self,
        seller: str,
        partner: str,
        order_id: str,
        expected: int,
        event: str,
        key: str,
        *,
        reason: str | None = None,
        sellable_return: bool | None = None,
    ) -> dict:
        """Apply confirmed fulfillment/cancellation/return events; stock changes once.

        Return completion here represents the full order and explicit inspection
        outcome. Partial lines and financial compensation require a later contract.
        """
        self._partner(seller, partner)

        def apply(db):
            order = self._order(db, seller, order_id)
            self._revision(order, expected)
            state, requested = order["state"], order["cancel_requested"]
            if event.startswith("return_") and order.get("return_summary"):
                raise CommerceError("USE_ITEM_RETURN_WORKFLOW")
            if order.get("cancellation_summary", {}).get(
                "pending_units", 0
            ) and event in {"handoff", "cancel"}:
                raise CommerceError("ITEM_CANCELLATION_PENDING")

            delta_on_hand = delta_reserved = 0
            if event == "handoff" and state == "PACKED" and not requested:
                state, delta_on_hand, delta_reserved = "HANDED_OVER", -1, -1
            elif event == "deliver" and state == "HANDED_OVER":
                state = "DELIVERED"
            elif (
                event == "cancel"
                and state in ("RESERVED", "ACCEPTED", "PACKED")
                and reason
            ):
                state, requested, delta_reserved = "CANCELLED", False, -1
            elif event == "cancel_rejected" and requested and reason:
                requested = False
            elif event == "return_request" and state == "DELIVERED" and reason:
                state = "RETURN_REQUESTED"
            elif (
                event == "return_complete"
                and state == "RETURN_REQUESTED"
                and type(sellable_return) is bool
            ):
                state, delta_on_hand = "RETURNED", int(sellable_return)
            elif event == "return_rejected" and state == "RETURN_REQUESTED" and reason:
                state = "RETURN_REJECTED"
            else:
                raise CommerceError("INVALID_ORDER_TRANSITION")
            if event != "return_complete" and sellable_return is not None:
                raise CommerceError("UNEXPECTED_RETURN_DISPOSITION", 422)
            for line in order["lines"]:
                units = line.get("active_quantity", line["quantity"])
                if units and (delta_on_hand or delta_reserved):
                    product = self._product(db, seller, line["catalog_id"])
                    if product["on_hand"] + delta_on_hand * units > 1_000_000:
                        raise CommerceError("STOCK_LIMIT_EXCEEDED")
                    db.execute(
                        "UPDATE commerce_products SET on_hand=on_hand+?,reserved=reserved+?,revision=revision+1 WHERE seller_id=? AND catalog_id=?",
                        (
                            delta_on_hand * units,
                            delta_reserved * units,
                            seller,
                            line["catalog_id"],
                        ),
                    )
                    self._stock_changed(db, seller, line["catalog_id"])
            db.execute(
                "UPDATE commerce_orders SET state=?,cancel_requested=?,reason=?,revision=revision+1 WHERE seller_id=? AND order_id=?",
                (state, int(requested), reason, seller, order_id),
            )
            return self._order(db, seller, order_id)

        return self._command(
            seller,
            f"partner:{partner}",
            key,
            {
                "op": event,
                "order": order_id,
                "expected": expected,
                "reason": reason,
                "sellable": sellable_return,
            },
            apply,
        )

    def _cancel_case(self, db, seller, order_id, case_id):
        """Read a seller-scoped item cancellation with original requested quantities."""
        row = db.execute(
            "SELECT * FROM commerce_cancel_cases WHERE seller_id=? AND order_id=? AND case_id=?",
            (seller, order_id, case_id),
        ).fetchone()
        if not row or row["partner_id"] != self._partner(seller):
            raise CommerceError("CANCEL_CASE_NOT_FOUND", 404)
        result = dict(row)
        result["lines"] = [
            dict(x)
            for x in db.execute(
                "SELECT catalog_id,quantity FROM commerce_cancel_lines WHERE seller_id=? AND order_id=? AND case_id=? ORDER BY catalog_id",
                (seller, order_id, case_id),
            )
        ]
        return result

    def list_cancel_cases(self, seller, order_id, partner=None):
        """List owner or assigned partner cancellation cases."""
        self._partner(seller, partner)
        db = self._connect()
        try:
            db.execute("BEGIN")
            self._order(db, seller, order_id)
            rows = db.execute(
                "SELECT case_id FROM commerce_cancel_cases WHERE seller_id=? AND order_id=? ORDER BY created_at,case_id",
                (seller, order_id),
            ).fetchall()
            return [
                self._cancel_case(db, seller, order_id, row["case_id"]) for row in rows
            ]
        finally:
            db.close()

    def request_item_cancel(
        self,
        seller,
        order_id,
        case_id,
        expected_order_revision,
        lines: list[CancelLine],
        reason,
        key,
        *,
        partner=None,
    ):
        """Seller intent or partner-recorded request; never release stock yet."""
        assigned = self._partner(seller, partner)
        actor = "partner" if partner else "seller"
        if (
            not reason
            or not 1 <= len(lines) <= 100
            or len({line.catalog_id for line in lines}) != len(lines)
        ):
            raise CommerceError("INVALID_CANCEL_LINES", 422)
        ordered = sorted(lines, key=lambda line: line.catalog_id)

        def apply(db):
            order = self._order(db, seller, order_id)
            self._revision(order, expected_order_revision)
            if (
                order["state"] not in {"RESERVED", "ACCEPTED", "PACKED"}
                or order["cancel_requested"]
            ):
                raise CommerceError("ITEM_CANCELLATION_NOT_ALLOWED")
            if db.execute(
                "SELECT 1 FROM commerce_cancel_cases WHERE seller_id=? AND order_id=? AND case_id=?",
                (seller, order_id, case_id),
            ).fetchone():
                raise CommerceError("CANCEL_CASE_EXISTS")
            if (
                db.execute(
                    "SELECT COUNT(*) FROM commerce_cancel_cases WHERE seller_id=? AND order_id=?",
                    (seller, order_id),
                ).fetchone()[0]
                >= 100
            ):
                raise CommerceError("CANCEL_CASE_LIMIT")
            quantities = {
                line["catalog_id"]: line.get("active_quantity", line["quantity"])
                - line.get("pending_cancel_quantity", 0)
                for line in order["lines"]
            }
            for line in ordered:
                if (
                    line.catalog_id not in quantities
                    or line.quantity > quantities[line.catalog_id]
                ):
                    raise CommerceError("CANCEL_QUANTITY_EXCEEDED")
            now = _now()
            db.execute(
                "INSERT INTO commerce_cancel_cases(seller_id,order_id,case_id,partner_id,initiator,state,reason,created_at,updated_at) VALUES(?,?,?,?,?,?,?,?,?)",
                (
                    seller,
                    order_id,
                    case_id,
                    assigned,
                    actor,
                    "REQUESTED",
                    reason,
                    now,
                    now,
                ),
            )
            for line in ordered:
                db.execute(
                    "INSERT INTO commerce_cancel_lines VALUES(?,?,?,?,?)",
                    (seller, order_id, case_id, line.catalog_id, line.quantity),
                )
            db.execute(
                "UPDATE commerce_orders SET revision=revision+1 WHERE seller_id=? AND order_id=?",
                (seller, order_id),
            )
            case = self._cancel_case(db, seller, order_id, case_id)
            if actor == "seller":
                self._enqueue(db, seller, "ORDER_ITEM_CANCEL_REQUEST", order_id, case)
            return case

        return self._command(
            seller,
            f"{actor}:{partner or seller}",
            key,
            {
                "op": "item_cancel_request",
                "order": order_id,
                "case": case_id,
                "expected": expected_order_revision,
                "reason": reason,
                "lines": [line.model_dump() for line in ordered],
            },
            apply,
        )

    def resolve_item_cancel(
        self, seller, partner, order_id, case_id, expected, confirmed, reason, key
    ):
        """Only partner's confirmation releases reserved units, exactly once."""
        self._partner(seller, partner)
        if type(confirmed) is not bool or not reason:
            raise CommerceError("INVALID_CANCEL_RESOLUTION", 422)

        def apply(db):
            case = self._cancel_case(db, seller, order_id, case_id)
            self._revision(case, expected)
            order = self._order(db, seller, order_id)
            if case["state"] != "REQUESTED" or order["state"] not in {
                "RESERVED",
                "ACCEPTED",
                "PACKED",
            }:
                raise CommerceError("INVALID_CANCEL_CASE_TRANSITION")
            if confirmed:
                for line in case["lines"]:
                    product = self._product(db, seller, line["catalog_id"])
                    if product["reserved"] < line["quantity"]:
                        raise CommerceError("STOCK_RESERVATION_MISMATCH")
                    db.execute(
                        "UPDATE commerce_products SET reserved=reserved-?,revision=revision+1 WHERE seller_id=? AND catalog_id=?",
                        (line["quantity"], seller, line["catalog_id"]),
                    )
                    self._stock_changed(db, seller, line["catalog_id"])
            state = "CONFIRMED" if confirmed else "REJECTED"
            db.execute(
                "UPDATE commerce_cancel_cases SET state=?,resolution_reason=?,revision=revision+1,updated_at=? WHERE seller_id=? AND order_id=? AND case_id=?",
                (state, reason, _now(), seller, order_id, case_id),
            )
            updated = self._order(db, seller, order_id)
            order_state = (
                "CANCELLED"
                if updated["cancellation_summary"]["active_units"] == 0
                else updated["state"]
            )
            db.execute(
                "UPDATE commerce_orders SET state=?,revision=revision+1 WHERE seller_id=? AND order_id=?",
                (order_state, seller, order_id),
            )
            return self._cancel_case(db, seller, order_id, case_id)

        return self._command(
            seller,
            f"partner:{partner}",
            key,
            {
                "op": "item_cancel_resolve",
                "order": order_id,
                "case": case_id,
                "expected": expected,
                "confirmed": confirmed,
                "reason": reason,
            },
            apply,
        )

    def _return_case(self, db, seller, order_id, case_id):
        """Return one tenant-bound case with immutable requested quantities."""
        row = db.execute(
            "SELECT * FROM commerce_return_cases WHERE seller_id=? AND order_id=? AND case_id=?",
            (seller, order_id, case_id),
        ).fetchone()
        if not row or row["partner_id"] != self._partner(seller):
            raise CommerceError("RETURN_CASE_NOT_FOUND", 404)
        result = dict(row)
        result["lines"] = [
            dict(x)
            for x in db.execute(
                "SELECT catalog_id,quantity,sellable_quantity FROM commerce_return_lines "
                "WHERE seller_id=? AND order_id=? AND case_id=? ORDER BY catalog_id",
                (seller, order_id, case_id),
            )
        ]
        return result

    def list_return_cases(self, seller, order_id, partner=None):
        """Read the verified seller or assigned partner cases, preserving order."""
        self._partner(seller, partner)
        db = self._connect()
        try:
            db.execute("BEGIN")
            self._order(db, seller, order_id)
            ids = db.execute(
                "SELECT case_id FROM commerce_return_cases WHERE seller_id=? AND order_id=? ORDER BY created_at,case_id",
                (seller, order_id),
            ).fetchall()
            return [
                self._return_case(db, seller, order_id, row["case_id"]) for row in ids
            ]
        finally:
            db.close()

    def request_item_return(
        self,
        seller,
        partner,
        order_id,
        case_id,
        expected_order_revision,
        lines: list[ReturnLine],
        reason,
        key,
    ):
        """Record a partner-authorized quantity-level request; reserve returning allocation."""
        self._partner(seller, partner)
        if (
            not reason
            or not 1 <= len(lines) <= 100
            or len({line.catalog_id for line in lines}) != len(lines)
        ):
            raise CommerceError("INVALID_RETURN_LINES", 422)
        ordered = sorted(lines, key=lambda line: line.catalog_id)

        def apply(db):
            order = self._order(db, seller, order_id)
            self._revision(order, expected_order_revision)
            if order["state"] != "DELIVERED":
                raise CommerceError("RETURN_REQUIRES_DELIVERED_ORDER")
            if db.execute(
                "SELECT 1 FROM commerce_return_cases WHERE seller_id=? AND order_id=? AND case_id=?",
                (seller, order_id, case_id),
            ).fetchone():
                raise CommerceError("RETURN_CASE_EXISTS")
            if order.get("return_summary", {}).get("case_count", 0) >= 100:
                raise CommerceError("RETURN_CASE_LIMIT")
            quantities = {
                line["catalog_id"]: line.get("active_quantity", line["quantity"])
                for line in order["lines"]
            }
            for line in ordered:
                claimed = db.execute(
                    """
                    SELECT COALESCE(SUM(l.quantity),0) FROM commerce_return_lines l JOIN commerce_return_cases c
                      ON l.seller_id=c.seller_id AND l.order_id=c.order_id AND l.case_id=c.case_id
                    WHERE l.seller_id=? AND l.order_id=? AND l.catalog_id=? AND c.state!='REJECTED'
                """,
                    (seller, order_id, line.catalog_id),
                ).fetchone()[0]
                if (
                    line.catalog_id not in quantities
                    or claimed + line.quantity > quantities[line.catalog_id]
                ):
                    raise CommerceError("RETURN_QUANTITY_EXCEEDED")
            now = _now()
            db.execute(
                "INSERT INTO commerce_return_cases(seller_id,order_id,case_id,partner_id,state,reason,created_at,updated_at) VALUES(?,?,?,?,?,?,?,?)",
                (seller, order_id, case_id, partner, "REQUESTED", reason, now, now),
            )
            for line in ordered:
                db.execute(
                    "INSERT INTO commerce_return_lines(seller_id,order_id,case_id,catalog_id,quantity) VALUES(?,?,?,?,?)",
                    (seller, order_id, case_id, line.catalog_id, line.quantity),
                )
            db.execute(
                "UPDATE commerce_orders SET revision=revision+1 WHERE seller_id=? AND order_id=?",
                (seller, order_id),
            )
            return self._return_case(db, seller, order_id, case_id)

        return self._command(
            seller,
            f"partner:{partner}",
            key,
            {
                "op": "item_return_request",
                "order": order_id,
                "case": case_id,
                "expected": expected_order_revision,
                "lines": [line.model_dump() for line in ordered],
                "reason": reason,
            },
            apply,
        )

    def inspect_item_return(
        self, seller, order_id, case_id, expected, lines: list[InspectionLine], key
    ):
        """Seller records actual sellable amounts after partner confirms receipt."""
        self._partner(seller)
        if not 1 <= len(lines) <= 100 or len(
            {line.catalog_id for line in lines}
        ) != len(lines):
            raise CommerceError("INVALID_INSPECTION_LINES", 422)
        ordered = sorted(lines, key=lambda line: line.catalog_id)

        def apply(db):
            case = self._return_case(db, seller, order_id, case_id)
            self._revision(case, expected)
            if case["state"] != "RECEIVED":
                raise CommerceError("RETURN_NOT_RECEIVED")
            requested = {line["catalog_id"]: line["quantity"] for line in case["lines"]}
            if set(requested) != {line.catalog_id for line in ordered}:
                raise CommerceError("INSPECTION_MISSING_LINES", 422)
            for line in ordered:
                if line.sellable_quantity > requested[line.catalog_id]:
                    raise CommerceError("INSPECTION_QUANTITY_EXCEEDED", 422)
                db.execute(
                    "UPDATE commerce_return_lines SET sellable_quantity=? WHERE seller_id=? AND order_id=? AND case_id=? AND catalog_id=?",
                    (
                        line.sellable_quantity,
                        seller,
                        order_id,
                        case_id,
                        line.catalog_id,
                    ),
                )
            db.execute(
                "UPDATE commerce_return_cases SET state='INSPECTED',revision=revision+1,updated_at=? WHERE seller_id=? AND order_id=? AND case_id=?",
                (_now(), seller, order_id, case_id),
            )
            db.execute(
                "UPDATE commerce_orders SET revision=revision+1 WHERE seller_id=? AND order_id=?",
                (seller, order_id),
            )
            updated = self._return_case(db, seller, order_id, case_id)
            self._enqueue(db, seller, "RETURN_INSPECTED", order_id, updated)
            return updated

        return self._command(
            seller,
            f"seller:{seller}",
            key,
            {
                "op": "item_return_inspect",
                "order": order_id,
                "case": case_id,
                "expected": expected,
                "lines": [line.model_dump() for line in ordered],
            },
            apply,
        )

    def partner_item_return_event(
        self, seller, partner, order_id, case_id, expected, event, key, reason=None
    ):
        """Confirm physical receipt, pre-receipt rejection or inspected completion.

        Only confirmed completion adds the inspected sellable quantity once.
        Damaged units never increase stock. No refund or payout is inferred.
        """
        self._partner(seller, partner)

        def apply(db):
            case = self._return_case(db, seller, order_id, case_id)
            self._revision(case, expected)
            state = case["state"]
            if event == "received" and state == "REQUESTED":
                state = "RECEIVED"
            elif event == "reject" and state == "REQUESTED" and reason:
                state = "REJECTED"
            elif event == "complete" and state == "INSPECTED":
                state = "COMPLETED"
                for line in case["lines"]:
                    quantity = line["sellable_quantity"]
                    if quantity is None:
                        raise CommerceError("INSPECTION_MISSING_LINES")
                    if quantity:
                        product = self._product(db, seller, line["catalog_id"])
                        if product["on_hand"] + quantity > 1_000_000:
                            raise CommerceError("STOCK_LIMIT_EXCEEDED")
                        db.execute(
                            "UPDATE commerce_products SET on_hand=on_hand+?,revision=revision+1 WHERE seller_id=? AND catalog_id=?",
                            (quantity, seller, line["catalog_id"]),
                        )
                        self._stock_changed(db, seller, line["catalog_id"])
            else:
                raise CommerceError("INVALID_ITEM_RETURN_TRANSITION")
            db.execute(
                "UPDATE commerce_return_cases SET state=?,resolution_reason=?,revision=revision+1,updated_at=? WHERE seller_id=? AND order_id=? AND case_id=?",
                (state, reason, _now(), seller, order_id, case_id),
            )
            db.execute(
                "UPDATE commerce_orders SET revision=revision+1 WHERE seller_id=? AND order_id=?",
                (seller, order_id),
            )
            return self._return_case(db, seller, order_id, case_id)

        return self._command(
            seller,
            f"partner:{partner}",
            key,
            {
                "op": "item_return_" + event,
                "order": order_id,
                "case": case_id,
                "expected": expected,
                "reason": reason,
            },
            apply,
        )

    def pending_event_page(
        self, seller: str, partner: str, *, limit: int = 100, after: str | None = None
    ) -> dict:
        """Read a bounded, ordered page of durable pending work.

        Cursor anchors are existing event IDs belonging to the same tenant and
        partner, even after acknowledgment. A page is a snapshot, not a claim
        that events were delivered. Poll from the beginning on the next round.
        """
        self._partner(seller, partner)
        if type(limit) is not int or not 1 <= limit <= 100:
            raise CommerceError("INVALID_EVENT_PAGE_SIZE", 422)
        db = self._connect()
        try:
            db.execute("BEGIN")
            cursor = 0
            if after is not None:
                anchor = db.execute(
                    "SELECT rowid FROM commerce_outbox WHERE event_id=? AND seller_id=? AND partner_id=?",
                    (after, seller, partner),
                ).fetchone()
                if not anchor:
                    raise CommerceError("EVENT_CURSOR_NOT_FOUND", 404)
                cursor = anchor["rowid"]
            rows = db.execute(
                "SELECT * FROM commerce_outbox WHERE seller_id=? AND partner_id=? "
                "AND state='PENDING' AND rowid>? ORDER BY rowid LIMIT ?",
                (seller, partner, cursor, limit + 1),
            ).fetchall()
            events = []
            for row in rows[:limit]:
                event = dict(row)
                event["payload"] = json.loads(event.pop("payload_json"))
                events.append(event)
            return {
                "items": events,
                "next_cursor": events[-1]["event_id"] if len(rows) > limit else None,
            }
        finally:
            db.close()

    def pending_events(self, seller: str, partner: str) -> list[dict]:
        """Compatibility view: bounded first pending page, not a full backlog."""
        return self.pending_event_page(seller, partner)["items"]

    def reconciliation_report(
        self, seller: str, partner: str | None = None, *, older_than_hours: int = 24
    ) -> dict:
        """Read-only operational checks. Age flags never expire stock or orders.

        A partner must explicitly confirm a cancellation/return; only then
        can the transaction change reserved or on-hand stock. Aged outbox
        work may require reconciliation rather than blind retransmission.
        """
        self._partner(seller, partner)
        if type(older_than_hours) is not int or not 1 <= older_than_hours <= 168:
            raise CommerceError("INVALID_RECONCILIATION_WINDOW", 422)
        now = datetime.now(UTC)
        cutoff = (now - timedelta(hours=older_than_hours)).isoformat()
        db = self._connect()
        try:
            db.execute("BEGIN")
            mismatch_sql = """
                WITH cancelled AS (
                    SELECT l.seller_id,l.order_id,l.catalog_id,SUM(l.quantity) AS cancelled_qty
                    FROM commerce_cancel_lines l JOIN commerce_cancel_cases c ON
                      c.seller_id=l.seller_id AND c.order_id=l.order_id AND c.case_id=l.case_id
                    WHERE c.state='CONFIRMED' GROUP BY l.seller_id,l.order_id,l.catalog_id
                ), open_allocations AS (
                    SELECT l.catalog_id, SUM(l.quantity-COALESCE(c.cancelled_qty,0)) AS expected_reserved
                    FROM commerce_order_lines l JOIN commerce_orders o
                      ON l.seller_id=o.seller_id AND l.order_id=o.order_id
                    LEFT JOIN cancelled c ON c.seller_id=l.seller_id AND c.order_id=l.order_id AND c.catalog_id=l.catalog_id
                    WHERE l.seller_id=? AND o.state IN ('RESERVED','ACCEPTED','PACKED')
                    GROUP BY l.catalog_id
                )
                SELECT p.catalog_id,p.on_hand,p.reserved,COALESCE(a.expected_reserved,0) AS expected_reserved
                FROM commerce_products p LEFT JOIN open_allocations a ON p.catalog_id=a.catalog_id
                WHERE p.seller_id=? AND p.reserved!=COALESCE(a.expected_reserved,0)
            """
            mismatches = db.execute(
                mismatch_sql + " ORDER BY p.catalog_id LIMIT 51", (seller, seller)
            ).fetchall()
            mismatch_count = db.execute(
                "SELECT COUNT(*) FROM (" + mismatch_sql + ")", (seller, seller)
            ).fetchone()[0]
            order_scope = "seller_id=? AND state IN ('RESERVED','ACCEPTED','PACKED')"
            aged_orders = db.execute(
                "SELECT order_id,state,created_at,cancel_requested,revision FROM commerce_orders WHERE "
                + order_scope
                + " AND created_at<? ORDER BY created_at,order_id LIMIT 50",
                (seller, cutoff),
            ).fetchall()
            aged_count = db.execute(
                "SELECT COUNT(*) FROM commerce_orders WHERE "
                + order_scope
                + " AND created_at<?",
                (seller, cutoff),
            ).fetchone()[0]
            cancellation_count = db.execute(
                "SELECT COUNT(*) FROM commerce_orders WHERE "
                + order_scope
                + " AND (cancel_requested=1 OR EXISTS(SELECT 1 FROM commerce_cancel_cases c WHERE "
                "c.seller_id=commerce_orders.seller_id AND c.order_id=commerce_orders.order_id AND c.state='REQUESTED'))",
                (seller,),
            ).fetchone()[0]
            counts = db.execute(
                """
                SELECT COUNT(*) AS pending_count,
                    COALESCE(SUM(CASE WHEN created_at<? THEN 1 ELSE 0 END),0) AS aged_count
                FROM commerce_outbox WHERE seller_id=? AND state='PENDING'
            """,
                (cutoff, seller),
            ).fetchone()
            # These events may conflict with an already-confirmed cancellation.
            # Do not drop or silently mark acknowledged: a partner must reconcile.
            old_order_event_count = db.execute(
                """
                SELECT COUNT(*) FROM commerce_outbox e JOIN commerce_orders o
                  ON e.seller_id=o.seller_id AND e.entity_id=o.order_id
                WHERE e.seller_id=? AND e.state='PENDING'
                AND e.kind IN ('ORDER_ACCEPTED','ORDER_PACKED','ORDER_CANCEL_REQUEST','ORDER_ITEM_CANCEL_REQUEST')
                AND o.state='CANCELLED'
            """,
                (seller,),
            ).fetchone()[0]
            return {
                "seller_id": seller,
                "as_of": now.isoformat(),
                "older_than_hours": older_than_hours,
                "reservation_mismatch_count": mismatch_count,
                "reservation_mismatches": [dict(r) for r in mismatches[:50]],
                "aged_open_order_count": aged_count,
                "aged_open_orders": [dict(r) for r in aged_orders],
                "cancel_requested_count": cancellation_count,
                "pending_event_count": counts["pending_count"],
                "aged_pending_event_count": counts["aged_count"],
                "cancelled_order_pending_event_count": old_order_event_count,
                "requires_attention": bool(
                    mismatch_count
                    or aged_count
                    or cancellation_count
                    or counts["aged_count"]
                    or old_order_event_count
                ),
            }
        finally:
            db.close()

    def acknowledge_event(
        self, seller: str, partner: str, event_id: str, key: str
    ) -> dict:
        """Acknowledge delivery only; publication has its own stronger result."""
        self._partner(seller, partner)

        def apply(db):
            row = db.execute(
                "SELECT kind,state FROM commerce_outbox WHERE event_id=? AND seller_id=? AND partner_id=?",
                (event_id, seller, partner),
            ).fetchone()
            if not row:
                raise CommerceError("EVENT_NOT_FOUND", 404)
            if row["kind"] in ("PUBLISH", "UNLIST"):
                raise CommerceError("VISIBILITY_RESULT_REQUIRED")
            if row["state"] != "PENDING":
                raise CommerceError("EVENT_NOT_PENDING")
            db.execute(
                "UPDATE commerce_outbox SET state='ACKNOWLEDGED' WHERE event_id=?",
                (event_id,),
            )
            return {"event_id": event_id, "state": "ACKNOWLEDGED"}

        return self._command(
            seller, f"partner:{partner}", key, {"op": "ack", "event": event_id}, apply
        )

    def _statement(self, db, seller, order_id, statement_revision):
        """Project a partner statement without converting it into a bank receipt."""
        row = db.execute(
            "SELECT * FROM commerce_statements WHERE seller_id=? AND order_id=? AND statement_revision=?",
            (seller, order_id, statement_revision),
        ).fetchone()
        if not row:
            raise CommerceError("STATEMENT_NOT_FOUND", 404)
        result = dict(row)
        if result["partner_id"] != self._partner(seller):
            raise CommerceError("PARTNER_REASSIGNMENT_REQUIRED")
        result["lines"] = json.loads(result.pop("lines_json"))
        payout = result["reported_payout_paise"]
        result["variance_paise"] = (
            None if payout is None else payout - result["expected_net_paise"]
        )
        result["currency"] = "INR"
        current = self._order(db, seller, order_id)
        result["order_revision_current"] = current["revision"]
        result["order_changed_since_report"] = (
            current["revision"] != result["order_revision_at_report"]
        )
        return result

    def report_statement(
        self,
        seller: str,
        partner: str,
        order_id: str,
        statement_ref: str,
        expected_revision: int,
        lines: list[StatementLine],
        reported_payout_paise: int | None,
        payout_ref: str | None,
        key: str,
    ) -> dict:
        """Append a verified partner's itemized statement, never initiate payment.

        All amounts are facts from the partner contract, not estimates from AI.
        A matched report means its arithmetic agrees, not independent bank proof.
        """
        self._partner(seller, partner)
        if not 1 <= len(lines) <= 100 or len({x.reference for x in lines}) != len(
            lines
        ):
            raise CommerceError("INVALID_STATEMENT_LINES", 422)
        if (reported_payout_paise is None) != (payout_ref is None):
            raise CommerceError("PAYOUT_REFERENCE_REQUIRED", 422)
        if reported_payout_paise is not None and (
            type(reported_payout_paise) is not int
            or abs(reported_payout_paise) > 10**12
        ):
            raise CommerceError("INVALID_PAYOUT_AMOUNT", 422)
        ordered = sorted(lines, key=lambda line: line.reference)
        line_records = [x.model_dump() for x in ordered]

        def apply(db):
            order = self._order(db, seller, order_id)
            if order["state"] not in (
                "DELIVERED",
                "CANCELLED",
                "RETURNED",
                "RETURN_REJECTED",
                "RETURN_REQUESTED",
            ):
                raise CommerceError("ORDER_NOT_READY_FOR_STATEMENT")
            merchandise = [x.amount_paise for x in ordered if x.kind == "MERCHANDISE"]
            if merchandise != [order["merchandise_total_paise"]]:
                raise CommerceError("STATEMENT_MERCHANDISE_MISMATCH", 422)
            latest = (
                db.execute(
                    "SELECT MAX(statement_revision) FROM commerce_statements WHERE seller_id=? AND order_id=?",
                    (seller, order_id),
                ).fetchone()[0]
                or 0
            )
            if latest != expected_revision:
                raise CommerceError("STALE_STATEMENT_REVISION")
            expected_net = sum(x.amount_paise for x in ordered)
            if abs(expected_net) > 10**12:
                raise CommerceError("STATEMENT_TOTAL_TOO_LARGE", 422)
            status = (
                "AWAITING_PARTNER_PAYOUT"
                if reported_payout_paise is None
                else "PARTNER_REPORTED_MATCH"
                if reported_payout_paise == expected_net
                else "PARTNER_REPORTED_MISMATCH"
            )
            try:
                db.execute(
                    "INSERT INTO commerce_statements VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)",
                    (
                        seller,
                        order_id,
                        partner,
                        latest + 1,
                        statement_ref,
                        _json(line_records),
                        order["revision"],
                        order["state"],
                        expected_net,
                        reported_payout_paise,
                        payout_ref,
                        status,
                        _now(),
                    ),
                )
            except sqlite3.IntegrityError as exc:
                raise CommerceError("STATEMENT_REFERENCE_CONFLICT") from exc
            return self._statement(db, seller, order_id, latest + 1)

        return self._command(
            seller,
            f"partner:{partner}",
            key,
            {
                "op": "statement",
                "order": order_id,
                "ref": statement_ref,
                "expected": expected_revision,
                "lines": line_records,
                "reported_payout_paise": reported_payout_paise,
                "payout_ref": payout_ref,
            },
            apply,
        )

    def list_earnings(self, seller: str) -> list[dict]:
        """Return latest reported statement per order; missing data stays missing."""
        self._partner(seller)
        db = self._connect()
        try:
            db.execute("BEGIN")
            rows = db.execute(
                """
                SELECT order_id,MAX(statement_revision) AS statement_revision
                FROM commerce_statements WHERE seller_id=? GROUP BY order_id ORDER BY order_id
            """,
                (seller,),
            )
            return [
                self._statement(db, seller, r["order_id"], r["statement_revision"])
                for r in rows
            ]
        finally:
            db.close()

    def statement_history(self, seller: str, order_id: str) -> list[dict]:
        """Retrieve every immutable statement version for the authenticated seller."""
        self._partner(seller)
        db = self._connect()
        try:
            db.execute("BEGIN")
            self._order(db, seller, order_id)
            rows = db.execute(
                "SELECT statement_revision FROM commerce_statements WHERE seller_id=? AND order_id=? ORDER BY statement_revision",
                (seller, order_id),
            )
            return [
                self._statement(db, seller, order_id, r["statement_revision"])
                for r in rows
            ]
        finally:
            db.close()
