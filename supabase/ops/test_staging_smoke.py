"""Verify the hosted smoke logic with synthetic transport only."""
import unittest

from staging_smoke import Reply, check_scope


class Fake:
    def __init__(self, break_scope=False):
        self.break_scope = break_scope
        self.requests = []

    def request(self, path, method="GET", body=None, token=None):
        self.requests.append((path, method, token, body))
        if path.endswith("/me"):
            if token in ("one", "two"):
                return Reply(200, {"seller_id": "sim-" + token})
            return Reply(401, {})
        if path.endswith(("/catalogue", "/orders")):
            return Reply(200, [{"seller_id": "sim-one" if self.break_scope else "sim-" + token}])
        if path.endswith("bzs_simulator_scope"):
            if token == "partner":
                return Reply(200, {"mode": "SYNTHETIC_ONLY", "sellers": ["sim-one", "sim-two"]})
            return Reply(403, {})
        if path.endswith("bzs_simulator_action"):
            if body["p_seller"] == "not-a-fixture":
                return Reply(403, {})
            return Reply(200, {"records": [{"seller_id": body["p_seller"]}]})
        raise AssertionError("Unexpected remote path")


class StagingSmokeTests(unittest.TestCase):
    def test_scoped_read_only_gate(self):
        fake = Fake()
        result = check_scope(fake, "one", "two", "partner")
        self.assertEqual(len(result), 15)
        self.assertTrue(all(row.startswith("PASS:") for row in result))
        for _, method, _, body in fake.requests:
            if method == "POST" and body:
                self.assertEqual(body["p_action"], "catalogue")

    def test_cross_tenant_response_is_detected(self):
        with self.assertRaisesRegex(RuntimeError, "seller 2 scoped catalogue"):
            check_scope(Fake(break_scope=True), "one", "two", "partner")

    def test_duplicate_actor_token_refused_before_requests(self):
        fake = Fake()
        with self.assertRaises(ValueError):
            check_scope(fake, "one", "one", "partner")
        self.assertEqual(fake.requests, [])


if __name__ == "__main__":
    unittest.main()
