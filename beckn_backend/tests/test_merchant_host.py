"""Signed bearer and isolated-host tests using only synthetic enrollments."""

import tempfile
import time
import unittest
from pathlib import Path
from uuid import uuid4

import httpx
import jwt
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from fastapi.testclient import TestClient

from app.commerce import CommerceStore
from app.intake_authorization import IntakeAuthorization
from app.listing_gateway import ListingGateway
from app.merchant_host import create_merchant_app
from app.merchant_identity import AccessKey, Enrollment, MerchantIdentity


class MerchantHostTests(unittest.TestCase):
    def setUp(self):
        self.issuer = "https://idp.example.test"
        self.audience = "https://merchant.example.test"
        self.signer = Ed25519PrivateKey.generate()
        self.identity = MerchantIdentity(
            self.issuer,
            self.audience,
            {"test": AccessKey("EdDSA", self.signer.public_key())},
            [
                Enrollment("subject-A", "mobile", "seller", "s1"),
                Enrollment("subject-B", "mobile", "seller", "s2"),
                Enrollment("partner-subject", "partner-client", "partner", "p1"),
            ],
        )
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.store = CommerceStore(
            Path(self.tmp.name) / "commerce.sqlite", {"s1": "p1", "s2": "p2"}
        )

        def never_call(_request):
            self.fail("Unexpected outbound request")

        self.gateway = ListingGateway(
            "https://ai.example.test",
            Ed25519PrivateKey.generate(),
            "test-ai",
            transport=httpx.MockTransport(never_call),
        )
        self.client = TestClient(
            create_merchant_app(self.store, self.identity, self.gateway)
        )
        self.addCleanup(self.client.close)
        self.addCleanup(self.gateway.close)

    def token(self, *, header=None, key=None, **claims):
        now = int(time.time())
        data = {
            "iss": self.issuer,
            "aud": self.audience,
            "sub": "subject-A",
            "client_id": "mobile",
            "jti": str(uuid4()),
            "iat": now,
            "exp": now + 120,
            "scope": "seller:commerce",
        }
        data.update(claims)
        return jwt.encode(
            data,
            key or self.signer,
            algorithm="EdDSA",
            headers=header or {"typ": "at+jwt", "kid": "test"},
        )

    def read(self, path="/api/v2/commerce/me", token=None):
        return self.client.get(
            path, headers={"Authorization": "Bearer " + (token or self.token())}
        )

    def test_authenticated_owner_not_client_claim(self):
        self.assertEqual(self.read().json(), {"seller_id": "s1"})
        self.assertEqual(
            self.read(token=self.token(sub="subject-B", seller_id="s1")).json(),
            {"seller_id": "s2"},
        )
        self.assertEqual(self.read("/api/v2/commerce/catalogue").json(), [])
        self.assertEqual(self.client.get("/api/v2/commerce/me").status_code, 401)
        self.assertEqual(
            self.client.get(
                "/api/v2/commerce/me", headers={"X-API-Key": "pilot"}
            ).status_code,
            401,
        )
        self.assertEqual(
            self.client.get(
                "/api/v2/commerce/me",
                headers={
                    "Authorization": "Bearer " + self.token(),
                    "X-Seller-Id": "s2",
                },
            ).status_code,
            401,
        )

    def test_wrong_issuer_audience_expiry_role_and_signature(self):
        cases = [
            self.token(iss="https://wrong.test"),
            self.token(aud="wrong"),
            self.token(exp=int(time.time()) - 30),
            self.token(exp=int(time.time()) + 2000),
            self.token(sub="stranger"),
            self.token(client_id="other"),
            self.token(scope="partner:commerce"),
            self.token(header={"typ": "JWT", "kid": "test"}),
            self.token(header={"typ": "at+jwt", "kid": "unknown"}),
            self.token(key=Ed25519PrivateKey.generate()),
            self.token(
                header={"typ": "at+jwt", "kid": "test", "jku": "https://untrusted.test"}
            ),
        ]
        for token in cases:
            with self.subTest(token_case=cases.index(token)):
                self.assertEqual(self.read(token=token).status_code, 401)

    def test_partner_is_not_seller_and_cannot_cross_partner_assignment(self):
        partner = self.token(
            sub="partner-subject", client_id="partner-client", scope="partner:commerce"
        )
        self.assertEqual(self.read(token=partner).status_code, 401)
        self.assertEqual(
            self.read(
                "/api/v2/commerce/partners/s1/events", token=self.token()
            ).status_code,
            401,
        )
        self.assertEqual(
            self.read("/api/v2/commerce/partners/s1/events", token=partner).status_code,
            200,
        )
        self.assertEqual(
            self.read("/api/v2/commerce/partners/s2/events", token=partner).status_code,
            404,
        )

    def test_intake_rejects_unverified_and_unbounded_input_before_upstream(self):
        path = "/api/v2/listing-sessions"
        self.assertEqual(
            self.client.post(path, data={"session_id": str(uuid4())}).status_code, 401
        )
        headers = {"Authorization": "Bearer " + self.token()}
        r = self.client.post(
            path,
            headers=headers,
            data={"session_id": str(uuid4()), "seller_id": "s2"},
            files={"photos": ("example.png", b"fixture", "image/png")},
        )
        self.assertEqual(r.status_code, 422)
        r = self.client.post(
            path,
            headers=headers,
            data={"session_id": str(uuid4()), "intake_notice": "artisan-intake-v1"},
            files={"photos": ("bad.exe", b"fixture", "application/octet-stream")},
        )
        self.assertEqual(r.status_code, 422)
        r = self.client.post(
            path,
            headers=headers,
            data={"session_id": str(uuid4())},
            files={"photos": ("example.png", b"fixture", "image/png")},
        )
        self.assertEqual(r.json()["detail"], "INTAKE_NOTICE_REQUIRED")
        r = self.client.post(
            "/api/v2/commerce/catalogue/import", headers=headers, content=b"x" * 140000
        )
        self.assertEqual(r.status_code, 413)

        def chunks():
            yield b"x" * 70000
            yield b"x" * 70000

        r = self.client.post(
            "/api/v2/commerce/catalogue/import",
            headers={**headers, "Content-Type": "application/json"},
            content=chunks(),
        )
        self.assertEqual(r.status_code, 413)

    def test_ai_admission_limit_blocks_create_and_retry_without_upstream_call(self):
        audit = IntakeAuthorization(Path(self.store.path + ".intake-audit.sqlite"))
        for _ in range(4):
            audit.record_retry("s1", str(uuid4()))
        sid = str(uuid4())
        headers = {"Authorization": "Bearer " + self.token()}
        res = self.client.post(
            "/api/v2/listing-sessions/" + sid + "/retry",
            headers=headers,
            json={"expected_revision": 1},
        )
        self.assertEqual(res.status_code, 429)
        self.assertEqual(res.headers["Retry-After"], "60")
        self.assertEqual(res.json()["detail"], "AI_ADMISSION_LIMIT")
        res = self.client.post(
            "/api/v2/listing-sessions",
            headers=headers,
            data={"session_id": sid, "intake_notice": "artisan-intake-v1"},
            files={"photos": ("fixture.png", b"fixture", "image/png")},
        )
        self.assertEqual(res.status_code, 429)
        self.assertEqual(res.headers["Retry-After"], "60")

    def test_operations_and_paging_are_authorized(self):
        report = self.read("/api/v2/commerce/operations")
        self.assertEqual(report.status_code, 200)
        self.assertEqual(report.json()["seller_id"], "s1")
        self.assertFalse(report.json()["requires_attention"])
        partner = self.token(
            sub="partner-subject", client_id="partner-client", scope="partner:commerce"
        )
        self.assertEqual(
            self.read(
                "/api/v2/commerce/partners/s1/operations", token=partner
            ).status_code,
            200,
        )
        self.assertEqual(
            self.read(
                "/api/v2/commerce/partners/s2/operations", token=partner
            ).status_code,
            404,
        )
        self.assertEqual(
            self.read(
                "/api/v2/commerce/partners/s1/events/page?limit=2", token=partner
            ).json(),
            {"items": [], "next_cursor": None},
        )
        self.assertEqual(
            self.read(
                "/api/v2/commerce/partners/s1/events/page?limit=101", token=partner
            ).status_code,
            422,
        )

    def test_partner_new_read_routes_require_verified_role_and_assignment(self):
        partner = self.token(
            sub="partner-subject", client_id="partner-client", scope="partner:commerce"
        )
        for path in ("catalogue", "orders"):
            self.assertEqual(
                self.read(f"/api/v2/commerce/partners/s1/{path}", token=partner).json()[
                    "records"
                ],
                [],
            )
            self.assertEqual(
                self.read(
                    f"/api/v2/commerce/partners/s2/{path}", token=partner
                ).status_code,
                404,
            )
            self.assertEqual(
                self.read(
                    f"/api/v2/commerce/partners/s1/{path}", token=self.token()
                ).status_code,
                401,
            )
        forged = self.token(
            sub="partner-subject",
            client_id="partner-client",
            scope="partner:commerce",
            key=Ed25519PrivateKey.generate(),
        )
        self.assertEqual(
            self.read("/api/v2/commerce/partners/s1/orders", token=forged).status_code,
            401,
        )

    def test_local_support_case_scope_and_explicit_resolution(self):
        seller = {
            "Authorization": "Bearer " + self.token(),
            "Idempotency-Key": "new-case",
        }
        body = {"category": "technical", "summary": "Fixture synchronisation issue"}
        r = self.client.post("/api/v2/commerce/support", headers=seller, json=body)
        self.assertEqual(r.status_code, 200, r.text)
        issue = r.json()
        self.assertEqual(issue["state"], "OPEN")
        self.assertIsNone(issue["partner_reported_reference"])
        bad = self.client.post(
            "/api/v2/commerce/support",
            headers={**seller, "Idempotency-Key": "missing-order"},
            json={**body, "order_id": "not-owned"},
        )
        self.assertEqual(bad.status_code, 404)

        self.assertEqual(
            self.client.post(
                "/api/v2/commerce/support", headers=seller, json=body
            ).json(),
            issue,
        )
        base = "/api/v2/commerce/support/" + issue["case_id"]
        self.assertEqual(
            self.read(base, token=self.token(sub="subject-B")).status_code, 404
        )
        partner = self.token(
            sub="partner-subject", client_id="partner-client", scope="partner:commerce"
        )
        path = "/api/v2/commerce/partners/s1/support/" + issue["case_id"] + "/action"

        def action(path, token, rev, name, key, note=None):
            payload = {"expected_revision": rev, "action": name}
            if note:
                payload["note"] = note
            return self.client.post(
                path,
                headers={"Authorization": "Bearer " + token, "Idempotency-Key": key},
                json=payload,
            )

        self.assertEqual(
            action(
                base + "/action", self.token(), 1, "accept_resolution", "early"
            ).status_code,
            409,
        )
        r = action(path, partner, 1, "acknowledge", "ack")
        self.assertEqual(r.json()["state"], "IN_REVIEW")
        self.assertEqual(
            action(path, partner, 1, "respond", "stale", "Old response").status_code,
            409,
        )
        link = self.client.post(
            path,
            headers={"Authorization": "Bearer " + partner, "Idempotency-Key": "link"},
            json={
                "expected_revision": 2,
                "action": "link_partner_reference",
                "reference": "not-network-linked",
            },
        )
        self.assertEqual(link.status_code, 409)

        r = action(
            path, partner, 2, "propose_resolution", "propose", "Fixture resolution"
        )
        self.assertEqual(r.json()["state"], "PROPOSED")
        r = action(
            base + "/action",
            self.token(),
            3,
            "reject_resolution",
            "reject",
            "Still failing",
        )
        self.assertEqual(r.json()["state"], "IN_REVIEW")
        r = action(
            base + "/action",
            self.token(),
            4,
            "request_escalation",
            "escalate",
            "More help",
        )
        self.assertTrue(r.json()["escalation_requested"])
        r = action(
            path, partner, 5, "propose_resolution", "proposal2", "Second proposal"
        )
        self.assertEqual(r.json()["state"], "PROPOSED")
        r = action(base + "/action", self.token(), 6, "accept_resolution", "accepted")
        self.assertEqual(r.json()["state"], "CLOSED")
        self.assertEqual(len(r.json()["actions"]), 7)
        # A new genuine request with identical text must not replay the closed one.
        new_intent = {**seller, "Idempotency-Key": "new-intent"}
        repeated = self.client.post(
            "/api/v2/commerce/support", headers=new_intent, json=body
        )
        self.assertEqual(repeated.status_code, 200)
        self.assertNotEqual(repeated.json()["case_id"], issue["case_id"])
        self.assertEqual(repeated.json()["state"], "OPEN")
        self.assertEqual(
            self.client.post(
                "/api/v2/commerce/support", headers=new_intent, json=body
            ).json(),
            repeated.json(),
        )
        self.assertEqual(
            self.read(
                "/api/v2/commerce/partners/s2/support", token=partner
            ).status_code,
            404,
        )
        self.assertEqual(self.read("/api/v2/commerce/catalogue").json(), [])
        self.assertEqual(self.read("/api/v2/commerce/earnings").json(), [])

    def test_legacy_routes_not_mounted(self):
        for path in (
            "/docs",
            "/openapi.json",
            "/storage/products/a/original/a.jpg",
            "/api/v1/bpp/listings",
            "/beckn/search",
        ):
            self.assertEqual(self.read(path).status_code, 404)
        self.assertEqual(self.client.get("/health").json(), {"status": "alive"})


if __name__ == "__main__":
    unittest.main()
