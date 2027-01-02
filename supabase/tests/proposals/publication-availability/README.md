# Publication availability reconciliation — isolated proposal only

**Not a production migration. Do not apply this patch to an already-applied
migration or a hosted/staging database.** This proposal changes no live
runtime, grant, route, schema, or existing migration in the branch.
Baseline: `cbc093f147b0f9f7627a8bc66052bcab1245c5d7`.

## Reproduced local business gap

Direct seller stock/price edits are blocked during publication pending or
accepted, but cancellation and inspected sellable return of an existing
order may increase available stock while the item is re-publishing.
The existing stock_changed helper emits INVENTORY only when status is
VISIBLE or UNLIST_PENDING. PUBLISH contains the available count at intent
creation; partner VISIBLE result changes local status, not inventory facts.
Consequently the local current stock/quote is correct, but a publication
snapshot can be stale and no current INVENTORY correction is queued.

The isolated patch checks original pending PUBLISH payload available against
the resulting authoritative product projection on first VISIBLE result. If
different, it invokes the existing stock_changed function in the same
transaction, which queues its existing revisioned INVENTORY snapshot
(available, revision, external_id). No new event type, no changed order
state or amount, no extra event on ACCEPTED/REJECTED, no event for unchanged
availability, no duplicate on exact replay. This is a **local correction
intent**, not proof a real network participant ingested or published it.

## Measured evidence

All fourteen baseline migration blobs verified byte-for-byte from the
specified commit; local PGlite 0.6.4 / Node 24.24.0. Synthetic fixture with
existing business RPCs only, no hosted accounts, real records or transactions.
Frozen case file SHA256
`a0a83a48ae813ddd5d279f7d2a9f2296d313c13cb8a7f605c1a7982e75053525`.
Baseline 6/9 (21.982s): all 3 failures expected one correction but saw zero
after cancellation during pending/accepted republish and inspected sellable
return. Development 4/5 and fresh 2/4. The first isolated attempt changed
the earlier 006 definition, but the 011 migration replaces the function;
all three misses were unchanged. Restore 006 byte-identical and apply
the seven-line business-only proof to the effective 011 definition instead.
No frozen case edits. Isolated corrected fixture 9/9 (24.863s), dev 5/5,
fresh 4/4. Exact replay and new-key duplicate, unchanged available handover,
rejected publication, older inventory ack, old publication rejection replay,
direct edit block and quote-price preservation verified. Further prior
item-removal scenarios 9/9 (21.579s); three selected existing stock, item
cancellation, damaged-return tests 3/3 (9.228s). No full suite, native
concurrent transaction, device, partner, ONDC or production results.

## Reproduce only in a disposable local checkout

1. Check out the exact baseline in a disposable local copy with the already
   installed, pinned test dependencies from its lockfile. Read-only source
   and synthetic test database only.
2. Copy the bytes of `frozen-business-cases.mjs.txt` from this proposal to
   the disposable copy's `supabase/tests/isolated_publication_revisions.mjs`.
   Verify the SHA above; run from the disposable copy with
   `node --test supabase/tests/isolated_publication_revisions.mjs`.
   Expect 6/9 on unchanged baseline, with three missing-correction cases.
3. For isolated PGlite proof only, apply `effective-business-function.patch`
   to that disposable copy (never the actual applied migration history).
   Rerun the identical frozen test. Expect 9/9. No hosted CLI or deployment.
4. A real migration must be a separately reviewed new migration, generated
   with the installed project's Supabase CLI, preserving prior migrations
   byte-for-byte. Verify actual partner supports receipt/revisioned inventory
   reconciliation and duplicate/out-of-order handling, check native
   PostgreSQL concurrent transition/retry behavior, validate existing
   migration/runtime paths and regression suite, and obtain deployment
   authorization before any hosted change.

Neither the patch artifact nor the frozen .txt test is automatically
executed or deployed by the existing project workflow.
