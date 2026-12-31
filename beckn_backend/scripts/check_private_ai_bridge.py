"""Optional cross-repo CPU acceptance check; all partner actions are local fixtures."""

import asyncio
import os
import sqlite3
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from unittest.mock import patch

import httpx
import jwt
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from fastapi.testclient import TestClient

AI_REPO = os.environ.get("BAAZARSETU_AI_CHECKOUT")
if not AI_REPO:
    raise SystemExit(
        "Set BAAZARSETU_AI_CHECKOUT to an authorized local checkout of the delegated AI branch."
    )
ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(Path(AI_REPO).resolve()), str(ROOT)]
from api import server
from eval.test_listing_delegation import DelegationTests
from pipeline.orchestrator import System1Pipeline

from app.commerce import CommerceStore
from app.listing_gateway import ListingGateway
from app.merchant_host import create_merchant_app
from app.merchant_identity import AccessKey, Enrollment, MerchantIdentity


class CrossRepositoryCheck(DelegationTests):
    async def test_actual_gateway_receipt_and_staging(self):
        """Use the public merchant host for the whole two-tenant CPU path."""
        sid = str(uuid.uuid4())
        photo = Path(AI_REPO) / "dataset/raw/pottery_wood/pottery_wood8.png"
        loop = asyncio.get_running_loop()

        def forward(request):
            async def send():
                response = await self.client.request(
                    request.method,
                    str(request.url),
                    headers=request.headers,
                    content=request.read(),
                )
                return httpx.Response(
                    response.status_code,
                    headers=response.headers,
                    content=response.content,
                )

            return asyncio.run_coroutine_threadsafe(send(), loop).result(timeout=60)

        gateway = ListingGateway(
            "https://ai.test",
            self.private,
            "test-key",
            transport=httpx.MockTransport(forward),
        )
        issuer_key = Ed25519PrivateKey.generate()
        issuer = "https://id.example.test"
        audience = "https://merchant.example.test"
        identity = MerchantIdentity(
            issuer,
            audience,
            {"issuer": AccessKey("EdDSA", issuer_key.public_key())},
            [
                Enrollment("a", "mobile", "seller", "seller_A"),
                Enrollment("b", "mobile", "seller", "seller_B"),
                Enrollment("p", "partner-client", "partner", "partner_A"),
                Enrollment("q", "other-partner-client", "partner", "partner_B"),
            ],
        )

        def auth(subject="a", client_id="mobile", scope="seller:commerce"):
            now = int(time.time())
            token = jwt.encode(
                {
                    "iss": issuer,
                    "aud": audience,
                    "sub": subject,
                    "client_id": client_id,
                    "iat": now,
                    "exp": now + 120,
                    "jti": str(uuid.uuid4()),
                    "scope": scope,
                },
                issuer_key,
                algorithm="EdDSA",
                headers={"typ": "at+jwt", "kid": "issuer"},
            )
            return {"Authorization": "Bearer " + token}

        def perform():
            with tempfile.TemporaryDirectory() as tmp:
                db = CommerceStore(
                    Path(tmp) / "commerce.sqlite",
                    {"seller_A": "partner_A", "seller_B": "partner_B"},
                )
                app = create_merchant_app(db, identity, gateway)
                with TestClient(app) as client:
                    listing = "/api/v2/listing-sessions"
                    r = client.post(
                        listing,
                        headers=auth(),
                        data={
                            "session_id": sid,
                            "language": "en",
                            "intake_notice": "artisan-intake-v1",
                        },
                        files=[
                            ("photos", (photo.name, photo.read_bytes(), "image/png"))
                        ],
                    )
                    self.assertEqual(r.status_code, 202, r.text)
                    with sqlite3.connect(db.path + ".intake-audit.sqlite") as audit_db:
                        audit = audit_db.execute(
                            "SELECT seller_id,session_id,notice_version,photo_count,includes_voice FROM intake_authorizations"
                        ).fetchall()
                    self.assertEqual(
                        audit, [("seller_A", sid, "artisan-intake-v1", 1, 0)]
                    )
                    for _ in range(400):
                        r = client.get(f"{listing}/{sid}", headers=auth())
                        self.assertEqual(r.status_code, 200, r.text)
                        state = r.json()
                        if state["status"] not in {"QUEUED", "PROCESSING"}:
                            break
                        time.sleep(0.02)
                    self.assertEqual(state["status"], "NEEDS_INPUT", state)
                    self.assertEqual(
                        client.get(f"{listing}/{sid}", headers=auth("b")).status_code,
                        404,
                    )
                    self.assertEqual(
                        client.get(state["studio_url"], headers=auth("b")).status_code,
                        404,
                    )
                    preview = client.get(state["studio_url"], headers=auth())
                    self.assertEqual(preview.status_code, 200)
                    answers = {
                        "product_name": "Clay lamp",
                        "category": "Pottery",
                        "domain_code": "ONDC:RET16",
                        "description_en": "Clay lamp",
                        "materials": None,
                        "final_price_inr": "100.50",
                        "stock_count": "3",
                        "cost_inr": "40",
                    }
                    r = client.patch(
                        f"{listing}/{sid}/answers",
                        headers=auth(),
                        json={
                            "expected_revision": state["revision"],
                            "answers": answers,
                        },
                    )
                    self.assertEqual(r.status_code, 200, r.text)
                    state = r.json()
                    rev = state["revision"]
                    r = client.post(
                        f"{listing}/{sid}/approve",
                        headers=auth(),
                        json={"expected_revision": rev, "studio_reviewed": True},
                    )
                    self.assertEqual(r.status_code, 200, r.text)
                    self.assertEqual(
                        r.json()["receipt"]["studio_image_url"], r.json()["studio_url"]
                    )
                    base = "/api/v2/commerce/catalogue"
                    r = client.post(
                        base + "/import",
                        headers={**auth(), "Idempotency-Key": "cross-import"},
                        json={"session_id": sid, "session_revision": rev},
                    )
                    self.assertEqual(r.status_code, 200, r.text)
                    p = r.json()
                    current = client.get(base + "/" + p["catalog_id"], headers=auth())
                    self.assertEqual(current.json(), p)
                    self.assertEqual(
                        client.get(
                            base + "/" + p["catalog_id"], headers=auth("b")
                        ).status_code,
                        404,
                    )
                    r = client.post(
                        base + "/" + p["catalog_id"] + "/prepare-media",
                        headers={**auth(), "Idempotency-Key": "cross-stage"},
                        json={"expected_revision": p["revision"]},
                    )
                    self.assertEqual(r.status_code, 200, r.text)
                    import hashlib

                    self.assertEqual(
                        r.json()["prepared_asset"]["sha256"],
                        hashlib.sha256(preview.content).hexdigest(),
                    )
                    self.assertEqual(r.json()["unit_price_paise"], 10050)
                    self.assertEqual(client.get(base, headers=auth("b")).json(), [])
                    prepared = r.json()
                    catalog = prepared["catalog_id"]
                    merchant = "/api/v2/commerce"
                    partner = merchant + "/partners/seller_A"
                    seller_order = merchant + "/orders/fixture-order"
                    partner_order = partner + "/orders/fixture-order"

                    def partner_auth():
                        return auth("p", "partner-client", "partner:commerce")

                    def other_partner():
                        return auth("q", "other-partner-client", "partner:commerce")

                    def post(path, body, key, headers, status=200):
                        result = client.post(
                            path, json=body, headers={**headers, "Idempotency-Key": key}
                        )
                        self.assertEqual(result.status_code, status, result.text)
                        return result.json()

                    def read(path, headers, status=200):
                        result = client.get(path, headers=headers)
                        self.assertEqual(result.status_code, status, result.text)
                        return result.json()

                    def current():
                        return read(seller_order, auth())

                    def product():
                        return read(base + "/" + catalog, auth())

                    # Seller explicitly requests publication; no external partner
                    # service, payment, shipment, or actual ONDC message is involved.
                    self.assertEqual(
                        read(partner + "/catalogue", partner_auth())["records"], []
                    )
                    read(partner + "/catalogue/" + catalog, partner_auth(), 404)
                    read(partner + "/catalogue", other_partner(), 404)
                    pending = post(
                        base + "/" + catalog + "/visibility",
                        {"expected_revision": prepared["revision"], "visible": True},
                        "publish",
                        auth(),
                    )
                    event = pending["event_id"]
                    pview = read(partner + "/catalogue/" + catalog, partner_auth())
                    self.assertNotIn("source_session_id", pview)
                    self.assertNotIn("receipt_hash", pview)
                    asset = client.get(
                        partner + "/assets/" + prepared["prepared_asset"]["asset_id"],
                        headers=partner_auth(),
                    )
                    self.assertEqual(asset.status_code, 200)
                    self.assertEqual(asset.content, preview.content)
                    publication = (
                        partner + "/catalogue/" + catalog + "/visibility-result"
                    )
                    accepted = post(
                        publication,
                        {
                            "event_id": event,
                            "visible": True,
                            "outcome": "ACCEPTED",
                            "external_id": "fixture-item",
                        },
                        "accept-publication",
                        partner_auth(),
                    )
                    self.assertEqual(accepted["status"], "SUBMISSION_ACCEPTED")
                    quote = {
                        "order_id": "fixture-order",
                        "lines": [
                            {
                                "catalog_id": catalog,
                                "quantity": 3,
                                "unit_price_paise": 10050,
                            }
                        ],
                    }
                    post(
                        partner + "/orders/reserve",
                        quote,
                        "too-early",
                        partner_auth(),
                        409,
                    )
                    visible = post(
                        publication,
                        {
                            "event_id": event,
                            "visible": True,
                            "outcome": "VISIBLE",
                            "external_id": "fixture-item",
                        },
                        "visible-publication",
                        partner_auth(),
                    )
                    self.assertEqual(visible["status"], "VISIBLE")
                    order = post(
                        partner + "/orders/reserve", quote, "reserve", partner_auth()
                    )
                    self.assertEqual(order["merchandise_total_paise"], 30150)
                    self.assertEqual(product()["reserved"], 3)
                    # Lost-response replay must not reserve another three units.
                    self.assertEqual(
                        post(
                            partner + "/orders/reserve",
                            quote,
                            "reserve",
                            partner_auth(),
                        ),
                        order,
                    )
                    self.assertEqual(product()["reserved"], 3)
                    read(seller_order, auth("b"), 404)
                    read(partner_order, other_partner(), 404)
                    self.assertEqual(read(partner_order, partner_auth()), order)

                    case = post(
                        seller_order + "/cancellations",
                        {
                            "case_id": "cancel-one",
                            "expected_order_revision": order["revision"],
                            "reason": "Fixture buyer request",
                            "lines": [{"catalog_id": catalog, "quantity": 1}],
                        },
                        "cancel-request",
                        auth(),
                    )
                    self.assertEqual(product()["reserved"], 3)
                    post(
                        partner_order + "/event",
                        {
                            "expected_revision": current()["revision"],
                            "event": "handoff",
                        },
                        "premature-handoff",
                        partner_auth(),
                        409,
                    )
                    cancelled = post(
                        partner_order + "/cancellations/cancel-one/resolve",
                        {
                            "expected_revision": case["revision"],
                            "confirmed": True,
                            "reason": "Fixture partner confirmed",
                        },
                        "cancel-confirm",
                        partner_auth(),
                    )
                    self.assertEqual(cancelled["state"], "CONFIRMED")
                    self.assertEqual(product()["reserved"], 2)
                    self.assertEqual(product()["on_hand"], 3)
                    for action in ("accept", "pack"):
                        post(
                            seller_order + "/action",
                            {
                                "expected_revision": current()["revision"],
                                "action": action,
                            },
                            "seller-" + action,
                            auth(),
                        )
                    for event_name in ("handoff", "deliver"):
                        post(
                            partner_order + "/event",
                            {
                                "expected_revision": current()["revision"],
                                "event": event_name,
                            },
                            "partner-" + event_name,
                            partner_auth(),
                        )
                    self.assertEqual(current()["state"], "DELIVERED")
                    self.assertEqual(
                        (product()["on_hand"], product()["reserved"]), (1, 0)
                    )

                    returned = post(
                        partner_order + "/returns",
                        {
                            "case_id": "return-one",
                            "expected_order_revision": current()["revision"],
                            "reason": "Fixture return",
                            "lines": [{"catalog_id": catalog, "quantity": 1}],
                        },
                        "return-request",
                        partner_auth(),
                    )
                    received = post(
                        partner_order + "/returns/return-one/event",
                        {
                            "expected_revision": returned["revision"],
                            "event": "received",
                        },
                        "return-received",
                        partner_auth(),
                    )
                    inspected = post(
                        seller_order + "/returns/return-one/inspect",
                        {
                            "expected_revision": received["revision"],
                            "lines": [{"catalog_id": catalog, "sellable_quantity": 1}],
                        },
                        "return-inspection",
                        auth(),
                    )
                    self.assertEqual(product()["on_hand"], 1)
                    returned = post(
                        partner_order + "/returns/return-one/event",
                        {
                            "expected_revision": inspected["revision"],
                            "event": "complete",
                        },
                        "return-completed",
                        partner_auth(),
                    )
                    self.assertEqual(returned["state"], "COMPLETED")
                    self.assertEqual(product()["on_hand"], 2)
                    self.assertEqual(current()["merchandise_total_paise"], 30150)

                    lines = [
                        {
                            "reference": "gross",
                            "kind": "MERCHANDISE",
                            "amount_paise": 30150,
                        },
                        {
                            "reference": "cancel",
                            "kind": "REFUND",
                            "amount_paise": -10050,
                        },
                        {
                            "reference": "return",
                            "kind": "REFUND",
                            "amount_paise": -10050,
                        },
                        {"reference": "fee", "kind": "FEE", "amount_paise": -500},
                    ]
                    stmt = post(
                        partner_order + "/statement",
                        {
                            "statement_ref": "report-one",
                            "expected_statement_revision": 0,
                            "lines": lines,
                            "reported_payout_paise": 9000,
                            "payout_ref": "fixture-payout-1",
                        },
                        "statement-1",
                        partner_auth(),
                    )
                    self.assertEqual(stmt["expected_net_paise"], 9550)
                    self.assertEqual(stmt["variance_paise"], -550)
                    self.assertEqual(stmt["status"], "PARTNER_REPORTED_MISMATCH")
                    stmt = post(
                        partner_order + "/statement",
                        {
                            "statement_ref": "report-two",
                            "expected_statement_revision": 1,
                            "lines": lines,
                            "reported_payout_paise": 9550,
                            "payout_ref": "fixture-payout-2",
                        },
                        "statement-2",
                        partner_auth(),
                    )
                    self.assertEqual(stmt["status"], "PARTNER_REPORTED_MATCH")
                    history = read(seller_order + "/statements", auth())
                    self.assertEqual([r["variance_paise"] for r in history], [-550, 0])
                    self.assertEqual(
                        read(partner_order + "/statements", partner_auth()), history
                    )

                    ticket = post(
                        merchant + "/support",
                        {
                            "category": "settlement",
                            "summary": "Fixture statement query",
                            "order_id": "fixture-order",
                        },
                        "ticket",
                        auth(),
                    )
                    ticket_id = ticket["case_id"]
                    proposed = post(
                        partner + "/support/" + ticket_id + "/action",
                        {
                            "expected_revision": ticket["revision"],
                            "action": "propose_resolution",
                            "note": "Fixture corrected report",
                        },
                        "proposal",
                        partner_auth(),
                    )
                    closed = post(
                        merchant + "/support/" + ticket_id + "/action",
                        {
                            "expected_revision": proposed["revision"],
                            "action": "accept_resolution",
                        },
                        "support-closed",
                        auth(),
                    )
                    self.assertEqual(closed["state"], "CLOSED")
                    self.assertEqual(
                        read(merchant + "/support/" + ticket_id, auth())["state"],
                        "CLOSED",
                    )
                    # All remaining outbox entries are only synthetic events.
                    report = read(merchant + "/operations", auth())
                    self.assertEqual(report["reservation_mismatch_count"], 0)
                    final_product = product()
                    final_order = current()
                # Fixture service is closed. Restore into a fresh isolated path.
                from app.support_cases import SupportCases
                from scripts.merchant_recovery import backup, restore

                bundle = Path(tmp) / "fixture-backup"
                restored = Path(tmp) / "fixture-restored"
                backup(Path(db.path), bundle, writers_stopped=True)
                restored_db = CommerceStore(
                    restore(bundle, restored),
                    {"seller_A": "partner_A", "seller_B": "partner_B"},
                )
                self.assertEqual(
                    restored_db.get_product("seller_A", catalog), final_product
                )
                self.assertEqual(
                    restored_db.get_order("seller_A", "fixture-order"), final_order
                )
                restored_support = SupportCases(
                    Path(restored_db.path + ".support.sqlite"), restored_db
                )
                self.assertEqual(
                    restored_support.read("seller_A", ticket_id)["state"], "CLOSED"
                )
                print(
                    "PASS: CPU intake + approved asset, authenticated partner fixture publication, reservation/replay, partial cancellation, delivery/return, statement history, seller support closure, isolated restore. NO LIVE ONDC/PAYMENT/GPU."
                )

        try:
            with patch.object(
                server, "get_pipeline_engine", return_value=System1Pipeline()
            ):
                await asyncio.to_thread(perform)
        finally:
            gateway.close()


if __name__ == "__main__":
    unittest.main(
        defaultTest="CrossRepositoryCheck.test_actual_gateway_receipt_and_staging"
    )
