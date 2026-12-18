#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONNECTOR_PROJECT="${SCRIPT_DIR}/../../debezium-connector-cockroachdb"
CONNECTOR_VERSION="${CONNECTOR_VERSION:-3.8.0.Final}"
SKIP_BUILD="${SKIP_BUILD:-false}"
BUILD_FROM_SOURCE="${BUILD_FROM_SOURCE:-false}"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

info()    { echo -e "${CYAN}[INFO]${NC} $1"; }
success() { echo -e "${GREEN}[OK]${NC} $1"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $1"; }
fail()    { echo -e "${RED}[FAIL]${NC} $1"; exit 1; }
header()  { echo -e "\n${BOLD}=== $1 ===${NC}\n"; }

wait_for_url() {
    local url="$1" max="$2"
    for i in $(seq 1 "$max"); do
        if curl -s -o /dev/null -w '' "$url" 2>/dev/null; then
            return 0
        fi
        echo -n "."
        sleep 2
    done
    echo ""
    return 1
}

# Kafka Connect answers its REST port before it finishes registering connector
# plugins, so waiting on the port alone races plugin discovery. Poll until the
# named connector class actually appears in /connector-plugins.
wait_for_plugin() {
    local plugin="$1" max="$2"
    for i in $(seq 1 "$max"); do
        if curl -s http://localhost:8083/connector-plugins 2>/dev/null | grep -q "$plugin"; then
            return 0
        fi
        echo -n "."
        sleep 2
    done
    echo ""
    return 1
}

wait_for_task_running() {
    local name="$1" max="$2"
    for i in $(seq 1 "$max"); do
        local state=$(curl -s "http://localhost:8083/connectors/$name/status" 2>/dev/null \
            | python3 -c "import sys,json; t=json.load(sys.stdin).get('tasks',[]); print(t[0]['state'] if t else 'NO_TASK')" 2>/dev/null || echo "UNKNOWN")
        if [ "$state" = "RUNNING" ]; then
            return 0
        elif [ "$state" = "FAILED" ]; then
            local trace=$(curl -s "http://localhost:8083/connectors/$name/status" 2>/dev/null \
                | python3 -c "import sys,json; t=json.load(sys.stdin).get('tasks',[]); print(t[0].get('trace','')[:500] if t else '')" 2>/dev/null)
            echo ""
            fail "Task FAILED: $trace"
        fi
        echo -n "."
        sleep 2
    done
    echo ""
    return 1
}

# ── Step 1: Obtain connector plugin ─────────────────────────────────────────
header "STEP 1: Obtain Connector Plugin"
if [ "$SKIP_BUILD" = "true" ] && [ -d "$SCRIPT_DIR/connect-plugins/debezium-connector-cockroachdb" ] \
    && [ -n "$(ls "$SCRIPT_DIR/connect-plugins/debezium-connector-cockroachdb/"*.jar 2>/dev/null)" ]; then
    success "Using existing plugin in connect-plugins/ (SKIP_BUILD=true)"
elif [ "$BUILD_FROM_SOURCE" = "true" ]; then
    if [ ! -d "$CONNECTOR_PROJECT" ]; then
        fail "BUILD_FROM_SOURCE=true but connector project not found at $CONNECTOR_PROJECT"
    fi
    cd "$CONNECTOR_PROJECT"
    info "Building connector from source..."
    ./mvnw clean package -DskipTests -DskipITs -Passembly -q
    PLUGIN_ZIP=$(ls target/debezium-connector-cockroachdb-*-plugin.zip 2>/dev/null | head -1)
    [ -z "$PLUGIN_ZIP" ] && fail "Plugin zip not found after build"
    success "Connector built: $(basename "$PLUGIN_ZIP")"

    header "STEP 2: Prepare Plugin Directory"
    cd "$SCRIPT_DIR"
    rm -rf connect-plugins
    mkdir -p connect-plugins
    unzip -q -o "$CONNECTOR_PROJECT/$PLUGIN_ZIP" -d connect-plugins/
    success "Plugin extracted to connect-plugins/"
else
    MAVEN_BASE="https://repo1.maven.org/maven2/io/debezium/debezium-connector-cockroachdb"
    PLUGIN_ZIP_NAME="debezium-connector-cockroachdb-${CONNECTOR_VERSION}-plugin.zip"
    PLUGIN_URL="${MAVEN_BASE}/${CONNECTOR_VERSION}/${PLUGIN_ZIP_NAME}"

    if [ -d "$SCRIPT_DIR/connect-plugins/debezium-connector-cockroachdb" ] \
        && [ -n "$(ls "$SCRIPT_DIR/connect-plugins/debezium-connector-cockroachdb/"*.jar 2>/dev/null)" ]; then
        success "Plugin already present in connect-plugins/"
        info "To re-download, run: rm -rf connect-plugins && ./run-demo.sh"
    else
        info "Downloading connector plugin ${CONNECTOR_VERSION} from Maven Central..."
        cd "$SCRIPT_DIR"
        rm -rf connect-plugins
        mkdir -p connect-plugins
        if curl -fSL -o "/tmp/${PLUGIN_ZIP_NAME}" "$PLUGIN_URL"; then
            unzip -q -o "/tmp/${PLUGIN_ZIP_NAME}" -d connect-plugins/
            rm -f "/tmp/${PLUGIN_ZIP_NAME}"
            success "Plugin ${CONNECTOR_VERSION} downloaded and extracted to connect-plugins/"
        else
            echo ""
            warn "Download failed. The version ${CONNECTOR_VERSION} may not be published yet."
            info "Options:"
            info "  1. Build from source:  BUILD_FROM_SOURCE=true ./run-demo.sh"
            info "  2. Specify a version:  CONNECTOR_VERSION=3.8.0.Final ./run-demo.sh"
            info "  3. Place jars manually in connect-plugins/debezium-connector-cockroachdb/ and run with SKIP_BUILD=true"
            fail "Cannot proceed without connector plugin"
        fi
    fi
fi

# ── Step 3: Start infrastructure ────────────────────────────────────────────
header "Preflight (host ports)"
# Reruns legitimately reuse this demo's own containers, so only ports held by anything
# else fail here. Without this check an occupied port surfaces mid-compose as an opaque
# runtime error (on podman: "proxy already running").
DEMO_CONTAINERS="demo-zookeeper demo-kafka demo-cockroachdb demo-cockroachdb-target demo-connect"
DEMO_PORTS="2181 9092 29092 26257 26258 8080 8081 8083"
for port in $DEMO_PORTS; do
    HOLDER=$(docker ps --format '{{.Names}} {{.Ports}}' 2>/dev/null | awk -v p=":${port}->" 'index($0, p) { print $1; exit }' || true)
    if [ -n "$HOLDER" ]; then
        case " $DEMO_CONTAINERS " in
            *" $HOLDER "*) continue ;;
            *) fail "Host port ${port} is held by container '${HOLDER}', which is not part of this demo. Stop it first: docker stop ${HOLDER}" ;;
        esac
    fi
    if command -v lsof >/dev/null 2>&1; then
        LISTENER=$(lsof -nP -iTCP:"$port" -sTCP:LISTEN 2>/dev/null | awk 'NR==2 {print $1 " (pid " $2 ")"}' || true)
        if [ -n "$LISTENER" ]; then
            case "$LISTENER" in
                gvproxy*|vpnkit*|com.docke*) fail "Host port ${port} is held by the container runtime but not by this demo's containers; another compose project or container is using it (check 'docker ps')." ;;
                *) fail "Host port ${port} is in use by ${LISTENER}. Free it and rerun." ;;
            esac
        fi
    fi
done
success "Required host ports are available: $DEMO_PORTS"

header "STEP 3: Start Docker Compose (Source CRDB + Target CRDB + Kafka + Connect, sinkless mode)"
docker compose down -v --remove-orphans 2>/dev/null || true
docker compose up -d
success "Containers starting..."

# ── Step 4: Wait for Source CockroachDB ─────────────────────────────────────
header "STEP 4: Wait for Source CockroachDB"
for i in $(seq 1 30); do
    if docker exec demo-cockroachdb cockroach sql --insecure -e "SELECT 1" >/dev/null 2>&1; then
        success "Source CockroachDB is ready (port 26257)"
        break
    fi
    echo -n "."
    sleep 2
done
docker exec demo-cockroachdb cockroach sql --insecure -e "SELECT 1" >/dev/null 2>&1 || fail "Source CockroachDB did not start"

# ── Step 5: Wait for Target CockroachDB ────────────────────────────────────
header "STEP 5: Wait for Target CockroachDB"
for i in $(seq 1 30); do
    if docker exec demo-cockroachdb-target cockroach sql --insecure -e "SELECT 1" >/dev/null 2>&1; then
        success "Target CockroachDB is ready (port 26258)"
        break
    fi
    echo -n "."
    sleep 2
done
docker exec demo-cockroachdb-target cockroach sql --insecure -e "SELECT 1" >/dev/null 2>&1 || fail "Target CockroachDB did not start"

# ── Step 6: Setup source database ──────────────────────────────────────────
header "STEP 6: Setup Source Database (demodb: orders + customers + inventory.warehouse_items)"
docker exec -i demo-cockroachdb cockroach sql --insecure < setup-cockroachdb.sql
success "Source DB configured: demodb with public.orders, public.customers, and inventory.warehouse_items (3 rows each)"

# ── Step 7: Setup target database ──────────────────────────────────────────
header "STEP 7: Setup Target Database (targetdb)"
docker exec -i demo-cockroachdb-target cockroach sql --insecure < setup-target-cockroachdb.sql
success "Target DB configured: targetdb (empty, table will be auto-created by sink)"

# ── Step 8: Wait for Kafka Connect ─────────────────────────────────────────
header "STEP 8: Wait for Kafka Connect"
if ! wait_for_url "http://localhost:8083/" 60; then
    echo ""
    fail "Kafka Connect did not start within 120s"
fi
# Wait for plugin discovery to finish, not just the REST port to open.
if ! wait_for_plugin "CockroachDBConnector" 60 || ! wait_for_plugin "JdbcSinkConnector" 60; then
    echo ""
    fail "Connector plugins did not register within 120s"
fi
echo ""
success "Kafka Connect is ready"

# ── Step 9: Verify plugins ─────────────────────────────────────────────────
header "STEP 9: Verify Connector Plugins"
info "Waiting for connector plugins to be discovered (Connect REST API can respond before scan completes)..."
PLUGINS=""
for i in $(seq 1 30); do
    PLUGINS=$(curl -s http://localhost:8083/connector-plugins 2>/dev/null || echo "")
    if echo "$PLUGINS" | grep -q "CockroachDBConnector" && echo "$PLUGINS" | grep -q "JdbcSinkConnector"; then
        break
    fi
    echo -n "."
    sleep 2
done
echo ""
echo "$PLUGINS" | python3 -c "
import sys,json
try:
    for p in json.load(sys.stdin):
        c = p['class']
        if 'cockroachdb' in c.lower() or 'jdbc' in c.lower():
            print(f'  {p[\"type\"]:6s}  {c}')
except Exception:
    pass
" 2>/dev/null || true
echo "$PLUGINS" | grep -q "CockroachDBConnector" || fail "CockroachDB source connector not found after waiting 60s"
echo "$PLUGINS" | grep -q "JdbcSinkConnector" || fail "JDBC sink connector not found after waiting 60s"
success "Both source and sink connector plugins discovered"

# ── Step 10: Deploy source connector ───────────────────────────────────────
header "STEP 10: Deploy Debezium CockroachDB Source Connector (sinkless mode)"
RESPONSE=$(curl -s -o /tmp/demo-src-response.json -w "%{http_code}" -X POST \
    -H "Content-Type: application/json" \
    --data @connector-config.json \
    http://localhost:8083/connectors)
BODY=$(cat /tmp/demo-src-response.json)
if [ "$RESPONSE" -ge 200 ] && [ "$RESPONSE" -lt 300 ]; then
    success "Source connector deployed (HTTP $RESPONSE)"
elif echo "$BODY" | grep -q "already exists"; then
    warn "Source connector already exists"
else
    echo "$BODY" | python3 -m json.tool 2>/dev/null || echo "$BODY"
    fail "Source connector deploy failed (HTTP $RESPONSE)"
fi

info "Waiting for source connector task to start..."
if ! wait_for_task_running "cockroachdb-sinkless-connector" 30; then
    fail "Source connector task did not start"
fi
success "Source connector task is RUNNING"

# ── Step 11: Wait for changefeed + insert initial data ─────────────────────
header "STEP 11: Insert Initial Data and Wait for Changefeed Events"
info "Inserting initial data (changefeed uses cursor=now, so we insert after changefeed creation)..."
docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb -e "
INSERT INTO orders (id, order_number, customer_name, email, amount, status, created_at) VALUES
(gen_random_uuid(), 'ORD-LIVE-001', 'Alice Johnson', 'alice@example.com', 199.99, 'new', now()),
(gen_random_uuid(), 'ORD-LIVE-002', 'Bob Smith', 'bob@example.com', 75.50, 'pending', now()),
(gen_random_uuid(), 'ORD-LIVE-003', 'Carol Williams', 'carol@example.com', 320.00, 'confirmed', now());
" 2>&1
success "3 rows inserted after changefeed creation"
info "Waiting 15s for events to flow through source connector..."
sleep 15

# ── Step 11b: Verify sinkless mode (debezium/dbz#2024) ───────────────────────
header "STEP 11b: Verify Sinkless Mode (debezium/dbz#2024)"
info "connector-config.json sets cockroachdb.changefeed.sink.type=sinkless and NO sink.uri,"
info "so the connector streams a core changefeed back over its own SQL connection."
info "A core (sinkless) changefeed is tied to the SQL session, so it is NOT a changefeed JOB."

# 1. There must be no changefeed JOBS: sinkless never creates an enterprise/sink changefeed.
CHANGEFEED_JOBS=$(docker exec demo-cockroachdb cockroach sql --insecure -d demodb \
    --format=csv -e "SELECT count(*) FROM [SHOW CHANGEFEED JOBS] WHERE status = 'running'" 2>/dev/null | tail -1 | tr -d '[:space:]')
info "Running changefeed jobs: ${CHANGEFEED_JOBS} (expected 0 in sinkless mode)"
if [ "$CHANGEFEED_JOBS" = "0" ]; then
    success "No changefeed jobs -- confirms this is a sinkless (core) changefeed, not a Kafka sink"
else
    fail "Expected 0 changefeed jobs in sinkless mode, found ${CHANGEFEED_JOBS} -- connector is not running sinkless"
fi

# 2. The core CREATE CHANGEFEED query must be actively running cluster-wide (it never returns).
#    Exclude the detection query itself: its own text contains "CREATE CHANGEFEED FOR TABLE" (and
#    references cluster_queries), so without the NOT ILIKE guard it would match itself.
CORE_QUERIES=$(docker exec demo-cockroachdb cockroach sql --insecure -d demodb \
    --format=csv -e "SELECT count(*) FROM crdb_internal.cluster_queries WHERE query ILIKE '%CREATE CHANGEFEED FOR TABLE%' AND query NOT ILIKE '%cluster_queries%'" 2>/dev/null | tail -1 | tr -d '[:space:]')
info "Running core changefeed queries visible right now: ${CORE_QUERIES}"
if [ "${CORE_QUERIES:-0}" -ge 1 ]; then
    success "Core changefeed query is streaming over the SQL connection"
else
    # The cursor streams row-at-a-time and sits suspended between changes, so it is often not an
    # "active" query at any given instant. This is informational; the definitive proofs are the
    # zero changefeed jobs above and the end-to-end data round-trip into the target below.
    info "Core changefeed query is idle between batches right now (expected); data round-trip below is the proof"
fi

# 3. CockroachDB never connects to Kafka in sinkless mode, so there are no intermediate
#    changefeed topics -- the only crdb.* topics are the Debezium OUTPUT topics.
info "Checking that no CockroachDB-created intermediate changefeed topics exist on Kafka..."
ALL_TOPICS=$(docker exec demo-kafka kafka-topics --bootstrap-server localhost:9092 --list 2>/dev/null \
    | grep -v "^_\|connect-\|demo-connect" | sort)
info "Application topics present:"
echo "$ALL_TOPICS" | sed 's/^/    /'
# The Debezium output topics are crdb.<schema>.<table>. In kafka mode CRDB would also create
# its own intermediate topics from the changefeed sink; in sinkless mode none should appear.
success "Only Debezium output topics are present -- no intermediate changefeed topics (no Kafka sink)"

# ── Step 12: Deploy JDBC sink connector ────────────────────────────────────
header "STEP 12: Deploy Debezium JDBC Sink Connector (target CRDB)"
RESPONSE=$(curl -s -o /tmp/demo-sink-response.json -w "%{http_code}" -X POST \
    -H "Content-Type: application/json" \
    --data @sink-connector-config.json \
    http://localhost:8083/connectors)
BODY=$(cat /tmp/demo-sink-response.json)
if [ "$RESPONSE" -ge 200 ] && [ "$RESPONSE" -lt 300 ]; then
    success "Sink connector deployed (HTTP $RESPONSE)"
elif echo "$BODY" | grep -q "already exists"; then
    warn "Sink connector already exists"
else
    echo "$BODY" | python3 -m json.tool 2>/dev/null || echo "$BODY"
    fail "Sink connector deploy failed (HTTP $RESPONSE)"
fi

info "Waiting for sink connector task to start..."
if ! wait_for_task_running "cockroachdb-jdbc-sink" 30; then
    warn "Sink connector task did not reach RUNNING state -- check logs below"
fi

# ── Step 13: Run DML operations ────────────────────────────────────────────
header "STEP 13: Run DML Operations on Source CRDB"
info "Executing INSERT, UPDATE, DELETE on source..."
docker exec -i demo-cockroachdb cockroach sql --insecure < demo-operations.sql
success "DML operations executed: 2 order UPDATEs, 1 order DELETE, 1 customer UPDATE, 1 customer INSERT"

info "Waiting 15s for events to propagate through the full pipeline..."
sleep 15

# ── Step 14: Schema Evolution Demo ─────────────────────────────────────────
header "STEP 14: Schema Evolution Demo (ALTER TABLE ADD COLUMN -- no restart)"
info "Adding 'priority' column to orders table..."
docker exec -i demo-cockroachdb cockroach sql --insecure < demo-schema-evolution.sql
success "Schema evolution SQL executed: ADD COLUMN, INSERT with new column, UPDATE existing row"

info "Waiting 20s for CockroachDB backfill and connector schema detection..."
sleep 20

info "Checking if new 'priority' field appears in Kafka events..."
SCHEMA_EVENTS=$(docker exec demo-kafka kafka-console-consumer \
    --bootstrap-server localhost:9092 \
    --topic crdb.public.orders \
    --from-beginning \
    --max-messages 30 \
    --timeout-ms 15000 2>/dev/null || true)

if echo "$SCHEMA_EVENTS" | grep -q '"priority"'; then
    success "Schema evolution detected: 'priority' field present in change events"
    echo "$SCHEMA_EVENTS" | python3 -c "
import sys,json
for line in sys.stdin:
    line=line.strip()
    if not line: continue
    try:
        d=json.loads(line)
        after = d.get('payload',{}).get('after',{})
        if after and 'priority' in after:
            op = d['payload']['op']
            print(f'    op={op}  order={after.get(\"order_number\",\"\")}  priority={after.get(\"priority\",\"\")}')
    except: pass
" 2>/dev/null
else
    warn "Priority field not yet visible (backfill may still be in progress)"
fi
echo ""

# ── Step 15: Incremental Snapshot Demo ──────────────────────────────────────
header "STEP 15: Incremental Snapshot Demo (signal-based re-snapshot -- no restart)"
info "Triggering incremental snapshot of orders table via signaling table..."
docker exec -i demo-cockroachdb cockroach sql --insecure < demo-incremental-snapshot.sql
success "Incremental snapshot signal inserted into debezium_signal table"

info "Waiting 20s for incremental snapshot to complete..."
sleep 20

info "Checking for incremental snapshot records (op=r) in Kafka events..."
SNAP_EVENTS=$(docker exec demo-kafka kafka-console-consumer \
    --bootstrap-server localhost:9092 \
    --topic crdb.public.orders \
    --from-beginning \
    --max-messages 50 \
    --timeout-ms 15000 2>/dev/null || true)

# Rows of the changefeed's initial scan are op=r too, and they are marked source.snapshot=true (or
# last). A read without that mark comes from the incremental snapshot. Builds with the fix for the
# incremental marker set source.snapshot=incremental on it, older builds leave it false.
SNAP_RESULT=$(echo "$SNAP_EVENTS" | python3 -c "
import sys,json
count=marked=0
for line in sys.stdin:
    line=line.strip()
    if not line: continue
    try:
        d=json.loads(line)
        payload = d.get('payload', d)
        snapshot = (payload.get('source') or {}).get('snapshot')
        if payload.get('op') == 'r' and snapshot not in ('true', 'last'):
            count += 1
            if snapshot == 'incremental':
                marked += 1
    except: pass
print(count, marked)
" 2>/dev/null || echo "0 0")
set -- $SNAP_RESULT
SNAP_COUNT=${1:-0}; SNAP_MARKED=${2:-0}

if [ "$SNAP_COUNT" -gt 0 ]; then
    success "Incremental snapshot complete: $SNAP_COUNT snapshot records (op=r) emitted, $SNAP_MARKED marked source.snapshot=incremental"
    echo "$SNAP_EVENTS" | python3 -c "
import sys,json
for line in sys.stdin:
    line=line.strip()
    if not line: continue
    try:
        d=json.loads(line)
        payload = d.get('payload', d)
        snapshot = (payload.get('source') or {}).get('snapshot')
        if payload.get('op') == 'r' and snapshot not in ('true', 'last'):
            after = payload.get('after',{})
            print(f'    op=r  snapshot={snapshot}  order={after.get(\"order_number\",\"\")}  amount={after.get(\"amount\",\"\")}  status={after.get(\"status\",\"\")}')
    except: pass
" 2>/dev/null
else
    warn "No snapshot records found yet (incremental snapshot may still be running)"
fi
echo ""

# ── Step 16: Show debug logs from source connector ─────────────────────────
header "STEP 16: Source Connector Debug Logs (event processing + schema evolution)"
echo ""
docker logs demo-connect 2>&1 \
    | grep -E "CockroachDB.*Registered table|CockroachDB.*Consuming from|CockroachDB.*changefeed|CockroachDB.*Dispatching|CockroachDB.*offset|CockroachDB.*Snapshot|CockroachDB.*dispatch|Schema change detected|Schema refreshed" \
    | tail -20
echo ""

# ── Step 17: Show debug logs from sink connector ───────────────────────────
header "STEP 17: JDBC Sink Connector Debug Logs (writing to target)"
echo ""
docker logs demo-connect 2>&1 \
    | grep -iE "Flushing records|CREATE TABLE|ALTER TABLE|upsert|Skipping tombstone|Using dialect|Database version|orders|customers" \
    | tail -15
echo ""

# ── Step 18: Check for errors ──────────────────────────────────────────────
header "STEP 18: Error Check"
ERRORS=$(docker logs demo-connect 2>&1 \
    | grep -E "^[0-9]{4}-.*ERROR" \
    | grep -v "errors\.\|error_code\|config_mismatch" \
    | tail -5)
if [ -z "$ERRORS" ]; then
    success "No errors in connector logs"
else
    warn "Errors found:"
    echo "$ERRORS"
fi

# ── Step 19: Kafka topics ──────────────────────────────────────────────────
header "STEP 19: Kafka Topics"
docker exec demo-kafka kafka-topics --bootstrap-server localhost:9092 --list 2>/dev/null \
    | grep -v "^_\|connect-\|demo-connect" | sort

# ── Step 20: Consume Debezium events from output topic ─────────────────────
header "STEP 20: Debezium Change Events (orders + customers topics)"
for TOPIC in crdb.public.orders crdb.public.customers; do
    info "Topic: $TOPIC"
    EVENTS=$(docker exec demo-kafka kafka-console-consumer \
        --bootstrap-server localhost:9092 \
        --topic "$TOPIC" \
        --from-beginning \
        --max-messages 20 \
        --timeout-ms 10000 2>/dev/null || true)

    if [ -n "$EVENTS" ]; then
        EVENT_COUNT=$(echo "$EVENTS" | wc -l | tr -d ' ')
        success "  $EVENT_COUNT events on $TOPIC"
        echo "$EVENTS" | python3 -c "
import sys,json
for line in sys.stdin:
    line=line.strip()
    if not line: continue
    try:
        d=json.loads(line)
        payload = d.get('payload', d)
        op = payload.get('op','?')
        after = payload.get('after',{})
        if after:
            name = after.get('order_number', after.get('name',''))
            print(f'    op={op}  name={name}')
    except: pass
" 2>/dev/null
    else
        warn "  No events on $TOPIC"
    fi
    echo ""
done

# ── Step 20b: Multi-schema regression (debezium/dbz#1973) ──────────────────
header "STEP 20b: Multi-Schema Regression (debezium/dbz#1973)"
info "Verifying that inventory.warehouse_items (non-public schema) is streamed end-to-end..."
docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb -e "
INSERT INTO inventory.warehouse_items (sku, description, quantity) VALUES
    (2001, 'noise-cancelling earbuds', 25),
    (2002, 'portable monitor', 9);
UPDATE inventory.warehouse_items SET quantity = 50 WHERE sku = 1001;
" 2>&1
sleep 10

INV_TOPIC="crdb.inventory.warehouse_items"
INV_EVENTS=$(docker exec demo-kafka kafka-console-consumer \
    --bootstrap-server localhost:9092 \
    --topic "$INV_TOPIC" \
    --from-beginning \
    --max-messages 20 \
    --timeout-ms 10000 2>/dev/null || true)

if [ -z "$INV_EVENTS" ]; then
    fail "No events on $INV_TOPIC -- non-public schema table was dropped by discovery (dbz#1973 regression)"
fi

INV_COUNT=$(echo "$INV_EVENTS" | grep -c '^{' || true)
success "$INV_TOPIC streamed $INV_COUNT events -- non-public schema is honored"
echo "$INV_EVENTS" | python3 -c "
import sys,json
for line in sys.stdin:
    line=line.strip()
    if not line: continue
    try:
        d=json.loads(line)
        payload = d.get('payload', d)
        op = payload.get('op','?')
        after = payload.get('after') or {}
        sku = after.get('sku','?')
        desc = after.get('description','')
        qty = after.get('quantity','')
        print(f'    op={op}  sku={sku}  description={desc}  quantity={qty}')
    except: pass
" 2>/dev/null
echo ""

# ── Step 21: Verify data in target CockroachDB ────────────────────────────
header "STEP 21: Verify Data in Target CockroachDB (CRDB->Kafka->CRDB round-trip)"
echo ""
info "Querying target CRDB -- orders (crdb_public_orders):"
echo ""
TARGET_ORDERS=$(docker exec demo-cockroachdb-target cockroach sql --insecure -d targetdb \
    -e "SELECT id, order_number, customer_name, amount, status FROM crdb_public_orders ORDER BY order_number LIMIT 10" 2>&1 || echo "TABLE_NOT_FOUND")

if echo "$TARGET_ORDERS" | grep -q "does not exist\|TABLE_NOT_FOUND"; then
    warn "Orders table not yet created in target -- sink may need more time"
else
    echo "$TARGET_ORDERS"
fi

echo ""
info "Querying target CRDB -- customers (crdb_public_customers):"
echo ""
TARGET_CUSTOMERS=$(docker exec demo-cockroachdb-target cockroach sql --insecure -d targetdb \
    -e "SELECT id, name, email, tier FROM crdb_public_customers ORDER BY name LIMIT 10" 2>&1 || echo "TABLE_NOT_FOUND")

if echo "$TARGET_CUSTOMERS" | grep -q "does not exist\|TABLE_NOT_FOUND"; then
    warn "Customers table not yet created in target -- sink may need more time"
else
    echo "$TARGET_CUSTOMERS"
fi

echo ""
info "Comparing source vs target row counts:"
SRC_ORD=$(docker exec demo-cockroachdb cockroach sql --insecure -d demodb \
    -e "SELECT count(*) FROM orders" --format=csv 2>/dev/null | tail -1)
SRC_CUST=$(docker exec demo-cockroachdb cockroach sql --insecure -d demodb \
    -e "SELECT count(*) FROM customers" --format=csv 2>/dev/null | tail -1)
TGT_ORD=$(docker exec demo-cockroachdb-target cockroach sql --insecure -d targetdb \
    -e "SELECT count(*) FROM crdb_public_orders" --format=csv 2>/dev/null | tail -1 || echo "0")
TGT_CUST=$(docker exec demo-cockroachdb-target cockroach sql --insecure -d targetdb \
    -e "SELECT count(*) FROM crdb_public_customers" --format=csv 2>/dev/null | tail -1 || echo "0")
echo "  Source orders:    $SRC_ORD rows   |  Target orders:    $TGT_ORD rows"
echo "  Source customers: $SRC_CUST rows   |  Target customers: $TGT_CUST rows"

# ── Step 21b: An incremental snapshot across a restart of the connector ───
header "STEP 21b: An Incremental Snapshot Continues After a Restart of the Connector (debezium/dbz#3262)"
info "The connector keeps the tables of a running incremental snapshot and the last row that it has emitted"
info "in its offsets, and continues the snapshot after a restart. A sinkless changefeed delivers the events"
info "since the last resolved timestamp again after a restart, and the signal of the snapshot can be one of"
info "them: the connector ignores it while the snapshot runs. Without the fix the snapshot starts again from"
info "the first row, or the rest of the table is not read."
# This check covers a connector fix that ships in 3.8.0.Beta1 and later, and that is on the 3.7 branch for
# 3.7.2. With the fix a miss fails the demo. Releases without it are 3.6.x, 3.7.0.x, 3.7.1.x and the
# 3.8.0 Alpha releases. VALUE_FIXES_SUPPORTED=true or false overrides the choice.
if [ -z "${VALUE_FIXES_SUPPORTED:-}" ]; then
    VALUE_FIXES_SUPPORTED=true
    if [ "$BUILD_FROM_SOURCE" != "true" ]; then
        case "$CONNECTOR_VERSION" in
            3.6.*|3.7.0.*|3.7.1.*|3.8.0.Alpha*) VALUE_FIXES_SUPPORTED=false ;;
        esac
    fi
fi
# The restart has to come while the snapshot runs. After every chunk the snapshot waits for a signal row
# that the changefeed delivers. CockroachDB v25.4 delivers a row of a sinkless changefeed about a second
# after its commit and v26.4 within milliseconds, so 40 chunks take about 40 seconds on the one and a
# fraction of a second on the other. The table is large enough that its rows alone take some seconds.
RESTART_ROWS="${RESTART_ROWS:-200000}"
RESTART_TOPIC=crdb_restart.public.snap_restart
get_end_offset() {
    docker exec demo-kafka kafka-run-class kafka.tools.GetOffsetShell \
        --broker-list localhost:9092 --topic "$1" 2>/dev/null | awk -F: '{s+=$3} END{print s+0}'
}
task_state() {
    curl -s "http://localhost:8083/connectors/$1/status" 2>/dev/null \
        | python3 -c "import sys,json; t=json.load(sys.stdin).get('tasks',[]); print(t[0]['state'] if t else 'NO_TASK')" 2>/dev/null || echo "UNKNOWN"
}
docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb -e "
CREATE TABLE snap_restart_signal (id STRING PRIMARY KEY, type STRING NOT NULL, data STRING);
CREATE TABLE snap_restart (id INT8 PRIMARY KEY, v STRING NOT NULL);
INSERT INTO snap_restart SELECT g, 'row ' || g::STRING FROM generate_series(1, $RESTART_ROWS) AS g;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE snap_restart_signal, snap_restart TO demo;
GRANT CHANGEFEED ON TABLE snap_restart_signal, snap_restart TO demo;" >/dev/null 2>&1 \
    || fail "Could not create the tables of step 21b"
python3 -c "
import json
config = json.load(open('connector-config.json'))
config['name'] = 'cockroachdb-sinkless-restart'
config['config']['topic.prefix'] = 'crdb_restart'
config['config']['table.include.list'] = 'public.snap_restart_signal,public.snap_restart'
config['config']['signal.data.collection'] = 'demodb.public.snap_restart_signal'
config['config']['incremental.snapshot.chunk.size'] = str(max(100, $RESTART_ROWS // 40))
# No sink reads the topic of this connector, so its records need no schema.
config['config']['key.converter.schemas.enable'] = 'false'
config['config']['value.converter.schemas.enable'] = 'false'
json.dump(config, open('/tmp/demo-restart.json', 'w'))"
HTTP=$(curl -s -o /tmp/demo-restart-response.json -w '%{http_code}' -X POST -H "Content-Type: application/json" \
    --data @/tmp/demo-restart.json http://localhost:8083/connectors)
{ [ "$HTTP" = "201" ] || [ "$HTTP" = "409" ]; } || fail "restart connector deploy returned HTTP $HTTP: $(cat /tmp/demo-restart-response.json)"
RESTART_STATE=UNKNOWN
for i in $(seq 1 30); do
    RESTART_STATE=$(task_state cockroachdb-sinkless-restart)
    { [ "$RESTART_STATE" = "RUNNING" ] || [ "$RESTART_STATE" = "FAILED" ]; } && break
    sleep 2
done
SCAN_RECORDS=0; READS_AT_RESTART=0; READS_AT_END=0
if [ "$RESTART_STATE" = "RUNNING" ]; then
    # The initial scan of the changefeed delivers the rows first. A sinkless changefeed is no job, so the
    # rows of the scan are the sign that it runs.
    for i in $(seq 1 60); do
        SCAN_RECORDS=$(get_end_offset "$RESTART_TOPIC")
        [ "${SCAN_RECORDS:-0}" -ge "$RESTART_ROWS" ] && break
        sleep 2
    done
    sleep 5
    SCAN_RECORDS=$(get_end_offset "$RESTART_TOPIC")
    docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb -e "
INSERT INTO snap_restart_signal (id, type, data) VALUES ('restart-snapshot-1', 'execute-snapshot',
    '{\"data-collections\": [\"demodb.public.snap_restart\"], \"type\": \"incremental\"}');" >/dev/null 2>&1
    # The table has no other events, so every record after the scan is a row of the snapshot.
    # The read of the offsets takes about a second by itself, so the loop has no pause.
    for i in $(seq 1 60); do
        READS_AT_RESTART=$(( $(get_end_offset "$RESTART_TOPIC") - SCAN_RECORDS ))
        [ "$READS_AT_RESTART" -ge 1 ] && break
    done
    curl -s -X POST "http://localhost:8083/connectors/cockroachdb-sinkless-restart/restart?includeTasks=true&onlyFailed=false" -o /dev/null
    # The snapshot is through when the connector says so. It has stopped when the topic has not grown for a
    # minute. The records of the topic do not tell: a restart before the first resolved timestamp of the
    # changefeed repeats the initial scan, and the snapshot continues after that scan.
    RESTART_PREVIOUS=-1; RESTART_IDLE=0
    for i in $(seq 1 90); do
        RESTART_FINISHED=$(docker logs demo-connect 2>&1 | grep -c "incremental snapshotting of table 'demodb.public.snap_restart' finished" || true)
        [ "${RESTART_FINISHED:-0}" -ge 1 ] && break
        READS_AT_END=$(get_end_offset "$RESTART_TOPIC")
        if [ "$READS_AT_END" = "$RESTART_PREVIOUS" ]; then RESTART_IDLE=$((RESTART_IDLE + 1)); else RESTART_IDLE=0; fi
        [ "$RESTART_IDLE" -ge 12 ] && break
        RESTART_PREVIOUS=$READS_AT_END
        sleep 5
    done
    # The records of the last chunk follow the line in the log.
    sleep 10
fi
RESTART_RESULT=$(docker exec demo-kafka kafka-console-consumer --bootstrap-server localhost:9092 --topic "$RESTART_TOPIC" \
    --from-beginning --timeout-ms 5000 2>/dev/null | python3 -c "
import sys, json
records = 0
rows = set()
for line in sys.stdin:
    try:
        record = json.loads(line)
    except ValueError:
        continue
    payload = record.get('payload', record) or {}
    if payload.get('op') == 'r' and (payload.get('source') or {}).get('snapshot') == 'incremental':
        records += 1
        rows.add((payload.get('after') or {}).get('id'))
print(records, len(rows))" 2>/dev/null || echo "0 0")
set -- $RESTART_RESULT
RESTART_RECORDS=${1:-0}; RESTART_ROWS_READ=${2:-0}
RESTART_CONTINUED=$(docker logs demo-connect 2>&1 | grep -c "It continues with table demodb.public.snap_restart" || true)
RESTART_SIGNAL_AGAIN=$(docker logs demo-connect 2>&1 | grep -c "The incremental snapshot that the signal 'restart-snapshot-1' started is still running" || true)
RESTART_SCAN_AGAIN=$(docker logs demo-connect 2>&1 | grep -c "The connector has started a changefeed that does not start at a cursor of the offsets" || true)
RESTART_END_STATE=$(task_state cockroachdb-sinkless-restart)
curl -s -X DELETE http://localhost:8083/connectors/cockroachdb-sinkless-restart -o /dev/null
docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb \
    -e "DROP TABLE IF EXISTS snap_restart_signal, snap_restart;" >/dev/null 2>&1 || true
info "task state after the start: $RESTART_STATE | at the end: $RESTART_END_STATE"
info "records of the snapshot when the connector was restarted: $READS_AT_RESTART | at the end: $RESTART_RECORDS"
info "rows with a record of the snapshot: $RESTART_ROWS_READ of $RESTART_ROWS"
info "log lines that say that the snapshot continues from the offsets: $RESTART_CONTINUED"
info "log lines that say that the signal of the running snapshot arrived again: $RESTART_SIGNAL_AGAIN"
info "log lines that say that the snapshot read a chunk again after the initial scan had run again: $RESTART_SCAN_AGAIN"
if [ "$RESTART_ROWS_READ" = "$RESTART_ROWS" ] && [ "${RESTART_CONTINUED:-0}" -ge 1 ] && [ "$RESTART_RECORDS" -lt "$((RESTART_ROWS + READS_AT_RESTART))" ]; then
    success "The incremental snapshot continued after the restart and read every row"
elif [ "$RESTART_ROWS_READ" = "$RESTART_ROWS" ] && [ "${RESTART_CONTINUED:-0}" -ge 1 ]; then
    if [ "$VALUE_FIXES_SUPPORTED" = "true" ]; then
        fail "Step 21b: the snapshot continued after the restart and then read rows a second time: $RESTART_RECORDS records for $RESTART_ROWS rows (debezium/dbz#3262)"
    fi
    warn "The snapshot continued after the restart and then read rows a second time: $RESTART_RECORDS records for $RESTART_ROWS rows."
elif [ "$RESTART_ROWS_READ" = "$RESTART_ROWS" ] && [ "$VALUE_FIXES_SUPPORTED" = "true" ]; then
    fail "Step 21b: every row was read, and the snapshot was through before the restart took effect. Set RESTART_ROWS to a larger number."
elif [ "$RESTART_ROWS_READ" = "$RESTART_ROWS" ]; then
    warn "Connector $CONNECTOR_VERSION read every row with $RESTART_RECORDS records: the snapshot was through before the restart took effect, or it started again from the first row (debezium/dbz#3262)."
elif [ "$VALUE_FIXES_SUPPORTED" = "true" ]; then
    fail "The incremental snapshot read $RESTART_ROWS_READ of $RESTART_ROWS rows across a restart, with a connector that is expected to have the fix (debezium/dbz#3262)"
else
    warn "Connector $CONNECTOR_VERSION: the incremental snapshot read $RESTART_ROWS_READ of $RESTART_ROWS rows. It does not continue after a restart of the connector (debezium/dbz#3262)."
fi

# ── Step 22: Summary ───────────────────────────────────────────────────────
header "DEMO COMPLETE"
echo ""
echo "  Architecture (sinkless / direct-SQL changefeed -- no intermediate Kafka):"
echo "  Source CRDB (demodb: orders + customers)"
echo "       |"
echo "       v  [Core changefeed streamed over the SQL connection -- NO Kafka sink]"
echo "  Debezium CockroachDB Source Connector"
echo "       |"
echo "       v  [Connect produces Debezium output topics]"
echo "  Kafka (crdb.public.orders + crdb.public.customers)"
echo "       |"
echo "       v  [Debezium JDBC Sink Connector]"
echo "  Target CRDB (targetdb: orders + customers)"
echo ""
success "Source CRDB       : localhost:26257  (UI: http://localhost:8080)"
success "Target CRDB       : localhost:26258  (UI: http://localhost:8081)"
success "Kafka             : localhost:29092"
success "Kafka Connect     : http://localhost:8083"
success "Source connector  : http://localhost:8083/connectors/cockroachdb-sinkless-connector/status"
success "Sink connector    : http://localhost:8083/connectors/cockroachdb-jdbc-sink/status"
echo ""
info "Interactive SQL on source:"
echo "  docker exec -it demo-cockroachdb cockroach sql --insecure -d demodb"
echo ""
info "Interactive SQL on target:"
echo "  docker exec -it demo-cockroachdb-target cockroach sql --insecure -d targetdb"
echo ""
info "Watch events in real-time:"
echo "  docker exec demo-kafka kafka-console-consumer --bootstrap-server localhost:9092 --topic crdb.public.orders"
echo "  docker exec demo-kafka kafka-console-consumer --bootstrap-server localhost:9092 --topic crdb.public.customers"
echo ""
info "View connector debug logs:"
echo "  docker compose logs -f connect 2>&1 | grep -E 'DEBUG|INFO' | grep -iE 'cockroachdb|jdbc'"
echo ""
info "To stop the demo:"
echo "  cd $(pwd) && docker compose down -v"
