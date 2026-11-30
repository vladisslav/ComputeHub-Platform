# Run the ComputeHub simulator

For the browser-only route, open the [Portfolio and Console guide](CONSOLE.md). Follow this walkthrough to exercise the real REST API and PostgreSQL-backed simulated provider.

Use a fresh PostgreSQL database you control and a dedicated login that owns only that database. Use the server's certificate hostname, public CA bundle, and a verified TLS route. Allow this login to create the domain and Minion schema objects in the disposable target. The demo creates synthetic records and leaves their history in that database. Install the locked dependencies below and run from the checkout root with Bash, OpenSSL, curl and jq. Ensure loopback port 3000 is free. The curl examples require version 7.76 or later.

## Install the locked dependencies

The release verification used Perl 5.42.0 and Carton 1.0.35. Install Carton in the active Perl, and make a C compiler, `make`, PostgreSQL client headers and `pg_config` available to build `DBD::Pg`.

```sh
perl -S cpanm --mirror https://cpan.metacpan.org --mirror-only 'Carton@1.0.35'
perl -S carton install --deployment
```

## Prepare PostgreSQL and start the services

In a fresh Bash shell set `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER` and `DB_SSLROOTCERT` to your disposable target. Export them before running the blocks below in the same shell. Start with the first block to initialize the domain and queue and launch the service processes. The password prompt is hidden. The generated API token is local to this run.

<!-- demo:startup -->
```bash
set +x
set -eo pipefail
: "${DB_HOST:?}" "${DB_PORT:?}" "${DB_NAME:?}" "${DB_USER:?}" "${DB_SSLROOTCERT:?}"
export DB_HOST DB_PORT DB_NAME DB_USER DB_SSLROOTCERT DB_SSLMODE=verify-full
read -rs -p 'Disposable database password: ' DB_PASSWORD
printf '\n'
export DB_PASSWORD MOJO_MODE=production
export MOJO_SECRET="$(openssl rand -hex 32)" API_TOKEN="$(openssl rand -hex 32)"

ch() { perl -S carton exec -- perl script/compute_hub "$@"; }
ch db_migrate
perl -S carton exec -- perl -Ilib -MComputeHub -MComputeHub::Lifecycle::Queue -e '
  my $queue = ComputeHub::Lifecycle::Queue->from_database(ComputeHub->new->database);
  $queue->minion->backend->pg->db->query("SELECT 1");
'
headers=$(mktemp)
(exec perl -S carton exec -- perl script/compute_hub lifecycle_dispatch) &
dispatcher=$!
(exec perl -S carton exec -- perl script/compute_hub lifecycle_worker --jobs 2) &
worker=$!
(exec perl -S carton exec -- perl script/compute_hub daemon -l http://127.0.0.1:3000) &
app=$!
trap 'kill "$app" "$worker" "$dispatcher" 2>/dev/null || true; rm -f "$headers"' EXIT
```

## Exercise capacity, replay and lifecycle settlement

Run the following block in the same shell. Use a fresh database for a clean run. Generated names keep the synthetic resources distinct if you run the lifecycle block again.

| Step | Expected result | Property exercised |
|---|---|---|
| Liveness, readiness and anonymous metrics | Health endpoints return HTTP 200 and anonymous metrics returns 401 | Database connectivity is verified separately from HTTP liveness; operational data is protected |
| Create node and provision | Node creation returns 201; provision returns 202 with an operation URL and settles as `stopped` | Accepted work settles asynchronously and reserves vCPU, memory and disk |
| Replay provision | Same instance and operation IDs, with the original allocation held | Replaying the same request preserves identity |
| Start and stop | Both writes return 202 and settle successfully; instance becomes `running`, then `stopped` | Accepted operations drive independent state transitions |
| Delete | Returns 202 and settles; instance becomes `released` and all three capacity dimensions return to the node | Capacity is released after simulated removal |

The script checks the provision response's `Location`, verifies the original IDs on replay, follows the other operation IDs to settlement, and checks that delete releases all three capacity dimensions.

<!-- demo:lifecycle -->
```bash
base=http://127.0.0.1:3000
api() {
  printf 'Authorization: Bearer %s\n' "$API_TOKEN" |
    curl -q --fail-with-body -sS --noproxy "*" --max-time 5 -H @- "$@"
}
curl -q --fail -sS --noproxy "*" --max-time 5 --retry 10 --retry-connrefused "$base/health/live"
curl -q --fail -sS --noproxy "*" --max-time 5 "$base/health/ready"
test "$(curl -q -sS --noproxy "*" --max-time 5 -o /dev/null -w '%{http_code}' "$base/metrics")" = 401
run="reviewer-$(openssl rand -hex 6)"
node_json=$(jq -nc --arg name "$run" \
  '{name:$name,total:{vcpu:2,memory_mib:4096,disk_mib:20480}}')
node=$(api -H 'Content-Type: application/json' -d "$node_json" "$base/v1/nodes" | jq -er .id)
instance_json=$(jq -nc --arg node "$node" --arg name "$run-vm" \
  '{node_id:$node,name:$name,resources:{vcpu:2,memory_mib:4096,disk_mib:20480}}')

provision() {
  api -D "$headers" -H 'Content-Type: application/json' -H "Idempotency-Key: $run-provision" \
    -d "$instance_json" "$base/v1/instances"
}
settle() {
  local location="$1" attempt reply status
  for ((attempt=0; attempt<30; attempt++)); do
    reply=$(api "$base$location") || return 1
    status=$(jq -er .status <<< "$reply") || return 1
    case "$status" in
      succeeded) jq . <<< "$reply"; return 0 ;;
      failed) jq . <<< "$reply"; return 1 ;;
    esac
    sleep 1
  done
  jq . <<< "$reply"
  return 1
}
accepted=$(provision)
instance=$(jq -er .instance_id <<< "$accepted")
operation=$(jq -er .operation_id <<< "$accepted")
location=$(awk 'tolower($1) == "location:" { sub(/\r$/, "", $2); print $2 }' "$headers")
test "$location" = "/v1/operations/$operation"
settle "$location"
replay=$(provision)
jq -e --arg instance "$instance" --arg operation "$operation" \
  '.instance_id == $instance and .operation_id == $operation' <<< "$replay"
url="$base/v1/instances/$instance"
api "$url" | jq -e '.state == "stopped"'
api "$base/v1/nodes/$node" | jq -e '.allocated == .total'

for action in start stop; do
  action_json=$(jq -nc --arg action "$action" '{action:$action}')
  accepted=$(api -H 'Content-Type: application/json' -H "Idempotency-Key: $run-$action" \
    -d "$action_json" "$url/actions")
  operation=$(jq -er .operation_id <<< "$accepted")
  settle "/v1/operations/$operation"
  state=running
  if [[ "$action" == stop ]]; then state=stopped; fi
  api "$url" | jq -e --arg state "$state" '.state == $state'
done
accepted=$(api -X DELETE -H "Idempotency-Key: $run-delete" "$url")
operation=$(jq -er .operation_id <<< "$accepted")
settle "/v1/operations/$operation"
api "$url" | jq -e '.state == "released"'
api "$base/v1/nodes/$node" | jq -e '.available == .total and (.allocated | all(. == 0))'
api "$base/metrics"
ch lifecycle_status
```

If a lifecycle write times out or reports `write_outcome_unknown`, reconcile with the operation status when its ID is known. Replay the exact original payload and key to recover its ID after a lost response. Exit the shell to stop the three processes and remove the temporary response-header file. The synthetic database records remain for inspection. Discard the disposable database when you have finished with it.

## Contention and worker recovery

To reproduce contention and process interruption, use the local Docker PostgreSQL fixture with the locked dependencies. The fixture verifies TLS and uses generated credentials and schemas. The load drill issues simultaneous provision attempts for one node and checks bounded admission, allocation and terminal outcomes. The process drill interrupts a worker after a simulator receipt is committed, then checks that its replacement settles the original operation with one receipt and one terminal transition. It also verifies guarded rearm of blocked delivery. These commands run test-induced failures only in the disposable fixture.

```sh
COMPUTEHUB_RUN_LOAD_TESTS=1 perl -S carton exec -- script/ci_postgres_fixture \
  prove -lv t/integration/lifecycle_load.t
COMPUTEHUB_RUN_PROCESS_TESTS=1 perl -S carton exec -- script/ci_postgres_fixture \
  prove -lv t/integration/lifecycle_process.t
```

The reviewer sequence passed on a fresh local PostgreSQL 19 database over verified TLS. One synthetic instance completed provision, start, stop and delete. The verification also inspected PostgreSQL and found one simulator receipt per operation. The VPS fault, replay and contention measurements are in the [case study](CASE-STUDY.md).

## View the OpenAPI contract locally

Use a local Swagger UI container to browse [openapi.yaml](openapi.yaml). The following immutable Swagger UI 5.27.1 image rendered the release contract in Chrome. Bind only the viewer to loopback, disable submission and the external validator, and keep credential persistence disabled. Open `http://127.0.0.1:8081/` and leave authorization empty. Use curl against the loopback application for live requests.

```sh
SWAGGER_UI_IMAGE=swaggerapi/swagger-ui@sha256:b1349bb9d73b731bef71bcbb40470d88386c7e806db4b8e2abef73410ab8f889
docker pull "$SWAGGER_UI_IMAGE"
docker run --rm --pull=never -p 127.0.0.1:8081:8080 \
  --mount "type=bind,source=$PWD/docs/openapi.yaml,target=/openapi.yaml,readonly" \
  -e SWAGGER_JSON=/openapi.yaml -e VALIDATOR_URL=none \
  -e PERSIST_AUTHORIZATION=false -e SUPPORTED_SUBMIT_METHODS='[]' \
  "$SWAGGER_UI_IMAGE"
```

For automated checks and their acceptance limits, see [testing](TESTING.md).
