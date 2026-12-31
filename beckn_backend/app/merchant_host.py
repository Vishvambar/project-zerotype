"""Isolated merchant API app factory, without legacy or public-storage routes.

Host configuration is external and operator-controlled. This module neither
provisions credentials nor starts a live service on import.
"""

from __future__ import annotations

from contextlib import asynccontextmanager
from pathlib import Path

from fastapi import Depends, FastAPI

from app.commerce import CommerceStore
from app.intake_authorization import IntakeAuthorization
from app.listing_gateway import ListingGateway
from app.merchant_identity import MerchantIdentity
from app.request_limits import BoundedRequestBody
from app.routes.commerce_routes import SellerIdentity, commerce_router
from app.routes.listing_routes import listing_router
from app.routes.support_routes import support_router
from app.support_cases import SupportCases


def create_merchant_app(
    store: CommerceStore,
    identity: MerchantIdentity,
    gateway: ListingGateway,
    *,
    seller_ai_attempts: int = 4,
    global_ai_attempts: int = 20,
) -> FastAPI:
    """Create the only externally intended resource API, with verified auth.

    The store and gateway are explicitly provisioned by the operator; no
    default or implicit authentication path exists. No live ONDC adapter is
    mounted. The private AI worker must be firewalled from phones.
    """
    if not isinstance(identity, MerchantIdentity) or not isinstance(
        gateway, ListingGateway
    ):
        raise TypeError("Trusted merchant identity and listing gateway required.")

    @asynccontextmanager
    async def lifespan(_app):
        """Close outbound HTTP connections when the isolated service stops."""
        try:
            yield
        finally:
            gateway.close()

    app = FastAPI(
        title="BaazarSetu Merchant API",
        docs_url=None,
        redoc_url=None,
        openapi_url=None,
        lifespan=lifespan,
    )
    app.include_router(
        commerce_router(
            store,
            identity.seller,
            identity.partner,
            gateway.resolve_receipt,
            gateway.resolve_prepared_image,
        )
    )

    app.add_middleware(BoundedRequestBody)
    app.include_router(
        listing_router(
            gateway,
            identity.seller,
            IntakeAuthorization(
                Path(store.path + ".intake-audit.sqlite"),
                seller_ai_attempts,
                global_ai_attempts,
            ),
        )
    )

    app.include_router(
        support_router(
            SupportCases(Path(store.path + ".support.sqlite"), store),
            identity.seller,
            identity.partner,
        )
    )

    @app.get("/health")
    def health():
        """Liveness only; no identity, configuration or readiness information."""
        return {"status": "alive"}

    seller_dependency = Depends(identity.seller)

    @app.get("/api/v2/commerce/me")
    def me(owner: SellerIdentity = seller_dependency):
        """Resolve seller scope using the validated provider token."""
        return {"seller_id": owner.seller_id}

    return app
