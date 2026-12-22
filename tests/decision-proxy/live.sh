#!/usr/bin/env bash
# Runs live.py through the proxy against the real providers. Costs two small
# requests. Expects STENCIL_API_KEY and TYPESAFE_API_KEY in the environment.
set -euo pipefail

: "${STENCIL_API_KEY:?STENCIL_API_KEY is missing or empty}"
: "${TYPESAFE_API_KEY:?TYPESAFE_API_KEY is missing or empty}"

tests_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly tests_dir
readonly image='hindsight-decision-proxy:live'
readonly proxy="decision-proxy-live-$$"
trap 'docker rm -f "$proxy" >/dev/null 2>&1 || true' EXIT

docker build --quiet --tag "$image" "${tests_dir}/../../decision-proxy" >/dev/null

expect() {
  if grep --quiet --extended-regexp "$2" <<<"$messages"; then
    printf 'PASS  %s\n' "$1"
    return
  fi
  printf 'FAIL  %s\n' "$1"
  result=1
}

# Stencil's limits per minute and per hour cover the whole account, so production
# traffic can throttle the first call. Then nothing about Stencil's answer was
# tested: wait for the reset if it is near and ask again, or fail and say when.
for attempt in 1 2 3; do
  result=0
  # A new proxy each time, so its log holds this attempt only. Names only for the
  # keys: docker reads the values from this environment.
  docker rm -f "$proxy" >/dev/null 2>&1 || true
  docker run --detach --name "$proxy" --env TYPESAFE_API_KEY "$image" >/dev/null
  docker run --rm --network "container:${proxy}" --env STENCIL_API_KEY \
    --volume "${tests_dir}:/tests:ro" python:3.13-alpine sh -c '
      for _ in $(seq 100); do nc -z 127.0.0.1 8889 && exec python /tests/live.py; sleep 0.1; done
      echo "The proxy never came up" >&2
      exit 1' || result=1

  # The proxy's own account of who answered.
  messages="$(docker logs "$proxy" 2>/dev/null | jq --raw-input --raw-output \
    'fromjson? | objects | select(.logger == "decision_proxy") | "\(.message) (\(.total_seconds) s)"')"
  if [[ -z "$messages" ]]; then
    printf 'FAIL  The proxy logged no request. Its output:\n'
    docker logs "$proxy" 2>&1 | tail -n 20
    exit 1
  fi
  printf '%s\n' "$messages"
  if ! grep --quiet '^stencil failed with 429' <<<"$messages"; then
    break
  fi
  printf 'Attempt %s: Stencil is throttling this account.\n' "$attempt"
  reason="$(docker run --rm --env STENCIL_API_KEY --volume "${tests_dir}:/tests:ro" \
    python:3.13-alpine python /tests/why_throttled.py || true)"
  printf '%s\n' "$reason"
  wait="$(sed -n 's/^ *retry-after: \([0-9]\{1,5\}\)$/\1/Ip' <<<"$reason")"
  if ((attempt == 3 || ${wait:-0} > 300)); then
    break
  fi
  sleep "$((${wait:-60} + 5))"
done

expect 'Stencil answered its own key' '^stencil answered 200 '
expect 'TypeSafe answered after Stencil refused the made-up key' '^stencil failed with 40[13], typesafe answered 200 '
exit "$result"
