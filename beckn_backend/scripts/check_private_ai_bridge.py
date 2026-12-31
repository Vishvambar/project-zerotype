"""Optional local cross-repo check; no network and synthetic seller IDs."""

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
                    {"seller_A": "partner_A", "seller_B": "partner_A"},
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
                    print(
                        "Cross-repo merchant login, actual CPU intake, review, approval and exact staging: PASS"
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
