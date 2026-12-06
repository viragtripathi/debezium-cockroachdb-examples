-- Tables for steps 21q to 21s of run-demo.sh: keys that CockroachDB adds or computes, a table name that
-- Kafka does not accept as a topic name, and values at the limits of their types.
USE demodb;

DROP TABLE IF EXISTS fid_signal, fid_hash, fid_nopk, fid_computed, "Order Items", fid_values;

CREATE TABLE fid_signal (id STRING PRIMARY KEY, type STRING NOT NULL, data STRING);

-- A hash-sharded primary key: CockroachDB adds a shard column to the primary index and computes it.
CREATE TABLE fid_hash (id INT8 NOT NULL, v STRING, PRIMARY KEY (id) USING HASH);

-- No primary key: CockroachDB adds the hidden column rowid and uses it as the primary key.
CREATE TABLE fid_nopk (id INT8 NOT NULL, v STRING);

-- A stored and a virtual computed column. A changefeed emits the stored one only.
CREATE TABLE fid_computed (
    id INT8 PRIMARY KEY,
    price DECIMAL(10,2) NOT NULL,
    qty INT8 NOT NULL,
    total DECIMAL(12,2) AS (price * qty) STORED,
    label STRING AS ('item-' || id::STRING) VIRTUAL
);

-- Kafka accepts no space in a topic name.
CREATE TABLE "Order Items" (id INT8 PRIMARY KEY, v STRING);

CREATE TABLE fid_values (
    id INT8 PRIMARY KEY,
    doc JSONB,
    raw BYTES DEFAULT b'\x01\x02',
    d DATE,
    ts TIMESTAMP,
    tstz TIMESTAMPTZ,
    t TIME,
    amount DECIMAL
);

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE fid_signal, fid_hash, fid_nopk, fid_computed, "Order Items", fid_values TO demo;
GRANT CHANGEFEED ON TABLE fid_signal, fid_hash, fid_nopk, fid_computed, "Order Items", fid_values TO demo;

INSERT INTO fid_hash (id, v) VALUES (1, 'one'), (2, 'two'), (3, 'three');
INSERT INTO fid_nopk (id, v) VALUES (1, 'one'), (2, 'two'), (3, 'three');
INSERT INTO fid_computed (id, price, qty) VALUES (1, 1.50, 4);
INSERT INTO "Order Items" (id, v) VALUES (1, 'first');
INSERT INTO fid_values (id, doc, d, ts, tstz, t, amount) VALUES
    (1, '"pending"', '2026-06-08', '2026-06-08 11:01:45.883123', '2026-06-08 11:01:45.883123+02', '11:01:45.883123', 12.50),
    (2, '{"state": "open"}', 'infinity', 'infinity', 'infinity', '23:59:59.999999', 0),
    (3, '[1, "two"]', '-infinity', '-infinity', '-infinity', '24:00:00', -1);
