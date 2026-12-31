"""Operator configuration tests. All cryptographic material is ephemeral."""

import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from fastapi.testclient import TestClient

from app.merchant_config import create_app_from_config


class MerchantConfigTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        access = Ed25519PrivateKey.generate()
        signer = Ed25519PrivateKey.generate()
        self.public = root / "issuer.pem"
        self.private = root / "ai.pem"
        self.public.write_bytes(
            access.public_key().public_bytes(
                serialization.Encoding.PEM,
                serialization.PublicFormat.SubjectPublicKeyInfo,
            )
        )
        self.private.write_bytes(
            signer.private_bytes(
                serialization.Encoding.PEM,
                serialization.PrivateFormat.PKCS8,
                serialization.NoEncryption(),
            )
        )
        self.private.chmod(0o600)
        self.config_path = root / "config.json"
        self.config = {
            "issuer": "https://issuer.example.test",
            "audience": "https://merchant.example.test",
            "keys": [
                {
                    "kid": "issuer",
                    "algorithm": "EdDSA",
                    "public_key_file": str(self.public),
                }
            ],
            "enrollments": [
                {
                    "subject": "a",
                    "client_id": "mobile",
                    "role": "seller",
                    "actor_id": "s1",
                },
                {
                    "subject": "b",
                    "client_id": "partner",
                    "role": "partner",
                    "actor_id": "p1",
                },
            ],
            "seller_partners": {"s1": "p1"},
            "database_file": str(root / "store.sqlite"),
            "ai_endpoint": "https://ai.example.test",
            "ai_signing_key_file": str(self.private),
            "ai_signing_key_id": "ai",
        }

    def create(self):
        self.config_path.write_text(json.dumps(self.config))
        with patch.dict(
            os.environ, {"BAAZARSETU_MERCHANT_CONFIG_FILE": str(self.config_path)}
        ):
            return create_app_from_config()

    def test_valid_factory_and_missing_config(self):
        with TestClient(self.create()) as client:
            self.assertEqual(client.get("/health").status_code, 200)
            self.assertEqual(client.get("/api/v2/commerce/me").status_code, 401)
            self.assertEqual(client.get("/api/v1/bpp/listings").status_code, 404)
        with (
            patch.dict(os.environ, {"BAAZARSETU_MERCHANT_CONFIG_FILE": ""}),
            self.assertRaises(RuntimeError),
        ):
            create_app_from_config()

    def test_reject_missing_partner_insecure_key_and_duplicate_config(self):
        self.config["seller_partners"] = {"s1": "not-enrolled"}
        with self.assertRaisesRegex(
            RuntimeError, "Invalid merchant host configuration"
        ):
            self.create()
        self.config["seller_partners"] = {"s1": "p1"}
        self.private.chmod(0o644)
        with self.assertRaises(RuntimeError):
            self.create()
        self.private.chmod(0o600)
        self.config["keys"].append(dict(self.config["keys"][0]))
        with self.assertRaises(RuntimeError):
            self.create()


if __name__ == "__main__":
    unittest.main()
