"""CPU contract tests: signatures, receipt binding, bounded media, commerce HTTP."""

import hashlib
import tempfile
import unittest
from pathlib import Path
from uuid import uuid4

import httpx
import jwt
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from fastapi import FastAPI
from fastapi.testclient import TestClient
from test_commerce import prepared_png, receipt

from app.commerce import CommerceError, CommerceStore, _digest
from app.listing_gateway import AUDIENCE, ISSUER, ROOT, TOKEN_TYPE, ListingGateway
from app.routes.commerce_routes import PartnerIdentity, SellerIdentity, commerce_router


class ListingGatewayTests(unittest.TestCase):
    def setUp(self):
        self.key = Ed25519PrivateKey.generate()
        self.sid = str(uuid4())
        self.image = prepared_png()
        self.record = receipt()
        self.record.update(
            source_session_id=self.sid,
            studio_sha256=hashlib.sha256(self.image).hexdigest(),
        )
        self.nonces = set()
        self.media_requests = 0
        self.override = None
        self.gateway = ListingGateway(
            "https://ai.test",
            self.key,
            "test",
            transport=httpx.MockTransport(self.serve),
        )
        self.addCleanup(self.gateway.close)

    def serve(self, request):
        claims = jwt.decode(
            request.headers["Authorization"].removeprefix("Bearer "),
            self.key.public_key(),
            algorithms=["EdDSA"],
            issuer=ISSUER,
            audience=AUDIENCE,
        )
        header = jwt.get_unverified_header(
            request.headers["Authorization"].removeprefix("Bearer ")
        )
        self.assertEqual(header, {"alg": "EdDSA", "kid": "test", "typ": TOKEN_TYPE})
        self.assertEqual(claims["method"], request.method)
        self.assertEqual(claims["path"], request.url.path)
        self.assertEqual(claims["rev"], int(request.url.params["expected_revision"]))
        self.assertLessEqual(claims["exp"] - claims["iat"], 60)
        self.assertNotIn(claims["jti"], self.nonces)
        self.nonces.add(claims["jti"])
        self.assertNotIn("x-api-key", request.headers)
        self.assertNotIn("x-seller-id", request.headers)
        if claims["sub"] != "s1" or claims["sid"] != self.sid or claims["rev"] != 3:
            return httpx.Response(403)
        if request.url.path == f"{ROOT}/{self.sid}/receipt":
            self.assertEqual(claims["op"], "receipt:read")
            if self.override == "redirect":
                return httpx.Response(302, headers={"location": "https://other.test"})
            if self.override == "huge":
                return httpx.Response(200, content=b"x" * 65537)
            return httpx.Response(200, json=self.record)
        self.assertEqual(request.url.path, f"{ROOT}/{self.sid}/prepared-image")
        self.assertEqual(claims["op"], "asset:read")
        self.media_requests += 1
        return httpx.Response(
            200,
            content=self.image if self.override != "tamper" else b"wrong",
            headers={
                "content-type": "image/png",
                "X-Prepared-SHA256": self.record["studio_sha256"],
            },
        )

    def error(self, code, call, *args):
        with self.assertRaises(CommerceError) as caught:
            call(*args)
        self.assertEqual(caught.exception.code, code)

    def test_signed_exact_scope_and_bytes(self):
        actual = self.gateway.resolve_receipt("s1", self.sid, 3)
        self.assertEqual(actual, self.record)
        self.assertEqual(
            self.gateway.resolve_prepared_image(
                "s1", self.sid, 3, actual["studio_image_url"], _digest(actual)
            ),
            self.image,
        )
        self.assertEqual(len(self.nonces), 3)
        self.error(
            "AI_LISTING_NOT_AUTHORIZED", self.gateway.resolve_receipt, "s2", self.sid, 3
        )
        self.error(
            "INVALID_LISTING_SCOPE",
            self.gateway.resolve_receipt,
            "default_artisan",
            self.sid,
            3,
        )

    def test_changed_receipt_and_asset_are_never_staged(self):
        first = _digest(self.record)
        self.record["description_en"] = "Changed"
        self.error(
            "AI_RECEIPT_CHANGED",
            self.gateway.resolve_prepared_image,
            "s1",
            self.sid,
            3,
            self.record["studio_image_url"],
            first,
        )
        self.assertEqual(self.media_requests, 0)
        self.override = "tamper"
        self.error(
            "AI_PREPARED_IMAGE_CHANGED",
            self.gateway.resolve_prepared_image,
            "s1",
            self.sid,
            3,
            self.record["studio_image_url"],
            _digest(self.record),
        )
        self.record["source_session_id"] = str(uuid4())
        self.error(
            "AI_INVALID_APPROVED_RECEIPT",
            self.gateway.resolve_receipt,
            "s1",
            self.sid,
            3,
        )

    def test_redirect_and_response_limit(self):
        self.override = "redirect"
        self.error(
            "AI_LISTING_UNAVAILABLE", self.gateway.resolve_receipt, "s1", self.sid, 3
        )
        self.override = "huge"
        self.error(
            "AI_RESPONSE_TOO_LARGE", self.gateway.resolve_receipt, "s1", self.sid, 3
        )
        for origin in (
            "http://ai.test",
            "https://ai.test/something",
            "https://u:p@ai.test",
            "https://ai.test?x=1",
            "https://ai.test#fragment",
        ):
            with self.subTest(origin=origin), self.assertRaises(ValueError):
                ListingGateway(origin, self.key, "test")

    def test_commerce_http_import_and_stage_uses_real_adapter(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = CommerceStore(Path(tmp) / "commerce.sqlite", {"s1": "p1"})
            app = FastAPI()
            app.include_router(
                commerce_router(
                    store,
                    lambda: SellerIdentity("s1"),
                    lambda: PartnerIdentity("p1"),
                    self.gateway.resolve_receipt,
                    self.gateway.resolve_prepared_image,
                )
            )
            with TestClient(app) as client:
                prefix = "/api/v2/commerce/catalogue"
                r = client.post(
                    prefix + "/import",
                    json={"session_id": self.sid, "session_revision": 3},
                    headers={"Idempotency-Key": "import-1"},
                )
                self.assertEqual(r.status_code, 200, r.text)
                product = r.json()
                r = client.post(
                    prefix + "/" + product["catalog_id"] + "/prepare-media",
                    json={"expected_revision": product["revision"]},
                    headers={"Idempotency-Key": "media-1"},
                )
                self.assertEqual(r.status_code, 200, r.text)
                self.assertEqual(
                    r.json()["prepared_asset"]["sha256"], self.record["studio_sha256"]
                )


if __name__ == "__main__":
    unittest.main()
