# Approved product details and price review

## Why these changes

The product list mixed drafts and approved records, then opened both in the same AI review route. The new approved-product detail screen consumes the saved, revision-bound local snapshot directly. It makes no request, no remote authentication call, and does not reopen the seller's original story or recording in review mode. A prior approved record without the new prepared-image cache shows its original photos and explains the missing prepared photo. New approvals cache the actual checked image at up to 400 pixels. Original photos and seller evidence remain unchanged.

The existing form treated product type as free text and had an incorrect retail group label. The current server supplies the available product-group and product-type choices; changing group resets type and the seller must choose a compatible value. The legacy group labels remain only for older-server compatibility. The official ONDC test bench lists RET17 as Toys & Games, not Agriculture. The pilot's curated product-type list is not a claim of complete ONDC conformance.

A clear suggested sale price from the story pre-fills the review field without confirming it. Confirmation is a separate explicit action and sends the current field value along with stock; the seller may change it. No price or stock is assumed. Local validation rejects malformed amounts, fractional quantity, and non-positive price/quantity. The server remains the authoritative approval gate.

## Sources

- [Flutter: send data to a new screen](https://docs.flutter.dev/cookbook/navigation/passing-data): a dedicated detail route accepts the selected item's data.
- [Flutter: form validation](https://docs.flutter.dev/cookbook/forms/validation): explicit validation and submit action.
- [ONDC Pramaan integration test bench](https://pramaan.ondc.org/): retail domain labels.

## Server approval versus phone persistence (31 Dec 2026)

An approved server receipt and a durable phone copy are separate outcomes. If the
device write fails, the UI must not mark the shared draft as approved or offer
Done. It shows that the server approved the product, but the phone has not saved
its copy. Retry uses the existing receipt locally rather than sending another
approval request. The pending draft remains resumable; the view temporarily
prevents navigation while the receipt is being committed to avoid competing
writes. No new network endpoint or GPU model is required.

## Test scope

Widget tests use mocked API replies and real local persistence: price suggestion remains unconfirmed until explicit submit; changing group requires compatible type; opening approved connected snapshots (including older ones with expired endpoints) shows only their saved details; unfinished drafts still resume. Unit tests verify bounded preview persistence and invalidation on edits. These are not physical-device or GPU model-accuracy tests. No ONDC publication or approved-product editing route is implemented.

### Verification of receipt-persistence change

On Flutter 3.50.4 / Dart 3.14.4, the injected storage-failure regression failed
against the original e65d6ba implementation (expected unapproved, actual
approved) and passed against the candidate. The complete connected listing
suite passed 6/6; all 117 Flutter tests passed and the analyzer reported no
issues. The revised assertion order was then independently re-run against both
versions. Flutter pub get resolved test_api 0.7.14 and listen 1.0.1 for this SDK;
the candidate does not include dependency changes. The test uses a mocked
server and injected device-store exception, not a real storage-full Android
device; durable device storage and live GPU behavior remain release gates.
