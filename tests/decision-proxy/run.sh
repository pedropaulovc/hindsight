#!/usr/bin/env bash
# Builds the proxy image and runs it, unmodified, against mock providers that
# answer on the real host names with certificates from a throwaway CA.
set -euo pipefail

tests_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
certs="$(mktemp -d)"
readonly tests_dir certs
readonly image="${1:-hindsight-decision-proxy:test}"
readonly python_image='python:3.13-alpine'
readonly run="decision-proxy-test-$$"

cleanup() {
  docker rm -f "${run}-mock" "${run}-proxy" >/dev/null 2>&1 || true
  docker network rm "$run" >/dev/null 2>&1 || true
  rm -rf -- "$certs"
}
trap cleanup EXIT

docker build --quiet --tag "$image" "${tests_dir}/../../decision-proxy"

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=decision-proxy test CA' \
  -keyout "${certs}/ca.key" -out "${certs}/ca.crt" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj '/CN=mock' \
  -keyout "${certs}/server.key" -out "${certs}/server.csr" 2>/dev/null
openssl x509 -req -days 1 -in "${certs}/server.csr" -CA "${certs}/ca.crt" -CAkey "${certs}/ca.key" \
  -extfile <(printf 'subjectAltName=DNS:cloud.stencil.so,DNS:api.typesafe.ai') \
  -out "${certs}/server.crt" 2>/dev/null
chmod 0644 "${certs}"/*
chmod 0755 "$certs"

docker network create "$run" >/dev/null
docker run --detach --name "${run}-mock" --network "$run" \
  --network-alias cloud.stencil.so --network-alias api.typesafe.ai \
  --volume "${certs}:/certs:ro" --volume "${tests_dir}:/tests:ro" \
  "$python_image" python /tests/mock.py >/dev/null
docker run --detach --name "${run}-proxy" --network "$run" \
  --env TYPESAFE_API_KEY=typesafe-key \
  --volume "${certs}/ca.crt:/etc/ssl/certs/ca-certificates.crt:ro" \
  "$image" >/dev/null

docker run --rm --network "container:${run}-proxy" --volume "${tests_dir}:/tests:ro" \
  "$python_image" sh -c '
    wait_for() {
      for _ in $(seq 100); do nc -z "$1" "$2" && return; sleep 0.1; done
      echo "$1:$2 never came up" >&2
      exit 1
    }
    wait_for cloud.stencil.so 443
    wait_for 127.0.0.1 8889
    python /tests/test_proxy.py' || { docker logs "${run}-proxy"; docker logs "${run}-mock"; exit 1; }

all_logs="$(docker logs "${run}-proxy" 2>&1)"
if grep -E 'stencil-key|typesafe-key' <<<"$all_logs"; then
  printf '%s\n' 'A key reached the logs.' >&2
  exit 1
fi
logs="$(grep '^{' <<<"$all_logs")"
# Every line is JSON, and only a plain Stencil answer is below WARNING.
jq --exit-status --slurp '
  length > 30
  and (group_by(.trace_id) | map([.[0].trace_id, length > 4]))
    == [["", false], ["0af7651916cd43dd8448eb211c80319c", true]]
  and (map(select(.trace_id == "")) | length) == 4
  and all(.[];
    .logger == "decision_proxy"
    and .severity == (if .provider == "stencil" then "INFO" else "WARNING" end)
    and (.upstream_status | contains(" : ")) == (.provider != "stencil")
    and .stencil_retry_after == (if .upstream_status | startswith("429") then "214" else "" end))' <<<"$logs" >/dev/null
jq --raw-output '.message' <<<"$logs" | sort | uniq -c
