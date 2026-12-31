# Merchant recovery drill (offline)
The merchant API stores commerce (incl. approved asset bytes, order and stock
state, idempotency records and outbox), local support, and media authorization
attempts in three separate SQLite databases. Do **not** copy just the SQLite
main file: committed WAL pages may be missing. See the [SQLite backup API](https://www.sqlite.org/backup.html)
and [WAL guide](https://www.sqlite.org/wal.html).

## Before the backup
* On an operator-controlled, encrypted persistent volume, stop ingress and
  drain all merchant hosts, workers and partner event processors. Record the
  cutoff timestamp and independently record the partner's last acknowledged
  event/reconciliation cursor. Three SQLite snapshots are **not** a distributed
  transaction; the `--writers-stopped` switch is an operator assertion, not a
  distributed lock or proof.
* Confirm all three database files exist. Do not include issuer keys, token
  configuration, raw photos/audio, seller identity documents or private AI
  evidence here. Provision separate restricted backups of worker evidence and
  required secret/configuration material under the owner's approved process.
* Use an isolated encrypted destination; the command creates a private new
  directory and private files but does not itself encrypt or authenticate them.
  Do not upload snapshots to GitHub, shared Drive or public artifacts.

## Commands
From the backend directory, with the matching release:
```sh
python scripts/merchant_recovery.py backup /secure/merchant.sqlite /secure/snapshot-01 --writers-stopped
python scripts/merchant_recovery.py verify /secure/snapshot-01
python scripts/merchant_recovery.py restore /secure/snapshot-01 /secure/recovery-drill-01
```
The snapshot contains only the three database files and an integrity manifest.
Manifest hashes protect against accidental corruption; keep trusted digests and
encrypted backup copies separately. Do not trust an attacker-provided bundle.
Checks include SQLite integrity/foreign keys, exact schema, receipt import
ledger consistency (not recreating the original AI signature from normalized
receipt fields), prepared image digest, seller enrollment and support references.
A directory must be new; the script will never replace an existing database.
No outbound requests or tokens are needed.

## Recovery gate
1. Restore into an **isolated new path**, keep old source unchanged, verify the
   matching release and operator identity/partner configuration separately.
2. Start the matching merchant host only in an isolated test environment with
   no external partner adapter or production credentials. Verify tenant
   isolation, sample product/asset/receipt, selected stock/reservations,
   cancellation/return/settlement state, support and intake audit. Compare
   partner-side inventory/orders, outstanding outbox events and settlements
   against the actual partner records before any network reactivation.
3. An older snapshot may replay already-executed external commands. No
   automatic dispatch after disaster recovery; unresolved event/settlement
   conflicts require manual partner reconciliation and explicit cutover approval.
4. Record measured recovery duration and data-loss interval (RTO/RPO) on an
   approved realistic-volume drill. Agree backup cadence, retention, encryption,
   restoration authorization, erasure propagation and offsite copy policy with
   the operator. The synthetic tests do not establish production RPO/RTO.
5. Keep the original environment available until the cutover is independently
   validated. This CLI has no destructive restore or live deployment step.

Private AI evidence/session backups, actual identity configuration, partner
reconciliation and production recovery exercises are separate release gates.

The admission-capacity addition uses offline bundle format v2 (commerce schema
remains v3). It includes the transient admission counter table in the intake
ledger; older v1 snapshots require the matching prior release to verify/restore,
then an explicitly tested forward host migration. Do not silently interpret
an old manifest as a new complete backup.
