"""CPU-only commerce contract tests with synthetic sellers and partner events."""

from __future__ import annotations

import io
import sqlite3
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from fastapi import FastAPI, Header, HTTPException
from fastapi.testclient import TestClient
from PIL import Image, PngImagePlugin

from app.commerce import (
    CancelLine,
    CommerceError,
    CommerceStore,
    InspectionLine,
    OrderLine,
    ReturnLine,
    StatementLine,
    price_to_paise,
)
from app.routes.commerce_routes import PartnerIdentity, SellerIdentity, commerce_router


def receipt(seller="s1", catalog="pot", stock=5, price=150.25):
    """Match the real private AI receipt's known fields; no real seller data."""
    return {
        "catalog_id": catalog,
        "seller_id": seller,
        "session_revision": 3,
        "draft_version": 4,
        "status": "LOCAL_LISTING_SAVED",
        "external_marketplace_status": "NOT_SUBMITTED",
        "product_name": "Clay pot",
        "description_en": "Handmade clay pot",
        "category": "Pottery & Claycraft",
        "domain_code": "ONDC:RET16",
        "final_price_inr": price,
        "stock_count": stock,
        "field_provenance": {"description_en": "test-fixture"},
        "studio_image_url": "/private/fixture/prepared.png",
        "materials": ["Clay"],
    }


def prepared_png(*, color="brown", metadata=False):
    """Small actual image bytes generated solely for CPU contract tests."""
    output = io.BytesIO()
    image = Image.new("RGB", (40, 40), color)
    info = None
    if metadata:
        info = PngImagePlugin.PngInfo()
        info.add_text("location", "synthetic private marker")
    image.save(output, format="PNG", pnginfo=info)
    return output.getvalue()


def line(catalog="pot", quantity=1, price=15025):
    """Build an exact quoted order line in integer paise."""
    return OrderLine(catalog_id=catalog, quantity=quantity, unit_price_paise=price)


class StoreTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.path = Path(self.directory.name) / "commerce.sqlite3"
        self.store = CommerceStore(self.path, {"s1": "p1", "s2": "p2"})
        self.serial = 0

    def key(self):
        """New idempotency key for distinct test commands."""
        self.serial += 1
        return f"command-{self.serial}"

    def import_receipt(self, seller, data, key):
        return self.store.import_receipt(
            seller,
            data,
            key,
            session_id=f"fixture-{data.get('catalog_id', 'none')}-{seller}",
        )

    def product(self, catalog="pot", seller="s1"):
        """Read one product from its authenticated seller scope."""
        return next(
            p for p in self.store.list_products(seller) if p["catalog_id"] == catalog
        )

    def stage(self, product, seller="s1"):
        return self.store.stage_prepared_media(
            seller,
            product["catalog_id"],
            product["revision"],
            product["receipt_hash"],
            prepared_png(),
            self.key(),
        )

    def visible(self, catalog="pot", stock=5, seller="s1", partner="p1"):
        """Import a receipt then simulate explicit partner visibility confirmation."""
        product = self.import_receipt(
            seller, receipt(seller, catalog, stock), self.key()
        )
        product = self.stage(product, seller)
        queued = self.store.request_visibility(
            seller, catalog, product["revision"], True, self.key()
        )
        return self.store.visibility_result(
            seller,
            partner,
            catalog,
            queued["event_id"],
            True,
            "VISIBLE",
            f"ext-{catalog}-{seller}",
            self.key(),
        )

    def reserve(self, order="order1", qty=2):
        """Reserve the pot for a simulated partner order."""
        return self.store.reserve_order(
            "s1", "p1", order, [line(quantity=qty)], self.key()
        )

    def seller_action(self, order, action, reason=None):
        return self.store.seller_order_action(
            "s1", order["order_id"], order["revision"], action, self.key(), reason
        )

    def partner_event(self, order, event, **kwargs):
        return self.store.partner_order_event(
            "s1",
            "p1",
            order["order_id"],
            order["revision"],
            event,
            self.key(),
            **kwargs,
        )

    def raises(self, code, callable_, *args, **kwargs):
        """Assert an exact safe domain error, not just any exception."""
        with self.assertRaises(CommerceError) as error:
            callable_(*args, **kwargs)
        self.assertEqual(error.exception.code, code)

    def test_receipt_content_owner_and_exact_money(self):
        original = self.import_receipt("s1", receipt(), "receipt-1")
        self.assertEqual(original["unit_price_paise"], 15025)
        self.assertEqual(original["status"], "LOCAL_APPROVED")
        self.assertEqual(original["available"], 5)
        self.assertNotIn("receipt_json", original)
        self.raises(
            "RECEIPT_NOT_AUTHORIZED", self.import_receipt, "s2", receipt(), self.key()
        )
        for bad in (0, -1, 10.001, float("inf"), True):
            self.raises("INVALID_PRICE", price_to_paise, bad)
        invalid = receipt()
        invalid["status"] = "NEEDS_INPUT"
        self.raises(
            "INVALID_APPROVED_RECEIPT", self.import_receipt, "s1", invalid, self.key()
        )
        invalid = receipt()
        del invalid["stock_count"]
        self.raises(
            "INVALID_APPROVED_RECEIPT", self.import_receipt, "s1", invalid, self.key()
        )

    def test_replay_conflict_and_no_stock_reset(self):
        original = self.import_receipt("s1", receipt(), "import")
        modified = self.store.adjust_stock(
            "s1", "pot", original["revision"], 9, "stock"
        )
        self.assertEqual(self.import_receipt("s1", receipt(), "import"), original)
        self.assertEqual(self.import_receipt("s1", receipt(), self.key()), modified)
        self.assertEqual(self.product()["on_hand"], 9)
        self.raises(
            "IDEMPOTENCY_CONFLICT",
            self.import_receipt,
            "s1",
            receipt(price=200),
            "import",
        )
        self.raises(
            "RECEIPT_ALREADY_IMPORTED_EDIT_REQUIRED",
            self.import_receipt,
            "s1",
            receipt(price=200),
            self.key(),
        )
        self.raises(
            "STALE_REVISION",
            self.store.adjust_stock,
            "s1",
            "pot",
            original["revision"],
            8,
            self.key(),
        )

    def test_partner_event_paging_retains_cursor_after_ack_and_is_tenant_scoped(self):
        product = self.visible()
        other = self.visible(seller="s2", partner="p2")
        self.store.adjust_stock(
            "s2", other["catalog_id"], other["revision"], 7, self.key()
        )
        for stock in (6, 7, 8, 9, 10):
            product = self.store.adjust_stock(
                "s1", "pot", product["revision"], stock, self.key()
            )
        first = self.store.pending_event_page("s1", "p1", limit=2)
        self.assertEqual([x["payload"]["available"] for x in first["items"]], [6, 7])
        anchor = first["next_cursor"]
        self.store.acknowledge_event("s1", "p1", anchor, self.key())
        second = self.store.pending_event_page("s1", "p1", limit=2, after=anchor)
        self.assertEqual([x["payload"]["available"] for x in second["items"]], [8, 9])
        third = self.store.pending_event_page(
            "s1", "p1", limit=2, after=second["next_cursor"]
        )
        self.assertEqual([x["payload"]["available"] for x in third["items"]], [10])
        self.assertIsNone(third["next_cursor"])
        foreign = self.store.pending_event_page("s2", "p2")["items"][0]["event_id"]
        self.raises(
            "EVENT_CURSOR_NOT_FOUND",
            self.store.pending_event_page,
            "s1",
            "p1",
            after=foreign,
        )
        self.raises(
            "INVALID_EVENT_PAGE_SIZE",
            self.store.pending_event_page,
            "s1",
            "p1",
            limit=101,
        )

    def test_reconciliation_flags_no_automatic_release_and_detects_reservation_mismatch(
        self,
    ):
        self.visible(stock=5)
        order = self.reserve("old", 2)
        self.assertEqual(
            self.store.reconciliation_report("s1")["reservation_mismatch_count"], 0
        )
        self.assertFalse(self.store.reconciliation_report("s1")["requires_attention"])
        with sqlite3.connect(self.path) as db:
            db.execute(
                "UPDATE commerce_orders SET created_at=? WHERE seller_id=? AND order_id=?",
                ("2025-01-01T00:00:00+00:00", "s1", "old"),
            )
            db.execute(
                "UPDATE commerce_outbox SET created_at=? WHERE seller_id=? AND state='PENDING'",
                ("2025-01-01T00:00:00+00:00", "s1"),
            )
        snapshot = self.product()
        report = self.store.reconciliation_report("s1", "p1")
        self.assertEqual(report["aged_open_order_count"], 1)
        self.assertGreater(report["aged_pending_event_count"], 0)
        self.assertTrue(report["requires_attention"])
        self.assertEqual(self.product(), snapshot)
        self.assertEqual(snapshot["reserved"], 2)
        self.assertFalse(self.store.reconciliation_report("s2")["requires_attention"])
        self.raises(
            "NOT_FOUND_OR_NOT_AUTHORIZED", self.store.reconciliation_report, "s1", "p2"
        )
        order = self.seller_action(order, "accept")
        order = self.seller_action(order, "request_cancel", "fixture reason")
        self.assertEqual(
            self.store.reconciliation_report("s1")["cancel_requested_count"], 1
        )
        order = self.partner_event(order, "cancel", reason="partner confirmed")
        self.assertEqual(order["state"], "CANCELLED")
        report = self.store.reconciliation_report("s1")
        self.assertEqual(report["aged_open_order_count"], 0)
        self.assertGreater(report["cancelled_order_pending_event_count"], 0)
        self.assertEqual(self.product()["reserved"], 0)
        with sqlite3.connect(self.path) as db:
            db.execute(
                "UPDATE commerce_products SET reserved=1 WHERE seller_id='s1' AND catalog_id='pot'"
            )
        report = self.store.reconciliation_report("s1")
        self.assertEqual(report["reservation_mismatch_count"], 1)
        self.assertEqual(report["reservation_mismatches"][0]["expected_reserved"], 0)
        self.assertEqual(
            self.product()["reserved"], 1
        )  # Read-only; never repair silently.

    def test_concurrent_reservation_report_sees_only_committed_invariants(self):
        self.visible(stock=10)

        def reserve_one(index):
            return self.store.reserve_order(
                "s1",
                "p1",
                f"parallel-{index}",
                [line(quantity=1)],
                f"parallel-key-{index}",
            )

        def check(_):
            return self.store.reconciliation_report("s1")["reservation_mismatch_count"]

        with ThreadPoolExecutor(max_workers=8) as pool:
            tasks = [pool.submit(reserve_one, i) for i in range(8)]
            reports = [pool.submit(check, i) for i in range(16)]
            for task in tasks:
                self.assertEqual(task.result()["state"], "RESERVED")
            self.assertEqual([task.result() for task in reports], [0] * 16)
        self.assertEqual(self.product()["reserved"], 8)

    def test_get_one_product_is_current_and_owner_scoped(self):
        p = self.visible()
        changed = self.store.adjust_stock("s1", "pot", p["revision"], 8, self.key())
        self.assertEqual(self.store.get_product("s1", "pot"), changed)
        self.raises("PRODUCT_NOT_FOUND", self.store.get_product, "s2", "pot")

    def test_visibility_requires_matching_partner_and_event(self):
        product = self.import_receipt("s1", receipt(), self.key())
        self.raises(
            "PREPARED_MEDIA_REQUIRED",
            self.store.request_visibility,
            "s1",
            "pot",
            product["revision"],
            True,
            self.key(),
        )
        product = self.stage(product)
        queue = self.store.request_visibility(
            "s1", "pot", product["revision"], True, "publish"
        )
        self.assertEqual(queue["product"]["status"], "SUBMISSION_PENDING")
        self.assertEqual(
            queue,
            self.store.request_visibility(
                "s1", "pot", product["revision"], True, "publish"
            ),
        )
        self.raises(
            "PRODUCT_NOT_VISIBLE",
            self.store.reserve_order,
            "s1",
            "p1",
            "early",
            [line()],
            self.key(),
        )
        self.raises(
            "NOT_FOUND_OR_NOT_AUTHORIZED",
            self.store.visibility_result,
            "s1",
            "p2",
            "pot",
            queue["event_id"],
            True,
            "VISIBLE",
            "ext",
            self.key(),
        )
        self.raises(
            "VISIBILITY_RESULT_REQUIRED",
            self.store.acknowledge_event,
            "s1",
            "p1",
            queue["event_id"],
            self.key(),
        )
        self.raises(
            "EVENT_NOT_PENDING",
            self.store.visibility_result,
            "s1",
            "p1",
            "pot",
            "incorrect",
            True,
            "VISIBLE",
            "ext",
            self.key(),
        )
        self.raises(
            "EXTERNAL_ID_REQUIRED",
            self.store.visibility_result,
            "s1",
            "p1",
            "pot",
            queue["event_id"],
            True,
            "VISIBLE",
            None,
            self.key(),
        )
        intermediate = self.store.visibility_result(
            "s1", "p1", "pot", queue["event_id"], True, "ACCEPTED", "ext", "accepted"
        )
        self.assertEqual(intermediate["status"], "SUBMISSION_ACCEPTED")
        self.raises(
            "PRODUCT_NOT_VISIBLE",
            self.store.reserve_order,
            "s1",
            "p1",
            "not-visible",
            [line()],
            self.key(),
        )
        self.raises(
            "EXTERNAL_ID_CONFLICT",
            self.store.visibility_result,
            "s1",
            "p1",
            "pot",
            queue["event_id"],
            True,
            "VISIBLE",
            "different",
            self.key(),
        )
        accepted = self.store.visibility_result(
            "s1", "p1", "pot", queue["event_id"], True, "VISIBLE", "ext", "confirm"
        )
        self.assertEqual(accepted["status"], "VISIBLE")
        self.assertEqual(
            self.store.visibility_result(
                "s1", "p1", "pot", queue["event_id"], True, "VISIBLE", "ext", "confirm"
            ),
            accepted,
        )
        self.assertEqual(self.store.pending_events("s1", "p1"), [])

    def test_static_webp_decoder_timestamp_is_not_private_metadata(self):
        product = self.import_receipt("s1", receipt(), self.key())
        # The real AI image studio produces single-frame WebP. Pillow adds
        # a decoder timestamp on load even without embedded metadata.
        clean = io.BytesIO()
        Image.new("RGB", (40, 40), "brown").save(clean, format="WEBP")
        private = io.BytesIO()
        Image.new("RGB", (40, 40), "brown").save(
            private, format="WEBP", xmp=b"<private>fixture location</private>"
        )
        self.raises(
            "PREPARED_IMAGE_METADATA_REQUIRES_REVIEW",
            self.store.stage_prepared_media,
            "s1",
            "pot",
            product["revision"],
            product["receipt_hash"],
            private.getvalue(),
            self.key(),
        )
        staged = self.store.stage_prepared_media(
            "s1",
            "pot",
            product["revision"],
            product["receipt_hash"],
            clean.getvalue(),
            self.key(),
        )
        self.assertEqual(staged["prepared_asset"]["mime_type"], "image/webp")

    def test_actual_prepared_media_bound_to_receipt_and_not_shared_early(self):
        p = self.import_receipt("s1", receipt(), self.key())
        self.raises(
            "INVALID_PREPARED_IMAGE",
            self.store.stage_prepared_media,
            "s1",
            "pot",
            p["revision"],
            p["receipt_hash"],
            b"not an image",
            self.key(),
        )
        self.raises(
            "PREPARED_IMAGE_METADATA_REQUIRES_REVIEW",
            self.store.stage_prepared_media,
            "s1",
            "pot",
            p["revision"],
            p["receipt_hash"],
            prepared_png(metadata=True),
            self.key(),
        )
        self.raises(
            "MEDIA_RECEIPT_MISMATCH",
            self.store.stage_prepared_media,
            "s1",
            "pot",
            p["revision"],
            "wrong",
            prepared_png(),
            self.key(),
        )
        staged = self.stage(p)
        asset = staged["prepared_asset"]["asset_id"]
        self.raises("ASSET_NOT_AUTHORIZED", self.store.partner_asset, "s1", "p1", asset)
        self.raises(
            "PREPARED_IMAGE_ALREADY_BOUND",
            self.store.stage_prepared_media,
            "s1",
            "pot",
            staged["revision"],
            staged["receipt_hash"],
            prepared_png(color="red"),
            self.key(),
        )
        q = self.store.request_visibility(
            "s1", "pot", staged["revision"], True, self.key()
        )
        self.assertEqual(
            self.store.partner_asset("s1", "p1", asset), (prepared_png(), "image/png")
        )
        self.raises(
            "NOT_FOUND_OR_NOT_AUTHORIZED", self.store.partner_asset, "s1", "p2", asset
        )
        payload = self.store.pending_events("s1", "p1")[0]["payload"]
        self.assertNotIn("source_session_id", payload)
        self.assertNotIn("receipt_hash", payload)
        self.assertNotIn("studio_image_url", payload)
        self.store.visibility_result(
            "s1", "p1", "pot", q["event_id"], True, "REJECTED", None, self.key()
        )
        self.raises("ASSET_NOT_AUTHORIZED", self.store.partner_asset, "s1", "p1", asset)

    def test_rejection_and_unlist_do_not_destroy_order(self):
        p = self.visible()
        order = self.reserve()
        p = self.product()
        intent = self.store.request_visibility(
            "s1", "pot", p["revision"], False, self.key()
        )
        self.assertEqual(intent["product"]["status"], "UNLIST_PENDING")
        self.raises(
            "PRODUCT_NOT_VISIBLE",
            self.store.reserve_order,
            "s1",
            "p1",
            "new",
            [line()],
            self.key(),
        )
        p = self.store.visibility_result(
            "s1", "p1", "pot", intent["event_id"], False, "UNLISTED", None, self.key()
        )
        self.assertEqual(p["status"], "UNLISTED")
        self.assertEqual(self.store.list_orders("s1")[0], order)
        self.assertEqual(p["reserved"], 2)
        # An existing order can still be fulfilled after unlisting.
        order = self.seller_action(order, "accept")
        order = self.seller_action(order, "pack")
        self.assertEqual(self.partner_event(order, "handoff")["state"], "HANDED_OVER")

    def test_price_edit_preserves_receipt_stock_order_and_external_id(self):
        p = self.visible()
        order = self.reserve()
        p = self.product()
        self.raises(
            "PRICE_REQUIRES_CONFIRMED_UNLISTING",
            self.store.adjust_price,
            "s1",
            "pot",
            p["revision"],
            18000,
            self.key(),
        )
        intent = self.store.request_visibility(
            "s1", "pot", p["revision"], False, self.key()
        )
        p = self.store.visibility_result(
            "s1", "p1", "pot", intent["event_id"], False, "UNLISTED", None, self.key()
        )
        self.raises(
            "PRICE_REQUIRES_NO_RESERVATIONS",
            self.store.adjust_price,
            "s1",
            "pot",
            p["revision"],
            18000,
            self.key(),
        )
        order = self.seller_action(order, "accept")
        order = self.seller_action(order, "pack")
        order = self.partner_event(order, "handoff")
        before = self.product()
        key = self.key()
        after = self.store.adjust_price("s1", "pot", before["revision"], 18000, key)
        self.assertEqual(after["unit_price_paise"], 18000)
        self.assertEqual(after["original_approved_price_paise"], 15025)
        self.assertTrue(after["price_differs_from_original"])
        for field in (
            "receipt_hash",
            "prepared_asset",
            "source_session_id",
            "on_hand",
            "external_id",
        ):
            self.assertEqual(before[field], after[field])
        self.assertEqual(after["status"], "UNLISTED")
        self.assertEqual(
            self.store.get_order("s1", order["order_id"])["lines"][0][
                "unit_price_paise"
            ],
            15025,
        )
        self.assertEqual(
            self.store.adjust_price("s1", "pot", before["revision"], 18000, key), after
        )
        self.raises(
            "STALE_REVISION",
            self.store.adjust_price,
            "s1",
            "pot",
            before["revision"],
            20000,
            self.key(),
        )
        q = self.store.request_visibility(
            "s1", "pot", after["revision"], True, self.key()
        )
        self.raises(
            "EXTERNAL_ID_CONFLICT",
            self.store.visibility_result,
            "s1",
            "p1",
            "pot",
            q["event_id"],
            True,
            "VISIBLE",
            "different-id",
            self.key(),
        )
        self.store.visibility_result(
            "s1",
            "p1",
            "pot",
            q["event_id"],
            True,
            "VISIBLE",
            before["external_id"],
            self.key(),
        )
        self.raises(
            "QUOTE_PRICE_CHANGED",
            self.store.reserve_order,
            "s1",
            "p1",
            "old-quote",
            [line()],
            self.key(),
        )
        next_order = self.store.reserve_order(
            "s1", "p1", "new-quote", [line(price=18000)], self.key()
        )
        self.assertEqual(next_order["merchandise_total_paise"], 18000)

    def test_partner_read_scope_pagination_and_local_draft_boundary(self):
        self.import_receipt("s1", receipt(catalog="local-only"), self.key())
        self.visible("pot")
        self.visible("bowl")
        self.visible("other", seller="s2", partner="p2")
        first = self.store.partner_records_page("s1", "p1", "catalogue", limit=1)
        self.assertEqual(first["records"][0]["catalog_id"], "bowl")
        self.assertEqual(first["next_after"], "bowl")
        second = self.store.partner_records_page(
            "s1", "p1", "catalogue", after=first["next_after"], limit=1
        )
        self.assertEqual(second["records"][0]["catalog_id"], "pot")
        self.assertIsNone(second["next_after"])
        record = self.store.partner_product("s1", "p1", "pot")
        for private in (
            "receipt_json",
            "receipt_hash",
            "source_session_id",
            "source_revision",
            "draft_version",
            "original_approved_price_paise",
        ):
            self.assertNotIn(private, record)
        self.raises(
            "PRODUCT_NOT_AUTHORIZED",
            self.store.partner_product,
            "s1",
            "p1",
            "local-only",
        )
        self.raises(
            "NOT_FOUND_OR_NOT_AUTHORIZED",
            self.store.partner_records_page,
            "s2",
            "p1",
            "catalogue",
        )
        order = self.reserve()
        self.assertEqual(self.store.partner_order("s1", "p1", order["order_id"]), order)
        self.assertEqual(
            self.store.partner_records_page("s1", "p1", "orders")["records"], [order]
        )
        self.assertEqual(
            self.store.partner_statement_history("s1", "p1", order["order_id"]), []
        )
        self.raises(
            "NOT_FOUND_OR_NOT_AUTHORIZED",
            self.store.partner_order,
            "s1",
            "p2",
            order["order_id"],
        )
        p = self.product()
        intent = self.store.request_visibility(
            "s1", "pot", p["revision"], False, self.key()
        )
        self.store.visibility_result(
            "s1", "p1", "pot", intent["event_id"], False, "UNLISTED", None, self.key()
        )
        self.raises(
            "PRODUCT_NOT_AUTHORIZED", self.store.partner_product, "s1", "p1", "pot"
        )
        self.assertEqual(self.store.partner_order("s1", "p1", order["order_id"]), order)
        self.assertEqual(
            len(self.store.partner_records_page("s1", "p1", "catalogue")["records"]), 1
        )

    def test_multi_line_rollback_and_quote_price(self):
        self.visible("pot", 5)
        self.visible("bowl", 1)
        self.raises(
            "INSUFFICIENT_STOCK",
            self.store.reserve_order,
            "s1",
            "p1",
            "bad",
            [line("pot", 2), line("bowl", 2)],
            self.key(),
        )
        self.assertEqual(self.product("pot")["reserved"], 0)
        self.assertEqual(self.product("bowl")["reserved"], 0)
        self.assertEqual(self.store.list_orders("s1"), [])
        self.raises(
            "QUOTE_PRICE_CHANGED",
            self.store.reserve_order,
            "s1",
            "p1",
            "wrong",
            [line("pot", 1, 15000)],
            self.key(),
        )
        self.raises(
            "INVALID_ORDER_LINES",
            self.store.reserve_order,
            "s1",
            "p1",
            "duplicate",
            [line("pot"), line("pot")],
            self.key(),
        )
        booked = self.store.reserve_order(
            "s1", "p1", "good", [line("pot", 2), line("bowl")], "reserve"
        )
        self.assertEqual(booked["merchandise_total_paise"], 45075)
        self.assertEqual(
            self.store.reserve_order(
                "s1", "p1", "good", [line("bowl"), line("pot", 2)], "reserve"
            ),
            booked,
        )
        self.assertEqual(self.product("pot")["reserved"], 2)
        self.assertEqual(self.product("bowl")["reserved"], 1)
        self.raises(
            "ORDER_ALREADY_EXISTS",
            self.store.reserve_order,
            "s1",
            "p1",
            "good",
            [line("pot")],
            self.key(),
        )

    def test_concurrent_reservations_no_oversell(self):
        self.visible(stock=5)

        def reserve(index):
            try:
                return self.store.reserve_order(
                    "s1", "p1", f"race-{index}", [line(quantity=4)], f"race-{index}"
                )["state"]
            except CommerceError as exc:
                return exc.code

        with ThreadPoolExecutor(max_workers=8) as pool:
            outcomes = list(pool.map(reserve, range(8)))
        self.assertEqual(outcomes.count("RESERVED"), 1)
        self.assertEqual(outcomes.count("INSUFFICIENT_STOCK"), 7)
        self.assertEqual(self.product()["available"], 1)

    def test_cancel_requested_releases_only_on_partner_ack(self):
        self.visible()
        order = self.reserve()
        self.raises(
            "STOCK_BELOW_RESERVED",
            self.store.adjust_stock,
            "s1",
            "pot",
            self.product()["revision"],
            1,
            self.key(),
        )
        order = self.seller_action(order, "request_cancel", "Seller unavailable")
        self.assertTrue(order["cancel_requested"])
        self.assertEqual(self.product()["reserved"], 2)
        self.raises("CANCELLATION_PENDING", self.seller_action, order, "accept")
        order = self.partner_event(order, "cancel_rejected", reason="Buyer declined")
        self.assertFalse(order["cancel_requested"])
        order = self.seller_action(order, "accept")
        cancelled = self.store.partner_order_event(
            "s1",
            "p1",
            order["order_id"],
            order["revision"],
            "cancel",
            "cancel-ack",
            reason="Buyer cancelled",
        )
        self.assertEqual(cancelled["state"], "CANCELLED")
        self.assertEqual(self.product()["reserved"], 0)
        self.assertEqual(self.product()["on_hand"], 5)
        self.assertEqual(
            self.store.partner_order_event(
                "s1",
                "p1",
                order["order_id"],
                order["revision"],
                "cancel",
                "cancel-ack",
                reason="Buyer cancelled",
            ),
            cancelled,
        )
        self.assertEqual(self.product()["on_hand"], 5)

    def test_order_fulfillment_return_and_immutable_price(self):
        self.visible(stock=5)
        order = self.reserve()
        self.raises("INVALID_ORDER_TRANSITION", self.partner_event, order, "deliver")
        order = self.seller_action(order, "accept")
        order = self.seller_action(order, "pack")
        order = self.partner_event(order, "handoff")
        self.assertEqual(
            (self.product()["on_hand"], self.product()["reserved"]), (3, 0)
        )
        self.raises(
            "INVALID_ORDER_TRANSITION",
            self.partner_event,
            order,
            "cancel",
            reason="Late",
        )
        order = self.partner_event(order, "deliver")
        self.assertEqual(self.product()["on_hand"], 3)
        order = self.partner_event(order, "return_request", reason="Unwanted")
        self.raises(
            "INVALID_ORDER_TRANSITION", self.partner_event, order, "return_complete"
        )
        returned = self.store.partner_order_event(
            "s1",
            "p1",
            order["order_id"],
            order["revision"],
            "return_complete",
            "return",
            sellable_return=True,
        )
        self.assertEqual(returned["state"], "RETURNED")
        self.assertEqual(self.product()["on_hand"], 5)
        self.assertEqual(returned["merchandise_total_paise"], 30050)
        self.assertEqual(
            self.store.partner_order_event(
                "s1",
                "p1",
                order["order_id"],
                order["revision"],
                "return_complete",
                "return",
                sellable_return=True,
            ),
            returned,
        )
        self.assertEqual(self.product()["on_hand"], 5)
        self.raises(
            "INVALID_ORDER_TRANSITION",
            self.partner_event,
            returned,
            "return_complete",
            sellable_return=True,
        )

    def test_damaged_return_not_restocked(self):
        self.visible()
        order = self.reserve()
        for action in ("accept", "pack"):
            order = self.seller_action(order, action)
        for event in ("handoff", "deliver"):
            order = self.partner_event(order, event)
        order = self.partner_event(order, "return_request", reason="Broken")
        order = self.partner_event(order, "return_complete", sellable_return=False)
        self.assertEqual(order["state"], "RETURNED")
        self.assertEqual(self.product()["on_hand"], 3)

    def test_statement_history_no_invented_payout_and_exact_reconciliation(self):
        self.visible()
        order = self.reserve()
        merchandise = StatementLine(
            reference="gross", kind="MERCHANDISE", amount_paise=30050
        )
        fee = StatementLine(reference="fee", kind="FEE", amount_paise=-1050)
        lines = [merchandise, fee]
        self.assertEqual(self.store.list_earnings("s1"), [])
        self.raises(
            "ORDER_NOT_READY_FOR_STATEMENT",
            self.store.report_statement,
            "s1",
            "p1",
            "order1",
            "before",
            0,
            lines,
            None,
            None,
            self.key(),
        )
        order = self.seller_action(order, "accept")
        order = self.seller_action(order, "pack")
        order = self.partner_event(order, "handoff")
        order = self.partner_event(order, "deliver")
        self.raises(
            "NOT_FOUND_OR_NOT_AUTHORIZED",
            self.store.report_statement,
            "s1",
            "p2",
            "order1",
            "bad",
            0,
            lines,
            None,
            None,
            self.key(),
        )
        self.raises(
            "PAYOUT_REFERENCE_REQUIRED",
            self.store.report_statement,
            "s1",
            "p1",
            "order1",
            "bad",
            0,
            lines,
            29000,
            None,
            self.key(),
        )
        self.raises(
            "STATEMENT_MERCHANDISE_MISMATCH",
            self.store.report_statement,
            "s1",
            "p1",
            "order1",
            "bad",
            0,
            [fee],
            None,
            None,
            self.key(),
        )
        first = self.store.report_statement(
            "s1", "p1", "order1", "statement1", 0, lines, None, None, "stmt-1"
        )
        self.assertEqual(first["status"], "AWAITING_PARTNER_PAYOUT")
        self.assertEqual(first["expected_net_paise"], 29000)
        self.assertIsNone(first["reported_payout_paise"])
        self.assertIsNone(first["variance_paise"])
        second = self.store.report_statement(
            "s1",
            "p1",
            "order1",
            "statement2",
            1,
            lines,
            28000,
            "external-payout-1",
            "stmt-2",
        )
        self.assertEqual(second["status"], "PARTNER_REPORTED_MISMATCH")
        self.assertEqual(second["variance_paise"], -1000)
        self.assertEqual(
            self.store.report_statement(
                "s1",
                "p1",
                "order1",
                "statement2",
                1,
                list(reversed(lines)),
                28000,
                "external-payout-1",
                "stmt-2",
            ),
            second,
        )
        self.raises(
            "STALE_STATEMENT_REVISION",
            self.store.report_statement,
            "s1",
            "p1",
            "order1",
            "statement-old",
            1,
            lines,
            29000,
            "external-payout-2",
            self.key(),
        )
        third = self.store.report_statement(
            "s1",
            "p1",
            "order1",
            "statement3",
            2,
            lines,
            29000,
            "external-payout-2",
            "stmt-3",
        )
        self.assertEqual(third["status"], "PARTNER_REPORTED_MATCH")
        self.assertEqual(third["variance_paise"], 0)
        self.assertEqual(
            self.store.statement_history("s1", "order1"), [first, second, third]
        )
        self.assertEqual(self.store.list_earnings("s1"), [third])
        self.assertEqual(self.store.list_earnings("s2"), [])
        self.raises("ORDER_NOT_FOUND", self.store.statement_history, "s2", "order1")
        self.assertNotIn("bank_verified", third)
        order = self.partner_event(
            order, "return_request", reason="Partner return request"
        )
        stale = self.store.list_earnings("s1")[0]
        self.assertTrue(stale["order_changed_since_report"])
        self.assertEqual(stale["order_state_at_report"], "DELIVERED")
        self.assertEqual(stale["reported_payout_paise"], 29000)

    def delivered_order(self, quantity=3):
        """Simulate a real delivery before testing any buyer return."""
        self.visible(stock=8)
        order = self.reserve("returned-order", quantity)
        order = self.seller_action(order, "accept")
        order = self.seller_action(order, "pack")
        order = self.partner_event(order, "handoff")
        return self.partner_event(order, "deliver")

    def test_partial_returns_require_physical_receipt_inspection_and_exact_once_stock(
        self,
    ):
        order = self.delivered_order()
        original = self.product()["on_hand"]
        case = self.store.request_item_return(
            "s1",
            "p1",
            order["order_id"],
            "r1",
            order["revision"],
            [ReturnLine(catalog_id="pot", quantity=2)],
            "fixture",
            self.key(),
        )
        order = self.store.list_orders("s1")[0]
        self.assertEqual(order["return_summary"]["pending_units"], 2)
        self.assertEqual(self.product()["on_hand"], original)
        self.raises(
            "RETURN_QUANTITY_EXCEEDED",
            self.store.request_item_return,
            "s1",
            "p1",
            order["order_id"],
            "too-many",
            order["revision"],
            [ReturnLine(catalog_id="pot", quantity=2)],
            "fixture",
            self.key(),
        )
        self.raises(
            "RETURN_NOT_RECEIVED",
            self.store.inspect_item_return,
            "s1",
            order["order_id"],
            "r1",
            case["revision"],
            [InspectionLine(catalog_id="pot", sellable_quantity=1)],
            self.key(),
        )
        self.raises(
            "RETURN_CASE_NOT_FOUND",
            self.store.inspect_item_return,
            "s2",
            order["order_id"],
            "r1",
            case["revision"],
            [InspectionLine(catalog_id="pot", sellable_quantity=1)],
            self.key(),
        )
        self.raises(
            "INVALID_ITEM_RETURN_TRANSITION",
            self.store.partner_item_return_event,
            "s1",
            "p1",
            order["order_id"],
            "r1",
            case["revision"],
            "complete",
            self.key(),
        )
        case = self.store.partner_item_return_event(
            "s1",
            "p1",
            order["order_id"],
            "r1",
            case["revision"],
            "received",
            self.key(),
        )
        self.raises(
            "INSPECTION_QUANTITY_EXCEEDED",
            self.store.inspect_item_return,
            "s1",
            order["order_id"],
            "r1",
            case["revision"],
            [InspectionLine(catalog_id="pot", sellable_quantity=3)],
            self.key(),
        )
        case = self.store.inspect_item_return(
            "s1",
            order["order_id"],
            "r1",
            case["revision"],
            [InspectionLine(catalog_id="pot", sellable_quantity=1)],
            self.key(),
        )
        self.assertEqual(self.product()["on_hand"], original)
        complete_key = self.key()
        completed = self.store.partner_item_return_event(
            "s1",
            "p1",
            order["order_id"],
            "r1",
            case["revision"],
            "complete",
            complete_key,
        )
        self.assertEqual(completed["state"], "COMPLETED")
        self.assertEqual(self.product()["on_hand"], original + 1)
        self.assertEqual(
            self.store.partner_item_return_event(
                "s1",
                "p1",
                order["order_id"],
                "r1",
                case["revision"],
                "complete",
                complete_key,
            ),
            completed,
        )
        self.assertEqual(self.product()["on_hand"], original + 1)
        order = self.store.list_orders("s1")[0]
        self.assertEqual(order["return_summary"]["returned_units"], 2)
        self.assertEqual(order["return_summary"]["restocked_units"], 1)
        self.raises(
            "USE_ITEM_RETURN_WORKFLOW",
            self.partner_event,
            order,
            "return_request",
            reason="legacy",
        )
        case2 = self.store.request_item_return(
            "s1",
            "p1",
            order["order_id"],
            "r2",
            order["revision"],
            [ReturnLine(catalog_id="pot", quantity=1)],
            "fixture",
            self.key(),
        )
        case2 = self.store.partner_item_return_event(
            "s1",
            "p1",
            order["order_id"],
            "r2",
            case2["revision"],
            "received",
            self.key(),
        )
        case2 = self.store.inspect_item_return(
            "s1",
            order["order_id"],
            "r2",
            case2["revision"],
            [InspectionLine(catalog_id="pot", sellable_quantity=0)],
            self.key(),
        )
        self.store.partner_item_return_event(
            "s1",
            "p1",
            order["order_id"],
            "r2",
            case2["revision"],
            "complete",
            self.key(),
        )
        summary = self.store.list_orders("s1")[0]["return_summary"]
        self.assertEqual(
            summary,
            {
                "case_count": 2,
                "ordered_units": 3,
                "returned_units": 3,
                "restocked_units": 1,
                "pending_units": 0,
            },
        )
        self.assertEqual(self.product()["on_hand"], original + 1)
        self.assertEqual(self.store.list_earnings("s1"), [])

    def test_rejected_return_releases_claim_but_cannot_reject_received_without_resolution(
        self,
    ):
        order = self.delivered_order(quantity=2)
        case = self.store.request_item_return(
            "s1",
            "p1",
            order["order_id"],
            "r1",
            order["revision"],
            [ReturnLine(catalog_id="pot", quantity=2)],
            "fixture",
            self.key(),
        )
        rejected = self.store.partner_item_return_event(
            "s1",
            "p1",
            order["order_id"],
            "r1",
            case["revision"],
            "reject",
            self.key(),
            reason="fixture",
        )
        self.assertEqual(rejected["state"], "REJECTED")
        order = self.store.list_orders("s1")[0]
        case = self.store.request_item_return(
            "s1",
            "p1",
            order["order_id"],
            "r2",
            order["revision"],
            [ReturnLine(catalog_id="pot", quantity=2)],
            "fixture",
            self.key(),
        )
        case = self.store.partner_item_return_event(
            "s1",
            "p1",
            order["order_id"],
            "r2",
            case["revision"],
            "received",
            self.key(),
        )
        self.raises(
            "INVALID_ITEM_RETURN_TRANSITION",
            self.store.partner_item_return_event,
            "s1",
            "p1",
            order["order_id"],
            "r2",
            case["revision"],
            "reject",
            self.key(),
            reason="fixture",
        )

    def test_multiline_return_inspection_and_stock_update_are_atomic(self):
        self.visible(stock=5)
        self.visible(catalog="lamp", stock=5)
        order = self.store.reserve_order(
            "s1", "p1", "multi-return", [line("pot", 2), line("lamp", 2)], self.key()
        )
        order = self.seller_action(order, "accept")
        order = self.seller_action(order, "pack")
        order = self.partner_event(order, "handoff")
        order = self.partner_event(order, "deliver")
        case = self.store.request_item_return(
            "s1",
            "p1",
            order["order_id"],
            "case",
            order["revision"],
            [
                ReturnLine(catalog_id="lamp", quantity=1),
                ReturnLine(catalog_id="pot", quantity=1),
            ],
            "fixture",
            self.key(),
        )
        case = self.store.partner_item_return_event(
            "s1",
            "p1",
            order["order_id"],
            "case",
            case["revision"],
            "received",
            self.key(),
        )
        self.raises(
            "INSPECTION_MISSING_LINES",
            self.store.inspect_item_return,
            "s1",
            order["order_id"],
            "case",
            case["revision"],
            [InspectionLine(catalog_id="pot", sellable_quantity=1)],
            self.key(),
        )
        case = self.store.inspect_item_return(
            "s1",
            order["order_id"],
            "case",
            case["revision"],
            [
                InspectionLine(catalog_id="lamp", sellable_quantity=1),
                InspectionLine(catalog_id="pot", sellable_quantity=1),
            ],
            self.key(),
        )
        pot = self.product()
        self.store.adjust_stock("s1", "pot", pot["revision"], 1_000_000, self.key())
        self.raises(
            "STOCK_LIMIT_EXCEEDED",
            self.store.partner_item_return_event,
            "s1",
            "p1",
            order["order_id"],
            "case",
            case["revision"],
            "complete",
            self.key(),
        )
        self.assertEqual(self.product("lamp")["on_hand"], 3)
        self.assertEqual(
            self.store.list_return_cases("s1", order["order_id"])[0]["state"],
            "INSPECTED",
        )
        self.store.adjust_stock("s1", "pot", self.product()["revision"], 3, self.key())
        self.store.partner_item_return_event(
            "s1",
            "p1",
            order["order_id"],
            "case",
            case["revision"],
            "complete",
            self.key(),
        )
        self.assertEqual(self.product("lamp")["on_hand"], 4)
        self.assertEqual(self.product()["on_hand"], 4)

    def test_item_cancellation_pending_then_confirmation_only_releases_exact_units(
        self,
    ):
        self.visible(stock=6)
        order = self.reserve("partial", 4)
        case = self.store.request_item_cancel(
            "s1",
            "partial",
            "first",
            order["revision"],
            [CancelLine(catalog_id="pot", quantity=1)],
            "seller request",
            self.key(),
        )
        self.assertEqual(self.product()["reserved"], 4)
        self.assertEqual(
            self.store.reconciliation_report("s1")["cancel_requested_count"], 1
        )
        order = self.store.get_order("s1", "partial")
        self.raises("CANCELLATION_PENDING", self.seller_action, order, "accept")
        self.raises(
            "CANCEL_QUANTITY_EXCEEDED",
            self.store.request_item_cancel,
            "s1",
            "partial",
            "too-many",
            order["revision"],
            [CancelLine(catalog_id="pot", quantity=4)],
            "fixture",
            self.key(),
        )
        self.raises(
            "NOT_FOUND_OR_NOT_AUTHORIZED",
            self.store.resolve_item_cancel,
            "s1",
            "p2",
            "partial",
            "first",
            case["revision"],
            True,
            "fixture",
            self.key(),
        )
        rejected = self.store.resolve_item_cancel(
            "s1",
            "p1",
            "partial",
            "first",
            case["revision"],
            False,
            "fixture",
            self.key(),
        )
        self.assertEqual(rejected["state"], "REJECTED")
        self.assertEqual(self.product()["reserved"], 4)
        order = self.seller_action(self.store.get_order("s1", "partial"), "accept")
        order = self.seller_action(order, "pack")
        case = self.store.request_item_cancel(
            "s1",
            "partial",
            "buyer",
            order["revision"],
            [CancelLine(catalog_id="pot", quantity=2)],
            "partner recorded buyer request",
            self.key(),
            partner="p1",
        )
        order = self.store.get_order("s1", "partial")
        self.raises("ITEM_CANCELLATION_PENDING", self.partner_event, order, "handoff")
        key = self.key()
        done = self.store.resolve_item_cancel(
            "s1", "p1", "partial", "buyer", case["revision"], True, "confirmed", key
        )
        self.assertEqual(done["state"], "CONFIRMED")
        self.assertEqual(self.product()["reserved"], 2)
        self.assertEqual(self.product()["on_hand"], 6)
        self.assertEqual(
            self.store.resolve_item_cancel(
                "s1", "p1", "partial", "buyer", case["revision"], True, "confirmed", key
            ),
            done,
        )
        self.assertEqual(self.product()["reserved"], 2)
        order = self.store.get_order("s1", "partial")
        self.assertEqual(order["lines"][0]["quantity"], 4)
        self.assertEqual(order["lines"][0]["active_quantity"], 2)
        self.assertEqual(order["merchandise_total_paise"], 60100)
        self.assertEqual(
            self.store.reconciliation_report("s1")["reservation_mismatch_count"], 0
        )
        order = self.partner_event(order, "handoff")
        self.assertEqual(self.product()["on_hand"], 4)
        self.assertEqual(self.product()["reserved"], 0)
        order = self.partner_event(order, "deliver")
        self.raises(
            "RETURN_QUANTITY_EXCEEDED",
            self.store.request_item_return,
            "s1",
            "p1",
            "partial",
            "too-many-return",
            order["revision"],
            [ReturnLine(catalog_id="pot", quantity=3)],
            "fixture",
            self.key(),
        )
        self.store.request_item_return(
            "s1",
            "p1",
            "partial",
            "valid-return",
            order["revision"],
            [ReturnLine(catalog_id="pot", quantity=2)],
            "fixture",
            self.key(),
        )
        self.assertEqual(
            self.store.get_order("s1", "partial")["return_summary"]["eligible_units"], 2
        )
        self.assertEqual(self.store.list_earnings("s1"), [])

    def test_whole_cancel_after_partial_confirmation_releases_remaining_not_all(self):
        self.visible(stock=5)
        order = self.reserve("mixed-cancel", 3)
        case = self.store.request_item_cancel(
            "s1",
            "mixed-cancel",
            "one",
            order["revision"],
            [CancelLine(catalog_id="pot", quantity=1)],
            "fixture",
            self.key(),
        )
        self.store.resolve_item_cancel(
            "s1",
            "p1",
            "mixed-cancel",
            "one",
            case["revision"],
            True,
            "confirmed",
            self.key(),
        )
        order = self.store.get_order("s1", "mixed-cancel")
        self.assertEqual(self.product()["reserved"], 2)
        order = self.seller_action(order, "request_cancel", "whole remaining")
        order = self.partner_event(order, "cancel", reason="confirmed")
        self.assertEqual(order["state"], "CANCELLED")
        self.assertEqual(order["cancellation_summary"]["active_units"], 0)
        self.assertEqual(self.product()["reserved"], 0)
        self.assertEqual(self.product()["on_hand"], 5)

    def test_all_cancelled_by_item_case_and_migration_preserves_v2_return_tables(self):
        self.visible(stock=5)
        order = self.reserve("all-cancel", 2)
        case = self.store.request_item_cancel(
            "s1",
            "all-cancel",
            "all",
            order["revision"],
            [CancelLine(catalog_id="pot", quantity=2)],
            "fixture",
            self.key(),
        )
        self.store.resolve_item_cancel(
            "s1",
            "p1",
            "all-cancel",
            "all",
            case["revision"],
            True,
            "confirmed",
            self.key(),
        )
        self.assertEqual(self.store.get_order("s1", "all-cancel")["state"], "CANCELLED")
        self.assertEqual(self.product()["reserved"], 0)

    def test_v2_migration_preserves_existing_return_case(self):
        order = self.delivered_order()
        case = self.store.request_item_return(
            "s1",
            "p1",
            order["order_id"],
            "r1",
            order["revision"],
            [ReturnLine(catalog_id="pot", quantity=1)],
            "fixture",
            self.key(),
        )
        with sqlite3.connect(self.path) as db:
            db.execute("DROP TABLE commerce_cancel_lines")
            db.execute("DROP TABLE commerce_cancel_cases")
            db.execute("DROP TABLE commerce_metadata")
            db.execute(
                "CREATE TABLE commerce_metadata(schema_version INTEGER NOT NULL CHECK(schema_version=2))"
            )
            db.execute("INSERT INTO commerce_metadata VALUES (2)")
        self.store = CommerceStore(self.path, {"s1": "p1", "s2": "p2"})
        self.assertEqual(self.store.list_return_cases("s1", order["order_id"]), [case])
        with sqlite3.connect(self.path) as db:
            self.assertEqual(
                db.execute("SELECT schema_version FROM commerce_metadata").fetchone()[
                    0
                ],
                3,
            )

    def test_version_one_migrates_without_losing_existing_order_or_stock(self):
        order = self.delivered_order()
        before = self.product()
        with sqlite3.connect(self.path) as db:
            db.execute("DROP TABLE commerce_cancel_lines")
            db.execute("DROP TABLE commerce_cancel_cases")
            db.execute("DROP TABLE commerce_return_lines")
            db.execute("DROP TABLE commerce_return_cases")
            db.execute("DROP TABLE commerce_metadata")
            db.execute(
                "CREATE TABLE commerce_metadata(schema_version INTEGER NOT NULL CHECK(schema_version=1))"
            )
            db.execute("INSERT INTO commerce_metadata VALUES (1)")
        self.store = CommerceStore(self.path, {"s1": "p1", "s2": "p2"})
        self.assertEqual(self.product(), before)
        self.assertEqual(self.store.list_orders("s1"), [order])
        self.assertEqual(self.store.list_return_cases("s1", order["order_id"]), [])
        with sqlite3.connect(self.path) as db:
            self.assertEqual(
                db.execute("SELECT schema_version FROM commerce_metadata").fetchone()[
                    0
                ],
                3,
            )

    def test_unknown_schema_requires_explicit_migration(self):
        other = Path(self.directory.name) / "old.sqlite"
        with sqlite3.connect(other) as db:
            db.execute("CREATE TABLE commerce_products (legacy TEXT)")
            db.execute("INSERT INTO commerce_products VALUES ('untouched')")
        self.raises(
            "COMMERCE_SCHEMA_MIGRATION_REQUIRED", CommerceStore, other, {"s1": "p1"}
        )
        with sqlite3.connect(other) as db:
            self.assertEqual(
                db.execute("SELECT legacy FROM commerce_products").fetchone()[0],
                "untouched",
            )
        legacy = Path(self.directory.name) / "legacy.sqlite"
        with sqlite3.connect(legacy) as db:
            db.execute("CREATE TABLE sellers (seller_id TEXT)")
        self.raises(
            "COMMERCE_DEDICATED_DATABASE_REQUIRED", CommerceStore, legacy, {"s1": "p1"}
        )

    def test_scope_restart_and_ack(self):
        self.visible(seller="s1", partner="p1")
        self.visible(seller="s2", partner="p2")
        self.reserve()
        events = self.store.pending_events("s1", "p1")
        self.assertTrue(any(event["kind"] == "INVENTORY" for event in events))
        self.raises(
            "NOT_FOUND_OR_NOT_AUTHORIZED", self.store.pending_events, "s1", "p2"
        )
        self.assertEqual(self.store.list_orders("s2"), [])
        self.assertEqual(self.product(seller="s2")["reserved"], 0)
        self.store = CommerceStore(self.path, {"s1": "p1", "s2": "p2"})
        self.assertEqual(self.product()["reserved"], 2)
        self.assertEqual(len(self.store.list_orders("s1")), 1)
        self.assertEqual(self.store.pending_events("s1", "p1"), events)
        inventory = next(event for event in events if event["kind"] == "INVENTORY")
        ack = self.store.acknowledge_event("s1", "p1", inventory["event_id"], "ack")
        self.assertEqual(ack["state"], "ACKNOWLEDGED")
        self.assertEqual(
            self.store.acknowledge_event("s1", "p1", inventory["event_id"], "ack"), ack
        )
        self.raises(
            "PARTNER_REASSIGNMENT_REQUIRED", CommerceStore, self.path, {"s1": "other"}
        )


class ApiTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        store = CommerceStore(
            Path(self.directory.name) / "http.sqlite", {"s1": "p1", "s2": "p2"}
        )
        self.store = store

        # These are deliberately test-only auth resolvers, not production auth.
        def seller_auth(x_fixture: str = Header(default="")):
            if x_fixture not in ("s1", "s2"):
                raise HTTPException(401)
            return SellerIdentity(x_fixture)

        def partner_auth(x_fixture: str = Header(default="")):
            if x_fixture not in ("p1", "p2"):
                raise HTTPException(401)
            return PartnerIdentity(x_fixture)

        def resolve(seller, session, revision):
            if (seller, session, revision) != ("s1", "session-fixture", 3):
                raise CommerceError("RECEIPT_NOT_AUTHORIZED", 404)
            return receipt()

        def resolve_image(seller, session, revision, ref, receipt_hash):
            if (seller, session, revision, ref) != (
                "s1",
                "session-fixture",
                3,
                "/private/fixture/prepared.png",
            ):
                raise CommerceError("ASSET_NOT_FOUND", 404)
            return prepared_png()

        app = FastAPI()
        app.include_router(
            commerce_router(store, seller_auth, partner_auth, resolve, resolve_image)
        )
        self.client = TestClient(app)
        self.addCleanup(self.client.close)
        self.prefix = "/api/v2/commerce"

    def test_partner_read_routes_reject_unassigned_partner_and_seller_token(self):
        p = self.send(
            "/catalogue/import",
            {"session_id": "session-fixture", "session_revision": 3},
            "s1",
            "import-read",
        )
        base = "/partners/s1"
        self.assertEqual(self.get(base + "/catalogue", "p1")["records"], [])
        self.get(base + "/catalogue/pot", "p1", 404)
        p = self.send(
            "/catalogue/pot/prepare-media",
            {"expected_revision": p["revision"]},
            "s1",
            "media-read",
        )
        intent = self.send(
            "/catalogue/pot/visibility",
            {"expected_revision": p["revision"], "visible": True},
            "s1",
            "queue-read",
        )
        current = self.get(base + "/catalogue/pot", "p1")
        self.assertEqual(current["status"], "SUBMISSION_PENDING")
        self.assertNotIn("receipt_hash", current)
        self.assertEqual(
            self.get(base + "/catalogue?limit=1", "p1")["records"], [current]
        )
        self.get(base + "/catalogue?limit=101", "p1", 422)
        self.get(base + "/catalogue", "p2", 404)
        self.get(base + "/catalogue", "s1", 401)
        self.send(
            base + "/catalogue/pot/visibility-result",
            {
                "event_id": intent["event_id"],
                "visible": True,
                "outcome": "VISIBLE",
                "external_id": "ext-pot",
            },
            "p1",
            "visible-read",
        )
        order = self.send(
            base + "/orders/reserve",
            {
                "order_id": "order-read",
                "lines": [
                    {"catalog_id": "pot", "quantity": 1, "unit_price_paise": 15025}
                ],
            },
            "p1",
            "order-read",
        )
        self.assertEqual(self.get(base + "/orders/order-read", "p1"), order)
        self.assertEqual(self.get(base + "/orders", "p1")["records"], [order])
        self.assertEqual(self.get(base + "/orders/order-read/statements", "p1"), [])
        self.get(base + "/orders/order-read", "p2", 404)
        self.get(base + "/orders/order-read/statements", "p2", 404)

    def test_price_route_requires_true_boolean_and_seller_scope(self):
        p = self.send(
            "/catalogue/import",
            {"session_id": "session-fixture", "session_revision": 3},
            "s1",
            "import-price",
        )
        body = {
            "expected_revision": p["revision"],
            "price_paise": 15500,
            "confirmed": True,
        }
        for idx, raw in enumerate((False, 1, "true", None)):
            self.send(
                "/catalogue/pot/price",
                {**body, "confirmed": raw},
                "s1",
                f"bad-confirm-{idx}",
                422,
            )
        self.send("/catalogue/pot/price", body, "s2", "foreign-price", 404)
        self.send(
            "/catalogue/pot/price",
            {**body, "price_paise": True},
            "s1",
            "bad-price",
            422,
        )
        result = self.send("/catalogue/pot/price", body, "s1", "new-price")
        self.assertEqual(result["unit_price_paise"], 15500)
        self.assertTrue(result["price_differs_from_original"])

    def send(self, path, body, actor, key, expected_status=200):
        response = self.client.post(
            self.prefix + path,
            headers={"X-Fixture": actor, "Idempotency-Key": key},
            json=body,
        )
        self.assertEqual(response.status_code, expected_status, response.text)
        return response.json()

    def get(self, path, actor, status=200):
        response = self.client.get(self.prefix + path, headers={"X-Fixture": actor})
        self.assertEqual(response.status_code, status, response.text)
        return response.json()

    def test_api_full_stakeholder_flow(self):
        self.get("/catalogue", "", 401)
        self.send(
            "/catalogue/import",
            {"session_id": "session-fixture", "session_revision": 3, "seller_id": "s1"},
            "s2",
            "forged",
            422,
        )
        self.send(
            "/catalogue/import",
            {"session_id": "session-fixture", "session_revision": 3},
            "s2",
            "unauth-receipt",
            404,
        )
        p = self.send(
            "/catalogue/import",
            {"session_id": "session-fixture", "session_revision": 3},
            "s1",
            "import",
        )
        self.assertEqual(self.get("/catalogue", "s2"), [])
        self.assertEqual(p["status"], "LOCAL_APPROVED")
        p = self.send(
            "/catalogue/pot/prepare-media",
            {"expected_revision": p["revision"]},
            "s1",
            "media",
        )
        asset = p["prepared_asset"]["asset_id"]
        self.get(f"/partners/s1/assets/{asset}", "p1", 404)
        q = self.send(
            "/catalogue/pot/visibility",
            {"expected_revision": p["revision"], "visible": True},
            "s1",
            "pub",
        )
        image = self.client.get(
            self.prefix + f"/partners/s1/assets/{asset}", headers={"X-Fixture": "p1"}
        )
        self.assertEqual(image.status_code, 200)
        self.assertEqual(image.content, prepared_png())
        self.assertEqual(image.headers["content-type"], "image/png")
        self.get(f"/partners/s1/assets/{asset}", "p2", 404)
        self.get("/partners/s1/events", "p2", 404)
        events = self.get("/partners/s1/events", "p1")
        self.assertEqual(events[0]["event_id"], q["event_id"])
        self.send(
            "/partners/s1/catalogue/pot/visibility-result",
            {
                "event_id": q["event_id"],
                "visible": True,
                "outcome": "VISIBLE",
                "external_id": "external-pot",
            },
            "p1",
            "pub-result",
        )
        o = self.send(
            "/partners/s1/orders/reserve",
            {
                "order_id": "order",
                "lines": [
                    {"catalog_id": "pot", "quantity": 2, "unit_price_paise": 15025}
                ],
            },
            "p1",
            "reserve",
        )
        self.assertEqual(o["state"], "RESERVED")
        self.send(
            "/orders/order/action",
            {"expected_revision": o["revision"], "action": "accept"},
            "s2",
            "hijack",
            404,
        )
        o = self.send(
            "/orders/order/action",
            {"expected_revision": o["revision"], "action": "accept"},
            "s1",
            "accept",
        )
        o = self.send(
            "/orders/order/action",
            {"expected_revision": o["revision"], "action": "pack"},
            "s1",
            "pack",
        )
        for event in ("handoff", "deliver"):
            o = self.send(
                "/partners/s1/orders/order/event",
                {"expected_revision": o["revision"], "event": event},
                "p1",
                event,
            )
        self.assertEqual(o["state"], "DELIVERED")
        self.assertEqual(self.get("/catalogue", "s1")[0]["available"], 3)
        self.assertEqual(self.get("/orders", "s1")[0]["merchandise_total_paise"], 30050)
        self.assertEqual(self.get("/orders", "s2"), [])
        self.assertNotIn("payment_status", o)
        self.assertNotIn("settled_amount", o)
        self.assertEqual(self.get("/earnings", "s1"), [])
        statement = self.send(
            "/partners/s1/orders/order/statement",
            {
                "statement_ref": "statement-fixture",
                "expected_statement_revision": 0,
                "lines": [
                    {
                        "reference": "gross",
                        "kind": "MERCHANDISE",
                        "amount_paise": 30050,
                    },
                    {"reference": "fee", "kind": "FEE", "amount_paise": -1050},
                ],
                "reported_payout_paise": 29000,
                "payout_ref": "fixture-payout",
            },
            "p1",
            "statement",
        )
        self.assertEqual(statement["status"], "PARTNER_REPORTED_MATCH")
        self.assertEqual(self.get("/earnings", "s1"), [statement])
        self.assertEqual(self.get("/earnings", "s2"), [])
        self.get("/orders/order/statements", "s2", 404)
        self.send(
            "/partners/s1/orders/order/event",
            {
                "expected_revision": o["revision"],
                "event": "return_request",
                "reason": "legacy",
            },
            "p1",
            "legacy-return",
            409,
        )
        case = self.send(
            "/partners/s1/orders/order/returns",
            {
                "case_id": "return1",
                "expected_order_revision": o["revision"],
                "reason": "fixture",
                "lines": [{"catalog_id": "pot", "quantity": 1}],
            },
            "p1",
            "request-item-return",
        )
        self.get("/orders/order/returns", "s2", 404)
        self.assertEqual(self.get("/partners/s1/orders/order/returns", "p1"), [case])
        self.get("/partners/s1/orders/order/returns", "p2", 404)
        case = self.send(
            "/partners/s1/orders/order/returns/return1/event",
            {"expected_revision": case["revision"], "event": "received"},
            "p1",
            "receive-return",
        )
        case = self.send(
            "/orders/order/returns/return1/inspect",
            {
                "expected_revision": case["revision"],
                "lines": [{"catalog_id": "pot", "sellable_quantity": 1}],
            },
            "s1",
            "inspect-return",
        )
        self.assertEqual(self.get("/catalogue", "s1")[0]["available"], 3)
        case = self.send(
            "/partners/s1/orders/order/returns/return1/event",
            {"expected_revision": case["revision"], "event": "complete"},
            "p1",
            "complete-return",
        )
        self.assertEqual(case["state"], "COMPLETED")
        self.assertEqual(self.get("/catalogue", "s1")[0]["available"], 4)
        self.assertTrue(self.get("/earnings", "s1")[0]["order_changed_since_report"])

    def test_authenticated_item_cancel_request_and_partner_resolution_http(self):
        p = self.store.import_receipt(
            "s1", receipt(), "pc-import", session_id="pc-session"
        )
        p = self.store.stage_prepared_media(
            "s1", "pot", p["revision"], p["receipt_hash"], prepared_png(), "pc-stage"
        )
        event = self.store.request_visibility(
            "s1", "pot", p["revision"], True, "pc-publish"
        )
        self.store.visibility_result(
            "s1",
            "p1",
            "pot",
            event["event_id"],
            True,
            "VISIBLE",
            "pc-ext",
            "pc-visible",
        )
        order = self.store.reserve_order(
            "s1", "p1", "part", [line(quantity=3)], "pc-reserve"
        )
        request = {
            "case_id": "case1",
            "expected_order_revision": order["revision"],
            "reason": "Fixture",
            "lines": [{"catalog_id": "pot", "quantity": 1}],
        }
        self.send("/orders/part/cancellations", request, "s2", "pc-forged", 404)
        case = self.send("/orders/part/cancellations", request, "s1", "pc-intent")
        self.assertEqual(case["state"], "REQUESTED")
        self.assertEqual(self.get("/catalogue", "s1")[0]["reserved"], 3)
        self.assertEqual(
            self.get("/partners/s1/orders/part/cancellations", "p1"), [case]
        )
        self.get("/partners/s1/orders/part/cancellations", "p2", 404)
        self.send(
            "/partners/s1/orders/part/cancellations/case1/resolve",
            {
                "expected_revision": case["revision"],
                "confirmed": True,
                "reason": "Fixture",
            },
            "p1",
            "pc-confirm",
        )
        self.assertEqual(self.get("/catalogue", "s1")[0]["reserved"], 2)
        order = self.get("/orders/part", "s1")
        self.assertEqual(order["lines"][0]["active_quantity"], 2)
        self.get("/orders/part", "s2", 404)

    def test_strict_input_and_required_key(self):
        self.send(
            "/catalogue/import",
            {"session_id": "session-fixture", "session_revision": "3"},
            "s1",
            "numeric-string",
            422,
        )
        response = self.client.post(
            self.prefix + "/catalogue/import",
            headers={"X-Fixture": "s1"},
            json={"session_id": "session-fixture", "session_revision": 3},
        )
        self.assertEqual(response.status_code, 422)
        self.send(
            "/partners/s1/orders/reserve",
            {
                "order_id": "bad",
                "lines": [
                    {"catalog_id": "pot", "quantity": True, "unit_price_paise": 15025}
                ],
            },
            "p1",
            "bool",
            422,
        )
        self.send(
            "/catalogue/import",
            {"session_id": "session-fixture", "session_revision": 3},
            "",
            "no-auth",
            401,
        )


if __name__ == "__main__":
    unittest.main()
