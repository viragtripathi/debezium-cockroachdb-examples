# CockroachDB to CockroachDB Replication

End-to-end example of **CockroachDB-to-CockroachDB replication** via Kafka Connect, using the
[Debezium CockroachDB source connector](https://github.com/debezium/debezium-connector-cockroachdb)
and the [Debezium JDBC sink connector](https://debezium.io/documentation/reference/stable/connectors/jdbc.html).

## Architecture

![img.png](architecture.png)

All DML operations (INSERT, UPDATE, DELETE) on the source are captured and replicated
to the target with full before/after images and Debezium envelope metadata.

## Prerequisites

- Docker and Docker Compose (or Podman)

**To build from source (optional):**
- JDK 21+
- Maven 3.9.8+
- The connector source at `../../debezium-connector-cockroachdb`

## Quick Start

By default, the script downloads the released connector plugin from Maven Central -- no build required:

```bash
./run-demo.sh
```

To build from source instead:
```bash
BUILD_FROM_SOURCE=true ./run-demo.sh
```

Override component versions via environment variables:
```bash
CONNECTOR_VERSION=3.8.0.Final COCKROACHDB_VERSION=v25.4.22 DEBEZIUM_VERSION=3.8.0.Final ./run-demo.sh
```

| Variable              | Default       | Description                                                  |
|-----------------------|---------------|--------------------------------------------------------------|
| `CONNECTOR_VERSION`   | `3.8.0.Final` | Connector plugin version to download from Maven Central     |
| `COCKROACHDB_VERSION` | `v25.4.22`    | CockroachDB image tag                                        |
| `DEBEZIUM_VERSION`    | `3.8.0.Final` | Debezium Connect image tag                                   |
| `CONFLUENT_VERSION`   | `7.4.0`       | Confluent Platform (Kafka/ZK) image tag                      |
| `BUILD_FROM_SOURCE`   | `false`       | Build connector from local source instead of downloading     |
| `SKIP_BUILD`          | `false`       | Skip download/build, use existing jars in `connect-plugins/` |
| `OBSERVABILITY`       | `false`       | Also start the Prometheus + Grafana metrics overlay (`observability/`) |
| `WORKLOAD`            | (unset)       | `bank` adds a realistic-traffic phase using `cockroach workload bank` |
| `OLD_PATCH_VERSION`   | (unset)       | Step 21p starts one more CockroachDB node of this version, for example `v25.4.21` |
| `VALUE_FIXES_SUPPORTED` | from the connector version | `true` makes a missed check of steps 21q to 21u fail the demo; otherwise it is reported |
| `SOURCE_TIME_SUPPORTED` | from the connector version | `true` makes a missed check of step 20c2 fail the demo; otherwise it is reported |
| `RESOLVED_TS_SUPPORTED` | from the connector version | `true` makes a missed check of step 20c3 fail the demo; otherwise it is reported |
| `TXN_METADATA_REFUSED` | from the connector version | `true` makes a missed check of `provide.transaction.metadata` in step 21l fail the demo; otherwise it is reported |
| `WORKLOAD_DURATION`   | `30s`         | How long the bank workload runs                              |
| `WORKLOAD_MAX_RATE`   | `50`          | Cap on bank workload operations per second                   |

The script is fully automated and runs through 22 steps:

1. **Obtain** the connector plugin (download from Maven Central, build from source, or use existing); `connect-plugins/.origin` records which one, so a later run with a different mode or version fetches again instead of reusing it
2. **Extract** the plugin into `connect-plugins/`
3. **Start** Docker Compose (source CRDB, target CRDB, Zookeeper, Kafka, Kafka Connect)
4. **Wait** for source CockroachDB (port 26257)
5. **Wait** for target CockroachDB (port 26258)
6. **Setup source database**: create `demodb`, `public.orders` + `public.customers` + `inventory.warehouse_items` tables (multi-schema), enable rangefeed, grant permissions
7. **Setup target database**: create `targetdb` (tables auto-created by sink connector)
8. **Wait** for Kafka Connect REST API (port 8083)
9. **Verify** both connector plugins are discovered (source + sink)
10. **Deploy** the Debezium CockroachDB source connector
11. **Insert** 3 rows into source (after changefeed creation so they are captured)
12. **Deploy** the Debezium JDBC sink connector (writes to target CRDB)
13. **Run DML** operations: 2 UPDATEs, 1 DELETE, 1 customer UPDATE, 1 customer INSERT
14. **Schema evolution demo**: `ALTER TABLE ADD COLUMN priority` -- detected without restart
15. **Incremental snapshot demo**: signal-based re-snapshot of orders table -- no restart. The step counts the `op=r` records that are not initial-scan rows and reports how many of them carry `source.snapshot=incremental`
16. **Show source connector debug logs** (changefeed processing, schema detection)
17. **Show JDBC sink connector debug logs** (CREATE TABLE, flushing records, tombstones)
18. **Error check** (verify zero connector errors)
19. **List Kafka topics**
20. **Display Debezium change events** from the output topic (op=c, op=u, op=d)
20b. **Multi-schema regression check** ([debezium/dbz#1973](https://github.com/debezium/dbz/issues/1973)): verify events from `inventory.warehouse_items` appear on `crdb.inventory.warehouse_items`
20c. **Per-row commit timestamp check** ([debezium/dbz#2919](https://github.com/debezium/dbz/issues/2919)): every changefeed event carries its row's MVCC timestamp in `source.ts_hlc`, and incremental-snapshot reads carry none
20c2. **Time of the change in `source.ts_ms`** ([debezium/dbz#2925](https://github.com/debezium/dbz/issues/2925)): `source.ts_ms`, `ts_us` and `ts_ns` of a create, update or delete are the time at which CockroachDB committed the change, the same instant as `source.ts_hlc`; a build without the change puts the time of the last resolved timestamp there
20c3. **Resolved timestamp in `source.resolved_ts`** ([debezium/dbz#3270](https://github.com/debezium/dbz/issues/3270)): a change carries the latest resolved timestamp that the connector had received for every captured table, and that timestamp is before the time of the change; a build without the change leaves the field empty
20d. **One-time copy with `snapshot.mode=initial_only`** ([debezium/dbz#2966](https://github.com/debezium/dbz/issues/2966)): a second connector emits each current order once as a snapshot read and stops; a restart does not scan again
21. **Verify data in target CRDB** and compare source vs target row counts
21e. **Changefeed redelivery check** ([debezium/dbz#2927](https://github.com/debezium/dbz/issues/2927)): the step inserts an order and pauses and resumes the changefeed job, which makes CockroachDB write the insert to the changefeed topic a second time; the connector must emit it once
21f. **Permanent SQL error check** ([debezium/dbz#3153](https://github.com/debezium/dbz/issues/3153)): a third connector connects as a user without the `CHANGEFEED` privilege; its task must fail with CockroachDB's error instead of retrying while it reports `RUNNING`
21g. **Quoted changefeed option check** ([debezium/dbz#3154](https://github.com/debezium/dbz/issues/3154)): a fourth connector sets `cockroachdb.changefeed.sink.options` to `min_checkpoint_frequency = '5s'`; the option must reach its changefeed job; it also sets `cockroachdb.changefeed.option.protect_data_from_gc_on_pause`, one property for one option, which must reach the job on a connector that has these properties
21h. **Added table check** ([debezium/dbz#3158](https://github.com/debezium/dbz/issues/3158)): the step creates the table `shipments`, grants the `CHANGEFEED` privilege on it to the demo user, adds it to `table.include.list`, and lets the connector restart; the table must get a changefeed of its own, and its inserts must arrive
21i. **Canceled changefeed check** ([debezium/dbz#3162](https://github.com/debezium/dbz/issues/3162)): the step cancels the changefeed job of `shipments`; the task must fail and name the job, and after a restart of the task a new changefeed must cover the table
21j. **Unknown changefeed option check** ([debezium/dbz#3163](https://github.com/debezium/dbz/issues/3163)): another connector sets `cockroachdb.changefeed.sink.options` to an option that does not exist; its task must fail with CockroachDB's error instead of retrying while it reports `RUNNING`
21k. **Sinkless source block check** ([debezium/dbz#3160](https://github.com/debezium/dbz/issues/3160)): the step creates a sinkless connector whose `cockroachdb.changefeed.enriched.properties` leaves out `source`; Kafka Connect must refuse it with the reason, or, with a connector that does not validate its configuration, its task must fail when it starts and the Connect log must name the reason
21l. **Configuration validation check** ([debezium/dbz#3165](https://github.com/debezium/dbz/issues/3165)): the step asks Kafka Connect to validate the source connector configuration with an invalid sink type, with a port that has no listener, and with a database that does not exist; each must come back with an error on the property, and the unchanged configuration must come back without one. With a connector that has the `cockroachdb.changefeed.option.<name>` properties, the step also validates a property for the reserved option `cursor` ([debezium/dbz#3241](https://github.com/debezium/dbz/issues/3241)): the validation must name the property, and Kafka Connect must refuse to create a connector with it. The step also validates `provide.transaction.metadata=true` ([debezium/dbz#3269](https://github.com/debezium/dbz/issues/3269)): the validation must say that the connector cannot provide transaction metadata; a build without the change accepts the property, and its task then fails at the first event
21m. **Missing sink URI check** ([debezium/dbz#3167](https://github.com/debezium/dbz/issues/3167)): the step creates a connector in `kafka` mode without `cockroachdb.changefeed.sink.uri`, which has to create its changefeed; its task must fail and name the property
21n. **Changefeed option check** ([debezium/dbz#3181](https://github.com/debezium/dbz/issues/3181)): the step creates a connector whose `cockroachdb.changefeed.sink.options` contain `split_column_families`; the connector must leave the option out, so that its changefeed runs without it
21o. **Column family check** ([debezium/dbz#3182](https://github.com/debezium/dbz/issues/3182)): the step creates a table with two column families and a connector for it; its task must fail and say that the connector cannot capture a table with more than one column family
21p. **Old patch release check** ([debezium/dbz#3240](https://github.com/debezium/dbz/issues/3240)): with `OLD_PATCH_VERSION` set, for example `OLD_PATCH_VERSION=v25.4.21`, the step starts one more CockroachDB node of that version and a connector for it. Since version 42.7.15 the PostgreSQL JDBC driver looks a table up by name with `OPERATOR(pg_catalog.~~)`, which CockroachDB accepts from v24.3.38, v25.2.30, v25.4.22, v26.2.13, v26.3.7 and v26.4.2 on; on an older patch release the task must fail and say that CockroachDB has to be upgraded. A connector whose driver is older runs on that node. Without `OLD_PATCH_VERSION` the step is skipped
21q. **Key check** ([debezium/dbz#3244](https://github.com/debezium/dbz/issues/3244), [debezium/dbz#3246](https://github.com/debezium/dbz/issues/3246)): the step creates a table with a hash-sharded primary key, a table without a primary key and a table with a stored and a virtual computed column, and a connector for them (`demo-value-fidelity.sql`, `check-value-fidelity.py`). Every event of a row must have the same record key: the declared primary key without the shard column, and `rowid` for the table without a primary key. The stored computed column must be captured, the virtual one not, and an incremental snapshot must read the rows of these tables
21r. **Topic name check** ([debezium/dbz#3247](https://github.com/debezium/dbz/issues/3247)): the table `"Order Items"` has a space in its name, which Kafka does not accept in a topic name. CockroachDB writes its events to the intermediate topic `crdb_names.demodb.public.Order_u0020_Items`, and the rows must arrive on `crdb_names.public.Order_Items`
21s. **Value check** ([debezium/dbz#3243](https://github.com/debezium/dbz/issues/3243), [debezium/dbz#3248](https://github.com/debezium/dbz/issues/3248), [debezium/dbz#3249](https://github.com/debezium/dbz/issues/3249), [debezium/dbz#3250](https://github.com/debezium/dbz/issues/3250), [debezium/dbz#3253](https://github.com/debezium/dbz/issues/3253)): a JSONB string must keep its quotation marks, `infinity`, `-infinity` and `24:00:00` must have the values of the PostgreSQL connector (a `DATE` that is `infinity` stays `null`, because the Debezium JDBC sink cannot write the value of the PostgreSQL connector), the default of a `BYTES` column must be its bytes, a `DECIMAL` of 1,100 digits must arrive with every digit, and an incremental snapshot must read every row with the values of its change event. With a connector that lacks these fixes the steps 21q to 21u report what they see; `VALUE_FIXES_SUPPORTED=true` makes a missed check fail the demo
21t. **Target check after the incremental snapshot** ([debezium/dbz#3243](https://github.com/debezium/dbz/issues/3243)): the sink has applied the records of the incremental snapshot of step 15 to the target, so the date and time columns of `orders` must be the same in source and target. A connector without the fix emits no value for a `TIMESTAMP` or `TIMESTAMPTZ` column in a snapshot record, and the sink sets these columns of the target to `NULL`
21u. **Restart check** ([debezium/dbz#3262](https://github.com/debezium/dbz/issues/3262)): the step starts an incremental snapshot of a table with 4,000 rows and restarts the connector while the snapshot runs. The connector keeps the progress of the snapshot in its offsets, so the snapshot must continue after the restart and read every row
22. **Print summary** with all service URLs and interactive commands

## What the Demo Proves

| Capability            | Status                                                                     |
|-----------------------|----------------------------------------------------------------------------|
| INSERT replication    | Rows inserted in source appear in target                                   |
| UPDATE replication    | Column changes (amount, status) propagated to target                       |
| DELETE replication    | Deleted rows removed from target via tombstone events                      |
| Multi-schema capture  | Tables from non-`public` schemas (e.g. `inventory.warehouse_items`) flow through with their schema name in the topic ([debezium/dbz#1973](https://github.com/debezium/dbz/issues/1973)) |
| Schema evolution      | `ALTER TABLE ADD COLUMN` detected automatically without restart            |
| Incremental snapshots | Signal-based re-snapshot of existing data without stopping the connector   |
| Schema auto-creation  | Target table created automatically by JDBC sink (`schema.evolution=basic`) |
| Upsert mode           | Idempotent writes using `INSERT ... ON CONFLICT ... DO UPDATE`             |
| Heartbeat support     | Resolved timestamps advance offsets and emit heartbeat records             |
| Restart resume        | A source connector restart resumes from its persisted position without replaying the backlog |
| Group offset mirror   | With `cockroachdb.changefeed.kafka.consumer.offset.commit.enabled=true` the connector mirrors its consumed positions to its Kafka consumer group, so `kafka-consumer-groups` and lag dashboards reflect its progress ([debezium/dbz#2472](https://github.com/debezium/dbz/issues/2472)) |
| Per-row commit time   | With `cockroachdb.changefeed.include.mvcc.timestamp=true` every event carries the row's MVCC commit timestamp in `source.ts_hlc`, including initial-scan rows (their real write time, not the scan time), while reads produced by an incremental snapshot carry none ([debezium/dbz#2944](https://github.com/debezium/dbz/issues/2944)); the demo checks a seeded row against `crdb_internal_mvcc_timestamp` and the snapshot reads for an absent `ts_hlc` ([debezium/dbz#2919](https://github.com/debezium/dbz/issues/2919)) |
| One-time copy         | `initial-only-source-config.json` registers a second connector with `snapshot.mode=initial_only`: each current order arrives once as a snapshot read, the last one is marked `source.snapshot=last`, the changefeed job ends, and a restart neither scans again nor creates another changefeed ([debezium/dbz#2966](https://github.com/debezium/dbz/issues/2966)) |
| Redelivered events    | CockroachDB delivers changefeed events at least once. After `PAUSE JOB` and `RESUME JOB` the changefeed writes again what it wrote since its last checkpoint, and the connector emits such a copy only once ([debezium/dbz#2927](https://github.com/debezium/dbz/issues/2927)) |
| Permanent SQL errors  | `no-privilege-source-config.json` registers a connector whose user lacks the `CHANGEFEED` privilege: the task fails with CockroachDB's error message, because no retry can fix a missing privilege ([debezium/dbz#3153](https://github.com/debezium/dbz/issues/3153)) |
| Quoted changefeed options | `sink-options-source-config.json` passes `min_checkpoint_frequency = '5s'` through `cockroachdb.changefeed.sink.options`. CockroachDB sends resolved timestamps no more often than that option allows (30 seconds by default), whatever `cockroachdb.changefeed.resolved.interval` says ([debezium/dbz#3154](https://github.com/debezium/dbz/issues/3154)) |
| Added tables          | A table that is added to `table.include.list` gets a changefeed of its own when the connector restarts, while the changefeeds of the other tables keep running. The demo user is not an admin: the privilege is granted before the table is added ([debezium/dbz#3158](https://github.com/debezium/dbz/issues/3158)) |
| Stopped changefeed jobs | CockroachDB reports the end of a changefeed job only in its job table. The connector reads the status of its jobs every 30 seconds and fails the task when one has ended. A restart of the task creates a new changefeed ([debezium/dbz#3162](https://github.com/debezium/dbz/issues/3162)) |
| Debug logging         | Full event pipeline visible in connector logs                              |
| Data types            | UUID, STRING, DECIMAL, BOOLEAN, JSONB, BYTES, TIMESTAMPTZ, arrays          |

## Realistic Traffic (`WORKLOAD=bank`)

The scripted DML above is deterministic on purpose: it makes the assertions exact and turns the
demo into a regression tripwire. For traffic that looks more like a real application, run:

```bash
WORKLOAD=bank ./run-demo.sh
```

After the core demo, the script initializes the built-in
[`cockroach workload bank`](https://www.cockroachlabs.com/docs/stable/cockroach-workload#bank-workload)
workload (1000 accounts in `bank.public.bank`), deploys a second source and sink connector pair
for that database, and runs concurrent balance transfers for `WORKLOAD_DURATION` at up to
`WORKLOAD_MAX_RATE` operations per second.

The verification uses the workload's own invariant: bank only moves money between accounts, so
once the pipeline drains, both the row count and `sum(balance)` must match exactly between
source and target. Because the total is the same before and after any transfer, the script also
compares a hash over the balance of every account. A mismatch in any of the three means an event
was lost, duplicated in a non-idempotent way, applied with wrong values, or applied out of order.

Before that check the script pauses and resumes the changefeed job of the bank connector.
CockroachDB then writes the events since the last checkpoint of the changefeed to the topic a
second time ([debezium/dbz#2927](https://github.com/debezium/dbz/issues/2927)). An account that
changed more than once is delivered again with all of those changes, in their order, so the
target must still end on the latest balance of every account. A higher `WORKLOAD_MAX_RATE`
puts more changes of the same accounts into that interval.

## Services

| Service                  | Port  | URL                                          |
|--------------------------|-------|----------------------------------------------|
| Source CockroachDB (SQL) | 26257 | `postgresql://root@localhost:26257/demodb`   |
| Source CockroachDB (UI)  | 8080  | http://localhost:8080                        |
| Target CockroachDB (SQL) | 26258 | `postgresql://root@localhost:26258/targetdb` |
| Target CockroachDB (UI)  | 8081  | http://localhost:8081                        |
| Kafka (external)         | 29092 | `localhost:29092`                            |
| Kafka Connect REST API   | 8083  | http://localhost:8083                        |

## Connector Configurations

### Source Connector (`connector-config.json`)

| Property                              | Value                                                   | Description                                                |
|---------------------------------------|---------------------------------------------------------|------------------------------------------------------------|
| `connector.class`                     | `CockroachDBConnector`                                  | Debezium CockroachDB source connector                      |
| `topic.prefix`                        | `crdb`                                                  | Prefix for output Kafka topics                             |
| `table.include.list`                  | `public.orders,public.customers,public.debezium_signal,inventory.warehouse_items` | Tables to capture (schema.table format). Includes a non-`public` schema to exercise [debezium/dbz#1973](https://github.com/debezium/dbz/issues/1973) |
| `signal.data.collection`              | `demodb.public.debezium_signal`                         | Signaling table for incremental snapshots                  |
| `cockroachdb.changefeed.max.tables.per.changefeed` | `2`                                        | Split the 4 captured tables across 2 changefeeds to avoid per-table coupling ([debezium/dbz#2014](https://github.com/debezium/dbz/issues/2014)). `0` would put them all in one changefeed |
| `cockroachdb.changefeed.include.diff` | `true`                                                  | Include before-image for updates                           |
| `cockroachdb.changefeed.include.mvcc.timestamp` | `true`                                   | Emit each row's MVCC commit timestamp as `source.ts_hlc` ([debezium/dbz#2919](https://github.com/debezium/dbz/issues/2919)); ships in releases after 3.7.0.Final, older builds ignore it and the demo's Step 20c reports instead of asserting |
| `cockroachdb.changefeed.cursor`       | `now`                                                   | Start from current time (no historical backfill)           |
| `heartbeat.interval.ms`               | `10000`                                                 | Emit heartbeat records every 10s using resolved timestamps |
| `cockroachdb.changefeed.sink.type`    | `kafka`                                                 | Changefeed sinks to Kafka                                  |
| `cockroachdb.changefeed.sink.uri`     | `kafka://kafka:9092`                                    | Internal Kafka bootstrap server                            |
| `cockroachdb.changefeed.kafka.consumer.group.prefix` | `debezium-cockroachdb-source`            | Distinct consumer group per connector; the default is one shared static group, so multiple connectors on the same intermediate Kafka would rebalance each other |
| `cockroachdb.changefeed.kafka.consumer.offset.commit.enabled` | `true`                          | Mirror consumed positions to the consumer group so external lag tooling works ([debezium/dbz#2472](https://github.com/debezium/dbz/issues/2472)); restart positions always come from the Debezium offsets. Requires connector 3.7.0.Final or newer (3.7.0.Alpha2 and older ignore the property, and on those builds the demo's Step 19b reports instead of asserting) |

### Sink Connector (`sink-connector-config.json`)

| Property                 | Value                                                 | Description                                           |
|--------------------------|-------------------------------------------------------|-------------------------------------------------------|
| `connector.class`        | `JdbcSinkConnector`                                   | Debezium JDBC sink connector                          |
| `topics`                 | `crdb.public.orders`                                  | Consumes from the source connector's output topic     |
| `connection.url`         | `jdbc:postgresql://cockroachdb-target:26257/targetdb` | Target CockroachDB JDBC URL                           |
| `insert.mode`            | `upsert`                                              | Idempotent writes (INSERT or UPDATE)                  |
| `delete.enabled`         | `true`                                                | Propagate DELETE events to target                     |
| `primary.key.mode`       | `record_key`                                          | Use the Kafka record key as the primary key           |
| `schema.evolution`       | `basic`                                               | Auto-create and alter target tables                   |
| `collection.name.format` | `orders_replica`                                      | Target table name                                     |

No `hibernate.dialect` pin: the staged 3.7 sink resolves the CockroachDB dialect from the
connection URL automatically. The bank sink (`bank-sink-config.json`, deployed with
`WORKLOAD=bank`) additionally enables set-based `UNNEST` batch writes; see
[Set-based UNNEST batch writes](#set-based-unnest-batch-writes-debeziumdbz2355).

## Topic Naming and Changefeed Grouping

**Intermediate topic names.** The connector names the CockroachDB-to-Kafka topics
`<prefix><database>.<schema>.<table>`, where `<prefix>` is
`cockroachdb.changefeed.sink.topic.prefix` used *verbatim* (or `<topic.prefix>.` when
the sink topic prefix is not set, which is the case in this demo, giving `crdb.`). The
prefix is used as-is, so include your own separator if you want one: `crdb.` yields
`crdb.demodb.public.orders`, while `env-prod-` would yield `env-prod-demodb.public.orders`.
Do not put `topic_name` or `topic_prefix` in `cockroachdb.changefeed.sink.uri`; the
connector manages topic naming and rejects those at startup.

**Changefeed grouping.** By default the connector puts all captured tables in a single
changefeed. This demo sets `cockroachdb.changefeed.max.tables.per.changefeed=2`, so its 4
tables are split across 2 changefeeds (see STEP 11b, which checks
`SHOW CHANGEFEED JOBS` returns 2 running jobs). Splitting avoids the performance coupling
CockroachDB warns about when one changefeed watches very many tables. Set it to `0` to keep
everything in one changefeed.

## Reusing an Existing Changefeed

By default the source connector creates and manages its own CockroachDB changefeed.
Before it creates one, it checks whether a running changefeed already covers the
configured tables. If a match is found, the connector skips creation and consumes
the existing changefeed instead. This makes connector restarts idempotent, avoids
duplicate changefeed jobs on the cluster, and lets you pre-provision a changefeed
that the connector then attaches to.

A changefeed is treated as a match only when its `SHOW CHANGEFEED JOBS` description
contains both:

- the fully-qualified name of each configured table, and
- `topic_prefix=<prefix>.`, where `<prefix>` is `cockroachdb.changefeed.sink.topic.prefix`
  (or `topic.prefix` when the sink topic prefix is not set, which is `crdb` in this demo).

For the connector to consume it correctly, the changefeed must publish to the same
topic names the connector subscribes to (`<prefix>.<database>.<schema>.<table>`).
To get that layout and the event structure the connector expects, create the
changefeed with options that match the connector configuration. The equivalent of
what this demo's connector creates for `public.orders` is:

```sql
CREATE CHANGEFEED FOR TABLE public.orders
  INTO 'kafka://kafka:9092?topic_prefix=crdb.'
  WITH full_table_name,
       format = 'json',
       envelope = 'enriched',
       enriched_properties = 'source',
       diff,
       updated,
       resolved = '10s';
```

This produces the topic `crdb.demodb.public.orders`, which is exactly what the
connector subscribes to, so the connector detects the running job and skips
creating its own. A changefeed created with a different `topic_prefix` or without
`full_table_name` is not recognized as a match, and the connector creates its own.
If a running changefeed does match the topic prefix and tables but uses an
envelope other than `enriched`, the connector cannot consume it and fails to
start with an error asking you to recreate it with `envelope='enriched'`. The
`enriched_properties` value does not affect reuse: the connector reads the base
enriched fields (`op`, `ts_ns`, `after`, and `before` when `diff` is set), so
`source` alone is sufficient.

For most setups, letting the connector own the changefeed is simpler. Reuse an
existing changefeed only when you have a specific reason, such as preserving an
existing cursor position or a custom partitioning scheme.

## Manual Interaction

### Interactive SQL on Source

```bash
docker exec -it demo-cockroachdb cockroach sql --insecure -d demodb
```

Try inserting, updating, or deleting rows -- changes replicate to the target in seconds:

```sql
INSERT INTO orders (order_number, customer_name, email, amount, status)
VALUES ('ORD-MANUAL-001', 'Manual Test', 'test@example.com', 42.00, 'new');
```

### Interactive SQL on Target

```bash
docker exec -it demo-cockroachdb-target cockroach sql --insecure -d targetdb
```

Verify replicated data:

```sql
SELECT order_number, customer_name, amount, status FROM orders_replica ORDER BY order_number;
```

### Watch Events in Real-Time

```bash
docker exec demo-kafka kafka-console-consumer \
  --bootstrap-server localhost:9092 \
  --topic crdb.public.orders
```

### View Debug Logs

Source connector (changefeed processing):
```bash
docker compose logs -f connect 2>&1 | grep -E 'DEBUG|INFO' | grep -i cockroachdb
```

JDBC sink connector (writes to target):
```bash
docker compose logs -f connect 2>&1 | grep -E 'DEBUG|INFO' | grep -i jdbc
```

### Check Connector Status

```bash
# Source connector
curl -s http://localhost:8083/connectors/debezium-cockroachdb-source/status | python3 -m json.tool

# Sink connector
curl -s http://localhost:8083/connectors/debezium-jdbc-sink/status | python3 -m json.tool
```

## Source Database Schema

The `demodb.orders` table uses a variety of CockroachDB data types:

```sql
CREATE TABLE orders (
    id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    order_number    STRING UNIQUE NOT NULL,
    customer_name   STRING NOT NULL,
    email           STRING,
    amount          DECIMAL(12,2) NOT NULL CHECK (amount >= 0),
    currency        STRING DEFAULT 'USD',
    status          STRING NOT NULL DEFAULT 'pending',
    items           JSONB,
    tags            STRING[],
    shipping_weight_kg DECIMAL(8,2),
    is_express      BOOLEAN DEFAULT false,
    notes           TEXT,
    created_at      TIMESTAMPTZ DEFAULT current_timestamp(),
    updated_at      TIMESTAMPTZ DEFAULT current_timestamp()
);
```

## Files

| File                            | Description                                                                |
|---------------------------------|----------------------------------------------------------------------------|
| `run-demo.sh`                   | Fully automated demo script (build, deploy, verify)                        |
| `docker-compose.yml`            | 5-service stack: Zookeeper, Kafka, source CRDB, target CRDB, Kafka Connect |
| `connector-config.json`         | Debezium CockroachDB source connector configuration                        |
| `sink-connector-config.json`    | Debezium JDBC sink connector configuration                                 |
| `setup-cockroachdb.sql`         | Source DB setup: database, `public.orders` + `public.customers` + `inventory.warehouse_items` (multi-schema), permissions, sample data |
| `setup-target-cockroachdb.sql`  | Target DB setup: database creation                                         |
| `demo-operations.sql`           | DML operations (UPDATE, DELETE) run during the demo                        |
| `demo-schema-evolution.sql`     | Schema evolution demo: ALTER TABLE ADD COLUMN without restart              |
| `demo-incremental-snapshot.sql` | Incremental snapshot demo: signal-based re-snapshot via signaling table    |
| `observability/`                | Prometheus + Grafana metrics overlay (see `observability/README.md`)       |

## Observability (Prometheus + Grafana)

The `observability/` overlay exposes the connector's JMX metrics through the Prometheus JMX exporter
java agent, scrapes them with Prometheus, and visualizes them in Grafana. Start it together with the
demo:

```bash
OBSERVABILITY=true ./run-demo.sh
```

- Grafana: http://localhost:3000 (admin / admin) -> dashboard "Debezium CockroachDB"
- Prometheus: http://localhost:9090
- Connector metrics: http://localhost:9404/metrics (`debezium_metrics_*`)

The dashboard shows a Connectors table (name, version, type, status), a live data-flow view
(records/sec at each hop: CRDB -> connector -> Kafka -> JDBC sink -> CRDB target), snapshot state,
lag, throughput, and create/update/delete counts. To drive sustained traffic, run
`./observability/continuous-writer.sh`. See `observability/README.md` for details.

## Known Limitations

- **CockroachDB insecure mode**: The demo uses `--insecure` for simplicity. For production, use SSL certificates.
- **JDBC sink version**: the demo stages the JDBC sink plugin (`connect-plugins-jdbc/`,
  mounted over the bundled one) so its version can be pinned independently of the Connect
  image; both default to the same release. The 3.7 sink resolves the CockroachDB dialect
  automatically, generates `INSERT ... ON CONFLICT ... DO UPDATE` upserts, and retries
  serialization conflicts (SQL states 40001/40P01) in place. On a 3.6 sink, set
  `hibernate.dialect=org.hibernate.dialect.PostgreSQLDialect`.
- The option must be paired with `use.reduction.buffer=true`. Without it, a batch that carries
  more than one event for the same primary key (routine under concurrent updates) makes the
  combined statement fail with `UPSERT or INSERT...ON CONFLICT command cannot affect row a
  second time` and the task stops
  ([debezium/dbz#2356](https://github.com/debezium/dbz/issues/2356)). The reduction buffer keeps
  only the most recent event per key per buffer, which guarantees unique keys per statement.
- Batches containing BYTES fields cannot be bound as SQL arrays by the PostgreSQL driver. On
  sinks before 3.7.0 this killed the task
  ([debezium/dbz#2357](https://github.com/debezium/dbz/issues/2357)); from 3.7.0 such
  batches fall back to the per-row path automatically, so tables like `orders` (which carries
  the `doc_hash` BYTES column) replicate correctly but without the UNNEST speedup, while tables
  without binary columns get the fast path.

## Multi-topic fan-in: one sink, many tables

`routing-sink-config.json` shows how a single JDBC sink consumes many topics
(the pattern a per-topic connector approach does not scale to):

- `topics.regex` selects the topics: `"crdb\\.public\\.(orders|customers)"`.
- `RegexRouter` strips the topic prefix so each topic maps to its own target table:
  `crdb.public.orders` becomes `public_orders`. The sink's table name comes from
  `collection.name.format`, which defaults to `${topic}` after transforms run.

The demo asserts that `public_orders` and `public_customers` in the target match the
source row counts (step 21b2), alongside the primary sink's `crdb_public_*` tables, so
the same events land twice through two differently-routed sinks.

From the release containing [debezium/dbz#2432](https://github.com/debezium/dbz/issues/2432),
the source block carries `schema` and `table`, and the transform-free form works too:

```json
"topics.regex": "crdb\\.public\\.(orders|customers)",
"collection.name.format": "${source.schema}_${source.table}"
```

A dotted format such as `${source.schema}.${source.table}` writes into a schema-qualified
table instead; the sink auto-creates tables but not schemas, so create the target schema
first in that case.

## Cleanup

```bash
docker compose down -v
rm -rf connect-plugins connect-plugins-jdbc
```
