"""Trusted commerce-to-AI receipt/media adapter.

No production keys, user-supplied AI URLs or unverified seller claims belong
here. Configure only behind an independently authenticated seller gateway.
The signature contract is mirrored in the private AI listing boundary.
"""

from __future__ import annotations

import hashlib
import json
import re
import time
from urllib.parse import urlsplit
from uuid import UUID, uuid4

import httpx
import jwt
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from pydantic import ValidationError

from app.commerce import ApprovedReceipt, CommerceError, _digest

ISSUER = "baazarsetu-commerce-gateway"
AUDIENCE = "baazarsetu-ai-listing"
TOKEN_TYPE = "baazarsetu-listing+jwt"
ROOT = "/api/v2/listing-sessions"
MAX_RECEIPT_BYTES = 65_536
MAX_SESSION_BYTES = 256 * 1024
MAX_IMAGE_BYTES = 8 * 1024 * 1024
HASH = re.compile(r"[0-9a-f]{64}")
SELLER = re.compile(r"[A-Za-z0-9_-]{1,80}")


class ListingGateway:
    """Read the current approved receipt and exact prepared bytes.

    The private key is passed by trusted host configuration, never received
    from HTTP request data. A unique 30-second token authorizes each call.
    """

    def __init__(
        self,
        endpoint: str,
        private_key: Ed25519PrivateKey,
        key_id: str,
        *,
        transport: httpx.BaseTransport | None = None,
    ):
        url = urlsplit(endpoint)
        if (
            not url.hostname
            or url.username
            or url.password
            or url.path not in {"", "/"}
            or url.query
            or url.fragment
            or not (
                url.scheme == "https"
                or (url.scheme == "http" and url.hostname in {"127.0.0.1", "::1"})
            )
        ):
            raise ValueError(
                "Configure a trusted HTTPS or explicit loopback AI origin."
            )
        if not isinstance(private_key, Ed25519PrivateKey) or not key_id:
            raise ValueError("Configure an Ed25519 delegation signing key and key ID.")
        self.endpoint = endpoint.rstrip("/")
        self._key = private_key
        self._key_id = key_id
        self._client = httpx.Client(
            transport=transport,
            follow_redirects=False,
            trust_env=False,
            timeout=httpx.Timeout(20, connect=5),
        )

    def close(self):
        self._client.close()

    @staticmethod
    def _scope(seller: str, session: str, revision: int):
        try:
            if not SELLER.fullmatch(seller) or seller == "default_artisan":
                raise ValueError
            if (
                str(UUID(session)) != session
                or type(revision) is not int
                or revision < -1
            ):
                raise ValueError
        except (ValueError, TypeError, AttributeError) as exc:
            raise CommerceError("INVALID_LISTING_SCOPE", 422) from exc

    def _exchange(
        self, seller, session, revision, method, path, operation, max_bytes, **kwargs
    ):
        """Send one exact signed operation with bounded response bytes."""
        self._scope(seller, session, revision)
        now = int(time.time())
        token = jwt.encode(
            {
                "iss": ISSUER,
                "aud": AUDIENCE,
                "sub": seller,
                "sid": session,
                "rev": revision,
                "op": operation,
                "method": method,
                "path": path,
                "iat": now,
                "nbf": now,
                "exp": now + (60 if operation == "session:create" else 30),
                "jti": str(uuid4()),
            },
            self._key,
            algorithm="EdDSA",
            headers={"typ": TOKEN_TYPE, "kid": self._key_id},
        )
        try:
            with self._client.stream(
                method,
                self.endpoint + path,
                headers={
                    "Authorization": "Bearer " + token,
                    "Accept-Encoding": "identity",
                },
                **kwargs,
            ) as response:
                if response.status_code in {401, 403, 404}:
                    raise CommerceError("AI_LISTING_NOT_AUTHORIZED", 404)
                if response.status_code == 409:
                    raise CommerceError("AI_LISTING_NOT_CURRENT")
                if response.status_code == 422:
                    raise CommerceError("AI_LISTING_INPUT_INVALID", 422)
                if response.status_code not in (
                    {200, 202}
                    if operation in {"session:create", "session:retry"}
                    else {200}
                ):
                    raise CommerceError("AI_LISTING_UNAVAILABLE", 503)
                # Reject compressed upstream bodies to avoid decompression bombs.
                if (
                    response.headers.get("Content-Encoding", "identity").lower()
                    != "identity"
                ):
                    raise CommerceError("AI_INVALID_ENCODING", 502)
                data = bytearray()
                for chunk in response.iter_bytes(chunk_size=65536):
                    data.extend(chunk)
                    if len(data) > max_bytes:
                        raise CommerceError("AI_RESPONSE_TOO_LARGE", 502)
                return bytes(data), response.headers
        except httpx.HTTPError as exc:
            raise CommerceError("AI_LISTING_UNAVAILABLE", 503) from exc

    def _get(self, seller, session, revision, suffix, operation, max_bytes):
        """Get a revision-bound receipt or prepared-image export."""
        if type(revision) is not int or revision < 0:
            raise CommerceError("INVALID_LISTING_SCOPE", 422)
        return self._exchange(
            seller,
            session,
            revision,
            "GET",
            f"{ROOT}/{session}/{suffix}",
            operation,
            max_bytes,
            params={"expected_revision": revision},
        )

    @staticmethod
    def _session_view(data, headers, seller, session):
        """Validate the upstream session, including receipt owner and preview scope."""
        try:
            if (
                headers.get("Content-Type", "").split(";")[0].lower()
                != "application/json"
            ):
                raise ValueError
            view = json.loads(data)
            if (
                not isinstance(view, dict)
                or view.get("session_id") != session
                or type(view.get("revision")) is not int
                or view["revision"] < 0
                or view.get("status")
                not in {
                    "QUEUED",
                    "PROCESSING",
                    "ACTION_REQUIRED",
                    "RETRYABLE",
                    "NEEDS_INPUT",
                    "READY_TO_APPROVE",
                    "APPROVED_LOCAL",
                }
            ):
                raise ValueError
            if (
                view.get("studio_url") is not None
                and view["studio_url"]
                != f"{ROOT}/{session}/prepared-image?expected_revision={view['revision']}"
            ):
                raise ValueError
            if view["status"] == "APPROVED_LOCAL":
                receipt = ApprovedReceipt.model_validate(view.get("receipt"))
                if (
                    receipt.seller_id != seller
                    or receipt.session_revision != view["revision"]
                ):
                    raise ValueError
                # Phone needs the receipt data, not the private storage locator.
                view["receipt"]["studio_image_url"] = view.get("studio_url")
            return view
        except (ValueError, TypeError, AttributeError, ValidationError) as exc:
            raise CommerceError("AI_INVALID_SESSION_VIEW", 502) from exc

    def create_session(self, seller, session, story, language, files):
        """Forward only the checked seller intake files, never the phone token."""
        data, headers = self._exchange(
            seller,
            session,
            -1,
            "POST",
            ROOT,
            "session:create",
            MAX_SESSION_BYTES,
            data={"session_id": session, "story_text": story, "language": language},
            files=files,
            timeout=httpx.Timeout(65, connect=5),
        )
        return self._session_view(data, headers, seller, session)

    def read_session(self, seller, session):
        """Read an existing session with a fresh owner-bound delegation."""
        data, headers = self._exchange(
            seller,
            session,
            -1,
            "GET",
            f"{ROOT}/{session}",
            "session:read",
            MAX_SESSION_BYTES,
        )
        return self._session_view(data, headers, seller, session)

    def command_session(self, seller, session, revision, operation, body):
        """Forward exact typed seller command, excluding any identity fields."""
        routes = {
            "session:answer": ("PATCH", "answers"),
            "session:retry": ("POST", "retry"),
            "session:approve": ("POST", "approve"),
        }
        if operation not in routes or type(revision) is not int or revision < 0:
            raise CommerceError("INVALID_LISTING_SCOPE", 422)
        method, suffix = routes[operation]
        data, headers = self._exchange(
            seller,
            session,
            revision,
            method,
            f"{ROOT}/{session}/{suffix}",
            operation,
            MAX_SESSION_BYTES,
            json=body,
        )
        return self._session_view(data, headers, seller, session)

    def preview_session(self, seller, session, revision):
        """Send only the hash-verified prepared bytes for the seller's exact revision."""
        data, headers = self._get(
            seller, session, revision, "prepared-image", "asset:read", MAX_IMAGE_BYTES
        )
        mime = headers.get("Content-Type", "").split(";")[0].lower()
        if mime not in {"image/png", "image/jpeg", "image/webp"} or hashlib.sha256(
            data
        ).hexdigest() != headers.get("X-Prepared-SHA256"):
            raise CommerceError("AI_PREPARED_IMAGE_CHANGED")
        return data, mime

    def resolve_receipt(self, seller: str, session: str, revision: int) -> dict:
        """Return authoritative JSON, validating scope without losing evidence fields."""
        data, headers = self._get(
            seller, session, revision, "receipt", "receipt:read", MAX_RECEIPT_BYTES
        )
        try:
            if (
                headers.get("Content-Type", "").split(";")[0].lower()
                != "application/json"
            ):
                raise ValueError("Not JSON")
            receipt = json.loads(data)
            approved = ApprovedReceipt.model_validate(receipt)
            if (
                approved.seller_id != seller
                or approved.session_revision != revision
                or receipt.get("source_session_id") != session
            ):
                raise ValueError("Wrong scope")
            if approved.studio_image_url and not HASH.fullmatch(
                receipt.get("studio_sha256") or ""
            ):
                raise ValueError("Missing image proof")
            _digest(receipt)
        except (ValidationError, ValueError, TypeError, AttributeError) as exc:
            raise CommerceError("AI_INVALID_APPROVED_RECEIPT", 502) from exc
        return receipt

    def resolve_prepared_image(
        self, seller, session, revision, source_ref, receipt_hash
    ) -> bytes:
        """Check stored receipt fingerprint then fetch a fixed, signed media route."""
        receipt = self.resolve_receipt(seller, session, revision)
        if (
            _digest(receipt) != receipt_hash
            or receipt.get("studio_image_url") != source_ref
            or not source_ref
        ):
            raise CommerceError("AI_RECEIPT_CHANGED")
        expected_hash = receipt.get("studio_sha256")
        data, headers = self._get(
            seller, session, revision, "prepared-image", "asset:read", MAX_IMAGE_BYTES
        )
        mime = headers.get("Content-Type", "").split(";")[0].lower()
        if (
            mime not in {"image/png", "image/jpeg", "image/webp"}
            or headers.get("X-Prepared-SHA256") != expected_hash
            or hashlib.sha256(data).hexdigest() != expected_hash
        ):
            raise CommerceError("AI_PREPARED_IMAGE_CHANGED")
        return data
