"""Optional local cross-repo check; no network and synthetic seller IDs."""

import asyncio
import os
import sys
import tempfile
import unittest
import uuid
from pathlib import Path

import httpx

AI_REPO = os.environ.get("BAAZARSETU_AI_CHECKOUT")
if not AI_REPO:
    raise SystemExit(
        "Set BAAZARSETU_AI_CHECKOUT to an authorized local checkout of the delegated AI branch."
    )
ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(Path(AI_REPO).resolve()), str(ROOT)]
from eval.test_listing_delegation import DelegationTests

from app.commerce import CommerceStore
from app.listing_gateway import ListingGateway


class CrossRepositoryCheck(DelegationTests):
    async def test_actual_gateway_receipt_and_staging(self):
        sid = str(uuid.uuid4())
        state = await self.create_real(sid)
        self.assertEqual(state["status"], "NEEDS_INPUT")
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
        r = await self.call(
            sid,
            "session:answer",
            rev=state["revision"],
            json={"expected_revision": state["revision"], "answers": answers},
        )
        self.assertEqual(r.status_code, 200, r.text)
        rev = r.json()["revision"]
        r = await self.call(
            sid,
            "session:approve",
            rev=rev,
            json={"expected_revision": rev, "studio_reviewed": True},
        )
        self.assertEqual(r.status_code, 200, r.text)
        loop = asyncio.get_running_loop()

        def forward(request):
            async def send():
                response = await self.client.request(
                    request.method, str(request.url), headers=request.headers
                )
                return httpx.Response(
                    response.status_code,
                    headers=response.headers,
                    content=response.content,
                )

            return asyncio.run_coroutine_threadsafe(send(), loop).result(timeout=30)

        gateway = ListingGateway(
            "https://ai.test",
            self.private,
            "test-key",
            transport=httpx.MockTransport(forward),
        )

        def perform():
            with tempfile.TemporaryDirectory() as tmp:
                db = CommerceStore(
                    Path(tmp) / "commerce.sqlite", {"seller_A": "partner_A"}
                )
                receipt = gateway.resolve_receipt("seller_A", sid, rev)
                product = db.import_receipt(
                    "seller_A", receipt, "import-cross", session_id=sid
                )
                source = db.prepared_media_source("seller_A", product["catalog_id"])
                image = gateway.resolve_prepared_image(
                    "seller_A",
                    source["session_id"],
                    source["source_revision"],
                    source["source_ref"],
                    source["receipt_hash"],
                )
                staged = db.stage_prepared_media(
                    "seller_A",
                    product["catalog_id"],
                    product["revision"],
                    source["receipt_hash"],
                    image,
                    "stage-cross",
                )
                self.assertEqual(
                    staged["prepared_asset"]["sha256"], receipt["studio_sha256"]
                )
                self.assertEqual(staged["unit_price_paise"], 10050)
                print(
                    "Cross-repository actual ASGI receipt, exact image bytes and commerce staging: PASS"
                )

        try:
            await asyncio.to_thread(perform)
        finally:
            gateway.close()


if __name__ == "__main__":
    unittest.main(
        defaultTest="CrossRepositoryCheck.test_actual_gateway_receipt_and_staging"
    )
