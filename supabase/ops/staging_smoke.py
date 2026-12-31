"""Verify hosted *synthetic staging* scope without writing commerce records.

Run only after authorized staging deployment/seed. This command is read-only
for catalogue/order data; it signs in/out three existing TEST Auth users.
Passwords are prompted locally and neither tokens nor response records are
printed or written. It cannot verify genuine AI, phone, ONDC or payments.
"""
from __future__ import annotations

import getpass
import json
import os
import urllib.error
import urllib.request
from dataclasses import dataclass
from typing import Any

from preview_build_config import settings

MAX_RESPONSE = 2 * 1024 * 1024


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


@dataclass(frozen=True)
class Reply:
    status: int
    data: Any


class StagingClient:
    def __init__(self, project: str, public_key: str):
        settings("supabase-staging", project, public_key)
        self.project = project.rstrip("/")
        self.public_key = public_key
        self.opener = urllib.request.build_opener(NoRedirect())

    def request(self, path: str, method: str = "GET", body=None, token=None) -> Reply:
        if not path.startswith(("/auth/v1/", "/functions/v1/merchant/", "/rest/v1/")):
            raise ValueError("Unexpected staging path")
        headers = {"apikey": self.public_key, "Content-Type": "application/json"}
        if token:
            headers["Authorization"] = "Bearer " + token
        request = urllib.request.Request(
            self.project + path, data=json.dumps(body).encode("utf-8") if body is not None else None,
            headers=headers, method=method,
        )
        try:
            response = self.opener.open(request, timeout=15)
        except urllib.error.HTTPError as error:
            response = error
        with response:
            data = response.read(MAX_RESPONSE + 1)
            if len(data) > MAX_RESPONSE:
                raise RuntimeError("Oversized staging response")
            try:
                parsed = json.loads(data) if data else None
            except (json.JSONDecodeError, UnicodeError):
                parsed = None
            return Reply(response.status, parsed)

    def login(self, email: str, password: str) -> str:
        reply = self.request("/auth/v1/token?grant_type=password", "POST", {"email": email, "password": password})
        if reply.status != 200 or not isinstance(reply.data, dict):
            raise RuntimeError(f"Test Auth sign-in failed (HTTP {reply.status})")
        token = reply.data.get("access_token")
        if not isinstance(token, str) or not token:
            raise RuntimeError("Invalid test Auth response")
        return token

    def logout(self, token: str) -> None:
        try:
            self.request("/auth/v1/logout?scope=local", "POST", {}, token)
        except (OSError, RuntimeError):
            pass


def check_scope(client: StagingClient, seller_one: str, seller_two: str, partner: str) -> list[str]:
    """Use only existing test actors. Each successful check returns a label, not data."""
    if len({seller_one, seller_two, partner}) != 3:
        raise ValueError("Three distinct fixture access tokens required")
    prefix = "/functions/v1/merchant/api/v2/commerce/"
    results = []

    def require(condition, label):
        if not condition:
            raise RuntimeError("FAIL: " + label)
        results.append("PASS: " + label)

    identities = []
    for name, token in (("seller 1", seller_one), ("seller 2", seller_two)):
        identity = client.request(prefix + "me", token=token)
        sid = identity.data.get("seller_id") if isinstance(identity.data, dict) else None
        require(identity.status == 200 and isinstance(sid, str) and sid.startswith("sim-"), name + " enrolled synthetic identity")
        identities.append(sid)
        for endpoint in ("catalogue", "orders"):
            reply = client.request(prefix + endpoint, token=token)
            require(reply.status == 200 and isinstance(reply.data, list)
                    and all(isinstance(row, dict) and row.get("seller_id") == sid for row in reply.data),
                    name + " scoped " + endpoint)
        denied = client.request("/rest/v1/rpc/bzs_simulator_scope", "POST", {}, token)
        require(denied.status in (401, 403), name + " denied simulator operator scope")
    require(identities[0] != identities[1], "seller identities distinct")
    partner_scope = client.request("/rest/v1/rpc/bzs_simulator_scope", "POST", {}, partner)
    scope = partner_scope.data if isinstance(partner_scope.data, dict) else {}
    require(partner_scope.status == 200 and scope.get("mode") == "SYNTHETIC_ONLY"
            and isinstance(scope.get("sellers"), list)
            and all(isinstance(x, str) for x in scope["sellers"])
            and set(scope["sellers"]) == set(identities), "operator exactly assigned synthetic sellers")
    denied = client.request(prefix + "me", token=partner)
    require(denied.status in (401, 403), "partner denied native seller workspace")
    for sid in identities:
        reply = client.request("/rest/v1/rpc/bzs_simulator_action", "POST", {
            "p_seller": sid, "p_action": "catalogue", "p_target": None, "p_case": None,
            "p_key": None, "p_body": {},
        }, partner)
        records = reply.data.get("records") if isinstance(reply.data, dict) else None
        require(reply.status == 200 and isinstance(records, list)
                and all(isinstance(row, dict) and row.get("seller_id") == sid for row in records),
                "operator fixture catalogue")
    denied = client.request("/rest/v1/rpc/bzs_simulator_action", "POST", {
        "p_seller": "not-a-fixture", "p_action": "catalogue", "p_target": None,
        "p_case": None, "p_key": None, "p_body": {},
    }, partner)
    require(denied.status in (401, 403), "non-fixture seller rejected")
    no_auth = client.request(prefix + "me")
    require(no_auth.status in (401, 403), "anonymous request rejected")
    return results


def main() -> int:
    if input("Type SYNTHETIC STAGING to verify only your isolated test project: ").strip() != "SYNTHETIC STAGING":
        print("Stopped; no requests made.")
        return 1
    sessions = []
    try:
        client = StagingClient(
            os.environ.get("BAAZARSETU_STAGING_URL") or input("Staging project URL: ").strip(),
            os.environ.get("BAAZARSETU_STAGING_PUBLISHABLE_KEY") or getpass.getpass("Public project key: "),
        )
        for actor in ("Synthetic seller 1", "Synthetic seller 2", "Synthetic partner"):
            email = input(actor + " test email: ").strip()
            password = getpass.getpass(actor + " test password: ")
            sessions.append(client.login(email, password))
            del password
        for result in check_scope(client, *sessions):
            print(result)
        print("Read-only staging identity and catalogue gate passed; not a phone/GPU/ONDC validation.")
        return 0
    except (OSError, RuntimeError, ValueError) as error:
        # Built-in HTTP or transport errors might include a URL. Print only our
        # short validation messages, or a generic failure for network errors.
        print(str(error) if isinstance(error, (RuntimeError, ValueError)) else "Staging network request failed.")
        return 1
    finally:
        if sessions:
            for token in sessions:
                client.logout(token)


if __name__ == "__main__":
    raise SystemExit(main())
