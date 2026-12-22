"""Asks Stencil directly why it throttles, since the proxy drops the body of a 429.

Prints only the limit's own fields and headers, never a key or an answer.
"""

import json
import os
import re
import urllib.error
import urllib.request

FIELDS = ("code", "type", "limit", "limit_source", "remaining", "resetsAt", "message")
HEADERS = re.compile(r"(stencil-limit|stencil-billed|x-ratelimit|ratelimit|retry-after)", re.IGNORECASE)


def show(name, value):
    if value is None:
        return
    text = str(value).replace(os.environ["STENCIL_API_KEY"], "<key>")
    print(f"      {name}: {re.sub(r'[^\w .,:/%+-]', '?', text)[:160]}")


body = {"model": "jev-latest", "state": "x", "questions": {"q": {"type": "noul", "instructions": "Is this a letter?"}}}
request = urllib.request.Request(
    "https://cloud.stencil.so/v1/systemone",
    json.dumps(body).encode(),
    {
        "Authorization": f"Bearer {os.environ['STENCIL_API_KEY']}",
        "Content-Type": "application/json",
        "User-Agent": "hindsight/1.3.0",
    },
)
try:
    with urllib.request.urlopen(request, timeout=20) as response:
        status, headers, reply = response.status, response.headers, {}
except urllib.error.HTTPError as error:
    status, headers = error.code, error.headers
    try:
        reply = json.loads(error.read())
    except ValueError:
        reply = {}

print(f"      Stencil, asked directly: HTTP {status}")
details = reply.get("error") if isinstance(reply, dict) else None
for field in FIELDS if isinstance(details, dict) else ():
    show(field, details.get(field))
for name, value in headers.items():
    if HEADERS.match(name):
        show(name, value)
