# Hindsight deployment

This repository provisions the Hindsight API and its Azure dependencies.

Generation uses Azure OpenAI `gpt-6-luna`, version `2026-09-22`, in `westus3`, through the Responses API with medium reasoning effort. The `GlobalStandard` deployment has 1,000 quota units (1,000,000 TPM and 1,000 RPM). Azure model versions are pinned in `infra/main-rg.bicep`; automatic upgrades are disabled.

Decision-making and recall ranking use Jev through Stencil Cloud at [https://cloud.stencil.so](https://cloud.stencil.so), falling back to TypeSafe through the [decision proxy](#decision-proxy) sidecar, via Hindsight's System One decision-model client (`HINDSIGHT_API_DECISION_MODEL_PROVIDER=typesafe`, `HINDSIGHT_API_DECISION_MODEL_BASE_URL=http://127.0.0.1:8889`, model alias `jev-latest`), covering recall ranking, consolidation triage, reflect orchestration, and mental-model page refreshes, with recall candidate pruning explicitly disabled (`HINDSIGHT_API_RECALL_DECISION_MODEL_PRUNE=false`). The alias follows the endpoint's latest Jev release rather than pinning a model version. The Stencil key is supplied through `HINDSIGHT_API_DECISION_MODEL_API_KEY`.

PostgreSQL housekeeping and vector-index settings in `infra/main-rg.bicep` keep the database footprint bounded on `Standard_B1ms`: `HINDSIGHT_API_AUDIT_LOG_RETENTION_DAYS=14` and `HINDSIGHT_API_OPERATION_RETENTION_DAYS=14` prune old audit rows and completed operation payloads, `HINDSIGHT_API_MENTAL_MODEL_HISTORY_MAX_ENTRIES=5` caps per-model refresh history snapshots, `HINDSIGHT_API_VECTOR_INDEX_MIN_ROWS=5000` avoids creating partial HNSW indexes on small banks, and `HINDSIGHT_API_ANN_MAX_SCAN_TUPLES=1500` bounds resumed `pgvector` iterative scans.

Embeddings are stored at 512 dimensions (`HINDSIGHT_API_EMBEDDINGS_OPENAI_DIMENSIONS=512`) so the vector indexes fit in the memory of `Standard_B1ms`. The setting must match the `vector(n)` size of `memory_units.embedding` and `mental_models.embedding`; Hindsight refuses to start on a mismatch. To shorten it further, use `scripts/compact-db.sh convert` below; `text-embedding-3-small` vectors need no re-embedding. Shortening cannot be undone without a restore or re-embedding.

### Database compaction

`scripts/compact-db.sh` shrinks the database. It needs `jq` and a signed-in Azure CLI, and creates and removes its own temporary subnet and container because the server has no public access.

```bash
./scripts/compact-db.sh status --server pg-hindsight-wu2
./scripts/compact-db.sh vacuum --server pg-hindsight-wu2 --production
./scripts/compact-db.sh convert 512 --server pg-hindsight-wu2 --production
```

- `status` is read-only and prints table sizes and vector dimensions.
- `vacuum` rewrites the history, log and link tables to return unused space.
- `convert` shortens stored vectors. It saves the index definitions, converts both columns and rebuilds the indexes in one transaction, which rolls back if row counts or indexes differ afterwards.

`vacuum` and `convert` stop Hindsight on production and start it again when they finish. Before running either there, restore the server under another name with `az postgres flexible-server restore` and pass that name to `--server`.

After a production `convert`, change `HINDSIGHT_API_EMBEDDINGS_OPENAI_DIMENSIONS` in `infra/main-rg.bicep` and merge it before any other deploy. Never merge it first: every push to `main` deploys, and Hindsight would not start.

## API image and deployment validation

The API runs the official Hindsight slim image without local source patches or a custom image build. `infra/Dockerfile` is the version pin tracked by Dependabot; Bicep reads its literal `FROM` line and deploys that image directly.

The API is pinned to `1.3.0-slim`, which includes upstream [#5794](https://github.com/vectorize-io/hindsight/pull/5794): adaptive retries with smaller request budgets when Jev returns `max_tokens_exceeded`. Retries are bounded, so oversized requests can still fail; this is not long-context mode. [Issue #23](https://github.com/pedropaulovc/hindsight/issues/23) records the earlier stock-image cutover and production verification.

GitHub Actions validates both Bicep entrypoints with `az bicep build --stdout` on pull requests, pushes to `main`, and manual runs, without requiring Azure credentials or application secrets for validation. Production deployment runs only on `main` after validation succeeds and uses the pinned stock image.

Workflow runs serialize per Git ref, so PR checks and branch validation cannot displace a queued production deployment.

## Decision proxy

`decision-proxy/` is a stock nginx image plus one configuration file. It runs as a [sidecar container](https://learn.microsoft.com/azure/app-service/overview-sidecar) of `app-hindsight-wu2`, listens on the app's loopback only, and forwards `POST /v1/systemone`:

| Stencil's result | What Hindsight gets |
| --- | --- |
| Success | Stencil's answer |
| 401, 402, 403, 404, 429, 5xx | TypeSafe's answer to the same request |
| No connection within 2 s, or no answer within 10 s | TypeSafe's answer to the same request |
| 400, 408, 413, 422 and anything else | Stencil's response, unchanged. Hindsight splits a request on `max_tokens_exceeded` and retries a 408 |

When TypeSafe fails too, its response goes back and Hindsight's own retries start over at Stencil. A TypeSafe 401, 402 or 403 becomes a 503, because Hindsight would not retry it otherwise.

Every request asks Stencil first, also while Stencil is throttling. There is no cooldown: a 429 costs one short round trip, and the proxy keeps no state. On December 22, 2026, Stencil allowed 500,000 tokens a minute and 3,000,000 an hour on `/v1/systemone`. Asking while throttled did not move the reset time.

The two providers share the request and response format and the `jev-latest` alias for the text requests Hindsight sends. Images differ: Stencil does not take TypeSafe's image format, so `HINDSIGHT_API_DECISION_MODEL_VISION` has to stay off.

The caller's `Authorization` header goes to Stencil only; the proxy replaces it with its own key for TypeSafe. It receives no other app setting. It logs one JSON line per request, without bodies or keys, at `INFO` when Stencil answers and `WARNING` otherwise. Those lines never trigger the model-error alert. `trace_id` holds the trace ID when a request carries a W3C `traceparent` header; Hindsight 1.4.1 and earlier don't send one, and the proxy never passes trace headers on to the providers. `stencil_retry_after` is the number of seconds until Stencil's limit resets; above 60, it was the hourly limit. To see how often, and why, requests fall back:

```kusto
AppServiceConsoleLogs
| extend entry = parse_json(ResultDescription)
| where entry.logger == 'decision_proxy'
| summarize requests = count(), p95_seconds = percentile(todouble(entry.total_seconds), 95)
    by tostring(entry.message), bin(TimeGenerated, 1h)
```

`alert-hindsight-decision-fallback` checks these lines every 15 minutes and fires when, within the last hour, either

- Stencil answered more than three calls with 401, 402 or 403, so its key or plan needs attention, or
- at least ten calls fell back, and most calls did in three or more 5-minute periods. Hitting the per-minute limit stays quiet; steady traffic after the hourly limit is used up can fire it.

TypeSafe is billed while either lasts.

`tests/decision-proxy/run.sh` builds the image and runs it against mock providers. It needs Docker, OpenSSL and `jq`.

`tests/decision-proxy/live.sh` asks the real providers two small requests, the second with a made-up Stencil key to force the fallback. Pull requests that change the proxy run it with the `STENCIL_API_KEY` and `TYPESAFE_API_KEY` secrets of the `provider-test` environment; forks and Dependabot never do.

`main` deployments publish the image as `ghcr.io/pedropaulovc/hindsight-decision-proxy`, tagged with the git tree hash of `decision-proxy/`. App Service pulls it anonymously, so the package must be public; the workflow checks that and stops before touching Azure if it is not.

To go back to the plain container, revert the change that introduced the proxy, then delete the `main` and `decision-proxy` containers with `az webapp sitecontainers delete`: incremental deployments leave them behind. In an emergency, `az webapp config appsettings set` can point `HINDSIGHT_API_DECISION_MODEL_BASE_URL` straight at `https://cloud.stencil.so`.

## Deploy infrastructure

The GitHub Actions deployment uses the `prod` environment. Configure its `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, and `AZURE_SUBSCRIPTION_ID` secrets for workload identity, and these application secrets:

| Secret | Purpose |
| --- | --- |
| `HINDSIGHT_API_KEY` | Authentication for Hindsight API clients |
| `STENCIL_CLOUD_API_KEY` | Authentication for the Stencil Cloud Jev decision model |
| `TYPESAFE_API_KEY` | Authentication for TypeSafe, the decision proxy's fallback |
| `OTEL_RECEIVER_TOKEN` | Authentication for the private OTLP collector |
| `POSTGRES_ADMIN_PASSWORD` | PostgreSQL administrator password |

The workflow rejects an unset or empty `STENCIL_CLOUD_API_KEY` or `TYPESAFE_API_KEY` before deploying infrastructure. Both Bicep entrypoints require the secure `stencilCloudApiKey` and `typesafeApiKey` parameters, alongside the existing secure application parameters, and `decisionProxyImage`. Never commit keys or populate parameter examples with real credentials.

For the initial subscription-scoped bootstrap, supply secrets through environment variables in a trusted shell with tracing disabled:

```bash
: "${HINDSIGHT_API_KEY:?HINDSIGHT_API_KEY must be set}"
: "${STENCIL_CLOUD_API_KEY:?STENCIL_CLOUD_API_KEY must be set}"
: "${TYPESAFE_API_KEY:?TYPESAFE_API_KEY must be set}"
: "${OTEL_RECEIVER_TOKEN:?OTEL_RECEIVER_TOKEN must be set}"
: "${POSTGRES_ADMIN_PASSWORD:?POSTGRES_ADMIN_PASSWORD must be set}"
az deployment sub create \
  --location westus2 \
  --template-file infra/main.bicep \
  --parameters \
    hindsightApiKey="$HINDSIGHT_API_KEY" \
    stencilCloudApiKey="$STENCIL_CLOUD_API_KEY" \
    typesafeApiKey="$TYPESAFE_API_KEY" \
    decisionProxyImage="ghcr.io/pedropaulovc/hindsight-decision-proxy:$(git rev-parse HEAD:decision-proxy)" \
    otelReceiverToken="$OTEL_RECEIVER_TOKEN" \
    postgresAdminPassword="$POSTGRES_ADMIN_PASSWORD"
```

Routine deployments use `az deployment group create --resource-group rg-hindsight-wu2 --template-file infra/main-rg.bicep` with the same parameters. No Azure reranker account or model deployment is provisioned.

Deployments are incremental. Removing the former Cohere account, deployment, and reranker-specific metric alerts from Bicep does **not** delete existing Azure resources. Those resources remain unused after the Jev cutover and can be retired separately; do not switch this deployment to complete mode or delete unrelated resources.

Azure OpenAI metric alerts remain in place for HTTP 429 and other model errors, except HTTP 408. Azure records a 408 when Hindsight drops a request, mostly because its own caller disconnected; no alert covers that. `alert-hindsight-database-errors` fires on 20 or more Postgres errors within 6 hours, or on 20 or more failures to reach Postgres, and its `Reason` dimension says which. Those failures count only when at least five 5-minute periods of the 6 hours have two or more, or when Postgres crashed. A short restart, such as Azure's maintenance, stays quiet; a lasting outage is reported about 15 to 35 minutes after it starts. `alert-hindsight-app-model-errors` fires on more than three model errors within 15 minutes, leaves out the Postgres ones and covers Jev decision model errors that Hindsight reports in application logs, including exhausted HTTP 429 retries: with the decision proxy, those are requests that neither provider answered. Azure OpenAI HTTP 429 and oversized embedding inputs remain excluded from that log alert; there is no decision-model-specific Azure metric alert.

## Open the Control Plane

The Azure deployment runs the API container only. Start the Control Plane locally and point it at the deployed API:

```bash
az login
./scripts/start-control-plane.sh
```

The script reads the API key from the `HINDSIGHT_API_TENANT_API_KEY` setting on `app-hindsight-wu2` and keeps it in the Control Plane process environment. It does not print or pass the key on the command line.

Open [http://localhost:9999](http://localhost:9999) after the server starts. The UI listens on `localhost:9999` by default.

To supply the key yourself instead of reading Azure App Service settings:

```bash
export HINDSIGHT_CP_DATAPLANE_API_KEY='your-api-key'
./scripts/start-control-plane.sh
```

When `HINDSIGHT_CP_DATAPLANE_API_URL` points to another deployment, set `HINDSIGHT_CP_DATAPLANE_API_KEY` explicitly. The launcher never sends the production key to an overridden URL.

To protect the local UI with a separate access key:

```bash
HINDSIGHT_CP_ACCESS_KEY='your-control-plane-key' ./scripts/start-control-plane.sh
```

The launcher uses `@vectorize-io/hindsight-control-plane@1.3.0`. It resolves the package before loading either key. Set `HINDSIGHT_CP_HOSTNAME` or `HINDSIGHT_CP_PORT` to override its local bind address or port.

The deployed API endpoint is [https://hindsight.vza.net](https://hindsight.vza.net). The Azure App Service origin remains `app-hindsight-wu2.azurewebsites.net`. It does not host a public Control Plane page; a hosted UI would require a separate Control Plane service.

## Run the Control Plane as a background service

To start the local Control Plane automatically with the user systemd manager:

```bash
./scripts/install-control-plane-service.sh
```

This installs and enables `hindsight-control-plane.service`, which runs
`scripts/start-control-plane.sh`, binds the UI to `localhost:9999`, restarts it
after failures, and writes output to the user journal. If the service
environment does not set `HINDSIGHT_CP_DATAPLANE_API_KEY`, the launcher reads
the backend API key from the Azure App Service settings. Check the service and
follow its logs with:

```bash
systemctl --user status hindsight-control-plane.service
journalctl --user -u hindsight-control-plane.service -f
```

On WSL, enable the systemd user manager before installing if `systemctl --user`
is unavailable. Add this to `/etc/wsl.conf`, restart WSL, and rerun the
installer:

```ini
[boot]
systemd=true
```

The service starts when the user systemd manager starts. To start it at WSL
boot before an interactive login, enable user lingering once:

```bash
loginctl enable-linger "$USER"
```

To provide the backend key without Azure CLI, or to require a separate key for
the local UI, create
`${XDG_CONFIG_HOME:-$HOME/.config}/hindsight/control-plane.env` with mode `600`:

```bash
env_file="${XDG_CONFIG_HOME:-$HOME/.config}/hindsight/control-plane.env"
install -d "$(dirname "$env_file")"
touch "$env_file"
chmod 600 "$env_file"
```

Add the required values:

```text
HINDSIGHT_CP_DATAPLANE_API_KEY=your-api-key
HINDSIGHT_CP_ACCESS_KEY=your-control-plane-key
```

Then restart the service:

```bash
systemctl --user restart hindsight-control-plane.service
```

Disable the background service with:

```bash
systemctl --user disable --now hindsight-control-plane.service
```

The service is local-only; it does not publish a hosted Control Plane endpoint.


## Custom API hostname

The base Bicep deployment creates the App Service and exposes `apiHostnameVerificationId`. The hostname binding is a separate deployment because App Service provides that verification ID only after the app exists.

When DNS is already configured, the GitHub Actions deployment runs the base deployment, hostname binding, and TLS phases. For a first bootstrap, deploy the base infrastructure, publish the DNS records, then deploy `infra/hostname-binding.bicep` and `infra/hostname-tls.bicep` in order.

| Record | Name | Value |
| --- | --- | --- |
| CNAME | `hindsight` | `app-hindsight-wu2.azurewebsites.net` |
| TXT | `asuid.hindsight` | The `apiHostnameVerificationId` deployment output |

The TXT record is the recommended App Service ownership protection. Deploy the hostname binding after both records resolve:

```bash
az deployment group create \
  --resource-group rg-hindsight-wu2 \
  --template-file infra/hostname-binding.bicep \
  --parameters \
    appName=app-hindsight-wu2 \
    apiHostname=hindsight.vza.net
```

The TLS phase creates a free App Service managed certificate and binds it with SNI:

```bash
az deployment group create \
  --resource-group rg-hindsight-wu2 \
  --template-file infra/hostname-tls.bicep \
  --parameters \
    appName=app-hindsight-wu2 \
    planName=plan-hindsight-wu2 \
    apiHostname=hindsight.vza.net
```

Wait for the managed certificate deployment to finish before using HTTPS. The certificate requires the custom hostname's CNAME to point directly to `app-hindsight-wu2.azurewebsites.net`.
