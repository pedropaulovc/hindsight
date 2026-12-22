"""Runs in the proxy's network namespace, as the Hindsight container does."""

import json
import time
import unittest
import urllib.error
import urllib.request

URL = "http://127.0.0.1:8889"
FALLS_BACK = [401, 402, 403, 404, 429, 500, 502, 503, 504, 520, 521, 522, 523, 524, 525, 526, 529, 530]
TRACE = {
    "traceparent": "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01",
    "tracestate": "vendor=value",
    "baggage": "bank=secret",
}
QUESTIONS = {"q": {"type": "choice", "instructions": {"task": "pick", "item": "é"}, "criteria": {"a": None}}}


def ask(stencil, typesafe, padding="", path="/v1/systemone", trace=TRACE):
    body = {
        "model": "jev-latest",
        "state": {"stencil": stencil, "typesafe": typesafe, "padding": padding},
        "questions": QUESTIONS,
    }
    request = urllib.request.Request(
        URL + path,
        json.dumps(body).encode(),
        {
            "Authorization": "Bearer stencil-key",
            "Content-Type": "application/json",
            "User-Agent": "hindsight/test",
            **trace,
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return response.status, response.read(), body
    except urllib.error.HTTPError as error:
        return error.code, error.read(), body


class ProxyTest(unittest.TestCase):
    def assert_answered_by(self, provider, status, reply):
        got_status, raw, sent = reply
        self.assertEqual(got_status, status)
        answer = json.loads(raw)
        self.assertEqual(answer["provider"], provider)
        self.assertEqual(answer["authorization"], f"Bearer {provider}-key")
        self.assertEqual(answer["path"], "/v1/systemone")
        self.assertEqual(answer["user_agent"], "hindsight/test")
        self.assertIsNone(answer["connection"], "upstream connections must be reusable")
        self.assertEqual(answer["http_version"], "HTTP/1.1")
        self.assertEqual(answer["trace_headers"], [])
        self.assertEqual(answer["body"], sent)

    def test_stencil_answers(self):
        self.assert_answered_by("stencil", 200, ask(200, 500))

    def test_stencil_failures_fall_back(self):
        for status in FALLS_BACK:
            with self.subTest(status=status):
                self.assert_answered_by("typesafe", 200, ask(status, 200))

    def test_other_answers_are_returned_unchanged(self):
        for status in (400, 408, 413, 422):
            with self.subTest(status=status):
                self.assert_answered_by("stencil", status, ask(status, 200))

    def test_dropped_connection_falls_back(self):
        self.assert_answered_by("typesafe", 200, ask("drop", 200))

    def test_timeout_falls_back_within_hindsights_read_timeout(self):
        started = time.monotonic()
        self.assert_answered_by("typesafe", 200, ask("hang", 200))
        self.assertLess(time.monotonic() - started, 15)

    def test_largest_hindsight_request_is_replayed_whole(self):
        self.assert_answered_by("typesafe", 200, ask(429, 200, padding="x" * 1_800_000))

    def test_typesafe_errors_are_returned_when_both_fail(self):
        for status in (400, 429, 500, 529):
            with self.subTest(status=status):
                self.assert_answered_by("typesafe", status, ask(429, status))

    def test_refused_fallback_key_stays_retryable(self):
        for refusal in (401, 402, 403):
            with self.subTest(status=refusal):
                status, raw, _ = ask(429, refusal)
                self.assertEqual(status, 503)
                self.assertEqual(json.loads(raw)["error"]["upstream_status"], f"429 : {refusal}")

    def test_requests_without_a_usable_trace_id(self):
        # run.sh expects these four to log an empty trace_id. The first is what
        # Hindsight sends today.
        for traceparent in (
            None,
            "junk",
            "00-00000000000000000000000000000000-0000000000000000-00",
            "00-0af7651916cd43dd8448eb211c80319c-short",
        ):
            with self.subTest(traceparent=traceparent):
                trace = {"traceparent": traceparent} if traceparent else {}
                self.assert_answered_by("stencil", 200, ask(200, 500, trace=trace))

    def test_other_paths_are_not_proxied(self):
        self.assertEqual(ask(200, 200, path="/v1/models")[0], 404)


if __name__ == "__main__":
    unittest.main(verbosity=2)
