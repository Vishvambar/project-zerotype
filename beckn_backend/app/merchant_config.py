"""Load explicit operator configuration for the isolated merchant host.

No configured secret/key files are accessed on import. The factory is suitable
for local test provisioning and future operator-controlled deployment only.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Literal

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from pydantic import BaseModel, ConfigDict, Field

from app.commerce import CommerceStore
from app.listing_gateway import ListingGateway
from app.merchant_host import create_merchant_app
from app.merchant_identity import AccessKey, Enrollment, MerchantIdentity


class ConfigModel(BaseModel):
    """Reject undefined configuration keys, including accidental typos."""

    model_config = ConfigDict(extra="forbid", strict=True)


class KeyConfig(ConfigModel):
    """Configured public key and algorithm for one trusted issuer key ID."""

    kid: str
    algorithm: Literal["RS256", "EdDSA"]
    public_key_file: str


class EnrollmentConfig(ConfigModel):
    """Explicit pre-enrollment operated outside the public application."""

    subject: str
    client_id: str
    role: Literal["seller", "partner"]
    actor_id: str


class HostConfig(ConfigModel):
    """Operator inputs; no client-defined origin, credentials or scope mapping."""

    issuer: str
    audience: str
    keys: list[KeyConfig] = Field(min_length=1)
    enrollments: list[EnrollmentConfig] = Field(min_length=1)
    seller_partners: dict[str, str]
    database_file: str
    ai_endpoint: str
    ai_signing_key_file: str
    ai_signing_key_id: str
    seller_ai_attempts_per_minute: int = Field(default=4, ge=1, le=1000)
    global_ai_attempts_per_minute: int = Field(default=20, ge=1, le=1000)


def _absolute(value: str) -> Path:
    """Avoid resolving relative paths against a surprising working directory."""
    path = Path(value)
    if not path.is_absolute():
        raise ValueError("Merchant configuration requires absolute file paths.")
    return path


def _bounded_read(path: Path, limit: int) -> bytes:
    """Bound config/key reads and avoid returning raw data in errors."""
    with path.open("rb") as handle:
        data = handle.read(limit + 1)
    if not data or len(data) > limit:
        raise ValueError("Invalid merchant configuration file size.")
    return data


def create_app_from_config():
    """Uvicorn factory: fail closed on absent or conflicting operator config."""
    path = os.getenv("BAAZARSETU_MERCHANT_CONFIG_FILE")
    if not path:
        raise RuntimeError("BAAZARSETU_MERCHANT_CONFIG_FILE is required.")
    try:
        config = HostConfig.model_validate(
            json.loads(_bounded_read(_absolute(path), 256 * 1024))
        )
        if config.seller_ai_attempts_per_minute > config.global_ai_attempts_per_minute:
            raise ValueError("AI admission seller limit exceeds global limit")
        keys = {}
        for item in config.keys:
            if item.kid in keys:
                raise ValueError("Duplicate access key ID.")
            key = serialization.load_pem_public_key(
                _bounded_read(_absolute(item.public_key_file), 16 * 1024)
            )
            keys[item.kid] = AccessKey(item.algorithm, key)
        enrollments = [Enrollment(**item.model_dump()) for item in config.enrollments]
        seller_ids = {item.actor_id for item in enrollments if item.role == "seller"}
        partner_ids = {item.actor_id for item in enrollments if item.role == "partner"}
        if (
            seller_ids != set(config.seller_partners)
            or not set(config.seller_partners.values()) <= partner_ids
        ):
            raise ValueError("Seller and partner enrollments do not match assignments.")
        private_path = _absolute(config.ai_signing_key_file)
        if private_path.stat().st_mode & 0o077:
            raise ValueError(
                "AI signing key file must be accessible only to its owner."
            )
        private_key = serialization.load_pem_private_key(
            _bounded_read(private_path, 16 * 1024), password=None
        )
        if not isinstance(private_key, Ed25519PrivateKey):
            raise TypeError("AI delegation requires an Ed25519 signing key.")
        # Separate issuer verification and AI signing keys even when both use EdDSA.
        for key in keys.values():
            if key.public_key.public_bytes(
                serialization.Encoding.PEM,
                serialization.PublicFormat.SubjectPublicKeyInfo,
            ) == private_key.public_key().public_bytes(
                serialization.Encoding.PEM,
                serialization.PublicFormat.SubjectPublicKeyInfo,
            ):
                raise ValueError(
                    "Access token and AI delegation keys must be distinct."
                )
        identity = MerchantIdentity(config.issuer, config.audience, keys, enrollments)
        store = CommerceStore(_absolute(config.database_file), config.seller_partners)
        gateway = ListingGateway(
            config.ai_endpoint, private_key, config.ai_signing_key_id
        )
        return create_merchant_app(
            store,
            identity,
            gateway,
            seller_ai_attempts=config.seller_ai_attempts_per_minute,
            global_ai_attempts=config.global_ai_attempts_per_minute,
        )
    except (OSError, ValueError, TypeError, KeyError):
        # Invalid config may include private values in validation errors. Never
        # include those in startup logs; inspect the local config as operator.
        raise RuntimeError("Invalid merchant host configuration.") from None
