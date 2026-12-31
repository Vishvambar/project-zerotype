"""Resource-server authentication for independently enrolled merchant principals.

This is an explicit JWT access-token profile (RFC 9068 / RFC 9700). An identity
provider must issue these claims; ID tokens and legacy pilot keys are denied.
Keys, client IDs and enrollment mappings are trusted host configuration, not
self-service registrations or data supplied by the caller.
"""

from __future__ import annotations

import re
import time
from dataclasses import dataclass
from typing import Literal
from urllib.parse import urlsplit

import jwt
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
from cryptography.hazmat.primitives.asymmetric.rsa import RSAPublicKey
from fastapi import HTTPException, Request

from app.routes.commerce_routes import PartnerIdentity, SellerIdentity

ID = re.compile(r"[A-Za-z0-9_-]{1,80}")
TOKEN_TYPES = {"at+jwt", "application/at+jwt"}
MAX_TOKEN_SIZE = 8192
MAX_TOKEN_TTL = 900
LEEWAY = 3


@dataclass(frozen=True)
class AccessKey:
    """Pin the expected key algorithm, not the caller's chosen algorithm."""

    algorithm: Literal["RS256", "EdDSA"]
    public_key: RSAPublicKey | Ed25519PublicKey

    def __post_init__(self):
        if not (
            (
                self.algorithm == "RS256"
                and isinstance(self.public_key, RSAPublicKey)
                and self.public_key.key_size >= 2048
            )
            or (
                self.algorithm == "EdDSA"
                and isinstance(self.public_key, Ed25519PublicKey)
            )
        ):
            raise ValueError("Invalid configured merchant access key.")


@dataclass(frozen=True)
class Enrollment:
    """Bind verified subject and authorized client to one local actor."""

    subject: str
    client_id: str
    role: Literal["seller", "partner"]
    actor_id: str


class MerchantIdentity:
    """Validate a bearer access token and map it to an existing enrollment."""

    def __init__(
        self,
        issuer,
        audience,
        keys: dict[str, AccessKey],
        enrollments: list[Enrollment],
    ):
        origin = urlsplit(issuer)
        if (
            origin.scheme != "https"
            or not origin.hostname
            or origin.username
            or origin.password
            or origin.query
            or origin.fragment
        ):
            raise ValueError("Configure a trusted HTTPS token issuer.")
        if not audience or not keys:
            raise ValueError("Merchant resource audience and access keys are required.")
        self._issuer = issuer
        self._audience = audience
        self._keys = dict(keys)
        if any(not kid or not isinstance(key, AccessKey) for kid, key in keys.items()):
            raise ValueError("Invalid merchant access key set.")
        self._enrollments = {}
        for item in enrollments:
            if (
                not item.subject
                or not item.client_id
                or item.role not in {"seller", "partner"}
                or not ID.fullmatch(item.actor_id)
                or item.actor_id == "default_artisan"
            ):
                raise ValueError("Invalid merchant enrollment.")
            binding = item.subject, item.client_id
            if binding in self._enrollments:
                raise ValueError("Ambiguous subject/client enrollment.")
            self._enrollments[binding] = item

    @staticmethod
    def _unauthorized() -> HTTPException:
        """Never reveal token verification details or principal IDs."""
        return HTTPException(
            401, "MERCHANT_AUTH_REQUIRED", headers={"WWW-Authenticate": "Bearer"}
        )

    def _principal(self, request: Request, role: str) -> Enrollment:
        """Perform signature verification and exact authorization independently."""
        values = request.headers.getlist("Authorization")
        if (
            len(values) != 1
            or request.headers.get("X-Seller-Id") is not None
            or request.headers.get("X-API-Key") is not None
        ):
            raise self._unauthorized()
        scheme, separator, token = values[0].partition(" ")
        if (
            scheme.lower() != "bearer"
            or not separator
            or not token
            or len(token) > MAX_TOKEN_SIZE
            or any(c.isspace() for c in token)
        ):
            raise self._unauthorized()
        try:
            header = jwt.get_unverified_header(token)
            # Never resolve a URL, embedded key, or token-chosen algorithm.
            if set(header) != {"typ", "kid", "alg"} or header["typ"] not in TOKEN_TYPES:
                raise ValueError("Not a merchant access token.")
            key = self._keys[header["kid"]]
            if header["alg"] != key.algorithm:
                raise ValueError("Wrong algorithm.")
            claims = jwt.decode(
                token,
                key.public_key,
                algorithms=[key.algorithm],
                issuer=self._issuer,
                audience=self._audience,
                leeway=LEEWAY,
                options={
                    "require": [
                        "iss",
                        "aud",
                        "sub",
                        "client_id",
                        "jti",
                        "iat",
                        "exp",
                        "scope",
                    ],
                    "strict_aud": True,
                },
            )
            issued, expires = claims["iat"], claims["exp"]
            if (
                type(issued) is not int
                or type(expires) is not int
                or not 0 < expires - issued <= MAX_TOKEN_TTL
                or issued > int(time.time()) + LEEWAY
                or not isinstance(claims["sub"], str)
                or not claims["sub"]
                or not isinstance(claims["client_id"], str)
                or not claims["client_id"]
                or not isinstance(claims["jti"], str)
                or not claims["jti"]
                or not isinstance(claims["scope"], str)
            ):
                raise ValueError("Invalid access claims.")
            enrollment = self._enrollments.get((claims["sub"], claims["client_id"]))
            if (
                not enrollment
                or enrollment.role != role
                or f"{role}:commerce" not in claims["scope"].split()
            ):
                raise ValueError("Unenrolled or wrong role.")
            return enrollment
        except (jwt.PyJWTError, KeyError, ValueError, TypeError) as exc:
            raise self._unauthorized() from exc

    def seller(self, request: Request) -> SellerIdentity:
        """Only the verified enrollment establishes a seller's tenant."""
        return SellerIdentity(self._principal(request, "seller").actor_id)

    def partner(self, request: Request) -> PartnerIdentity:
        """A seller token never establishes partner authority."""
        return PartnerIdentity(self._principal(request, "partner").actor_id)
