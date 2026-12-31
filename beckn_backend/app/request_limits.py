"""Bound ingress body sizes for the isolated resource API."""

from fastapi import HTTPException
from starlette.responses import JSONResponse

JSON_MAX_BYTES = 128 * 1024
INTAKE_MAX_BYTES = 4 * 25 * 1024 * 1024 + 64 * 1024
INTAKE_PATH = "/api/v2/listing-sessions"


class BoundedRequestBody:
    """Reject excessive declared or streamed body size without buffering media."""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            return await self.app(scope, receive, send)
        limit = (
            INTAKE_MAX_BYTES
            if scope["method"] == "POST" and scope["path"] == INTAKE_PATH
            else JSON_MAX_BYTES
        )
        headers = [value for key, value in scope["headers"] if key == b"content-length"]
        if headers:
            try:
                if (
                    len(headers) != 1
                    or not headers[0].isdigit()
                    or int(headers[0]) > limit
                ):
                    raise ValueError
            except ValueError:
                return await JSONResponse(
                    {"detail": "REQUEST_BODY_TOO_LARGE"}, status_code=413
                )(scope, receive, send)

        total = 0

        async def bounded_receive():
            nonlocal total
            message = await receive()
            if message["type"] == "http.request":
                total += len(message.get("body", b""))
                if total > limit:
                    raise HTTPException(413, "REQUEST_BODY_TOO_LARGE")
            return message

        async def private_send(message):
            if message["type"] == "http.response.start":
                headers = [
                    (key, value)
                    for key, value in message.get("headers", [])
                    if key not in {b"cache-control", b"x-content-type-options"}
                ]
                headers.extend(
                    [
                        (b"cache-control", b"private, no-store"),
                        (b"x-content-type-options", b"nosniff"),
                    ]
                )
                message = {**message, "headers": headers}
            await send(message)

        await self.app(scope, bounded_receive, private_send)
