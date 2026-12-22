"""Asks the real providers one small request each, through the proxy.

Runs in the proxy's network namespace. A made-up Stencil key forces the
fallback. Prints statuses, model names and field types, never an answer.
"""

import json
import os
import re
import sys
import urllib.error
import urllib.request

# The three question kinds Hindsight sends, with its named instruction parts and an
# option without a description.
BODY = {
    "model": "jev-latest",
    "state": "The library closes at 6 PM on Sundays.",
    "questions": {
        "choice": {
            "type": "choice",
            "instructions": {"task": "Which day is this about?", "item": "library hours"},
            "criteria": {"sunday": "It is about Sunday", "monday": None},
        },
        "noul": {"type": "noul", "instructions": "Does the text give a closing time?"},
        "score": {
            "type": "score",
            "instructions": "How completely does the text answer when the library closes on Sunday?",
            "criteria": ["Not at all", "Partly", "Fully"],
        },
    },
}
# What Hindsight 1.3.0 reads from each answer.
READ_BY_HINDSIGHT = {
    "choice": {"choice": str, "probabilities": dict, "confidence": (int, float)},
    "noul": {"noul": (int, float)},
    "score": {"score": (int, float), "probabilities": dict, "confidence": (int, float)},
}


def safe(text):
    return text if re.fullmatch(r"[\w.:/-]{1,60}", str(text)) else "<unprintable>"


def ask(key):
    request = urllib.request.Request(
        "http://127.0.0.1:8889/v1/systemone",
        json.dumps(BODY).encode(),
        {"Authorization": f"Bearer {key}", "Content-Type": "application/json", "User-Agent": "hindsight/1.3.0"},
    )
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return response.status, json.load(response)
    except urllib.error.HTTPError as error:
        return error.code, {}


def fields(answers):
    return {(safe(name), safe(field), type(value).__name__.replace("int", "float"))
            for name, answer in answers.items() for field, value in answer.items()}


def check(name, passed):
    print(f"{'PASS' if passed else 'FAIL'}  {name}")
    return passed


results = []
answers = {}
for call, key in (("Stencil key", os.environ["STENCIL_API_KEY"]), ("made-up Stencil key", "sk-not-a-key")):
    status, reply = ask(key)
    answers[call] = reply.get("answers", {})
    results.append(check(f"{call}: HTTP {status}, model {safe(reply.get('model'))}", status == 200))
    results.append(check(f"{call}: every field Hindsight reads is there", all(
        isinstance(answers[call].get(name, {}).get(field), kind)
        for name, wanted in READ_BY_HINDSIGHT.items() for field, kind in wanted.items())))

first, second = (fields(answer) for answer in answers.values())
results.append(check("both answers have the same fields and types", first == second))
for only, difference in (("first", first - second), ("second", second - first)):
    for name, field, kind in sorted(difference):
        print(f"      only in the {only} answer: {name}.{field} ({kind})")
sys.exit(not all(results))
