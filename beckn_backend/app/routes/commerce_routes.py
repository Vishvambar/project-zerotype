"""Opt-in commerce API contract; host must supply real identity and receipt resolvers.

Never mount it with a caller-supplied seller ID or the existing insecure legacy
routes. Tests inject fixture principals and receipts. This router contains no
production network adapter or credentials and does not publish anything itself.
"""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass
from typing import Annotated, Literal

from fastapi import APIRouter, Depends, Header, HTTPException, Query, Response
from pydantic import Field

from app.commerce import (
    ID,
    CancelLine,
    CommerceError,
    CommerceStore,
    InspectionLine,
    OrderLine,
    Paise,
    Qty,
    Reason,
    ReturnLine,
    Revision,
    SignedPaise,
    StatementLine,
    StrictModel,
)


@dataclass(frozen=True)
class SellerIdentity:
    """Trusted authenticated seller identity supplied by the host."""

    seller_id: str


@dataclass(frozen=True)
class PartnerIdentity:
    """Trusted authenticated SNP/partner identity supplied by the host."""

    partner_id: str


class ReceiptReference(StrictModel):
    """Reference only; no receipt fields or owner claims from the phone."""

    session_id: ID
    session_revision: Revision


class VisibilityRequest(StrictModel):
    expected_revision: Revision
    visible: bool


class VisibilityResult(StrictModel):
    event_id: ID
    visible: bool
    outcome: Literal["ACCEPTED", "VISIBLE", "REJECTED", "UNLISTED"]
    external_id: ID | None = None


class ExpectedRevision(StrictModel):
    expected_revision: Revision


class StockRequest(StrictModel):
    expected_revision: Revision
    on_hand: Qty


class PriceRequest(StrictModel):
    expected_revision: Revision
    price_paise: Paise
    confirmed: bool


class ReserveRequest(StrictModel):
    order_id: ID
    lines: Annotated[list[OrderLine], Field(min_length=1, max_length=100)]


class SellerAction(StrictModel):
    expected_revision: Revision
    action: Literal["accept", "pack", "request_cancel"]
    reason: Reason | None = None


class PartnerEvent(StrictModel):
    expected_revision: Revision
    event: Literal[
        "handoff",
        "deliver",
        "cancel",
        "cancel_rejected",
        "return_request",
        "return_complete",
        "return_rejected",
    ]
    reason: Reason | None = None
    sellable_return: bool | None = None


class ItemCancelRequest(StrictModel):
    """Pre-handoff cancellation intent; original order quantities remain immutable."""

    case_id: ID
    expected_order_revision: Revision
    reason: Reason
    lines: Annotated[list[CancelLine], Field(min_length=1, max_length=100)]


class ItemCancelResolution(StrictModel):
    """Only the assigned partner may confirm or reject the exact case."""

    expected_revision: Revision
    confirmed: bool
    reason: Reason


class ItemReturnRequest(StrictModel):
    """Partner-authorized partial return against exact delivered order revision."""

    case_id: ID
    expected_order_revision: Revision
    reason: Reason
    lines: Annotated[list[ReturnLine], Field(min_length=1, max_length=100)]


class ItemReturnInspection(StrictModel):
    """Seller records each returned line's physically sellable quantity."""

    expected_revision: Revision
    lines: Annotated[list[InspectionLine], Field(min_length=1, max_length=100)]


class ItemReturnEvent(StrictModel):
    """Partner confirms receipt, rejection before receipt, or inspected completion."""

    expected_revision: Revision
    event: Literal["received", "reject", "complete"]
    reason: Reason | None = None


class StatementReport(StrictModel):
    statement_ref: ID
    expected_statement_revision: Revision
    lines: Annotated[list[StatementLine], Field(min_length=1, max_length=100)]
    reported_payout_paise: SignedPaise | None = None
    payout_ref: ID | None = None


CommandKey = Annotated[ID, Header(alias="Idempotency-Key")]


def _call(command: Callable, *args, **kwargs):
    """Translate only known domain failures to safe API responses."""
    try:
        return command(*args, **kwargs)
    except CommerceError as error:
        raise HTTPException(status_code=error.status, detail=error.code) from error


def commerce_router(
    store: CommerceStore,
    seller_auth: Callable,
    partner_auth: Callable,
    resolve_receipt: Callable[[str, str, int], dict],
    resolve_prepared_image: Callable[[str, str, int, str, str], bytes],
) -> APIRouter:
    """Build a router with explicit trusted identity and receipt dependencies.

    resolve_receipt(seller_id, session_id, revision) must read the actual
    approved receipt from authoritative server storage, checking session owner
    and exact revision. Never pass untrusted client fields into this function.
    resolve_prepared_image(seller, session, revision, source_ref, receipt_hash) must return
    the exact reviewed studio image via authorized private storage, never raw
    image bytes or an arbitrary URL fetch. The host is responsible for actual
    authentication, authorization and transport.
    """
    router = APIRouter(prefix="/api/v2/commerce", tags=["Artisan commerce"])

    seller_dependency = Depends(seller_auth)
    partner_dependency = Depends(partner_auth)

    def seller(identity=seller_dependency) -> str:
        """Fail closed if the configured authentication dependency is wrong."""
        if not isinstance(identity, SellerIdentity) or not identity.seller_id:
            raise HTTPException(401, detail="SELLER_AUTH_REQUIRED")
        return identity.seller_id

    def partner(identity=partner_dependency) -> str:
        """Partner authorization also requires a seller assignment in the store."""
        if not isinstance(identity, PartnerIdentity) or not identity.partner_id:
            raise HTTPException(401, detail="PARTNER_AUTH_REQUIRED")
        return identity.partner_id

    @router.get("/catalogue")
    def products(owner: str = Depends(seller)):
        """List the authenticated seller's catalogue only."""
        return _call(store.list_products, owner)

    @router.get("/catalogue/{catalog_id}")
    def product(catalog_id: ID, owner: str = Depends(seller)):
        """Read current record under verified seller scope."""
        return _call(store.get_product, owner, catalog_id)

    @router.post("/catalogue/import")
    def import_receipt(
        body: ReceiptReference, key: CommandKey, owner: str = Depends(seller)
    ):
        """Import the exact verified server receipt, with replay-safe persistence."""
        try:
            receipt = resolve_receipt(owner, body.session_id, body.session_revision)
        except CommerceError as error:
            raise HTTPException(status_code=error.status, detail=error.code) from error
        if (
            not isinstance(receipt, dict)
            or receipt.get("session_revision") != body.session_revision
        ):
            raise HTTPException(409, detail="RECEIPT_REVISION_MISMATCH")
        return _call(
            store.import_receipt, owner, receipt, key, session_id=body.session_id
        )

    @router.post("/catalogue/{catalog_id}/prepare-media")
    def prepare_media(
        catalog_id: ID,
        body: ExpectedRevision,
        key: CommandKey,
        owner: str = Depends(seller),
    ):
        """Stage only the server-approved prepared product image."""
        source = _call(store.prepared_media_source, owner, catalog_id)
        data = _call(
            resolve_prepared_image,
            owner,
            source["session_id"],
            source["source_revision"],
            source["source_ref"],
            source["receipt_hash"],
        )
        return _call(
            store.stage_prepared_media,
            owner,
            catalog_id,
            body.expected_revision,
            source["receipt_hash"],
            data,
            key,
        )

    @router.get("/partners/{seller_id}/catalogue")
    def partner_catalogue(
        seller_id: ID,
        provider: str = Depends(partner),
        after: ID | None = None,
        limit: Annotated[int, Query(ge=1, le=100)] = 50,
    ):
        """Browse currently authorized product records, not local drafts."""
        return _call(
            store.partner_records_page, seller_id, provider, "catalogue", after, limit
        )

    @router.get("/partners/{seller_id}/catalogue/{catalog_id}")
    def partner_product(
        seller_id: ID, catalog_id: ID, provider: str = Depends(partner)
    ):
        return _call(store.partner_product, seller_id, provider, catalog_id)

    @router.get("/partners/{seller_id}/orders")
    def partner_orders(
        seller_id: ID,
        provider: str = Depends(partner),
        after: ID | None = None,
        limit: Annotated[int, Query(ge=1, le=100)] = 50,
    ):
        """Browse only the assigned seller's current partner orders."""
        return _call(
            store.partner_records_page, seller_id, provider, "orders", after, limit
        )

    @router.get("/partners/{seller_id}/orders/{order_id}")
    def partner_order(seller_id: ID, order_id: ID, provider: str = Depends(partner)):
        return _call(store.partner_order, seller_id, provider, order_id)

    @router.get("/partners/{seller_id}/orders/{order_id}/statements")
    def partner_statements(
        seller_id: ID, order_id: ID, provider: str = Depends(partner)
    ):
        return _call(store.partner_statement_history, seller_id, provider, order_id)

    @router.get("/partners/{seller_id}/assets/{asset_id}")
    def asset(seller_id: ID, asset_id: ID, provider: str = Depends(partner)):
        """Fetch a prepared asset only during authorized publication."""
        data, mime = _call(store.partner_asset, seller_id, provider, asset_id)
        return Response(
            content=data,
            media_type=mime,
            headers={
                "Cache-Control": "private, no-store",
                "X-Content-Type-Options": "nosniff",
            },
        )

    @router.post("/catalogue/{catalog_id}/visibility")
    def change_visibility(
        catalog_id: ID,
        body: VisibilityRequest,
        key: CommandKey,
        owner: str = Depends(seller),
    ):
        """Queue publish/unlist intent; never assert visibility from seller action."""
        return _call(
            store.request_visibility,
            owner,
            catalog_id,
            body.expected_revision,
            body.visible,
            key,
        )

    @router.post("/catalogue/{catalog_id}/stock")
    def stock(
        catalog_id: ID,
        body: StockRequest,
        key: CommandKey,
        owner: str = Depends(seller),
    ):
        """Record a revision-checked physical stock count."""
        return _call(
            store.adjust_stock,
            owner,
            catalog_id,
            body.expected_revision,
            body.on_hand,
            key,
        )

    @router.post("/catalogue/{catalog_id}/price")
    def price(
        catalog_id: ID,
        body: PriceRequest,
        key: CommandKey,
        owner: str = Depends(seller),
    ):
        """Reprice only a locally editable product after explicit confirmation."""
        if body.confirmed is not True:
            raise HTTPException(422, detail="PRICE_CONFIRMATION_REQUIRED")
        return _call(
            store.adjust_price,
            owner,
            catalog_id,
            body.expected_revision,
            body.price_paise,
            key,
        )

    @router.get("/orders")
    def orders(owner: str = Depends(seller)):
        """List authenticated seller's order history and current state."""
        return _call(store.list_orders, owner)

    @router.post("/orders/{order_id}/action")
    def order_action(
        order_id: ID, body: SellerAction, key: CommandKey, owner: str = Depends(seller)
    ):
        """Seller accepts, packs or requests cancellation; no payment effects."""
        return _call(
            store.seller_order_action,
            owner,
            order_id,
            body.expected_revision,
            body.action,
            key,
            body.reason,
        )

    @router.get("/orders/{order_id}")
    def current_order(order_id: ID, owner: str = Depends(seller)):
        """Read exact current order for order actions and support."""
        return _call(store.get_order, owner, order_id)

    @router.get("/orders/{order_id}/cancellations")
    def cancel_cases(order_id: ID, owner: str = Depends(seller)):
        """Read own item cancellation cases and partner outcomes."""
        return _call(store.list_cancel_cases, owner, order_id)

    @router.post("/orders/{order_id}/cancellations")
    def seller_cancel_items(
        order_id: ID,
        body: ItemCancelRequest,
        key: CommandKey,
        owner: str = Depends(seller),
    ):
        """Seller requests item cancellation; stock remains reserved."""
        return _call(
            store.request_item_cancel,
            owner,
            order_id,
            body.case_id,
            body.expected_order_revision,
            body.lines,
            body.reason,
            key,
        )

    @router.get("/partners/{seller_id}/orders/{order_id}/cancellations")
    def partner_cancel_cases(
        seller_id: ID, order_id: ID, provider: str = Depends(partner)
    ):
        """Assigned partner can recover exact item cancellation state."""
        return _call(store.list_cancel_cases, seller_id, order_id, provider)

    @router.post("/partners/{seller_id}/orders/{order_id}/cancellations")
    def partner_cancel_items(
        seller_id: ID,
        order_id: ID,
        body: ItemCancelRequest,
        key: CommandKey,
        provider: str = Depends(partner),
    ):
        """Partner records a buyer/item request, not a release before confirmation."""
        return _call(
            store.request_item_cancel,
            seller_id,
            order_id,
            body.case_id,
            body.expected_order_revision,
            body.lines,
            body.reason,
            key,
            partner=provider,
        )

    @router.post(
        "/partners/{seller_id}/orders/{order_id}/cancellations/{case_id}/resolve"
    )
    def resolve_cancel_items(
        seller_id: ID,
        order_id: ID,
        case_id: ID,
        body: ItemCancelResolution,
        key: CommandKey,
        provider: str = Depends(partner),
    ):
        """Verified partner confirms or rejects exact requested quantities."""
        return _call(
            store.resolve_item_cancel,
            seller_id,
            provider,
            order_id,
            case_id,
            body.expected_revision,
            body.confirmed,
            body.reason,
            key,
        )

    @router.get("/orders/{order_id}/returns")
    def return_cases(order_id: ID, owner: str = Depends(seller)):
        """Seller can read item-level return cases for their own order."""
        return _call(store.list_return_cases, owner, order_id)

    @router.post("/orders/{order_id}/returns/{case_id}/inspect")
    def inspect_return(
        order_id: ID,
        case_id: ID,
        body: ItemReturnInspection,
        key: CommandKey,
        owner: str = Depends(seller),
    ):
        """Inspection records quality only; partner completion updates stock."""
        return _call(
            store.inspect_item_return,
            owner,
            order_id,
            case_id,
            body.expected_revision,
            body.lines,
            key,
        )

    @router.get("/partners/{seller_id}/orders/{order_id}/returns")
    def partner_return_cases(
        seller_id: ID, order_id: ID, provider: str = Depends(partner)
    ):
        """Recover current item-return state after lost messages, assignment checked."""
        return _call(store.list_return_cases, seller_id, order_id, provider)

    @router.post("/partners/{seller_id}/orders/{order_id}/returns")
    def request_return(
        seller_id: ID,
        order_id: ID,
        body: ItemReturnRequest,
        key: CommandKey,
        provider: str = Depends(partner),
    ):
        """Partner-authorized item quantity return; cannot exceed delivered units."""
        return _call(
            store.request_item_return,
            seller_id,
            provider,
            order_id,
            body.case_id,
            body.expected_order_revision,
            body.lines,
            body.reason,
            key,
        )

    @router.post("/partners/{seller_id}/orders/{order_id}/returns/{case_id}/event")
    def item_return_event(
        seller_id: ID,
        order_id: ID,
        case_id: ID,
        body: ItemReturnEvent,
        key: CommandKey,
        provider: str = Depends(partner),
    ):
        """Resolve case from authoritative partner event, with explicit disposition."""
        return _call(
            store.partner_item_return_event,
            seller_id,
            provider,
            order_id,
            case_id,
            body.expected_revision,
            body.event,
            key,
            body.reason,
        )

    @router.get("/operations")
    def operations(
        owner: str = Depends(seller),
        older_than_hours: Annotated[int, Query(ge=1, le=168)] = 24,
    ):
        """Seller-visible operational warnings, never automatic expiry."""
        return _call(
            store.reconciliation_report, owner, older_than_hours=older_than_hours
        )

    @router.get("/partners/{seller_id}/operations")
    def partner_operations(
        seller_id: ID,
        provider: str = Depends(partner),
        older_than_hours: Annotated[int, Query(ge=1, le=168)] = 24,
    ):
        """Assigned partner sees the same seller-scoped reconciliation snapshot."""
        return _call(
            store.reconciliation_report,
            seller_id,
            provider,
            older_than_hours=older_than_hours,
        )

    @router.get("/partners/{seller_id}/events/page")
    def event_page(
        seller_id: ID,
        provider: str = Depends(partner),
        limit: Annotated[int, Query(ge=1, le=100)] = 100,
        after: Annotated[str | None, Query(max_length=128)] = None,
    ):
        """Read bounded pending events with an owner-bound cursor."""
        return _call(
            store.pending_event_page, seller_id, provider, limit=limit, after=after
        )

    @router.get("/partners/{seller_id}/events")
    def events(seller_id: ID, provider: str = Depends(partner)):
        """Read only queued events belonging to this assigned partner."""
        return _call(store.pending_events, seller_id, provider)

    @router.post("/partners/{seller_id}/events/{event_id}/ack")
    def acknowledge(
        seller_id: ID, event_id: ID, key: CommandKey, provider: str = Depends(partner)
    ):
        """Acknowledge a delivered event, not a completed order or payout."""
        return _call(store.acknowledge_event, seller_id, provider, event_id, key)

    @router.post("/partners/{seller_id}/catalogue/{catalog_id}/visibility-result")
    def visibility_result(
        seller_id: ID,
        catalog_id: ID,
        body: VisibilityResult,
        key: CommandKey,
        provider: str = Depends(partner),
    ):
        """Record exact publication outcome only from assigned partner."""
        return _call(
            store.visibility_result,
            seller_id,
            provider,
            catalog_id,
            body.event_id,
            body.visible,
            body.outcome,
            body.external_id,
            key,
        )

    @router.post("/partners/{seller_id}/orders/reserve")
    def reserve(
        seller_id: ID,
        body: ReserveRequest,
        key: CommandKey,
        provider: str = Depends(partner),
    ):
        """Reserve every line atomically on a verified partner command."""
        return _call(
            store.reserve_order, seller_id, provider, body.order_id, body.lines, key
        )

    @router.post("/partners/{seller_id}/orders/{order_id}/event")
    def order_event(
        seller_id: ID,
        order_id: ID,
        body: PartnerEvent,
        key: CommandKey,
        provider: str = Depends(partner),
    ):
        """Apply confirmed partner fulfillment, cancellation or return event."""
        # The isolated merchant API uses item cases even for a full return:
        # an aggregate boolean must not bypass seller inspection.
        if body.event.startswith("return_"):
            raise HTTPException(409, detail="USE_ITEM_RETURN_WORKFLOW")
        return _call(
            store.partner_order_event,
            seller_id,
            provider,
            order_id,
            body.expected_revision,
            body.event,
            key,
            reason=body.reason,
            sellable_return=body.sellable_return,
        )

    @router.get("/earnings")
    def earnings(owner: str = Depends(seller)):
        """Read the seller's latest partner-reported statements only."""
        return _call(store.list_earnings, owner)

    @router.get("/orders/{order_id}/statements")
    def statement_history(order_id: ID, owner: str = Depends(seller)):
        """Show immutable report revisions with evidence references."""
        return _call(store.statement_history, owner, order_id)

    @router.post("/partners/{seller_id}/orders/{order_id}/statement")
    def statement(
        seller_id: ID,
        order_id: ID,
        body: StatementReport,
        key: CommandKey,
        provider: str = Depends(partner),
    ):
        """Append a verified report; this endpoint cannot initiate a payout."""
        return _call(
            store.report_statement,
            seller_id,
            provider,
            order_id,
            body.statement_ref,
            body.expected_statement_revision,
            body.lines,
            body.reported_payout_paise,
            body.payout_ref,
            key,
        )

    return router
