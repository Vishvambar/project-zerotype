"""Authenticated local support API; no external IGM or financial mutation."""

from typing import Annotated, Literal

from fastapi import APIRouter, Depends, Header, HTTPException
from pydantic import StringConstraints

from app.commerce import ID, CommerceError, Revision, StrictModel
from app.routes.commerce_routes import PartnerIdentity, SellerIdentity
from app.support_cases import SupportCases

Summary = Annotated[
    str, StringConstraints(strip_whitespace=True, min_length=1, max_length=500)
]
Note = Annotated[
    str, StringConstraints(strip_whitespace=True, min_length=1, max_length=1000)
]
CommandKey = Annotated[ID, Header(alias="Idempotency-Key")]


class OpenSupport(StrictModel):
    """Local request can be technical/non-order or linked to one owned record."""

    category: Literal[
        "listing", "stock", "pickup", "return", "settlement", "technical", "other"
    ]
    summary: Summary
    order_id: ID | None = None
    catalog_id: ID | None = None


class SellerSupportAction(StrictModel):
    """Seller provides information, decides on proposal, or requests escalation."""

    expected_revision: Revision
    action: Literal[
        "provide_info", "accept_resolution", "reject_resolution", "request_escalation"
    ]
    note: Note | None = None


class PartnerSupportAction(StrictModel):
    """Assigned partner responds or records a reported network reference."""

    expected_revision: Revision
    action: Literal[
        "acknowledge",
        "request_info",
        "propose_resolution",
        "respond",
        "link_partner_reference",
    ]
    note: Note | None = None
    reference: ID | None = None


def _call(fn, *args, **kwargs):
    """Only safe domain codes cross the API boundary."""
    try:
        return fn(*args, **kwargs)
    except CommerceError as exc:
        raise HTTPException(exc.status, exc.code) from exc


def support_router(store: SupportCases, seller_auth, partner_auth) -> APIRouter:
    """Mount only with independently verified merchant auth dependencies."""
    router = APIRouter(prefix="/api/v2/commerce", tags=["Local support"])
    seller_dependency = Depends(seller_auth)
    partner_dependency = Depends(partner_auth)

    @router.get("/support")
    def listing(owner: SellerIdentity = seller_dependency):
        """Read the seller's current local support queue."""
        return _call(store.list_cases, owner.seller_id)

    @router.post("/support")
    def create(
        body: OpenSupport, key: CommandKey, owner: SellerIdentity = seller_dependency
    ):
        """Open a support case, not a network complaint."""
        return _call(
            store.create,
            owner.seller_id,
            body.category,
            body.summary,
            key,
            order_id=body.order_id,
            catalog_id=body.catalog_id,
        )

    @router.get("/support/{case_id}")
    def read(case_id: ID, owner: SellerIdentity = seller_dependency):
        """Read one verified seller case and actions."""
        return _call(store.read, owner.seller_id, case_id)

    @router.post("/support/{case_id}/action")
    def seller_action(
        case_id: ID,
        body: SellerSupportAction,
        key: CommandKey,
        owner: SellerIdentity = seller_dependency,
    ):
        """Seller explicitly accepts or disputes a proposal."""
        return _call(
            store.action,
            owner.seller_id,
            case_id,
            body.expected_revision,
            body.action,
            key,
            note=body.note,
        )

    @router.get("/partners/{seller_id}/support")
    def partner_list(seller_id: ID, provider: PartnerIdentity = partner_dependency):
        """Assigned partner sees this seller's support cases only."""
        return _call(store.list_cases, seller_id, provider.partner_id)

    @router.get("/partners/{seller_id}/support/{case_id}")
    def partner_read(
        seller_id: ID, case_id: ID, provider: PartnerIdentity = partner_dependency
    ):
        """Read current case and dialogue for reconciliation."""
        return _call(store.read, seller_id, case_id, provider.partner_id)

    @router.post("/partners/{seller_id}/support/{case_id}/action")
    def partner_action(
        seller_id: ID,
        case_id: ID,
        body: PartnerSupportAction,
        key: CommandKey,
        provider: PartnerIdentity = partner_dependency,
    ):
        """Partner proposes a resolution, never forces seller closure."""
        return _call(
            store.action,
            seller_id,
            case_id,
            body.expected_revision,
            body.action,
            key,
            partner=provider.partner_id,
            note=body.note,
            reference=body.reference,
        )

    return router
