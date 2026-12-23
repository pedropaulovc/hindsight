#!/usr/bin/env bash
# Shrinks the Hindsight database. See "Database compaction" in README.md.
set -euo pipefail

usage() {
  cat >&2 <<'USAGE'
Usage: scripts/compact-db.sh COMMAND --server NAME [--production]

  status              Print sizes and vector dimensions. Read-only.
  convert DIMENSIONS  Shorten stored vectors and rebuild their indexes.
  vacuum              Return unused space in the history, log and link tables.

convert and vacuum on pg-hindsight-wu2 also need --production, and stop
Hindsight while they run. Try them on a restored copy first.
USAGE
  exit 2
}

resource_group=rg-hindsight-wu2
production_server=pg-hindsight-wu2
app="app-hindsight-wu2"
health_url=https://hindsight.vza.net/health
vnet="vnet-hindsight-wu2"
subnet=snet-compact-db
subnet_prefix=10.20.9.0/28
container=aci-hindsight-compact-db
dimensions_setting=HINDSIGHT_API_EMBEDDINGS_OPENAI_DIMENSIONS
job_timeout_seconds=3600
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

command="${1:-}"
[[ $command =~ ^(status|convert|vacuum)$ ]] || usage
shift

job_args=("$command")
if [[ $command == convert ]]; then
  [[ ${1:-} =~ ^[1-9][0-9]*$ ]] || usage
  job_args+=("$1")
  shift
fi

server=
confirmation=none
while (($#)); do
  case "$1" in
    --server) server="${2:-}"; shift; (($#)) && shift ;;
    --production) confirmation=production; shift ;;
    *) usage ;;
  esac
done
[[ $server =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || usage

target=copy
[[ $server == "$production_server" ]] && target=production
if [[ $target == production && $command != status && $confirmation != production ]]; then
  echo "$command on $server stops Hindsight; add --production to confirm." >&2
  exit 2
fi

log_file="$(mktemp -t compact-db.XXXXXX.log)"
access=none
subnet_id=
# running: untouched or restarted. stopped: safe to start. unknown: a conversion may have committed.
app_state=running

wait_for_health() {
  local deadline=$((SECONDS + 600))
  until curl -fsS -m 10 -o /dev/null "$health_url" 2>/dev/null; do
    if ((SECONDS > deadline)); then
      echo "Hindsight is not healthy after 10 minutes: $health_url" >&2
      return 1
    fi
    sleep 5
  done
  echo "Hindsight is healthy."
}

start_app() {
  az webapp start -g "$resource_group" -n "$app" -o none || return 1
  app_state=running
  wait_for_health
}

close_access() {
  [[ $access == open ]] || return 0
  az container delete -g "$resource_group" -n "$container" --yes -o none || true
  local attempt
  for attempt in {1..10}; do
    if az network vnet subnet delete -g "$resource_group" --vnet-name "$vnet" -n "$subnet" 2>/dev/null; then
      access=none
      return 0
    fi
    sleep 30
  done
  echo "Could not delete subnet $subnet after $attempt attempts; delete it by hand." >&2
  return 1
}

cleanup() {
  local exit_code=$?
  trap - EXIT
  trap '' INT TERM
  set +e
  if [[ $app_state == stopped ]]; then
    start_app || exit_code=1
  fi
  close_access || exit_code=1
  if [[ $app_state == unknown ]]; then
    echo "Hindsight is still stopped: the conversion's outcome is unknown." >&2
    echo "Run 'status', set $dimensions_setting to match, then start $app." >&2
    exit_code=1
  fi
  echo "Log: $log_file"
  exit "$exit_code"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

open_access() {
  local existing
  # The subnet lives for the whole run, so it also keeps a second run out.
  existing="$(az network vnet subnet list -g "$resource_group" --vnet-name "$vnet" \
    --query "[?name=='$subnet'].name" -o tsv)"
  if [[ -n $existing ]]; then
    echo "$subnet already exists: another run is active or was interrupted." >&2
    return 1
  fi
  subnet_id="$(az network vnet subnet create -g "$resource_group" --vnet-name "$vnet" -n "$subnet" \
    --address-prefixes "$subnet_prefix" \
    --delegations Microsoft.ContainerInstance/containerGroups --query id -o tsv)"
  access=open
}

fetch_logs() {
  local attempt
  for attempt in {1..5}; do
    if az container logs -g "$resource_group" -n "$container" | tr -d '\r' >"$log_file"; then
      cat "$log_file"
      return 0
    fi
    sleep 5
  done
  access=kept
  echo "Could not read the job's log after $attempt attempts. Keeping $container and $subnet;" >&2
  echo "read it with 'az container logs', then delete both." >&2
  return 1
}

# Reads the password from the environment, so it never shows up in a process listing.
container_definition() {
  DBURL="$database_url" JOB="$job_source" jq -n \
    --arg name "$container" --arg image "$image" --arg subnet "$subnet_id" --arg args "$*" '{
      apiVersion: "2023-05-01",
      type: "Microsoft.ContainerInstance/containerGroups",
      location: "westus2",
      name: $name,
      properties: {
        osType: "Linux",
        restartPolicy: "Never",
        subnetIds: [{id: $subnet}],
        containers: [{
          name: $name,
          properties: {
            image: $image,
            command: ["/bin/sh", "-c", ("echo $JOB | base64 -d > /tmp/job.py && exec python -u /tmp/job.py " + $args)],
            environmentVariables: [
              {name: "DBURL", secureValue: env.DBURL},
              {name: "JOB", secureValue: env.JOB}
            ],
            resources: {requests: {cpu: 1, memoryInGB: 1}}
          }
        }]
      }
    }'
}

# Runs compact-db.py as the container's only process, so its exit ends the container.
# Callers may use it with ||, which turns off set -e in here: check every step.
run_job() {
  local state deadline existing
  : >"$log_file"
  az container create -g "$resource_group" --file <(container_definition "$@") -o none || {
    existing="$(az container list -g "$resource_group" --query "[?name=='$container'].name" -o tsv)" || return 1
    if [[ -z $existing ]]; then
      echo "ABORT: the container was not created" | tee "$log_file" >&2
      return 1
    fi
  }

  deadline=$((SECONDS + job_timeout_seconds))
  while true; do
    # "<provisioning state>/<container state>", for example Succeeded/Running
    state="$(az container show -g "$resource_group" -n "$container" --query \
      "join('/', [provisioningState, containers[0].instanceView.currentState.state || 'None'])" -o tsv || true)"
    [[ $state == */Terminated ]] && break
    if [[ $state == Failed/None || $state == Failed/Waiting ]]; then
      echo "ABORT: the container never started" | tee "$log_file" >&2
      return 1
    fi
    if ((SECONDS > deadline)); then
      echo "Job did not finish within $job_timeout_seconds seconds." >&2
      fetch_logs
      return 1
    fi
    sleep 10
  done

  fetch_logs || return 1
  grep -q '^DONE' "$log_file" || return 1
  az container delete -g "$resource_group" -n "$container" --yes -o none
}

image="$(awk '$1 == "FROM" { print $2; exit }' "$script_dir/../infra/Dockerfile")"
job_source="$(base64 -w0 "$script_dir/compact-db.py")"
database_url="$(az webapp config appsettings list -g "$resource_group" -n "$app" \
  --query "[?name=='HINDSIGHT_API_DATABASE_URL'].value" -o tsv)"
if [[ $database_url != *"@$production_server."* ]]; then
  echo "HINDSIGHT_API_DATABASE_URL does not point at $production_server." >&2
  exit 1
fi
database_url="${database_url/@"$production_server."/@"$server."}"

open_access

if [[ $command == convert ]]; then
  # Refuse a pointless conversion before it costs any downtime.
  run_job status
  grep -q '^DIMENSIONS ' "$log_file"
  while read -r _ table current; do
    if ((current <= job_args[1])); then
      echo "$table already has $current dimensions; nothing converted." >&2
      exit 1
    fi
  done < <(grep '^DIMENSIONS ' "$log_file")
fi

if [[ $target == production && $command != status ]]; then
  echo "Restore point before stopping Hindsight: $(date -u +%FT%TZ)"
  app_state=stopped
  az webapp stop -g "$resource_group" -n "$app" -o none
fi

if [[ $command != convert || $target != production ]]; then
  run_job "${job_args[@]}"
  exit 0
fi

app_state=unknown
job_result=ok
run_job "${job_args[@]}" || job_result=failed
if grep -q "^COMMITTED ${job_args[1]}\$" "$log_file"; then
  az webapp config appsettings set -g "$resource_group" -n "$app" \
    --settings "$dimensions_setting=${job_args[1]}" -o none
  app_state=stopped
  echo "Now set $dimensions_setting to ${job_args[1]} in infra/main-rg.bicep and merge it before any other deploy."
elif grep -q '^ABORT' "$log_file"; then
  # Nothing was committed.
  app_state=stopped
fi
[[ $job_result == ok ]]
