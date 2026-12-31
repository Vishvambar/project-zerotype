"""Authenticated artisan intake proxy. Never forwards phone credentials upstream."""

from __future__ import annotations

from pathlib import Path
from typing import Annotated, Any

from fastapi import APIRouter, Depends, HTTPException, Query, Request, Response
from pydantic import BaseModel, ConfigDict, Field
from starlette.concurrency import run_in_threadpool
from starlette.datastructures import UploadFile

from app.commerce import CommerceError
from app.intake_authorization import NOTICE_VERSION, WINDOW_SECONDS, IntakeAuthorization
from app.listing_gateway import ListingGateway
from app.routes.commerce_routes import SellerIdentity

FILE_LIMIT = 25 * 1024 * 1024
IMAGE_EXTS = {".jpg", ".jpeg", ".png", ".webp"}
VOICE_EXTS = {".wav", ".m4a", ".ogg", ".mp3"}


class Revision(BaseModel):
    """Mutations require the exact current session revision."""

    model_config = ConfigDict(extra="forbid", strict=True)
    expected_revision: Annotated[int, Field(ge=0)]


class Answers(Revision):
    """Seller answers only; identity is never in the body."""

    answers: dict[str, Any]


class Retry(Revision):
    """Retry the checkpoint or explicitly skip failed voice."""

    skip_voice: bool = False


class Approval(Revision):
    """Require explicit studio review if a prepared image exists."""

    studio_reviewed: bool = False


def _call(fn, *args):
    """Convert bounded domain failures to safe codes without provider detail."""
    try:
        return fn(*args)
    except CommerceError as exc:
        raise HTTPException(
            exc.status,
            exc.code,
            headers={"Retry-After": str(WINDOW_SECONDS)} if exc.status == 429 else None,
        ) from exc


def listing_router(
    gateway: ListingGateway, seller_auth, audit: IntakeAuthorization
) -> APIRouter:
    """Expose only typed seller-scoped listing operations on the public gateway."""
    router = APIRouter(prefix="/api/v2/listing-sessions", tags=["Artisan listing"])
    seller_dependency = Depends(seller_auth)

    @router.post("", status_code=202)
    async def create(request: Request, owner: SellerIdentity = seller_dependency):
        """Authenticate before parsing multipart; preserve exact original bytes."""
        if (
            not request.headers.get("Content-Type", "")
            .lower()
            .startswith("multipart/form-data;")
        ):
            raise HTTPException(415, "MULTIPART_REQUIRED")
        async with request.form(max_files=4, max_fields=4, max_part_size=8192) as form:
            if not set(form.keys()) <= {
                "session_id",
                "story_text",
                "language",
                "photos",
                "voice",
                "intake_notice",
            }:
                raise HTTPException(422, "UNKNOWN_INTAKE_FIELD")
            notice = form.getlist("intake_notice")
            if notice != [NOTICE_VERSION]:
                raise HTTPException(422, "INTAKE_NOTICE_REQUIRED")
            session = form.getlist("session_id")
            story = form.getlist("story_text")
            language = form.getlist("language")
            photos = form.getlist("photos")
            voice = form.getlist("voice")
            if (
                len(session) != 1
                or not isinstance(session[0], str)
                or len(story) > 1
                or (story and (not isinstance(story[0], str) or len(story[0]) > 2000))
                or len(language) > 1
                or (language and language[0] not in {"en", "hi", "mr"})
                or not 1 <= len(photos) <= 3
                or len(voice) > 1
            ):
                raise HTTPException(422, "INVALID_INTAKE")
            files = []
            for field, uploads, extensions in (
                ("photos", photos, IMAGE_EXTS),
                ("voice", voice, VOICE_EXTS),
            ):
                for upload in uploads:
                    if (
                        not isinstance(upload, UploadFile)
                        or not upload.filename
                        or upload.size is None
                        or not 1 <= upload.size <= FILE_LIMIT
                    ):
                        raise HTTPException(422, "INVALID_INTAKE_FILE")
                    suffix = Path(upload.filename).suffix.lower()
                    if suffix not in extensions:
                        raise HTTPException(422, "UNSUPPORTED_INTAKE_FILE")
                    await upload.seek(0)
                    files.append(
                        (
                            field,
                            (field + suffix, upload.file, "application/octet-stream"),
                        )
                    )
            await run_in_threadpool(
                _call,
                audit.record,
                owner.seller_id,
                session[0],
                NOTICE_VERSION,
                language[0] if language else "en",
                len(photos),
                bool(story and story[0]),
                bool(voice),
            )
            return await run_in_threadpool(
                _call,
                gateway.create_session,
                owner.seller_id,
                session[0],
                story[0] if story else "",
                language[0] if language else "en",
                files,
            )

    @router.get("/{session_id}")
    def read(session_id: str, owner: SellerIdentity = seller_dependency):
        """Read only the authenticated seller's listing."""
        return _call(gateway.read_session, owner.seller_id, session_id)

    @router.patch("/{session_id}/answers")
    def answer(
        session_id: str, body: Answers, owner: SellerIdentity = seller_dependency
    ):
        """Forward seller answers bound to the exact current revision."""
        return _call(
            gateway.command_session,
            owner.seller_id,
            session_id,
            body.expected_revision,
            "session:answer",
            body.model_dump(),
        )

    @router.post("/{session_id}/retry", status_code=202)
    def retry(session_id: str, body: Retry, owner: SellerIdentity = seller_dependency):
        """Resume work without permitting another tenant or stale revision."""
        _call(audit.record_retry, owner.seller_id, session_id)
        return _call(
            gateway.command_session,
            owner.seller_id,
            session_id,
            body.expected_revision,
            "session:retry",
            body.model_dump(),
        )

    @router.post("/{session_id}/approve")
    def approve(
        session_id: str, body: Approval, owner: SellerIdentity = seller_dependency
    ):
        """Create an exact local approval, not marketplace publication."""
        return _call(
            gateway.command_session,
            owner.seller_id,
            session_id,
            body.expected_revision,
            "session:approve",
            body.model_dump(),
        )

    @router.get("/{session_id}/prepared-image")
    def preview(
        session_id: str,
        expected_revision: Annotated[int, Query(ge=0)],
        owner: SellerIdentity = seller_dependency,
    ):
        """Serve the seller's verified preview, without the raw storage URL."""
        data, mime = _call(
            gateway.preview_session, owner.seller_id, session_id, expected_revision
        )
        return Response(
            data,
            media_type=mime,
            headers={
                "Cache-Control": "private, no-store",
                "X-Content-Type-Options": "nosniff",
            },
        )

    return router
