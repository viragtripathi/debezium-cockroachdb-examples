#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONNECTOR_PROJECT="${SCRIPT_DIR}/../../debezium-connector-cockroachdb"
CONNECTOR_VERSION="${CONNECTOR_VERSION:-3.8.0.Final}"
# The JDBC sink is staged separately so its version can be pinned independently of the
# Connect image (both default to the same release now).
JDBC_SINK_VERSION="${JDBC_SINK_VERSION:-3.8.0.Final}"
SKIP_BUILD="${SKIP_BUILD:-false}"
BUILD_FROM_SOURCE="${BUILD_FROM_SOURCE:-false}"

# Optional Prometheus + Grafana observability overlay (observability/). When OBSERVABILITY=true the
# demo also starts the JMX-exporter-enabled Connect image, Prometheus, and Grafana.
OBSERVABILITY="${OBSERVABILITY:-false}"

# Optional realistic traffic: WORKLOAD=bank runs the built-in cockroach bank workload through the
# pipeline and verifies row-count and total-balance parity between source and target.
WORKLOAD="${WORKLOAD:-}"

# Optional check of step 21p: OLD_PATCH_VERSION=v25.4.21 starts one more CockroachDB node of a patch
# release that does not accept the operator of the PostgreSQL JDBC driver 42.7.15 for a lookup by name.
OLD_PATCH_VERSION="${OLD_PATCH_VERSION:-}"
COMPOSE_FILES="-f docker-compose.yml"
if [ "$OBSERVABILITY" = "true" ]; then
    COMPOSE_FILES="$COMPOSE_FILES -f observability/docker-compose.observability.yml"
fi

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
    echo "source $(git -C "$CONNECTOR_PROJECT" rev-parse --short HEAD 2>/dev/null || echo unknown)" > connect-plugins/.origin
    success "Plugin extracted to connect-plugins/"
else
    MAVEN_BASE="https://repo1.maven.org/maven2/io/debezium/debezium-connector-cockroachdb"
    PLUGIN_ZIP_NAME="debezium-connector-cockroachdb-${CONNECTOR_VERSION}-plugin.zip"
    PLUGIN_URL="${MAVEN_BASE}/${CONNECTOR_VERSION}/${PLUGIN_ZIP_NAME}"

    # connect-plugins/.origin records where the cached plugin came from (a source build or a
    # release), so a default run after BUILD_FROM_SOURCE=true, or after a version change, does
    # not silently keep the other plugin.
    PLUGIN_ORIGIN=$(cat "$SCRIPT_DIR/connect-plugins/.origin" 2>/dev/null || true)
    if [ -d "$SCRIPT_DIR/connect-plugins/debezium-connector-cockroachdb" ] \
        && [ -n "$(ls "$SCRIPT_DIR/connect-plugins/debezium-connector-cockroachdb/"*.jar 2>/dev/null)" ] \
        && [ "$PLUGIN_ORIGIN" = "release ${CONNECTOR_VERSION}" ]; then
        success "Plugin ${CONNECTOR_VERSION} already present in connect-plugins/"
        info "To re-download, run: rm -rf connect-plugins && ./run-demo.sh"
    else
        if [ -n "$PLUGIN_ORIGIN" ]; then
            info "connect-plugins/ holds a plugin from '${PLUGIN_ORIGIN}'; replacing it with release ${CONNECTOR_VERSION}"
        fi
        info "Downloading connector plugin ${CONNECTOR_VERSION} from Maven Central..."
        cd "$SCRIPT_DIR"
        rm -rf connect-plugins
        mkdir -p connect-plugins
        if curl -fSL -o "/tmp/${PLUGIN_ZIP_NAME}" "$PLUGIN_URL"; then
            unzip -q -o "/tmp/${PLUGIN_ZIP_NAME}" -d connect-plugins/
            rm -f "/tmp/${PLUGIN_ZIP_NAME}"
            echo "release ${CONNECTOR_VERSION}" > connect-plugins/.origin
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

# ── Step 2b: Obtain JDBC sink plugin ────────────────────────────────────────
header "STEP 2b: Obtain JDBC Sink Plugin (${JDBC_SINK_VERSION})"
if [ -d "$SCRIPT_DIR/connect-plugins-jdbc/debezium-connector-jdbc" ] \
    && [ -n "$(ls "$SCRIPT_DIR/connect-plugins-jdbc/debezium-connector-jdbc/"*.jar 2>/dev/null)" ]; then
    success "JDBC sink plugin already present in connect-plugins-jdbc/"
    info "To re-download, run: rm -rf connect-plugins-jdbc && ./run-demo.sh"
else
    JDBC_MAVEN_BASE="https://repo1.maven.org/maven2/io/debezium/debezium-connector-jdbc"
    JDBC_ZIP_NAME="debezium-connector-jdbc-${JDBC_SINK_VERSION}-plugin.zip"
    info "Downloading JDBC sink plugin ${JDBC_SINK_VERSION} from Maven Central..."
    cd "$SCRIPT_DIR"
    rm -rf connect-plugins-jdbc
    mkdir -p connect-plugins-jdbc
    if curl -fSL -o "/tmp/${JDBC_ZIP_NAME}" "${JDBC_MAVEN_BASE}/${JDBC_SINK_VERSION}/${JDBC_ZIP_NAME}"; then
        unzip -q -o "/tmp/${JDBC_ZIP_NAME}" -d connect-plugins-jdbc/
        rm -f "/tmp/${JDBC_ZIP_NAME}"
        success "JDBC sink plugin ${JDBC_SINK_VERSION} extracted to connect-plugins-jdbc/"
    else
        fail "JDBC sink plugin download failed; cannot proceed (the sink config relies on the ${JDBC_SINK_VERSION} dialect and UNNEST support)"
    fi
fi

# ── Step 3: Start infrastructure ────────────────────────────────────────────
header "Preflight (host ports)"
# Reruns legitimately reuse this demo's own containers, so only ports held by anything
# else fail here. Without this check an occupied port surfaces mid-compose as an opaque
# runtime error (on podman: "proxy already running").
DEMO_CONTAINERS="demo-zookeeper demo-kafka demo-cockroachdb demo-cockroachdb-target demo-connect demo-prometheus demo-grafana"
DEMO_PORTS="2181 9092 29092 26257 26258 8080 8081 8083"
if [ "$OBSERVABILITY" = "true" ]; then DEMO_PORTS="$DEMO_PORTS 9404 9090 3000"; fi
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

header "STEP 3: Start Docker Compose (Source CRDB + Target CRDB + Kafka + Connect)"
docker rm -f demo-cockroachdb-old-patch >/dev/null 2>&1 || true
docker compose $COMPOSE_FILES down -v --remove-orphans 2>/dev/null || true
docker compose $COMPOSE_FILES up -d --build
success "Containers starting..."
if [ "$OBSERVABILITY" = "true" ]; then
    success "Observability overlay enabled (Prometheus + Grafana + JMX exporter)"
fi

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
header "STEP 10: Deploy Debezium CockroachDB Source Connector"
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
if ! wait_for_task_running "debezium-cockroachdb-source" 30; then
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

# ── Step 11b: Changefeed splitting demo (debezium/dbz#2014) ──────────────────
header "STEP 11b: Changefeed Splitting (debezium/dbz#2014)"
info "connector-config.json sets cockroachdb.changefeed.max.tables.per.changefeed=2,"
info "so the 4 captured tables are split across 2 changefeeds to avoid per-table coupling."
CHANGEFEED_COUNT=$(docker exec demo-cockroachdb cockroach sql --insecure -d demodb \
    --format=csv -e "SELECT count(*) FROM [SHOW CHANGEFEED JOBS] WHERE status = 'running'" 2>/dev/null | tail -1 | tr -d '[:space:]')
info "Running changefeed jobs: ${CHANGEFEED_COUNT}"
if [ "$CHANGEFEED_COUNT" = "2" ]; then
    success "Tables split into 2 changefeeds (max 2 tables each) -- coupling avoided"
else
    warn "Expected 2 running changefeeds, found ${CHANGEFEED_COUNT} (set max.tables.per.changefeed=0 for a single changefeed)"
fi
info "Verifying kafka_sink_config reached the changefeed jobs (debezium/dbz#2278)..."
SINKCFG=$(docker exec demo-cockroachdb cockroach sql --insecure --format=csv \
    -e "SELECT count(*) FROM [SHOW CHANGEFEED JOBS] WHERE status = 'running' AND description LIKE '%kafka_sink_config%'" 2>/dev/null | tail -1 | tr -d '[:space:]')
if [ "$SINKCFG" != "0" ] && [ -n "$SINKCFG" ]; then
    success "kafka_sink_config present in ${SINKCFG} changefeed job(s)"
else
    warn "kafka_sink_config not found in any running changefeed job description"
fi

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
if ! wait_for_task_running "debezium-jdbc-sink" 30; then
    warn "Sink connector task did not reach RUNNING state -- check logs below"
fi

# ── Step 12b: CockroachDB dialect + UNNEST batch writes (3.7+ sink) ─────────
header "STEP 12b: CockroachDB Dialect Auto-Resolution + UNNEST Batch Writes"
if docker logs demo-connect 2>&1 | grep -qi "CockroachDBDatabaseDialect"; then
    success "Sink resolved the CockroachDB dialect (no hibernate.dialect pin needed on 3.7+)"
else
    fail "CockroachDB dialect not resolved: the staged ${JDBC_SINK_VERSION} sink plugin did not take effect"
fi
if docker logs demo-connect 2>&1 | grep -q "Using UnnestRecordWriter for UNNEST optimization"; then
    success "Sink engaged the UnnestRecordWriter (debezium/dbz#2355); batches with BYTES fields fall back to per-row safely (debezium/dbz#2357, fixed in 3.7.0.Final)"
else
    fail "UnnestRecordWriter log line not found: dialect.postgres.unnest.insert.enabled did not take effect"
fi

# ── Step 12c: Multi-topic fan-in with topics.regex (one sink, many tables) ──
header "STEP 12c: Multi-Topic Fan-In (topics.regex + RegexRouter)"
info "routing-sink-config.json consumes several topics with one connector: topics.regex"
info "selects them and RegexRouter strips the prefix, so each topic lands in its own table."
RESPONSE=$(curl -s -o /tmp/demo-routing-response.json -w "%{http_code}" -X POST \
    -H "Content-Type: application/json" \
    --data @routing-sink-config.json \
    http://localhost:8083/connectors)
if [ "$RESPONSE" -ge 200 ] && [ "$RESPONSE" -lt 300 ]; then
    success "Routing sink deployed (HTTP $RESPONSE)"
elif grep -q "already exists" /tmp/demo-routing-response.json; then
    warn "Routing sink already exists"
else
    cat /tmp/demo-routing-response.json
    fail "Routing sink deploy failed (HTTP $RESPONSE)"
fi
wait_for_task_running "routing-sink" 30 || warn "Routing sink task did not reach RUNNING"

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

info "Checking if the NOT NULL JSONB 'audit' field appears in Kafka events (debezium/dbz#2253)..."
if echo "$SCHEMA_EVENTS" | grep -q '"audit"'; then
    success "NOT NULL JSONB column detected: 'audit' field present in change events"
else
    warn "Audit field not yet visible (backfill may still be in progress)"
fi

info "Checking DECIMAL(28,18) precision passthrough (debezium/dbz#2256)..."
if echo "$SCHEMA_EVENTS" | grep -q '9999999999.999999999'; then
    success "High-precision DECIMAL preserved: precise_qty carries all 19 significant digits"
else
    warn "Full-precision decimal not found in sampled events"
fi

info "Checking BYTES decoding (debezium/dbz#2310): doc_hash x'beef' must arrive as bytes (base64 vu8=)..."
if echo "$SCHEMA_EVENTS" | grep -q '"doc_hash":"vu8="'; then
    success "BYTES column decoded end to end: doc_hash arrived as base64-encoded bytes"
else
    warn "doc_hash bytes value not found in sampled events"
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
    | grep -iE "Flushing records|CREATE TABLE|ALTER TABLE|upsert|Unnest|Skipping tombstone|Using dialect|Database version|orders|customers" \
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

# ── Step 19b: Consumer group offset mirror (debezium/dbz#2472) ─────────────
header "STEP 19b: Consumer Group Offset Mirror (debezium/dbz#2472)"
info "The connector resumes from Debezium offsets and by default never commits to its Kafka"
info "consumer group, so kafka-consumer-groups normally shows no committed offsets for it."
info "With cockroachdb.changefeed.kafka.consumer.offset.commit.enabled=true it mirrors its"
info "positions to the group so standard lag tooling reflects connector progress..."
# The offset mirror property ships in connector builds after 3.7.0.Final. Released builds
# up to Alpha2 ignore the property, so on those the step reports instead of asserting.
OFFSET_MIRROR_SUPPORTED=true
if [ "$BUILD_FROM_SOURCE" != "true" ]; then
    case "$CONNECTOR_VERSION" in
        3.6.*|3.7.0.Alpha*) OFFSET_MIRROR_SUPPORTED=false ;;
    esac
fi
GROUP_OFFSETS=$(docker exec demo-kafka kafka-consumer-groups \
    --bootstrap-server localhost:9092 \
    --describe --group debezium-cockroachdb-source 2>/dev/null | grep -v "^$" || true)
echo "$GROUP_OFFSETS"
MIRRORED=$(echo "$GROUP_OFFSETS" | awk 'NR > 1 && $4 ~ /^[0-9]+$/ { count++ } END { print count+0 }')
if [ "$MIRRORED" -gt 0 ]; then
    success "Consumer group shows committed offsets on $MIRRORED partition(s): lag tooling works"
elif [ "$OFFSET_MIRROR_SUPPORTED" = "true" ]; then
    fail "Consumer group shows no committed offsets; the offset mirror did not commit"
else
    warn "Connector $CONNECTOR_VERSION predates the offset mirror (debezium/dbz#2472): group offsets stay empty on this build. Use BUILD_FROM_SOURCE=true or a newer release to see them."
fi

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

# ── Step 20c: Per-row commit timestamp (debezium/dbz#2919) ─────────────────
header "STEP 20c: Per-Row Commit Timestamp in source.ts_hlc (debezium/dbz#2919)"
info "source.ts_ms is the last resolved checkpoint, so rows between two checkpoints share it."
info "With cockroachdb.changefeed.include.mvcc.timestamp=true every event carries the row's own"
info "MVCC commit timestamp in source.ts_hlc, including initial-scan rows (their real write time,"
info "not the scan time). Checking the orders topic..."
# The option ships in 3.8.0.Alpha1 and later. 3.6.x and 3.7.x releases, including 3.7.1.Final,
# ignore it and emit no ts_hlc, so on those the step reports instead of asserting.
TS_HLC_SUPPORTED=true
if [ "$BUILD_FROM_SOURCE" != "true" ]; then
    case "$CONNECTOR_VERSION" in
        3.6.*|3.7.*) TS_HLC_SUPPORTED=false ;;
    esac
fi
# Every changefeed-sourced event (initial scan, live DML, schema-change backfills) must carry
# the row's MVCC commit timestamp, and the latest such event for a row must match the row's
# current crdb_internal_mvcc_timestamp. Events the connector itself generates for the
# incremental snapshot (op=r from the signal) are reads, not changefeed deliveries, so they
# must carry no ts_hlc at all (debezium/dbz#2944). Rows of the changefeed's initial scan are
# op=r too, but they are marked source.snapshot=true (or last) and count as changefeed events.
ROW_MVCC=$(docker exec demo-cockroachdb cockroach sql --insecure -d demodb --format=csv \
    -e "SELECT crdb_internal_mvcc_timestamp::STRING FROM orders WHERE order_number = 'ORD-1001';" 2>/dev/null | tail -1)
EVENTS=$(docker exec demo-kafka kafka-console-consumer \
    --bootstrap-server localhost:9092 --topic crdb.public.orders \
    --from-beginning --max-messages 200 --timeout-ms 10000 2>/dev/null || true)
TS_HLC_RESULT=$(echo "$EVENTS" | ROW_MVCC="$ROW_MVCC" python3 -c "
import sys, json, os
from decimal import Decimal
cf_total = cf_with_hlc = inc_total = inc_with_hlc = 0
last_cf_hlc = None
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        payload = json.loads(line).get('payload') or {}
    except Exception:
        continue
    op = payload.get('op')
    if not op:
        continue
    hlc = (payload.get('source') or {}).get('ts_hlc')
    if op == 'r' and (payload.get('source') or {}).get('snapshot') not in ('true', 'last'):
        inc_total += 1
        if hlc:
            inc_with_hlc += 1
        continue
    cf_total += 1
    if hlc:
        cf_with_hlc += 1
    row = (payload.get('after') or payload.get('before') or {})
    if row.get('order_number') == 'ORD-1001':
        last_cf_hlc = hlc
row_mvcc = os.environ.get('ROW_MVCC', '')
match = 'yes' if (last_cf_hlc and row_mvcc and Decimal(last_cf_hlc) == Decimal(row_mvcc)) else 'no'
print(f'{cf_total} {cf_with_hlc} {last_cf_hlc or \"-\"} {match} {inc_total} {inc_with_hlc}')
" 2>/dev/null || echo "0 0 - no 0 0")
set -- $TS_HLC_RESULT
CF_EVENTS=${1:-0}; CF_WITH_HLC=${2:-0}; LAST_CF_HLC=${3:--}; SEED_MATCH=${4:-no}; INC_EVENTS=${5:-0}; INC_WITH_HLC=${6:-0}
info "changefeed events on orders: $CF_EVENTS, with source.ts_hlc: $CF_WITH_HLC; incremental-snapshot reads: $INC_EVENTS, with source.ts_hlc: $INC_WITH_HLC"
info "ORD-1001 latest changefeed event ts_hlc: $LAST_CF_HLC  |  row crdb_internal_mvcc_timestamp: ${ROW_MVCC:-?}"
if [ "$CF_EVENTS" -gt 0 ] && [ "$CF_WITH_HLC" = "$CF_EVENTS" ] && [ "$SEED_MATCH" = "yes" ] && [ "$INC_WITH_HLC" = "0" ]; then
    success "Every changefeed event carries its row's MVCC commit timestamp, the latest one for ORD-1001 matches the row's current write time, and the $INC_EVENTS incremental-snapshot reads carry none"
elif [ "$TS_HLC_SUPPORTED" = "true" ] && [ "$INC_WITH_HLC" != "0" ]; then
    fail "Incremental-snapshot reads must not carry a changefeed event's ts_hlc (debezium/dbz#2944): $INC_WITH_HLC of $INC_EVENTS do"
elif [ "$TS_HLC_SUPPORTED" = "true" ]; then
    fail "Expected source.ts_hlc on every changefeed event and the latest ORD-1001 event to match the row's MVCC timestamp"
else
    warn "Connector $CONNECTOR_VERSION does not include per-row commit timestamps (debezium/dbz#2919): source.ts_hlc stays empty on this build. Use BUILD_FROM_SOURCE=true or a newer release to see them."
fi

# ── Step 20c2: Time of the change in source.ts_ms (debezium/dbz#2925) ──────
header "STEP 20c2: Time of the Change in source.ts_ms (debezium/dbz#2925)"
info "source.ts_ms, ts_us and ts_ns are the time at which CockroachDB committed the change of the row."
info "Builds without debezium/dbz#2925 put the time of the last resolved timestamp there, so the rows"
info "between two resolved timestamps share one value. Checking the changes on the orders topic..."
# For a create, an update or a delete, source.ts_hlc (the MVCC timestamp of the row, step 20c) and
# source.ts_ns are the same instant. A row that CockroachDB sends again after a schema change has the
# time of that schema change in source.ts_ns, which is later than its source.ts_hlc. No change has a
# time before its source.ts_hlc. On a build without the change every one has, because the last
# resolved timestamp is older than the commit of a row that follows it.
# The change ships in 3.8.0.Beta1 and later. 3.6.x, 3.7.x and the 3.8.0 Alpha releases do not have it,
# and on those the step reports instead of asserting. With the change a topic without a matching change
# fails the step. SOURCE_TIME_SUPPORTED=true or false overrides the choice.
if [ -z "${SOURCE_TIME_SUPPORTED:-}" ]; then
    SOURCE_TIME_SUPPORTED=true
    if [ "$BUILD_FROM_SOURCE" != "true" ]; then
        case "$CONNECTOR_VERSION" in
            3.6.*|3.7.*|3.8.0.Alpha*) SOURCE_TIME_SUPPORTED=false ;;
        esac
    fi
fi
SOURCE_TIME_RESULT=$(echo "$EVENTS" | python3 -c "
import sys, json
from decimal import Decimal
changes = same = earlier = wrong_ms = 0
millis = set()
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        payload = json.loads(line).get('payload') or {}
    except Exception:
        continue
    if payload.get('op') not in ('c', 'u', 'd'):
        continue
    source = payload.get('source') or {}
    hlc, ns, ms = source.get('ts_hlc'), source.get('ts_ns'), source.get('ts_ms')
    if not hlc or ns is None or ms is None:
        continue
    changes += 1
    millis.add(ms)
    written = int(Decimal(hlc))
    if int(ns) == written:
        same += 1
    elif int(ns) < written:
        earlier += 1
    if int(ms) != int(ns) // 1000000:
        wrong_ms += 1
print(f'{changes} {same} {earlier} {len(millis)} {wrong_ms}')
" 2>/dev/null || echo "0 0 0 0 0")
set -- $SOURCE_TIME_RESULT
ST_CHANGES=${1:-0}; ST_SAME=${2:-0}; ST_EARLIER=${3:-0}; ST_MILLIS=${4:-0}; ST_WRONG_MS=${5:-0}
ST_LATER=$((ST_CHANGES - ST_SAME - ST_EARLIER))
info "changes on orders with source.ts_hlc: $ST_CHANGES, with source.ts_ns at the same instant: $ST_SAME, sent again after a schema change with the later time: $ST_LATER, with a time before their commit: $ST_EARLIER, distinct source.ts_ms values: $ST_MILLIS"
if [ "$ST_SAME" -gt 0 ] && [ "$ST_EARLIER" = "0" ] && [ "$ST_WRONG_MS" = "0" ]; then
    success "$ST_SAME of $ST_CHANGES changes carry the commit time of their row in source.ts_ns, none carries an earlier time, and source.ts_ms is the same time in milliseconds"
elif [ "$SOURCE_TIME_SUPPORTED" = "true" ]; then
    fail "Expected changes whose source.ts_ns is the commit time of the row (debezium/dbz#2925): $ST_SAME of $ST_CHANGES, with a time before their commit: $ST_EARLIER, source.ts_ms that differ from source.ts_ns: $ST_WRONG_MS"
else
    warn "Connector $CONNECTOR_VERSION does not put the time of the change into source.ts_ms (debezium/dbz#2925): the field is the time of the last resolved timestamp on this build."
fi

# ── Step 20c3: Resolved timestamp in source.resolved_ts (debezium/dbz#3270) ─
header "STEP 20c3: Resolved Timestamp in source.resolved_ts (debezium/dbz#3270)"
info "source.resolved_ts is the latest resolved timestamp that the connector has received for every"
info "captured table. Before CockroachDB emits a resolved timestamp, it emits every change up to it."
info "Builds without debezium/dbz#3270 leave the field empty. Checking the changes on the orders topic..."
# The field is empty until every captured table has delivered a resolved timestamp after a start of the
# connector. A row arrives before the resolved timestamp that covers it, so the value is earlier than
# the time of the change (source.ts_ns, step 20c2) unless CockroachDB delivers the row again.
# The change ships in 3.8.0.CR1 and later. 3.6.x, 3.7.x and the 3.8.0 Alpha and Beta releases do not have
# it, and on those the step reports instead of asserting. With the change a topic without a resolved
# timestamp fails the step. RESOLVED_TS_SUPPORTED=true or false overrides the choice.
if [ -z "${RESOLVED_TS_SUPPORTED:-}" ]; then
    RESOLVED_TS_SUPPORTED=true
    if [ "$BUILD_FROM_SOURCE" != "true" ]; then
        case "$CONNECTOR_VERSION" in
            3.6.*|3.7.*|3.8.0.Alpha*|3.8.0.Beta*) RESOLVED_TS_SUPPORTED=false ;;
        esac
    fi
fi
RESOLVED_TS_RESULT=$(echo "$EVENTS" | python3 -c "
import sys, json, re
from decimal import Decimal
changes = with_resolved = malformed = earlier = 0
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        payload = json.loads(line).get('payload') or {}
    except Exception:
        continue
    if payload.get('op') not in ('c', 'u', 'd'):
        continue
    changes += 1
    source = payload.get('source') or {}
    resolved = source.get('resolved_ts')
    if resolved is None:
        continue
    with_resolved += 1
    if not re.fullmatch(r'[0-9]+[.][0-9]{10}', str(resolved)):
        malformed += 1
        continue
    ns = source.get('ts_ns')
    if ns is not None and int(Decimal(resolved)) < int(ns):
        earlier += 1
print(f'{changes} {with_resolved} {malformed} {earlier}')
" 2>/dev/null || echo "0 0 0 0")
set -- $RESOLVED_TS_RESULT
RT_CHANGES=${1:-0}; RT_WITH=${2:-0}; RT_MALFORMED=${3:-0}; RT_EARLIER=${4:-0}
info "changes on orders: $RT_CHANGES, with source.resolved_ts: $RT_WITH, of them with a resolved timestamp before the time of the change: $RT_EARLIER, with a value that is not a CockroachDB timestamp: $RT_MALFORMED"
if [ "$RT_WITH" -gt 0 ] && [ "$RT_MALFORMED" = "0" ] && [ "$RT_EARLIER" -gt 0 ]; then
    success "$RT_WITH of $RT_CHANGES changes carry the resolved timestamp that the connector had received, $RT_EARLIER of them one before the time of the change"
elif [ "$RESOLVED_TS_SUPPORTED" = "true" ]; then
    fail "Expected changes with a resolved timestamp in source.resolved_ts (debezium/dbz#3270): $RT_WITH of $RT_CHANGES, before the time of the change: $RT_EARLIER, not a CockroachDB timestamp: $RT_MALFORMED"
else
    warn "Connector $CONNECTOR_VERSION leaves source.resolved_ts empty (debezium/dbz#3270)."
fi

# ── Step 20d: One-time copy with snapshot.mode=initial_only ─────────────────
header "STEP 20d: One-Time Copy with snapshot.mode=initial_only (debezium/dbz#2966)"
info "A second source connector (initial-only-source-config.json) copies the current orders once:"
info "every row arrives as a snapshot read (op=r), the last one is marked source.snapshot=last, the"
info "changefeed job ends, and a restart neither scans again nor creates another changefeed."
info "The config also enables include.updated and include.diff, which initial_only ignores."
# The fix ships in 3.8.0.Alpha2 and later, and is on the 3.7 branch for 3.7.2. Releases without it
# (3.6.x, 3.7.0.x, 3.7.1.x, and 3.8.0.Alpha1) cannot create an initial_only changefeed at all, so
# the step is skipped there.
INITIAL_ONLY_SUPPORTED=true
if [ "$BUILD_FROM_SOURCE" != "true" ]; then
    case "$CONNECTOR_VERSION" in
        3.6.*|3.7.0.*|3.7.1.*|3.8.0.Alpha1) INITIAL_ONLY_SUPPORTED=false ;;
    esac
fi
if [ "$INITIAL_ONLY_SUPPORTED" != "true" ]; then
    warn "Connector $CONNECTOR_VERSION does not include the initial_only fix (debezium/dbz#2966): skipping. Use BUILD_FROM_SOURCE=true or a newer release."
else
    ONCE_TOPIC="crdb_once.public.orders"
    count_once_events() {
        docker exec demo-kafka kafka-console-consumer --bootstrap-server localhost:9092 --topic "$ONCE_TOPIC" \
            --from-beginning --timeout-ms 8000 2>/dev/null | python3 -c "
import sys, json
total = reads = 0
last = '-'
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        m = json.loads(line)
    except Exception:
        continue
    p = m.get('payload', m) if isinstance(m, dict) else None
    if not isinstance(p, dict) or not p.get('op'):
        continue
    total += 1
    if p['op'] == 'r':
        reads += 1
    last = (p.get('source') or {}).get('snapshot') or '-'
print(total, reads, last)
" 2>/dev/null || echo "0 0 -"
    }
    once_job_count() {
        docker exec demo-cockroachdb cockroach sql --insecure --format=csv \
            -e "SELECT count(*) FROM [SHOW CHANGEFEED JOBS] WHERE description LIKE '%crdb_once%';" 2>/dev/null | tail -1 || true
    }
    ORDER_ROWS=$(docker exec demo-cockroachdb cockroach sql --insecure -d demodb --format=csv \
        -e "SELECT count(*) FROM orders;" 2>/dev/null | tail -1 || true)
    HTTP=$(curl -s -o /tmp/demo-once-response.json -w '%{http_code}' -X POST -H "Content-Type: application/json" \
        --data @initial-only-source-config.json http://localhost:8083/connectors)
    { [ "$HTTP" = "201" ] || [ "$HTTP" = "409" ]; } || fail "initial_only source deploy returned HTTP $HTTP: $(cat /tmp/demo-once-response.json)"
    wait_for_task_running "debezium-cockroachdb-initial-only" 45 || fail "initial_only source task did not reach RUNNING"

    ONCE_RESULT="0 0 -"
    for i in $(seq 1 20); do
        ONCE_RESULT=$(count_once_events)
        set -- $ONCE_RESULT
        if [ "${1:-0}" -ge "${ORDER_ROWS:-1}" ] && [ "${3:--}" = "last" ]; then
            break
        fi
        sleep 3
    done
    set -- $ONCE_RESULT
    ONCE_TOTAL=${1:-0}; ONCE_READS=${2:-0}; ONCE_LAST=${3:--}
    ONCE_JOB_STATUS=$(docker exec demo-cockroachdb cockroach sql --insecure --format=csv \
        -e "SELECT status FROM [SHOW CHANGEFEED JOBS] WHERE description LIKE '%crdb_once%' ORDER BY created DESC LIMIT 1;" 2>/dev/null | tail -1 || true)
    info "orders rows: $ORDER_ROWS | events on $ONCE_TOPIC: $ONCE_TOTAL (op=r: $ONCE_READS) | last event source.snapshot: $ONCE_LAST | changefeed job: $ONCE_JOB_STATUS"
    if [ "$ONCE_TOTAL" = "$ORDER_ROWS" ] && [ "$ONCE_READS" = "$ORDER_ROWS" ] && [ "$ONCE_LAST" = "last" ] && [ "$ONCE_JOB_STATUS" = "succeeded" ]; then
        success "initial_only copied all $ORDER_ROWS orders as snapshot reads, marked the last one, and its changefeed job ended"
    else
        fail "Expected $ORDER_ROWS op=r events on $ONCE_TOPIC ending with source.snapshot=last, and a succeeded changefeed job"
    fi

    info "Restarting the initial_only connector after its completed snapshot..."
    ONCE_JOBS_BEFORE=$(once_job_count)
    SKIP_LINES_BEFORE=$(docker logs demo-connect 2>&1 | grep -c "initial snapshot already completed" || true)
    # Connect answers 409 while a rebalance is in progress, so retry until the restart is accepted.
    RESTART_HTTP=000
    for i in 1 2 3 4 5; do
        RESTART_HTTP=$(curl -s -o /dev/null -w '%{http_code}' -X POST \
            "http://localhost:8083/connectors/debezium-cockroachdb-initial-only/restart?includeTasks=true&onlyFailed=false" || true)
        case "$RESTART_HTTP" in 2*) break ;; esac
        sleep 3
    done
    info "restart request answered HTTP $RESTART_HTTP"
    sleep 20
    set -- $(count_once_events)
    ONCE_TOTAL_AFTER=${1:-0}
    ONCE_JOBS_AFTER=$(once_job_count)
    ONCE_TASK_STATE=$(curl -s http://localhost:8083/connectors/debezium-cockroachdb-initial-only/status 2>/dev/null \
        | python3 -c "import sys,json; t=json.load(sys.stdin).get('tasks',[]); print(t[0]['state'] if t else 'NO_TASK')" 2>/dev/null || echo "UNKNOWN")
    SKIP_LINES_AFTER=$(docker logs demo-connect 2>&1 | grep -c "initial snapshot already completed" || true)
    info "after restart: task $ONCE_TASK_STATE | events: $ONCE_TOTAL_AFTER | changefeed jobs: $ONCE_JOBS_AFTER | skip log lines: $SKIP_LINES_BEFORE -> $SKIP_LINES_AFTER"
    # The restarted task must be running and must have taken the completed-snapshot path, not
    # merely produced nothing.
    if [ "$ONCE_TASK_STATE" = "RUNNING" ] && [ "$SKIP_LINES_AFTER" -gt "$SKIP_LINES_BEFORE" ] \
        && [ "$ONCE_TOTAL_AFTER" = "$ONCE_TOTAL" ] && [ "$ONCE_JOBS_AFTER" = "$ONCE_JOBS_BEFORE" ]; then
        success "The restarted task found the completed snapshot, emitted no events, and created no changefeed"
    else
        docker logs demo-connect 2>&1 | grep -i "initial-only\|initial_only" | tail -15 || true
        fail "Restart after the completed snapshot: expected a RUNNING task that logs the completed snapshot, no new events, and no new changefeed"
    fi
    curl -s -X DELETE http://localhost:8083/connectors/debezium-cockroachdb-initial-only -o /dev/null
    info "Removed the initial_only connector"
fi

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

# ── Step 21b2: Verify multi-topic fan-in routing ───────────────────────────
header "STEP 21b2: Verify Multi-Topic Fan-In Routing (topics.regex sink)"
ROUTED_ORD=$(docker exec demo-cockroachdb-target cockroach sql --insecure -d targetdb \
    -e "SELECT count(*) FROM public_orders" --format=csv 2>/dev/null | tail -1 || echo "0")
ROUTED_CUST=$(docker exec demo-cockroachdb-target cockroach sql --insecure -d targetdb \
    -e "SELECT count(*) FROM public_customers" --format=csv 2>/dev/null | tail -1 || echo "0")
if [ "$ROUTED_ORD" = "$SRC_ORD" ] && [ "$ROUTED_CUST" = "$SRC_CUST" ]; then
    success "One sink, many tables: public_orders=$ROUTED_ORD and public_customers=$ROUTED_CUST match the source"
else
    fail "Routing sink mismatch: public_orders=$ROUTED_ORD (want $SRC_ORD), public_customers=$ROUTED_CUST (want $SRC_CUST)"
fi

# ── Step 21c: Restart resume (debezium/dbz#2154) ─────────────────────────────
header "STEP 21c: Restart Resume (debezium/dbz#2154 -- no replay on restart)"

get_end_offset() {
    docker exec demo-kafka kafka-run-class kafka.tools.GetOffsetShell \
        --broker-list localhost:9092 --topic "$1" 2>/dev/null | awk -F: '{s+=$3} END{print s+0}'
}

OUTPUT_TOPIC="crdb.public.orders"
RESUME_BEFORE=$(get_end_offset "$OUTPUT_TOPIC")
info "Output topic $OUTPUT_TOPIC end offset before restart: $RESUME_BEFORE"
info "Restarting the source connector with no new data..."
curl -s -X POST "http://localhost:8083/connectors/debezium-cockroachdb-source/restart?includeTasks=true&onlyFailed=false" -o /dev/null
sleep 45
RESUME_AFTER=$(get_end_offset "$OUTPUT_TOPIC")
info "Output topic $OUTPUT_TOPIC end offset after restart:  $RESUME_AFTER"
# With no new data, a connector that resumes from its persisted offset does not re-emit the backlog,
# so the output topic offset is unchanged. The small slack tolerates an occasional heartbeat record.
if [ "$RESUME_AFTER" -le "$((RESUME_BEFORE + 2))" ]; then
    success "Restart did not replay: output offset stayed at ~$RESUME_BEFORE (connector resumed from its persisted position)"
else
    warn "Output topic grew from $RESUME_BEFORE to $RESUME_AFTER after a restart with no new data -- possible replay"
fi

# The checks in steps 21d to 21g cover connector fixes that are in no release up to 3.7.1.Final and
# 3.8.0.Alpha2. On those releases each check reports what it sees instead of asserting.
NEXT_FIXES_SUPPORTED=true
if [ "$BUILD_FROM_SOURCE" != "true" ]; then
    case "$CONNECTOR_VERSION" in
        3.6.*|3.7.0.*|3.7.1.*|3.8.0.Alpha1|3.8.0.Alpha2) NEXT_FIXES_SUPPORTED=false ;;
    esac
fi
# Lines of a topic that contain a text. One Kafka record is one line.
count_in_topic() {
    docker exec demo-kafka kafka-console-consumer --bootstrap-server localhost:9092 --topic "$1" \
        --from-beginning --timeout-ms 5000 2>/dev/null | grep -c -- "$2" || true
}
task_state() {
    curl -s "http://localhost:8083/connectors/$1/status" 2>/dev/null \
        | python3 -c "import sys,json; t=json.load(sys.stdin).get('tasks',[]); print(t[0]['state'] if t else 'NO_TASK')" 2>/dev/null || echo "UNKNOWN"
}
wait_for_job_status() {
    local job="$1" want="$2" status
    for i in $(seq 1 30); do
        status=$(docker exec demo-cockroachdb cockroach sql --insecure --format=csv \
            -e "SELECT status FROM [SHOW CHANGEFEED JOBS] WHERE job_id = $job;" 2>/dev/null | tail -1 | tr -d '[:space:]' || true)
        [ "$status" = "$want" ] && return 0
        sleep 1
    done
    return 1
}

# ── Step 21d: Optional bank workload (WORKLOAD=bank) ───────────────────────
if [ "$WORKLOAD" = "bank" ]; then
    header "STEP 21d: Bank Workload (realistic traffic + balance conservation check)"
    WORKLOAD_DURATION="${WORKLOAD_DURATION:-30s}"
    WORKLOAD_MAX_RATE="${WORKLOAD_MAX_RATE:-50}"
    PGURL='postgresql://root@localhost:26257?sslmode=disable'

    info "Initializing the bank workload (1000 accounts in bank.public.bank)..."
    docker exec demo-cockroachdb cockroach workload init bank "$PGURL" >/dev/null 2>&1
    success "bank database initialized"

    HTTP=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Content-Type: application/json" \
        --data @bank-source-config.json http://localhost:8083/connectors)
    { [ "$HTTP" = "201" ] || [ "$HTTP" = "409" ]; } || fail "bank source deploy returned HTTP $HTTP"
    wait_for_task_running "bank-source" 45 || fail "bank source task did not reach RUNNING"
    success "bank source connector is RUNNING (initial scan backfills the 1000 accounts)"

    HTTP=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Content-Type: application/json" \
        --data @bank-sink-config.json http://localhost:8083/connectors)
    { [ "$HTTP" = "201" ] || [ "$HTTP" = "409" ]; } || fail "bank sink deploy returned HTTP $HTTP"
    wait_for_task_running "bank-jdbc-sink" 45 || fail "bank sink task did not reach RUNNING"
    success "bank sink connector is RUNNING"

    # Set-based UNNEST batch writes (debezium/dbz#2355): the bank sink enables
    # dialect.postgres.unnest.insert.enabled plus use.reduction.buffer (required when a batch
    # can repeat a primary key, debezium/dbz#2356). The parity check below then proves
    # correctness under concurrent same-key updates.
    if docker logs demo-connect 2>&1 | grep -q "Using UnnestRecordWriter for UNNEST optimization"; then
        success "bank sink engaged the UnnestRecordWriter: batches write as set-based UNNEST statements"
    else
        fail "UnnestRecordWriter log line not found for the bank sink (dialect.postgres.unnest.insert.enabled did not take effect)"
    fi

    info "Running balance transfers for ${WORKLOAD_DURATION} (max ${WORKLOAD_MAX_RATE} ops/s)..."
    docker exec demo-cockroachdb cockroach workload run bank \
        --duration="$WORKLOAD_DURATION" --max-rate="$WORKLOAD_MAX_RATE" "$PGURL" >/dev/null 2>&1
    success "Workload finished"

    # Make CockroachDB deliver the tail of the workload again (debezium/dbz#2927): pause and resume the
    # changefeed of the bank connector. An account that changed more than once gets all of those changes
    # again, in their order, so the target must still end on the latest balance of every account.
    BANK_JOB=$(docker exec demo-cockroachdb cockroach sql --insecure --format=csv \
        -e "SELECT job_id FROM [SHOW CHANGEFEED JOBS] WHERE status = 'running' AND description LIKE '%topic_prefix=bank.%' LIMIT 1;" 2>/dev/null | tail -1 | tr -d '[:space:]' || true)
    case "$BANK_JOB" in
        ''|*[!0-9]*)
            warn "No running changefeed job of the bank connector found, skipping the redelivery"
            ;;
        *)
            BANK_MESSAGES_BEFORE=$(get_end_offset bank.bank.public.bank)
            docker exec demo-cockroachdb cockroach sql --insecure -e "PAUSE JOB $BANK_JOB;" >/dev/null 2>&1
            wait_for_job_status "$BANK_JOB" paused || fail "Changefeed job $BANK_JOB did not pause"
            docker exec demo-cockroachdb cockroach sql --insecure -e "RESUME JOB $BANK_JOB;" >/dev/null 2>&1
            wait_for_job_status "$BANK_JOB" running || fail "Changefeed job $BANK_JOB did not resume"
            # The changefeed needs some seconds to start again. Wait until the topic has stopped growing.
            BANK_MESSAGES_AFTER=$BANK_MESSAGES_BEFORE
            for i in $(seq 1 20); do
                sleep 3
                BANK_MESSAGES_NOW=$(get_end_offset bank.bank.public.bank)
                if [ "$BANK_MESSAGES_NOW" = "$BANK_MESSAGES_AFTER" ] && [ "$i" -ge 5 ]; then
                    break
                fi
                BANK_MESSAGES_AFTER=$BANK_MESSAGES_NOW
            done
            info "Paused and resumed changefeed job $BANK_JOB: $((BANK_MESSAGES_AFTER - BANK_MESSAGES_BEFORE)) more messages on bank.bank.public.bank afterwards"
            ;;
    esac

    # The bank workload only moves money between accounts, so the row count and the total balance
    # are invariants. They hold for many intermediate states too (the total is the same before and
    # after any transfer), so the check also compares a hash over the balance of every account: once
    # the pipeline drains, the target must hold the latest balance of each one.
    bank_state() {
        docker exec "$1" cockroach sql --insecure -d "$2" --format=csv \
            -e "SELECT count(*) || '|' || sum(balance) || '|' || sha256(string_agg(id::STRING || ':' || balance::STRING, ',' ORDER BY id)) FROM $3" 2>/dev/null | tail -1
    }
    SRC_STATE=$(bank_state demo-cockroachdb bank bank)
    case "$SRC_STATE" in
        *'|'*'|'*) ;;
        *) fail "Could not read the state of the bank table from the source: '$SRC_STATE'" ;;
    esac
    info "Source after workload: count|sum(balance)|hash of all balances = $(echo "$SRC_STATE" | cut -c1-40)..."

    info "Waiting for the pipeline to drain (polling target for parity)..."
    TGT_STATE=""
    for i in $(seq 1 60); do
        TGT_STATE=$(bank_state demo-cockroachdb-target targetdb bank_public_bank || echo "")
        if [ "$TGT_STATE" = "$SRC_STATE" ]; then break; fi
        echo -n "."
        sleep 3
    done
    echo ""
    info "Target after drain:   count|sum(balance)|hash of all balances = $(echo "$TGT_STATE" | cut -c1-40)..."
    [ "$TGT_STATE" = "$SRC_STATE" ] || fail "Bank parity check failed: source '$SRC_STATE' vs target '$TGT_STATE'"
    success "Bank parity verified: row count, total balance, and the balance of every account match after live transfer traffic"
fi

# ── Step 21e: Changefeed redelivery (debezium/dbz#2927) ─────────────────────
header "STEP 21e: Changefeed Redelivery (debezium/dbz#2927 -- a redelivered event is emitted once)"
info "CockroachDB delivers changefeed events at least once: after PAUSE JOB and RESUME JOB a changefeed"
info "writes again what it wrote since its last checkpoint. The copy differs from the first message only"
info "in its processing time, and the connector must not emit it a second time."
ORDERS_JOB=$(docker exec demo-cockroachdb cockroach sql --insecure --format=csv \
    -e "SELECT job_id FROM [SHOW CHANGEFEED JOBS] WHERE status = 'running' AND description LIKE '%topic_prefix=crdb.%' AND description LIKE '%orders%' LIMIT 1;" 2>/dev/null | tail -1 | tr -d '[:space:]' || true)
case "$ORDERS_JOB" in
    ''|*[!0-9]*) fail "No running changefeed job for the orders table found" ;;
esac
# A checkpoint can fall between the insert and the pause, and then nothing is written twice. So the
# sequence is repeated with a new order until the changefeed topic holds one of the inserts twice.
REDELIVERED_ORDER=""
REDELIVERED_COPIES=0
for attempt in 1 2 3 4; do
    ORDER_NUMBER="ORD-REDELIVERY-$attempt"
    docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb -e \
        "INSERT INTO orders (order_number, customer_name, amount, status) VALUES ('$ORDER_NUMBER', 'Redelivery Check', 10.00, 'new');" >/dev/null 2>&1
    # Give the changefeed time to write the insert to its topic before the job is paused.
    sleep 3
    docker exec demo-cockroachdb cockroach sql --insecure -e "PAUSE JOB $ORDERS_JOB;" >/dev/null 2>&1
    wait_for_job_status "$ORDERS_JOB" paused || fail "Changefeed job $ORDERS_JOB did not pause"
    docker exec demo-cockroachdb cockroach sql --insecure -e "RESUME JOB $ORDERS_JOB;" >/dev/null 2>&1
    wait_for_job_status "$ORDERS_JOB" running || fail "Changefeed job $ORDERS_JOB did not resume"
    for i in 1 2 3 4; do
        REDELIVERED_COPIES=$(count_in_topic crdb.demodb.public.orders "$ORDER_NUMBER")
        [ "${REDELIVERED_COPIES:-0}" -ge 2 ] && break
        sleep 2
    done
    info "attempt $attempt: the changefeed wrote $ORDER_NUMBER to crdb.demodb.public.orders ${REDELIVERED_COPIES:-0} time(s)"
    if [ "${REDELIVERED_COPIES:-0}" -ge 2 ]; then
        REDELIVERED_ORDER="$ORDER_NUMBER"
        break
    fi
done
if [ -z "$REDELIVERED_ORDER" ]; then
    warn "CockroachDB wrote no insert twice in 4 attempts (a checkpoint fell between each insert and its pause), so there is nothing to check"
else
    # The connector emitted the insert before the pause. Give it time to read the copy.
    sleep 10
    EMITTED_COPIES=$(count_in_topic crdb.public.orders "$REDELIVERED_ORDER")
    info "$REDELIVERED_ORDER: $REDELIVERED_COPIES messages in the changefeed topic, ${EMITTED_COPIES:-0} record(s) on crdb.public.orders"
    if [ "${EMITTED_COPIES:-0}" = "1" ]; then
        success "The connector emitted the redelivered insert once"
    elif [ "$NEXT_FIXES_SUPPORTED" = "true" ]; then
        fail "Expected one record for $REDELIVERED_ORDER on crdb.public.orders, found ${EMITTED_COPIES:-0} (debezium/dbz#2927)"
    else
        warn "Connector $CONNECTOR_VERSION emits a redelivered event again (debezium/dbz#2927): ${EMITTED_COPIES:-0} records for $REDELIVERED_ORDER. Use BUILD_FROM_SOURCE=true or a newer release."
    fi
fi

# ── Step 21f: Permanent SQL errors (debezium/dbz#3153) ────────────────────
header "STEP 21f: Permanent SQL Errors Fail the Task (debezium/dbz#3153)"
info "A third source connector (no-privilege-source-config.json) connects as a user without the"
info "CHANGEFEED privilege. CockroachDB rejects its CREATE CHANGEFEED, and no retry changes that, so"
info "the task must fail with CockroachDB's message instead of retrying while it reports RUNNING."
docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb -e "
CREATE USER IF NOT EXISTS demo_no_changefeed;
GRANT SELECT ON TABLE customers TO demo_no_changefeed;
GRANT SYSTEM VIEWCLUSTERSETTING TO demo_no_changefeed;" >/dev/null 2>&1
HTTP=$(curl -s -o /tmp/demo-noprivilege-response.json -w '%{http_code}' -X POST -H "Content-Type: application/json" \
    --data @no-privilege-source-config.json http://localhost:8083/connectors)
{ [ "$HTTP" = "201" ] || [ "$HTTP" = "409" ]; } || fail "no-privilege source deploy returned HTTP $HTTP: $(cat /tmp/demo-noprivilege-response.json)"
NO_PRIVILEGE_STATE=UNKNOWN
for i in $(seq 1 30); do
    NO_PRIVILEGE_STATE=$(task_state debezium-cockroachdb-no-privilege)
    [ "$NO_PRIVILEGE_STATE" = "FAILED" ] && break
    sleep 2
done
NO_PRIVILEGE_MESSAGE=$(curl -s http://localhost:8083/connectors/debezium-cockroachdb-no-privilege/status 2>/dev/null \
    | python3 -c "
import sys, json
tasks = json.load(sys.stdin).get('tasks', [])
trace = (tasks[0].get('trace') or '') if tasks else ''
lines = [line.strip() for line in trace.splitlines() if 'privilege' in line.lower()]
print(lines[0][:220] if lines else '-')
" 2>/dev/null || echo "-")
NO_PRIVILEGE_ATTEMPTS=$(docker logs demo-connect 2>&1 | grep -c "demo_no_changefeed.*privilege" || true)
info "task state: $NO_PRIVILEGE_STATE | privilege error lines in the Connect log: $NO_PRIVILEGE_ATTEMPTS"
info "task error: $NO_PRIVILEGE_MESSAGE"
if [ "$NO_PRIVILEGE_STATE" = "FAILED" ] && [ "$NO_PRIVILEGE_MESSAGE" != "-" ]; then
    success "The task failed with CockroachDB's privilege error instead of retrying"
elif [ "$NEXT_FIXES_SUPPORTED" = "true" ]; then
    docker logs demo-connect 2>&1 | grep -i "no-privilege\|demo_no_changefeed" | tail -15 || true
    fail "Expected a FAILED task that names the missing privilege (debezium/dbz#3153)"
else
    warn "Connector $CONNECTOR_VERSION retries a missing privilege forever while the task reports $NO_PRIVILEGE_STATE (debezium/dbz#3153). Use BUILD_FROM_SOURCE=true or a newer release."
fi
curl -s -X DELETE http://localhost:8083/connectors/debezium-cockroachdb-no-privilege -o /dev/null
info "Removed the no-privilege connector"

# ── Step 21g: Quoted changefeed options (debezium/dbz#3154) ─────────────
header "STEP 21g: Quoted Changefeed Options (debezium/dbz#3154)"
info "cockroachdb.changefeed.sink.options adds options to CREATE CHANGEFEED as they are written."
info "A fourth source connector (sink-options-source-config.json) sets min_checkpoint_frequency = '5s'."
info "It also sets cockroachdb.changefeed.option.protect_data_from_gc_on_pause: one property per option,"
info "which replaces the list. The connector writes the option itself, with a quoted value if it has one."
info "CockroachDB does not send resolved timestamps more often than that option allows (30s by default),"
info "whatever cockroachdb.changefeed.resolved.interval says."
sink_options_jobs() {
    docker exec demo-cockroachdb cockroach sql --insecure --format=csv \
        -e "SELECT count(*) FROM [SHOW CHANGEFEED JOBS] WHERE status = 'running' AND description LIKE '%topic_prefix=crdb_options.%' AND description LIKE '%min_checkpoint_frequency = ''5s''%';" 2>/dev/null | tail -1 | tr -d '[:space:]' || true
}
HTTP=$(curl -s -o /tmp/demo-sinkoptions-response.json -w '%{http_code}' -X POST -H "Content-Type: application/json" \
    --data @sink-options-source-config.json http://localhost:8083/connectors)
{ [ "$HTTP" = "201" ] || [ "$HTTP" = "409" ]; } || fail "sink-options source deploy returned HTTP $HTTP: $(cat /tmp/demo-sinkoptions-response.json)"
SINK_OPTIONS_JOBS=0
for i in $(seq 1 20); do
    SINK_OPTIONS_JOBS=$(sink_options_jobs)
    [ "$SINK_OPTIONS_JOBS" = "1" ] && break
    sleep 2
done
if [ "$SINK_OPTIONS_JOBS" = "1" ]; then
    # Resolved timestamps go to the changefeed topic. Count what arrives in 30 seconds.
    RESOLVED_BEFORE=$(count_in_topic crdb_options.demodb.public.customers '"resolved"')
    sleep 30
    RESOLVED_AFTER=$(count_in_topic crdb_options.demodb.public.customers '"resolved"')
    info "resolved timestamps on crdb_options.demodb.public.customers: $RESOLVED_BEFORE, and $RESOLVED_AFTER about 35 seconds later"
    success "The changefeed runs with min_checkpoint_frequency = '5s'"
    OPTION_PROPERTY_JOBS=$(docker exec demo-cockroachdb cockroach sql --insecure --format=csv \
        -e "SELECT count(*) FROM [SHOW CHANGEFEED JOBS] WHERE status = 'running' AND description LIKE '%topic_prefix=crdb_options.%' AND description LIKE '%protect_data_from_gc_on_pause%';" 2>/dev/null | tail -1 | tr -d '[:space:]' || true)
    if [ "$OPTION_PROPERTY_JOBS" = "1" ]; then
        success "The option of the cockroachdb.changefeed.option.* property reached the changefeed"
    else
        warn "Connector $CONNECTOR_VERSION has no cockroachdb.changefeed.option.<name> properties and ignores them; it takes changefeed options from cockroachdb.changefeed.sink.options only."
    fi
elif [ "$NEXT_FIXES_SUPPORTED" = "true" ]; then
    docker logs demo-connect 2>&1 | grep -i "sink-options\|crdb_options" | tail -15 || true
    fail "Expected a running changefeed with min_checkpoint_frequency = '5s' (debezium/dbz#3154)"
else
    warn "Connector $CONNECTOR_VERSION doubles the quotes in cockroachdb.changefeed.sink.options, so CockroachDB rejects the statement and no changefeed exists (debezium/dbz#3154). Use BUILD_FROM_SOURCE=true or a newer release."
fi
curl -s -X DELETE http://localhost:8083/connectors/debezium-cockroachdb-sink-options -o /dev/null
docker exec demo-cockroachdb cockroach sql --insecure \
    -e "CANCEL JOBS (SELECT job_id FROM [SHOW CHANGEFEED JOBS] WHERE status = 'running' AND description LIKE '%topic_prefix=crdb_options.%');" >/dev/null 2>&1 || true
info "Removed the sink-options connector and its changefeed"

# The checks in steps 21h to 21k cover connector fixes that ship in 3.8.0.Beta1 and later, and that are on
# the 3.7 branch for 3.7.2. They do not run on a release without the fixes (3.6.x, 3.7.0.x, 3.7.1.x and
# the 3.8.0 Alpha releases). REUSE_FIXES_SUPPORTED=true or false overrides the choice.
if [ -z "${REUSE_FIXES_SUPPORTED:-}" ]; then
    REUSE_FIXES_SUPPORTED=true
    if [ "$BUILD_FROM_SOURCE" != "true" ]; then
        case "$CONNECTOR_VERSION" in
            3.6.*|3.7.0.*|3.7.1.*|3.8.0.Alpha*) REUSE_FIXES_SUPPORTED=false ;;
        esac
    fi
fi
task_trace_line() {
    curl -s "http://localhost:8083/connectors/$1/status" 2>/dev/null | python3 -c "
import sys, json
tasks = json.load(sys.stdin).get('tasks', [])
trace = (tasks[0].get('trace') or '') if tasks else ''
lines = [line.strip() for line in trace.splitlines() if sys.argv[1].lower() in line.lower()]
print(lines[0][:300] if lines else '-')
" "$2" 2>/dev/null || echo "-"
}
shipments_jobs() {
    docker exec demo-cockroachdb cockroach sql --insecure --format=csv \
        -e "SELECT count(*) FROM [SHOW CHANGEFEED JOBS] WHERE status = 'running' AND description LIKE '%topic_prefix=crdb.''%' AND description LIKE '%shipments%';" 2>/dev/null | tail -1 | tr -d '[:space:]' || true
}

# ── Step 21h: A table that is added to table.include.list ─────────────────
header "STEP 21h: A Table Added to table.include.list"
info "The changefeeds of the connector keep running in CockroachDB while the connector restarts. A table"
info "that is added to table.include.list needs a changefeed of its own. The demo user is not an admin:"
info "the table is created, the CHANGEFEED privilege is granted, and then the table is added."
if [ "$REUSE_FIXES_SUPPORTED" != "true" ]; then
    warn "Connector $CONNECTOR_VERSION gives an added table no changefeed while the changefeed of the other tables runs. Steps 21h to 21k need BUILD_FROM_SOURCE=true or a newer release."
else
    docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb -e "
CREATE TABLE IF NOT EXISTS public.shipments (id INT PRIMARY KEY, order_number STRING, carrier STRING);
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.shipments TO demo;
GRANT CHANGEFEED ON TABLE public.shipments TO demo;
UPSERT INTO public.shipments VALUES (1, 'SHIP-BEFORE-RESTART', 'ground');" >/dev/null 2>&1
    curl -s http://localhost:8083/connectors/debezium-cockroachdb-source/config | python3 -c "
import sys, json
config = json.load(sys.stdin)
tables = config['table.include.list'].split(',')
if 'public.shipments' not in tables:
    tables.append('public.shipments')
config['table.include.list'] = ','.join(tables)
print(json.dumps(config))" > /tmp/demo-source-with-shipments.json
    HTTP=$(curl -s -o /tmp/demo-shipments-response.json -w '%{http_code}' -X PUT -H "Content-Type: application/json" \
        --data @/tmp/demo-source-with-shipments.json http://localhost:8083/connectors/debezium-cockroachdb-source/config)
    [ "$HTTP" = "200" ] || fail "Updating the source connector returned HTTP $HTTP: $(cat /tmp/demo-shipments-response.json)"
    sleep 5
    wait_for_task_running debezium-cockroachdb-source 60 || fail "The source connector did not run again after table.include.list changed"
    # The new changefeed captures what happens after it has started. Insert until an insert arrives.
    SHIPMENT_SEEN=0
    for i in $(seq 2 21); do
        docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb -e \
            "INSERT INTO public.shipments VALUES ($i, 'SHIP-AFTER-RESTART-$i', 'air');" >/dev/null 2>&1
        sleep 3
        SHIPMENT_SEEN=$(count_in_topic crdb.public.shipments "SHIP-AFTER-RESTART")
        [ "${SHIPMENT_SEEN:-0}" -ge 1 ] && break
    done
    SHIPMENTS_JOBS=$(shipments_jobs)
    docker logs demo-connect 2>&1 | grep -E "did not exist at the stored cursor|rejected the stored cursor .* for the added table|starts at the stored cursor .* and does not scan" | tail -2 | cut -c1-260 || true
    info "inserts into shipments on crdb.public.shipments: ${SHIPMENT_SEEN:-0} | running changefeeds that cover shipments: ${SHIPMENTS_JOBS:-0}"
    if [ "${SHIPMENT_SEEN:-0}" -ge 1 ] && [ "${SHIPMENTS_JOBS:-0}" = "1" ]; then
        success "The added table has a changefeed, and its changes arrive"
    else
        docker logs demo-connect 2>&1 | grep -i "shipments" | tail -15 || true
        fail "Expected one running changefeed for shipments and its inserts on crdb.public.shipments"
    fi
fi

# ── Step 21i: A changefeed job that is canceled ───────────────────────────
header "STEP 21i: A Canceled Changefeed Job Stops the Task"
info "CockroachDB reports the end of a changefeed job nowhere but in its job table: the intermediate topics"
info "just stay silent. The connector looks at its jobs every 30 seconds and stops when one has ended."
if [ "$REUSE_FIXES_SUPPORTED" = "true" ]; then
    SHIPMENTS_JOB=$(docker exec demo-cockroachdb cockroach sql --insecure --format=csv \
        -e "SELECT job_id FROM [SHOW CHANGEFEED JOBS] WHERE status = 'running' AND description LIKE '%topic_prefix=crdb.''%' AND description LIKE '%shipments%' LIMIT 1;" 2>/dev/null | tail -1 | tr -d '[:space:]' || true)
    case "$SHIPMENTS_JOB" in
        ''|*[!0-9]*) fail "No running changefeed job for the shipments table found" ;;
    esac
    docker exec demo-cockroachdb cockroach sql --insecure -e "CANCEL JOB $SHIPMENTS_JOB;" >/dev/null 2>&1
    CANCELED_STATE=UNKNOWN
    for i in $(seq 1 60); do
        CANCELED_STATE=$(task_state debezium-cockroachdb-source)
        [ "$CANCELED_STATE" = "FAILED" ] && break
        sleep 2
    done
    CANCELED_MESSAGE=$(task_trace_line debezium-cockroachdb-source "Changefeed job $SHIPMENTS_JOB")
    info "task state: $CANCELED_STATE"
    info "task error: $CANCELED_MESSAGE"
    if [ "$CANCELED_STATE" != "FAILED" ] || [ "$CANCELED_MESSAGE" = "-" ]; then
        docker logs demo-connect 2>&1 | grep -i "changefeed job" | tail -10 || true
        fail "Expected a FAILED task that names changefeed job $SHIPMENTS_JOB"
    fi
    success "The task stopped and names the job that ended"
    info "Restarting the task: the connector creates a new changefeed for the table"
    curl -s -X POST "http://localhost:8083/connectors/debezium-cockroachdb-source/tasks/0/restart" -o /dev/null
    sleep 5
    wait_for_task_running debezium-cockroachdb-source 60 || fail "The source connector did not run again after the restart"
    RESTARTED_SEEN=0
    for i in $(seq 101 120); do
        docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb -e \
            "INSERT INTO public.shipments VALUES ($i, 'SHIP-AFTER-CANCEL-$i', 'sea');" >/dev/null 2>&1
        sleep 3
        RESTARTED_SEEN=$(count_in_topic crdb.public.shipments "SHIP-AFTER-CANCEL")
        [ "${RESTARTED_SEEN:-0}" -ge 1 ] && break
    done
    SHIPMENTS_JOBS=$(shipments_jobs)
    # While the stored cursor is older than the table or than its grant, the offsets hold where the first
    # changefeed of the table started, and the new one starts there again.
    docker logs demo-connect 2>&1 | grep -E "as the point where a changefeed for the table\(s\) .* starts" | tail -1 | cut -c1-260 || true
    info "inserts after the restart on crdb.public.shipments: ${RESTARTED_SEEN:-0} | running changefeeds that cover shipments: ${SHIPMENTS_JOBS:-0}"
    if [ "${RESTARTED_SEEN:-0}" -ge 1 ] && [ "${SHIPMENTS_JOBS:-0}" = "1" ]; then
        success "After the restart a new changefeed covers the table, and its changes arrive"
    else
        fail "Expected one running changefeed for shipments and its inserts after the restart"
    fi
else
    warn "Connector $CONNECTOR_VERSION does not notice a changefeed job that has ended."
fi

# ── Step 21j: A changefeed option that does not exist ─────────────────────
header "STEP 21j: A Changefeed Option That Does Not Exist Fails the Task"
info "CockroachDB reports an option that does not exist without a specific SQLSTATE, like a sink that it"
info "cannot reach. No retry can fix it, so the task must fail instead of restarting without end."
if [ "$REUSE_FIXES_SUPPORTED" = "true" ]; then
    python3 -c "
import json
config = json.load(open('sink-options-source-config.json'))
config['name'] = 'debezium-cockroachdb-unknown-option'
config['config']['topic.prefix'] = 'crdb_unknown_option'
config['config']['cockroachdb.changefeed.sink.options'] = 'no_such_option'
config['config']['cockroachdb.changefeed.kafka.consumer.group.prefix'] = 'debezium-cockroachdb-unknown-option'
print(json.dumps(config))" > /tmp/demo-unknown-option.json
    HTTP=$(curl -s -o /tmp/demo-unknown-option-response.json -w '%{http_code}' -X POST -H "Content-Type: application/json" \
        --data @/tmp/demo-unknown-option.json http://localhost:8083/connectors)
    { [ "$HTTP" = "201" ] || [ "$HTTP" = "409" ]; } || fail "unknown-option source deploy returned HTTP $HTTP: $(cat /tmp/demo-unknown-option-response.json)"
    UNKNOWN_OPTION_STATE=UNKNOWN
    for i in $(seq 1 30); do
        UNKNOWN_OPTION_STATE=$(task_state debezium-cockroachdb-unknown-option)
        [ "$UNKNOWN_OPTION_STATE" = "FAILED" ] && break
        sleep 2
    done
    UNKNOWN_OPTION_MESSAGE=$(task_trace_line debezium-cockroachdb-unknown-option "invalid option")
    info "task state: $UNKNOWN_OPTION_STATE"
    info "task error: $UNKNOWN_OPTION_MESSAGE"
    curl -s -X DELETE http://localhost:8083/connectors/debezium-cockroachdb-unknown-option -o /dev/null
    if [ "$UNKNOWN_OPTION_STATE" = "FAILED" ] && [ "$UNKNOWN_OPTION_MESSAGE" != "-" ]; then
        success "The task failed with CockroachDB's message instead of retrying"
    else
        fail "Expected a FAILED task that names the invalid option"
    fi
else
    warn "Connector $CONNECTOR_VERSION retries a changefeed option that does not exist forever."
fi

# ── Step 21k: A sinkless changefeed without the source block ──────────────
header "STEP 21k: A Sinkless Changefeed Needs the Source Block"
info "A sinkless changefeed sends the events of all tables in one stream, and the table of an event is in"
info "its source block. A configuration that leaves the block out is refused: by Kafka Connect when the"
info "connector validates its configuration (debezium/dbz#3165), otherwise by the task when it starts."
if [ "$REUSE_FIXES_SUPPORTED" = "true" ]; then
    HTTP=$(curl -s -o /tmp/demo-no-source-response.json -w '%{http_code}' -X POST -H "Content-Type: application/json" \
        --data '{"name": "debezium-cockroachdb-no-source", "config": {"connector.class": "io.debezium.connector.cockroachdb.CockroachDBConnector", "database.hostname": "cockroachdb", "database.port": "26257", "database.user": "demo", "database.password": "", "database.dbname": "demodb", "topic.prefix": "crdb_no_source", "table.include.list": "public.customers", "cockroachdb.changefeed.sink.type": "sinkless", "cockroachdb.changefeed.enriched.properties": "schema", "key.converter": "org.apache.kafka.connect.json.JsonConverter", "value.converter": "org.apache.kafka.connect.json.JsonConverter", "key.converter.schemas.enable": "false", "value.converter.schemas.enable": "false"}}' \
        http://localhost:8083/connectors)
    if [ "$HTTP" = "400" ]; then
        info "Kafka Connect answered HTTP 400: $(cut -c1-300 /tmp/demo-no-source-response.json)"
        if grep -q "Must include 'source' for a sinkless changefeed" /tmp/demo-no-source-response.json; then
            success "Kafka Connect refuses the configuration, and the response names the reason"
        else
            fail "Kafka Connect refused the configuration without the expected reason"
        fi
    else
        { [ "$HTTP" = "201" ] || [ "$HTTP" = "409" ]; } || fail "no-source connector deploy returned HTTP $HTTP: $(cat /tmp/demo-no-source-response.json)"
        NO_SOURCE_STATE=UNKNOWN
        for i in $(seq 1 30); do
            NO_SOURCE_STATE=$(task_state debezium-cockroachdb-no-source)
            [ "$NO_SOURCE_STATE" = "FAILED" ] && break
            sleep 2
        done
        # The task fails with "check the logs for details", and the log has the reason.
        NO_SOURCE_REASON=$(docker logs demo-connect 2>&1 | grep -c "Must include 'source' for a sinkless changefeed" || true)
        info "task state: $NO_SOURCE_STATE | lines in the Connect log that name the reason: ${NO_SOURCE_REASON:-0}"
        info "task error: $(task_trace_line debezium-cockroachdb-no-source "configuring")"
        curl -s -X DELETE http://localhost:8083/connectors/debezium-cockroachdb-no-source -o /dev/null
        if [ "$NO_SOURCE_STATE" = "FAILED" ] && [ "${NO_SOURCE_REASON:-0}" -ge 1 ]; then
            success "The task refuses to start, and the log names the reason"
        else
            fail "Expected a FAILED task and the reason in the Connect log"
        fi
    fi
else
    warn "Connector $CONNECTOR_VERSION accepts the configuration and then drops every event of a sinkless changefeed."
fi

# ── Step 21l: Kafka Connect validates the configuration ───────────────────
header "STEP 21l: Kafka Connect Validates the Configuration (debezium/dbz#3165)"
info "Kafka Connect asks a connector to validate a configuration before it creates or updates the connector."
info "The connector checks its properties and then connects to CockroachDB."
# Errors that the validation reports for a variant of the source connector configuration:
# validation_errors <property to change> <value> prints the error count and the messages.
validation_errors() {
    python3 -c "
import json, sys
config = json.load(open('connector-config.json'))['config']
config['name'] = 'debezium-cockroachdb-validation'
if sys.argv[1]:
    config[sys.argv[1]] = sys.argv[2]
print(json.dumps(config))" "$1" "$2" > /tmp/demo-validate-request.json
    curl -s -X PUT -H "Content-Type: application/json" --data @/tmp/demo-validate-request.json \
        http://localhost:8083/connector-plugins/io.debezium.connector.cockroachdb.CockroachDBConnector/config/validate \
        | python3 -c "
import json, sys
result = json.load(sys.stdin)
errors = ['%s: %s' % (c['value']['name'], e) for c in result.get('configs', []) for e in c['value'].get('errors', [])]
print('%s|%s' % (result.get('error_count', '?'), ' ; '.join(errors)[:400]))" 2>/dev/null || echo "?|"
}
VALIDATE_INVALID=$(validation_errors cockroachdb.changefeed.sink.type webhook)
info "sink type 'webhook': error count | messages = $VALIDATE_INVALID"
case "$VALIDATE_INVALID" in
    0\|*)
        warn "Connector $CONNECTOR_VERSION does not validate its configuration when Kafka Connect asks (debezium/dbz#3165): an invalid property or an unreachable database shows only as a failed task."
        ;;
    *"cockroachdb.changefeed.sink.type: "*"Must be 'kafka' or 'sinkless'"*)
        VALIDATE_PORT=$(validation_errors database.port 26299)
        info "port without a listener: error count | messages = $VALIDATE_PORT"
        VALIDATE_DATABASE=$(validation_errors database.dbname no_such_database)
        info "database that does not exist: error count | messages = $VALIDATE_DATABASE"
        VALIDATE_GOOD=$(validation_errors "" "")
        info "configuration of the running connector: error count | messages = $VALIDATE_GOOD"
        case "$VALIDATE_PORT" in *"database.hostname: Unable to connect"*) ;; *) fail "Expected a connection error for a port without a listener" ;; esac
        case "$VALIDATE_DATABASE" in *"database.hostname: Unable to connect"*no_such_database*) ;; *) fail "Expected an error that names the database that does not exist" ;; esac
        case "$VALIDATE_GOOD" in 0\|*) ;; *) fail "Expected no error for the configuration of the running connector" ;; esac
        success "Kafka Connect reports an invalid property, a failed connection and a database that does not exist, and accepts the valid configuration"
        # A cockroachdb.changefeed.option.<name> property for an option that is reserved for the connector
        # (debezium/dbz#3241). The task refuses it when it starts.
        VALIDATE_OPTION=$(validation_errors cockroachdb.changefeed.option.cursor 1700000000000000000.0000000000)
        info "changefeed option property for the reserved option cursor: error count | messages = $VALIDATE_OPTION"
        case "$VALIDATE_OPTION" in
            1\|"cockroachdb.changefeed.option.cursor: "*"reserved for the connector"*)
                python3 -c "
import json
config = json.load(open('connector-config.json'))
config['name'] = 'debezium-cockroachdb-reserved-option'
config['config']['topic.prefix'] = 'crdb_reserved_option'
config['config']['cockroachdb.changefeed.option.cursor'] = '1700000000000000000.0000000000'
print(json.dumps(config))" > /tmp/demo-reserved-option.json
                HTTP=$(curl -s -o /tmp/demo-reserved-option-response.json -w '%{http_code}' -X POST -H "Content-Type: application/json" \
                    --data @/tmp/demo-reserved-option.json http://localhost:8083/connectors)
                info "create with that property: HTTP $HTTP"
                if [ "$HTTP" = "400" ] && grep -q "reserved for the connector" /tmp/demo-reserved-option-response.json; then
                    success "Kafka Connect reports a changefeed option property that is reserved for the connector and does not create the connector"
                else
                    curl -s -X DELETE http://localhost:8083/connectors/debezium-cockroachdb-reserved-option -o /dev/null
                    fail "Expected HTTP 400 with the reason for a connector with a reserved changefeed option property, got HTTP $HTTP: $(cut -c1-300 /tmp/demo-reserved-option-response.json)"
                fi
                ;;
            0\|*)
                if [ "${OPTION_PROPERTY_JOBS:-0}" = "1" ]; then
                    warn "Connector $CONNECTOR_VERSION accepts a changefeed option property for a reserved option when Kafka Connect validates the configuration; the task refuses it when it starts (debezium/dbz#3241)."
                else
                    info "Connector $CONNECTOR_VERSION has no cockroachdb.changefeed.option.<name> properties, so the validation has nothing to report for them."
                fi
                ;;
            *)
                fail "Unexpected validation result for a reserved changefeed option property: $VALIDATE_OPTION"
                ;;
        esac
        # provide.transaction.metadata=true (debezium/dbz#3269). A changefeed does not report which rows a
        # transaction changed together, so the connector refuses the option. A build without the change
        # accepts it, and its task then fails at the first event. The change ships in 3.8.0.CR1 and later,
        # and is on the 3.7 branch for 3.7.2. TXN_METADATA_REFUSED=true or false overrides the choice.
        if [ -z "${TXN_METADATA_REFUSED:-}" ]; then
            TXN_METADATA_REFUSED=true
            if [ "$BUILD_FROM_SOURCE" != "true" ]; then
                case "$CONNECTOR_VERSION" in
                    3.6.*|3.7.0.*|3.7.1.*|3.8.0.Alpha*|3.8.0.Beta*) TXN_METADATA_REFUSED=false ;;
                esac
            fi
        fi
        VALIDATE_TXN=$(validation_errors provide.transaction.metadata true)
        info "provide.transaction.metadata=true: error count | messages = $VALIDATE_TXN"
        case "$VALIDATE_TXN" in
            1\|"provide.transaction.metadata: "*"cannot provide transaction metadata"*)
                success "Kafka Connect reports that the connector cannot provide transaction metadata"
                ;;
            0\|*)
                if [ "$TXN_METADATA_REFUSED" = "true" ]; then
                    fail "Expected a validation error for provide.transaction.metadata=true (debezium/dbz#3269): $VALIDATE_TXN"
                else
                    warn "Connector $CONNECTOR_VERSION accepts provide.transaction.metadata=true, and its task then fails at the first event (debezium/dbz#3269)."
                fi
                ;;
            *)
                fail "Unexpected validation result for provide.transaction.metadata=true: $VALIDATE_TXN"
                ;;
        esac
        ;;
    *)
        fail "Unexpected validation result for an invalid sink type: $VALIDATE_INVALID"
        ;;
esac

# ── Step 21m: A changefeed that has to be created without the sink URI ────
header "STEP 21m: A Missing Sink URI Is Named (debezium/dbz#3167)"
info "In kafka mode the connector creates its changefeed into the sink of cockroachdb.changefeed.sink.uri."
info "Without the property it can read a changefeed that exists already, and it cannot create one."
python3 -c "
import json
config = json.load(open('connector-config.json'))
config['name'] = 'debezium-cockroachdb-no-sink-uri'
config['config']['topic.prefix'] = 'crdb_no_sink_uri'
config['config']['table.include.list'] = 'public.customers'
config['config'].pop('cockroachdb.changefeed.sink.uri', None)
config['config'].pop('signal.data.collection', None)
config['config']['cockroachdb.changefeed.kafka.bootstrap.servers'] = 'kafka:9092'
config['config']['cockroachdb.changefeed.kafka.consumer.group.prefix'] = 'debezium-cockroachdb-no-sink-uri'
print(json.dumps(config))" > /tmp/demo-no-sink-uri.json
HTTP=$(curl -s -o /tmp/demo-no-sink-uri-response.json -w '%{http_code}' -X POST -H "Content-Type: application/json" \
    --data @/tmp/demo-no-sink-uri.json http://localhost:8083/connectors)
{ [ "$HTTP" = "201" ] || [ "$HTTP" = "409" ]; } || fail "no-sink-uri connector deploy returned HTTP $HTTP: $(cat /tmp/demo-no-sink-uri-response.json)"
NO_SINK_URI_STATE=UNKNOWN
for i in $(seq 1 30); do
    NO_SINK_URI_STATE=$(task_state debezium-cockroachdb-no-sink-uri)
    [ "$NO_SINK_URI_STATE" = "FAILED" ] && break
    sleep 2
done
NO_SINK_URI_MESSAGE=$(task_trace_line debezium-cockroachdb-no-sink-uri "cockroachdb.changefeed.sink.uri is not set")
info "task state: $NO_SINK_URI_STATE"
info "task error: $NO_SINK_URI_MESSAGE"
curl -s -X DELETE http://localhost:8083/connectors/debezium-cockroachdb-no-sink-uri -o /dev/null
if [ "$NO_SINK_URI_STATE" = "FAILED" ] && [ "$NO_SINK_URI_MESSAGE" != "-" ]; then
    success "The task failed and names the property that is missing"
elif [ "$NO_SINK_URI_STATE" = "FAILED" ]; then
    warn "Connector $CONNECTOR_VERSION fails with a NullPointerException when it has to create a changefeed without cockroachdb.changefeed.sink.uri (debezium/dbz#3167)."
else
    fail "Expected a FAILED task for a connector that has to create a changefeed without the sink URI"
fi

# ── Step 21n: The changefeed option split_column_families is left out ─────
header "STEP 21n: split_column_families Is Left Out (debezium/dbz#3181)"
info "With split_column_families CockroachDB sends one event per column family for a table that has more"
info "than one, with the columns of that family only. The connector reads every event as a complete row,"
info "so it leaves the option out of the changefeed and logs a warning. A table with one column family"
info "is read as before."
python3 -c "
import json
config = json.load(open('connector-config.json'))
config['name'] = 'debezium-cockroachdb-column-families'
config['config']['topic.prefix'] = 'crdb_column_families'
config['config']['table.include.list'] = 'public.customers'
config['config'].pop('signal.data.collection', None)
config['config']['cockroachdb.changefeed.sink.options'] = 'split_column_families'
config['config']['cockroachdb.changefeed.kafka.consumer.group.prefix'] = 'debezium-cockroachdb-column-families'
print(json.dumps(config))" > /tmp/demo-column-families.json
HTTP=$(curl -s -o /tmp/demo-column-families-response.json -w '%{http_code}' -X POST -H "Content-Type: application/json" \
    --data @/tmp/demo-column-families.json http://localhost:8083/connectors)
{ [ "$HTTP" = "201" ] || [ "$HTTP" = "409" ]; } || fail "column-families connector deploy returned HTTP $HTTP: $(cat /tmp/demo-column-families-response.json)"
COLUMN_FAMILIES_JOBS=0
for i in $(seq 1 20); do
    COLUMN_FAMILIES_JOBS=$(docker exec demo-cockroachdb cockroach sql --insecure --format=csv \
        -e "SELECT count(*) FROM [SHOW CHANGEFEED JOBS] WHERE status = 'running' AND description LIKE '%topic_prefix=crdb_column_families.%' AND description NOT LIKE '%split_column_families%';" 2>/dev/null | tail -1 | tr -d '[:space:]' || true)
    [ "$COLUMN_FAMILIES_JOBS" = "1" ] && break
    sleep 2
done
info "task state: $(task_state debezium-cockroachdb-column-families) | running changefeeds without the option: $COLUMN_FAMILIES_JOBS"
curl -s -X DELETE http://localhost:8083/connectors/debezium-cockroachdb-column-families -o /dev/null
docker exec demo-cockroachdb cockroach sql --insecure \
    -e "CANCEL JOBS (SELECT job_id FROM [SHOW CHANGEFEED JOBS] WHERE status = 'running' AND description LIKE '%topic_prefix=crdb_column_families.%');" >/dev/null 2>&1 || true
if [ "$COLUMN_FAMILIES_JOBS" = "1" ]; then
    success "The connector left split_column_families out, and its changefeed runs"
else
    warn "Connector $CONNECTOR_VERSION passes split_column_families to CockroachDB, which rejects it together with resolved (debezium/dbz#3181). A sinkless changefeed accepts it, and for a table with more than one column family the connector then emits the events of each column family as rows."
fi

# ── Step 21o: A table with more than one column family ────────────────────
header "STEP 21o: A Table With Two Column Families Stops the Task (debezium/dbz#3182)"
info "CockroachDB rejects a changefeed on a table with more than one column family, unless the changefeed is"
info "split by column family, which the connector cannot read. The task must fail and say so, instead of"
info "retrying an error that names an option the connector does not accept."
docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb -e "
CREATE TABLE IF NOT EXISTS two_families (id INT PRIMARY KEY, a STRING, b STRING, FAMILY f1 (id, a), FAMILY f2 (b));
UPSERT INTO two_families VALUES (1, 'a', 'b');" >/dev/null 2>&1
python3 -c "
import json
config = json.load(open('connector-config.json'))
config['name'] = 'debezium-cockroachdb-two-families'
config['config']['topic.prefix'] = 'crdb_two_families'
config['config']['table.include.list'] = 'public.two_families'
config['config'].pop('signal.data.collection', None)
config['config']['cockroachdb.changefeed.kafka.consumer.group.prefix'] = 'debezium-cockroachdb-two-families'
print(json.dumps(config))" > /tmp/demo-two-families.json
HTTP=$(curl -s -o /tmp/demo-two-families-response.json -w '%{http_code}' -X POST -H "Content-Type: application/json" \
    --data @/tmp/demo-two-families.json http://localhost:8083/connectors)
{ [ "$HTTP" = "201" ] || [ "$HTTP" = "409" ]; } || fail "two-families connector deploy returned HTTP $HTTP: $(cat /tmp/demo-two-families-response.json)"
TWO_FAMILIES_STATE=UNKNOWN
for i in $(seq 1 30); do
    TWO_FAMILIES_STATE=$(task_state debezium-cockroachdb-two-families)
    [ "$TWO_FAMILIES_STATE" = "FAILED" ] && break
    sleep 2
done
TWO_FAMILIES_MESSAGE=$(task_trace_line debezium-cockroachdb-two-families "cannot capture a table with more than one column family")
info "task state: $TWO_FAMILIES_STATE"
info "task error: $TWO_FAMILIES_MESSAGE"
curl -s -X DELETE http://localhost:8083/connectors/debezium-cockroachdb-two-families -o /dev/null
docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb -e "DROP TABLE IF EXISTS two_families;" >/dev/null 2>&1 || true
if [ "$TWO_FAMILIES_STATE" = "FAILED" ] && [ "$TWO_FAMILIES_MESSAGE" != "-" ]; then
    success "The task failed and says that the connector cannot capture a table with more than one column family"
else
    warn "Connector $CONNECTOR_VERSION retries CockroachDB's error for a table with more than one column family while the task reports $TWO_FAMILIES_STATE (debezium/dbz#3182)."
fi

# ── Step 21p: A CockroachDB patch release without the name operator of the driver ─
header "STEP 21p: A CockroachDB Patch Release Without OPERATOR(pg_catalog.~~) (debezium/dbz#3240)"
info "Since version 42.7.15 the PostgreSQL JDBC driver looks a table up by name with OPERATOR(pg_catalog.~~)."
info "CockroachDB accepts that operator from v24.3.38, v25.2.30, v25.4.22, v26.2.13, v26.3.7 and v26.4.2 on."
info "On an older patch release the task must fail and say that CockroachDB has to be upgraded."
if [ -z "$OLD_PATCH_VERSION" ]; then
    info "Skipped: OLD_PATCH_VERSION is not set. OLD_PATCH_VERSION=v25.4.21 starts one more CockroachDB node of that version for this step."
else
    docker rm -f demo-cockroachdb-old-patch >/dev/null 2>&1 || true
    docker run -d --name demo-cockroachdb-old-patch --hostname cockroachdb-old-patch --network debezium-demo \
        "cockroachdb/cockroach:$OLD_PATCH_VERSION" start-single-node --insecure >/dev/null \
        || fail "Could not start a CockroachDB $OLD_PATCH_VERSION node"
    for i in $(seq 1 30); do
        docker exec demo-cockroachdb-old-patch cockroach sql --insecure -e "SELECT 1" >/dev/null 2>&1 && break
        sleep 2
    done
    docker exec -i demo-cockroachdb-old-patch cockroach sql --insecure < setup-cockroachdb.sql >/dev/null 2>&1 \
        || fail "Could not set up the database on the CockroachDB $OLD_PATCH_VERSION node"
    # 't' when this CockroachDB version accepts the operator, CockroachDB's error when it does not.
    OLD_PATCH_OPERATOR=$(docker exec demo-cockroachdb-old-patch cockroach sql --insecure --format=csv \
        -e "SELECT 'abc' OPERATOR(pg_catalog.~~) 'a%';" 2>&1 | grep -v '^?column?' | head -1 | cut -c1-80 || true)
    python3 -c "
import json
config = json.load(open('connector-config.json'))
config['name'] = 'debezium-cockroachdb-old-patch'
config['config']['database.hostname'] = 'cockroachdb-old-patch'
config['config']['topic.prefix'] = 'crdb_old_patch'
config['config']['table.include.list'] = 'public.customers'
config['config'].pop('signal.data.collection', None)
config['config']['cockroachdb.changefeed.kafka.consumer.group.prefix'] = 'debezium-cockroachdb-old-patch'
print(json.dumps(config))" > /tmp/demo-old-patch.json
    HTTP=$(curl -s -o /tmp/demo-old-patch-response.json -w '%{http_code}' -X POST -H "Content-Type: application/json" \
        --data @/tmp/demo-old-patch.json http://localhost:8083/connectors)
    { [ "$HTTP" = "201" ] || [ "$HTTP" = "409" ]; } || fail "old-patch connector deploy returned HTTP $HTTP: $(cat /tmp/demo-old-patch-response.json)"
    OLD_PATCH_STATE=UNKNOWN
    for i in $(seq 1 30); do
        OLD_PATCH_STATE=$(task_state debezium-cockroachdb-old-patch)
        [ "$OLD_PATCH_STATE" = "FAILED" ] && break
        sleep 2
    done
    OLD_PATCH_MESSAGE=$(task_trace_line debezium-cockroachdb-old-patch "does not accept the operator")
    OLD_PATCH_SYNTAX_ERROR=$(task_trace_line debezium-cockroachdb-old-patch "at or near")
    info "CockroachDB $OLD_PATCH_VERSION answers the operator with: $OLD_PATCH_OPERATOR"
    info "task state: $OLD_PATCH_STATE"
    info "task error: $OLD_PATCH_MESSAGE"
    curl -s -X DELETE http://localhost:8083/connectors/debezium-cockroachdb-old-patch -o /dev/null
    docker rm -f demo-cockroachdb-old-patch >/dev/null 2>&1 || true
    if [ "$OLD_PATCH_STATE" = "FAILED" ] && [ "$OLD_PATCH_MESSAGE" != "-" ]; then
        success "The task failed and says that CockroachDB has to be upgraded"
    elif [ "$OLD_PATCH_STATE" = "FAILED" ] && [ "$OLD_PATCH_SYNTAX_ERROR" != "-" ]; then
        warn "Connector $CONNECTOR_VERSION fails with CockroachDB's syntax error and does not say that the CockroachDB version is the cause (debezium/dbz#3240)."
    elif [ "$OLD_PATCH_STATE" = "RUNNING" ] && [ "$OLD_PATCH_OPERATOR" = "t" ]; then
        warn "CockroachDB $OLD_PATCH_VERSION accepts the operator, so the task runs. Set OLD_PATCH_VERSION to an older patch release for this step."
    elif [ "$OLD_PATCH_STATE" = "RUNNING" ]; then
        success "The task runs: the PostgreSQL JDBC driver of connector $CONNECTOR_VERSION does not use the operator"
    else
        fail "Expected a FAILED or a RUNNING task for the connector on CockroachDB $OLD_PATCH_VERSION, got $OLD_PATCH_STATE"
    fi
fi

# The checks in steps 21q to 21t cover connector fixes that ship in 3.8.0.Beta1 and later, and that are on
# the 3.7 branch for 3.7.2. Each check reports what the topics have. With the fixes a check that misses
# fails the demo. Releases without them are 3.6.x, 3.7.0.x, 3.7.1.x and the 3.8.0 Alpha releases.
# VALUE_FIXES_SUPPORTED=true or false overrides the choice.
if [ -z "${VALUE_FIXES_SUPPORTED:-}" ]; then
    VALUE_FIXES_SUPPORTED=true
    if [ "$BUILD_FROM_SOURCE" != "true" ]; then
        case "$CONNECTOR_VERSION" in
            3.6.*|3.7.0.*|3.7.1.*|3.8.0.Alpha*) VALUE_FIXES_SUPPORTED=false ;;
        esac
    fi
fi
fidelity_report() {
    local step="$1" text="$2" issues="$3" oks misses
    oks=$(echo "$FIDELITY_RESULT" | grep -c "^OK $step " || true)
    misses=$(echo "$FIDELITY_RESULT" | grep -c "^MISS $step " || true)
    echo "$FIDELITY_RESULT" | grep -E "^(OK|MISS) $step " | sed -E "s/^(OK|MISS) $step /    \1: /" || true
    if [ "${oks:-0}" -gt 0 ] && [ "${misses:-0}" = "0" ]; then
        success "$text"
    elif [ "$VALUE_FIXES_SUPPORTED" = "true" ]; then
        fail "Step $step: ${misses:-0} check(s) missed with a connector that is expected to have the fixes ($issues)"
    else
        warn "Connector $CONNECTOR_VERSION misses ${misses:-0} check(s) of step $step ($issues)."
    fi
}
# RUNNING or FAILED, whichever the task of a connector reaches first.
settled_task_state() {
    local state=UNKNOWN
    for i in $(seq 1 30); do
        state=$(task_state "$1")
        { [ "$state" = "RUNNING" ] || [ "$state" = "FAILED" ]; } && break
        sleep 2
    done
    echo "$state"
}
# Waits until a topic has a number of records that contain a text, for at most a minute.
wait_for_records() {
    local seen=0
    for i in $(seq 1 6); do
        seen=$(count_in_topic "$1" "$2")
        [ "${seen:-0}" -ge "$3" ] && break
        sleep 5
    done
}

# ── Step 21q: Keys that CockroachDB adds or computes ──────────────────────
header "STEP 21q: A Hash-Sharded Primary Key, No Primary Key, Computed Columns (debezium/dbz#3244, debezium/dbz#3246)"
info "CockroachDB adds a computed shard column to a hash-sharded primary key, and the hidden column rowid to"
info "a table without a primary key. A changefeed emits a stored computed column and no virtual one. Every"
info "event of a row must have the same record key, and an incremental snapshot must read these tables."
docker exec -i demo-cockroachdb cockroach sql --insecure < demo-value-fidelity.sql >/dev/null 2>&1 \
    || fail "Could not create the tables of steps 21q to 21s"
python3 -c "
import json
config = json.load(open('connector-config.json'))
config['name'] = 'debezium-cockroachdb-fidelity'
config['config']['topic.prefix'] = 'crdb_fidelity'
config['config']['table.include.list'] = 'public.fid_signal,public.fid_hash,public.fid_nopk,public.fid_computed,public.fid_values'
config['config']['signal.data.collection'] = 'demodb.public.fid_signal'
config['config'].pop('cockroachdb.changefeed.max.tables.per.changefeed', None)
config['config']['cockroachdb.changefeed.kafka.consumer.group.prefix'] = 'debezium-cockroachdb-fidelity'
json.dump(config, open('/tmp/demo-fidelity.json', 'w'))
config['name'] = 'debezium-cockroachdb-names'
config['config']['topic.prefix'] = 'crdb_names'
config['config']['table.include.list'] = 'public.Order Items'
config['config'].pop('signal.data.collection', None)
config['config']['cockroachdb.changefeed.kafka.consumer.group.prefix'] = 'debezium-cockroachdb-names'
json.dump(config, open('/tmp/demo-names.json', 'w'))"
for name in fidelity names; do
    HTTP=$(curl -s -o /tmp/demo-$name-response.json -w '%{http_code}' -X POST -H "Content-Type: application/json" \
        --data @/tmp/demo-$name.json http://localhost:8083/connectors)
    { [ "$HTTP" = "201" ] || [ "$HTTP" = "409" ]; } || fail "$name connector deploy returned HTTP $HTTP: $(cat /tmp/demo-$name-response.json)"
done
FIDELITY_STATE=$(settled_task_state debezium-cockroachdb-fidelity)
NAMES_STATE=$(settled_task_state debezium-cockroachdb-names)
if [ "$FIDELITY_STATE" = "RUNNING" ]; then
    # The rows that exist arrive with the initial scan of the changefeed.
    wait_for_records crdb_fidelity.public.fid_values '"tstz"' 3
    docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb -e "
UPDATE fid_hash SET v = 'two changed' WHERE id = 2;
DELETE FROM fid_hash WHERE id = 3;
UPDATE fid_nopk SET v = 'two changed' WHERE id = 2;
DELETE FROM fid_nopk WHERE id = 3;
UPDATE fid_computed SET qty = 5 WHERE id = 1;" >/dev/null 2>&1
    wait_for_records crdb_fidelity.public.fid_nopk '"op":"d"' 1
    docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb -e "
INSERT INTO fid_signal (id, type, data) VALUES ('fidelity-snapshot-1', 'execute-snapshot',
    '{\"data-collections\": [\"demodb.public.fid_hash\", \"demodb.public.fid_nopk\", \"demodb.public.fid_values\"], \"type\": \"incremental\"}');" >/dev/null 2>&1
    wait_for_records crdb_fidelity.public.fid_values '"snapshot":"incremental"' 3
    # A DECIMAL of 1,100 digits, after the other rows, so that a connector that cannot read it has delivered them.
    docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb -e "
INSERT INTO fid_values (id, amount) VALUES (4, ('1' || repeat('2', 1099))::DECIMAL);" >/dev/null 2>&1
    wait_for_records crdb_fidelity.public.fid_values '"id":4,' 1
fi
if [ "$NAMES_STATE" = "RUNNING" ]; then
    wait_for_records crdb_names.public.Order_Items '"first"' 1
    docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb \
        -e "INSERT INTO \"Order Items\" (id, v) VALUES (2, 'second');" >/dev/null 2>&1
    wait_for_records crdb_names.public.Order_Items '"second"' 1
fi
FIDELITY_RESULT=$(python3 check-value-fidelity.py 2>/dev/null || true)
FIDELITY_END_STATE=$(task_state debezium-cockroachdb-fidelity)
NAMES_ERROR=$(task_trace_line debezium-cockroachdb-names "Invalid topics")
for name in fidelity names; do
    curl -s -X DELETE http://localhost:8083/connectors/debezium-cockroachdb-$name -o /dev/null
done
docker exec demo-cockroachdb cockroach sql --insecure \
    -e "CANCEL JOBS (SELECT job_id FROM [SHOW CHANGEFEED JOBS] WHERE status = 'running' AND (description LIKE '%topic_prefix=crdb_fidelity.%' OR description LIKE '%topic_prefix=crdb_names.%'));" >/dev/null 2>&1 || true
docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb \
    -e "DROP TABLE IF EXISTS fid_signal, fid_hash, fid_nopk, fid_computed, \"Order Items\", fid_values;" >/dev/null 2>&1 || true
info "task state after the start: $FIDELITY_STATE | at the end: $FIDELITY_END_STATE"
fidelity_report 21q "Every event of a row has the same record key, and the incremental snapshot reads the tables" \
    "debezium/dbz#3244, debezium/dbz#3246"

# ── Step 21r: A table name that Kafka does not accept as a topic name ─────
header "STEP 21r: A Table Name That Kafka Does Not Accept as a Topic Name (debezium/dbz#3247)"
info "Kafka accepts letters, digits, '.', '_' and '-' in a topic name. CockroachDB escapes every other"
info "character of a table name in the name of the intermediate topic: \"Order Items\" becomes"
info "Order_u0020_Items. The connector must read from that topic."
info "task state: $NAMES_STATE"
info "task error: $NAMES_ERROR"
fidelity_report 21r "The rows of the table \"Order Items\" arrive" "debezium/dbz#3247"

# ── Step 21s: Values at the limits of their types ─────────────────────────
header "STEP 21s: Values in Change Events and in an Incremental Snapshot (debezium/dbz#3243, debezium/dbz#3248 to debezium/dbz#3250, debezium/dbz#3253)"
info "A JSONB string keeps its quotation marks, infinity and 24:00:00 have the values of the PostgreSQL"
info "connector, the default of a BYTES column is its bytes, a DECIMAL of 1,100 digits arrives, and an"
info "incremental snapshot reads every row with the values of its change event."
fidelity_report 21s "The values arrive as CockroachDB has them, in change events and in the incremental snapshot" \
    "debezium/dbz#3243, debezium/dbz#3248, debezium/dbz#3249, debezium/dbz#3250, debezium/dbz#3253"

# ── Step 21t: The date and time columns of orders after the incremental snapshot ─
header "STEP 21t: Source and Target Agree on Date and Time Columns After the Incremental Snapshot (debezium/dbz#3243)"
info "Step 15 ran an incremental snapshot of orders, and the sink applied its records to the target. A"
info "snapshot record must have the values of the change event of its row. Without the fix it has no value"
info "for a TIMESTAMP or TIMESTAMPTZ column, and the sink sets these columns of the target to NULL."
TEMPORAL_STATE="SELECT count(*)::STRING || '|' || sha256(string_agg(order_number || ':' || COALESCE(archive_after::STRING, 'NULL') || ':' || COALESCE(promo_at::STRING, 'NULL') || ':' || COALESCE(created_at::STRING, 'NULL') || ':' || COALESCE(pickup_time::STRING, 'NULL') || ':' || COALESCE(pickup_time_tz::STRING, 'NULL') || ':' || COALESCE(ship_by_date::STRING, 'NULL'), ',' ORDER BY order_number))"
SRC_TEMPORAL=""; TGT_TEMPORAL=""
for i in $(seq 1 20); do
    SRC_TEMPORAL=$(docker exec demo-cockroachdb cockroach sql --insecure -d demodb --format=csv -e "$TEMPORAL_STATE FROM orders" 2>/dev/null | tail -1 || true)
    TGT_TEMPORAL=$(docker exec demo-cockroachdb-target cockroach sql --insecure -d targetdb --format=csv -e "$TEMPORAL_STATE FROM crdb_public_orders" 2>/dev/null | tail -1 || true)
    [ -n "$SRC_TEMPORAL" ] && [ "$SRC_TEMPORAL" = "$TGT_TEMPORAL" ] && break
    sleep 3
done
TGT_TEMPORAL_NULLS=$(docker exec demo-cockroachdb-target cockroach sql --insecure -d targetdb --format=csv \
    -e "SELECT (count(*) FILTER (WHERE archive_after IS NULL))::STRING || ' of ' || count(*)::STRING FROM crdb_public_orders" 2>/dev/null | tail -1 || true)
info "source orders (count|hash of the date and time columns): $SRC_TEMPORAL"
info "target orders (count|hash of the date and time columns): $TGT_TEMPORAL"
info "orders without archive_after at the target: $TGT_TEMPORAL_NULLS"
if [ -n "$SRC_TEMPORAL" ] && [ "$SRC_TEMPORAL" = "$TGT_TEMPORAL" ]; then
    success "Source and target agree on the date and time columns of every order"
elif [ "$VALUE_FIXES_SUPPORTED" = "true" ]; then
    fail "The date and time columns of orders differ between source and target with a connector that is expected to have the fix (debezium/dbz#3243)"
else
    warn "Connector $CONNECTOR_VERSION: the date and time columns of orders differ between source and target after the incremental snapshot (debezium/dbz#3243)."
fi

# ── Step 21u: An incremental snapshot across a restart of the connector ───
header "STEP 21u: An Incremental Snapshot Continues After a Restart of the Connector (debezium/dbz#3262)"
info "The connector keeps the tables of a running incremental snapshot and the last row that it has emitted"
info "in its offsets, and continues the snapshot after a restart. Without the fix the rest of the table is"
info "not read after the restart, and no line of the log says so."
# A chunk takes about a second, so a snapshot of 40 chunks runs long enough for a restart in its middle.
RESTART_ROWS="${RESTART_ROWS:-4000}"
RESTART_TOPIC=crdb_restart.public.snap_restart
docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb -e "
CREATE TABLE snap_restart_signal (id STRING PRIMARY KEY, type STRING NOT NULL, data STRING);
CREATE TABLE snap_restart (id INT8 PRIMARY KEY, v STRING NOT NULL);
INSERT INTO snap_restart SELECT g, 'row ' || g::STRING FROM generate_series(1, $RESTART_ROWS) AS g;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE snap_restart_signal, snap_restart TO demo;
GRANT CHANGEFEED ON TABLE snap_restart_signal, snap_restart TO demo;" >/dev/null 2>&1 \
    || fail "Could not create the tables of step 21u"
python3 -c "
import json
config = json.load(open('connector-config.json'))
config['name'] = 'debezium-cockroachdb-restart'
config['config']['topic.prefix'] = 'crdb_restart'
config['config']['table.include.list'] = 'public.snap_restart_signal,public.snap_restart'
config['config']['signal.data.collection'] = 'demodb.public.snap_restart_signal'
config['config']['snapshot.mode'] = 'no_data'
config['config']['incremental.snapshot.chunk.size'] = '100'
config['config'].pop('cockroachdb.changefeed.max.tables.per.changefeed', None)
config['config']['cockroachdb.changefeed.kafka.consumer.group.prefix'] = 'debezium-cockroachdb-restart'
json.dump(config, open('/tmp/demo-restart.json', 'w'))"
HTTP=$(curl -s -o /tmp/demo-restart-response.json -w '%{http_code}' -X POST -H "Content-Type: application/json" \
    --data @/tmp/demo-restart.json http://localhost:8083/connectors)
{ [ "$HTTP" = "201" ] || [ "$HTTP" = "409" ]; } || fail "restart connector deploy returned HTTP $HTTP: $(cat /tmp/demo-restart-response.json)"
RESTART_STATE=$(settled_task_state debezium-cockroachdb-restart)
RESTART_JOBS=0; READS_AT_RESTART=0; READS_AT_END=0
if [ "$RESTART_STATE" = "RUNNING" ]; then
    # The changefeed delivers a row that is written after it has started.
    for i in $(seq 1 30); do
        RESTART_JOBS=$(docker exec demo-cockroachdb cockroach sql --insecure --format=csv \
            -e "SELECT count(*) FROM [SHOW CHANGEFEED JOBS] WHERE status = 'running' AND description LIKE '%topic_prefix=crdb_restart.%';" 2>/dev/null | tail -1 | tr -d '[:space:]' || true)
        [ "${RESTART_JOBS:-0}" -ge 1 ] && break
        sleep 1
    done
    docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb -e "
INSERT INTO snap_restart_signal (id, type, data) VALUES ('restart-snapshot-1', 'execute-snapshot',
    '{\"data-collections\": [\"demodb.public.snap_restart\"], \"type\": \"incremental\"}');" >/dev/null 2>&1
    # The table has no other events, so every record of its topic is a row of the snapshot.
    for i in $(seq 1 60); do
        READS_AT_RESTART=$(get_end_offset "$RESTART_TOPIC")
        [ "${READS_AT_RESTART:-0}" -ge 1 ] && break
        sleep 1
    done
    curl -s -X POST "http://localhost:8083/connectors/debezium-cockroachdb-restart/restart?includeTasks=true&onlyFailed=false" -o /dev/null
    # The snapshot is through when every row has a record. It has stopped when the topic has not grown for
    # a minute.
    RESTART_PREVIOUS=-1; RESTART_IDLE=0
    for i in $(seq 1 60); do
        READS_AT_END=$(get_end_offset "$RESTART_TOPIC")
        [ "${READS_AT_END:-0}" -ge "$RESTART_ROWS" ] && break
        if [ "$READS_AT_END" = "$RESTART_PREVIOUS" ]; then RESTART_IDLE=$((RESTART_IDLE + 1)); else RESTART_IDLE=0; fi
        [ "$RESTART_IDLE" -ge 12 ] && break
        RESTART_PREVIOUS=$READS_AT_END
        sleep 5
    done
    # A snapshot that started again from the first row is still running here. Its records count as well.
    sleep 10
    READS_AT_END=$(get_end_offset "$RESTART_TOPIC")
fi
RESTART_ROWS_READ=$(docker exec demo-kafka kafka-console-consumer --bootstrap-server localhost:9092 --topic "$RESTART_TOPIC" \
    --from-beginning --timeout-ms 5000 2>/dev/null | python3 -c "
import sys, json
rows = set()
for line in sys.stdin:
    try:
        record = json.loads(line)
    except ValueError:
        continue
    payload = record.get('payload', record) or {}
    if payload.get('op') == 'r' and (payload.get('after') or {}).get('id') is not None:
        rows.add(payload['after']['id'])
print(len(rows))" 2>/dev/null || echo 0)
RESTART_CONTINUED=$(docker logs demo-connect 2>&1 | grep -c "It continues with table demodb.public.snap_restart" || true)
RESTART_END_STATE=$(task_state debezium-cockroachdb-restart)
curl -s -X DELETE http://localhost:8083/connectors/debezium-cockroachdb-restart -o /dev/null
docker exec demo-cockroachdb cockroach sql --insecure \
    -e "CANCEL JOBS (SELECT job_id FROM [SHOW CHANGEFEED JOBS] WHERE status = 'running' AND description LIKE '%topic_prefix=crdb_restart.%');" >/dev/null 2>&1 || true
docker exec -i demo-cockroachdb cockroach sql --insecure -d demodb \
    -e "DROP TABLE IF EXISTS snap_restart_signal, snap_restart;" >/dev/null 2>&1 || true
info "task state after the start: $RESTART_STATE | at the end: $RESTART_END_STATE"
info "records of the snapshot when the connector was restarted: $READS_AT_RESTART | at the end: $READS_AT_END"
info "rows with a record of the snapshot: $RESTART_ROWS_READ of $RESTART_ROWS"
info "log lines that say that the snapshot continues from the offsets: $RESTART_CONTINUED"
if [ "$RESTART_ROWS_READ" = "$RESTART_ROWS" ] && [ "${RESTART_CONTINUED:-0}" -ge 1 ] && [ "$READS_AT_END" -lt "$((RESTART_ROWS + READS_AT_RESTART))" ]; then
    success "The incremental snapshot continued after the restart and read every row"
elif [ "$RESTART_ROWS_READ" = "$RESTART_ROWS" ] && [ "${RESTART_CONTINUED:-0}" -ge 1 ]; then
    if [ "$VALUE_FIXES_SUPPORTED" = "true" ]; then
        fail "Step 21u: the snapshot continued after the restart and then read rows a second time: $READS_AT_END records for $RESTART_ROWS rows (debezium/dbz#3262)"
    fi
    warn "The snapshot continued after the restart and then read rows a second time: $READS_AT_END records for $RESTART_ROWS rows."
elif [ "$RESTART_ROWS_READ" = "$RESTART_ROWS" ] && [ "$VALUE_FIXES_SUPPORTED" = "true" ]; then
    fail "Step 21u: every row was read, and the snapshot was through before the restart took effect. Set RESTART_ROWS to a larger number."
elif [ "$RESTART_ROWS_READ" = "$RESTART_ROWS" ]; then
    warn "Connector $CONNECTOR_VERSION read every row: the snapshot was through before the restart took effect, or it started again from the first row. Set RESTART_ROWS to a larger number for this step."
elif [ "$VALUE_FIXES_SUPPORTED" = "true" ]; then
    fail "The incremental snapshot read $RESTART_ROWS_READ of $RESTART_ROWS rows across a restart, with a connector that is expected to have the fix (debezium/dbz#3262)"
else
    warn "Connector $CONNECTOR_VERSION: the incremental snapshot read $RESTART_ROWS_READ of $RESTART_ROWS rows. It does not continue after a restart of the connector (debezium/dbz#3262)."
fi

# ── Step 22: Summary ───────────────────────────────────────────────────────
header "DEMO COMPLETE"
echo ""
echo "  Architecture (multi-table changefeed):"
echo "  Source CRDB (demodb: orders + customers)"
echo "       |"
echo "       v  [Single CockroachDB enriched changefeed for ALL tables]"
echo "  Kafka (per-table intermediate topics)"
echo "       |"
echo "       v  [Debezium CockroachDB Source Connector]"
echo "  Kafka (crdb.public.orders + crdb.public.customers)"
echo "       |"
echo "       v  [Debezium JDBC Sink Connector]"
echo "  Target CRDB (targetdb: orders + customers)"
echo ""
success "Source CRDB       : localhost:26257  (UI: http://localhost:8080)"
success "Target CRDB       : localhost:26258  (UI: http://localhost:8081)"
success "Kafka             : localhost:29092"
success "Kafka Connect     : http://localhost:8083"
success "Source connector  : http://localhost:8083/connectors/debezium-cockroachdb-source/status"
success "Sink connector    : http://localhost:8083/connectors/debezium-jdbc-sink/status"
if [ "$OBSERVABILITY" = "true" ]; then
    success "Grafana           : http://localhost:3000  (admin/admin) -> dashboard 'Debezium CockroachDB'"
    success "Prometheus        : http://localhost:9090"
    success "Connector metrics : http://localhost:9404/metrics  (debezium_metrics_*)"
fi
echo ""
if [ "$OBSERVABILITY" = "true" ]; then
    info "Drive continuous change events for the dashboard:"
    echo "  ./observability/continuous-writer.sh"
    echo ""
fi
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
echo "  cd $(pwd) && docker compose $COMPOSE_FILES down -v"
