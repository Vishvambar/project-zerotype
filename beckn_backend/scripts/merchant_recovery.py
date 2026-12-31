"""Operator-only, offline merchant backup and restore drill.

No network, no secret/key files, no in-place restoration. Use an encrypted
operator-controlled filesystem; mode 0700/0600 is not encryption. Stop *all*
merchant and partner writers before a backup of the three related databases.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import sqlite3
from contextlib import closing
from datetime import UTC, datetime
from pathlib import Path

NAMES = (
    "merchant.sqlite",
    "merchant.sqlite.support.sqlite",
    "merchant.sqlite.intake-audit.sqlite",
)
MANIFEST = "manifest.json"
SCHEMA_VERSION = 3


def _files(base: Path) -> tuple[Path, ...]:
    return (
        base,
        Path(str(base) + ".support.sqlite"),
        Path(str(base) + ".intake-audit.sqlite"),
    )


def _regular(path: Path) -> None:
    if path.is_symlink() or not path.is_file():
        raise ValueError("Missing or nonregular required file")


def _hash(path: Path) -> str:
    _regular(path)
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def _read(path: Path) -> sqlite3.Connection:
    _regular(path)
    conn = sqlite3.connect(path.absolute().as_uri() + "?mode=ro", uri=True, timeout=5)
    conn.execute("PRAGMA query_only=ON")
    conn.execute("PRAGMA trusted_schema=OFF")
    return conn


def _sync(path: Path) -> None:
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def _check_db(conn: sqlite3.Connection, tables: set[str]) -> None:
    actual = {
        r[0]
        for r in conn.execute(
            "SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%'"
        )
    }
    if actual != tables:
        raise ValueError("Unexpected database schema")
    if conn.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
        raise ValueError("SQLite integrity check failed")
    if conn.execute("PRAGMA foreign_key_check").fetchone() is not None:
        raise ValueError("SQLite foreign key check failed")


def _validate(paths: tuple[Path, ...]) -> None:
    """Check file shape, media evidence and relationships across local ledgers."""
    with (
        closing(_read(paths[0])) as merchant,
        closing(_read(paths[1])) as support,
        closing(_read(paths[2])) as intake,
    ):
        _check_db(
            merchant,
            {
                "commerce_metadata",
                "commerce_enrollments",
                "commerce_products",
                "commerce_assets",
                "commerce_orders",
                "commerce_order_lines",
                "commerce_commands",
                "commerce_outbox",
                "commerce_statements",
                "commerce_return_cases",
                "commerce_return_lines",
                "commerce_cancel_cases",
                "commerce_cancel_lines",
            },
        )
        _check_db(support, {"support_cases", "support_actions", "support_commands"})
        _check_db(intake, {"intake_authorizations", "ai_admission_attempts"})
        if merchant.execute(
            "SELECT schema_version FROM commerce_metadata"
        ).fetchall() != [(SCHEMA_VERSION,)]:
            raise ValueError("Unsupported commerce schema; use matching release")
        enrollments = dict(
            merchant.execute("SELECT seller_id,partner_id FROM commerce_enrollments")
        )
        # The receipt hash identifies the original signed response, while
        # receipt_json intentionally keeps a normalized subset of that response.
        # Match the original digest to the immutable import command, not to the
        # normalized JSON bytes. This is local consistency, not signature proof.
        imported = set()
        for seller, operation, fingerprint in merchant.execute(
            "SELECT seller_id,operation_json,fingerprint FROM commerce_commands"
        ):
            if hashlib.sha256(operation.encode()).hexdigest() != fingerprint:
                raise ValueError("Commerce command fingerprint mismatch")
            payload = json.loads(operation)
            if payload.get("op") == "import":
                imported.add((seller, payload.get("session_id"), payload.get("digest")))
        for (
            seller,
            partner,
            catalog,
            session,
            revision,
            draft,
            receipt,
            expected,
        ) in merchant.execute(
            "SELECT seller_id,partner_id,catalog_id,source_session_id,source_revision,draft_version,receipt_json,receipt_hash FROM commerce_products"
        ):
            approved = json.loads(receipt)
            if (
                enrollments.get(seller) != partner
                or (seller, session, expected) not in imported
                or approved.get("seller_id") != seller
                or approved.get("catalog_id") != catalog
                or approved.get("session_revision") != revision
                or approved.get("draft_version") != draft
            ):
                raise ValueError("Catalogue scope or receipt consistency mismatch")
        for data, expected, asset_receipt, product_receipt in merchant.execute(
            "SELECT a.data,a.sha256,a.receipt_hash,p.receipt_hash FROM commerce_assets a "
            "JOIN commerce_products p ON a.seller_id=p.seller_id AND a.catalog_id=p.catalog_id"
        ):
            if (
                hashlib.sha256(data).hexdigest() != expected
                or asset_receipt != product_receipt
            ):
                raise ValueError("Prepared asset integrity mismatch")
        for seller, partner, order, product in support.execute(
            "SELECT seller_id,partner_id,order_id,catalog_id FROM support_cases"
        ):
            if enrollments.get(seller) != partner:
                raise ValueError("Support scope mismatch")
            if (
                order is not None
                and merchant.execute(
                    "SELECT 1 FROM commerce_orders WHERE seller_id=? AND order_id=?",
                    (seller, order),
                ).fetchone()
                is None
            ):
                raise ValueError("Support order reference missing")
            if (
                product is not None
                and merchant.execute(
                    "SELECT 1 FROM commerce_products WHERE seller_id=? AND catalog_id=?",
                    (seller, product),
                ).fetchone()
                is None
            ):
                raise ValueError("Support product reference missing")
        if any(
            seller not in enrollments
            for (seller,) in intake.execute(
                "SELECT seller_id FROM intake_authorizations UNION SELECT seller_id FROM ai_admission_attempts"
            )
        ):
            raise ValueError("Intake enrollment missing")


def _new_dir(path: Path) -> None:
    # No overwrite or symlink target; operator must choose a new name.
    path.mkdir(mode=0o700, exist_ok=False)
    if path.stat().st_mode & 0o077:
        raise ValueError("Destination must be private")


def _new_file(path: Path) -> None:
    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    os.close(fd)


def _snapshot(source: Path, destination: Path) -> None:
    _new_file(destination)
    # SQLite's backup API includes committed WAL pages; copying only the main
    # file is not a consistent backup. These are independent DB snapshots.
    with (
        closing(_read(source)) as src,
        closing(sqlite3.connect(destination, timeout=5)) as dst,
    ):
        src.backup(dst)
        # A self-contained snapshot has no sidecar WAL dependency.
        dst.execute("PRAGMA journal_mode=DELETE")
        dst.commit()
    _sync(destination)


def backup(base: Path, output: Path, *, writers_stopped: bool) -> dict:
    """Build a new private snapshot bundle; manifest is written last."""
    if not writers_stopped:
        raise ValueError("Stop and drain all merchant and partner writers first")
    inputs = _files(base)
    for file in inputs:
        _regular(file)
    _new_dir(output)
    try:
        targets = tuple(output / name for name in NAMES)
        for source, target in zip(inputs, targets, strict=True):
            _snapshot(source, target)
        _validate(targets)
        manifest = {
            "format": "baazarsetu-merchant-offline-v2",
            "schema_version": SCHEMA_VERSION,
            "created_at": datetime.now(UTC).isoformat(),
            "scope": "merchant-commerce-support-intake-only",
            "files": {
                name: {"bytes": path.stat().st_size, "sha256": _hash(path)}
                for name, path in zip(NAMES, targets, strict=True)
            },
        }
        mark = output / MANIFEST
        _new_file(mark)
        mark.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        _sync(mark)
        _sync(output)
        _sync(output.parent)
        return manifest
    except BaseException:
        # Only remove the new directory created by this invocation.
        shutil.rmtree(output)
        raise


def verify(bundle: Path) -> dict:
    """Detect incomplete/corrupt bundles; hashes do not authenticate an attacker."""
    if bundle.is_symlink() or not bundle.is_dir() or bundle.stat().st_mode & 0o077:
        raise ValueError("Bundle directory must be private and regular")
    if {p.name for p in bundle.iterdir()} != set(NAMES) | {MANIFEST}:
        raise ValueError("Incomplete or unexpected bundle files")
    marker = bundle / MANIFEST
    _regular(marker)
    if marker.stat().st_mode & 0o077 or marker.stat().st_size > 8192:
        raise ValueError("Invalid manifest")
    result = json.loads(marker.read_text(encoding="utf-8"))
    if (
        not isinstance(result, dict)
        or result.get("format") != "baazarsetu-merchant-offline-v2"
        or result.get("schema_version") != SCHEMA_VERSION
        or result.get("scope") != "merchant-commerce-support-intake-only"
        or not isinstance(result.get("files"), dict)
        or set(result["files"]) != set(NAMES)
    ):
        raise ValueError("Unsupported manifest")
    for name in NAMES:
        path = bundle / name
        _regular(path)
        if path.stat().st_mode & 0o077:
            raise ValueError("Snapshot file must be private")
        expected = result["files"][name]
        if expected != {"bytes": path.stat().st_size, "sha256": _hash(path)}:
            raise ValueError("Snapshot hash or byte count mismatch")
    _validate(tuple(bundle / name for name in NAMES))
    return result


def restore(bundle: Path, output: Path) -> Path:
    """Restore only into a new directory; never point live writers here yet."""
    manifest = verify(bundle)
    _new_dir(output)
    try:
        for name in NAMES:
            target = output / name
            _new_file(target)
            with (bundle / name).open("rb") as src, target.open("wb") as dst:
                shutil.copyfileobj(src, dst)
            _sync(target)
            expected = manifest["files"][name]
            if expected != {"bytes": target.stat().st_size, "sha256": _hash(target)}:
                raise ValueError("Restore copy mismatch")
        _validate(tuple(output / name for name in NAMES))
        _sync(output)
        _sync(output.parent)
        return output / NAMES[0]
    except BaseException:
        shutil.rmtree(output)
        raise


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subs = parser.add_subparsers(dest="command", required=True)
    create = subs.add_parser("backup")
    create.add_argument("database", type=Path)
    create.add_argument("output", type=Path)
    create.add_argument("--writers-stopped", action="store_true")
    check = subs.add_parser("verify")
    check.add_argument("bundle", type=Path)
    recovery = subs.add_parser("restore")
    recovery.add_argument("bundle", type=Path)
    recovery.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        if args.command == "backup":
            backup(args.database, args.output, writers_stopped=args.writers_stopped)
        elif args.command == "verify":
            verify(args.bundle)
        else:
            restore(args.bundle, args.output)
    except (OSError, ValueError, sqlite3.Error):
        # Never print paths, IDs, row data, or arbitrary parser content.
        print("Recovery operation rejected; inspect local inputs and runbook.")
        return 1
    print(
        "Verified merchant local recovery operation. Network and AI recovery not performed."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
