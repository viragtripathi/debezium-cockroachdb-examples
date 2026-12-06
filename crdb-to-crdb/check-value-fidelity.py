#!/usr/bin/env python3
"""Checks of steps 21q to 21s of run-demo.sh.

Reads the output topics of the connectors debezium-cockroachdb-fidelity and debezium-cockroachdb-names with
their record keys and prints
one line per check: "OK <step> <check>" or "MISS <step> <check>: <what the topic has>". The exit code is 0
in both cases, run-demo.sh decides what a MISS means for the connector version that it runs.
"""
import datetime
import json
import subprocess
import sys

PREFIX = "crdb_fidelity"
NAMES_PREFIX = "crdb_names"
SEPARATOR = "\t"


def consume(topic):
    """The records of a topic as (key, value) pairs of the payloads. A tombstone has the value None."""
    command = ["docker", "exec", "demo-kafka", "kafka-console-consumer", "--bootstrap-server", "localhost:9092",
               "--topic", topic, "--from-beginning", "--timeout-ms", "8000",
               "--property", "print.key=true", "--property", "key.separator=" + SEPARATOR]
    output = subprocess.run(command, capture_output=True, text=True).stdout
    records = []
    for line in output.splitlines():
        if SEPARATOR not in line:
            continue
        key_text, value_text = line.split(SEPARATOR, 1)
        try:
            key = json.loads(key_text)
            value = json.loads(value_text)
        except ValueError:
            continue
        records.append((key, value))
    return records


def payload(document):
    return document.get("payload") if isinstance(document, dict) else None


def rows(records):
    """The data change events of a topic as (key payload, value payload), without tombstones."""
    result = []
    for key, value in records:
        event = payload(value)
        if isinstance(event, dict) and event.get("op"):
            result.append((payload(key) or {}, event))
    return result


def is_incremental(event):
    return event.get("op") == "r" and (event.get("source") or {}).get("snapshot") == "incremental"


def image(event):
    return event.get("after") or event.get("before") or {}


def topics():
    command = ["docker", "exec", "demo-kafka", "kafka-topics", "--bootstrap-server", "localhost:9092", "--list"]
    return subprocess.run(command, capture_output=True, text=True).stdout.split()


class Report:
    def __init__(self):
        self.lines = []

    def check(self, step, what, passed, seen):
        if passed:
            self.lines.append(f"OK {step} {what}")
        else:
            self.lines.append(f"MISS {step} {what}: {str(seen)[:220]}")


def check_keys(report):
    step = "21q"
    hash_records = consume(f"{PREFIX}.public.fid_hash")
    hash_rows = rows(hash_records)
    key_fields = sorted({tuple(sorted((payload(key) or {}).keys())) for key, _ in hash_records})
    report.check(step, "every record of the table with the hash-sharded primary key has the record key (id)",
                 bool(hash_records) and key_fields == [("id",)], key_fields)
    value_fields = sorted({tuple(sorted(image(event).keys())) for _, event in hash_rows})
    report.check(step, "the rows of that table have the columns id and v, without the shard column",
                 value_fields == [("id", "v")], value_fields)
    # CockroachDB can deliver an event again, so the checks compare sets and accept a record that arrives twice.
    changes = sorted({(event["op"], key.get("id")) for key, event in hash_rows if event["op"] in ("u", "d")})
    report.check(step, "its update and its delete arrive with the key of the row", changes == [("d", 3), ("u", 2)], changes)
    tombstones = [payload(key) for key, value in hash_records if value is None]
    report.check(step, "the tombstone of the deleted row has the same key",
                 bool(tombstones) and all(key == {"id": 3} for key in tombstones), tombstones)
    snapshot = sorted({key.get("id") for key, event in hash_rows if is_incremental(event)})
    report.check(step, "the incremental snapshot reads the rows of the table with the hash-sharded primary key",
                 snapshot == [1, 2], snapshot)

    nopk_records = consume(f"{PREFIX}.public.fid_nopk")
    nopk_rows = rows(nopk_records)
    key_fields = sorted({tuple(sorted((payload(key) or {}).keys())) for key, _ in nopk_records})
    report.check(step, "every record of the table without a primary key has the record key (rowid)",
                 bool(nopk_records) and key_fields == [("rowid",)], key_fields)
    rowid_of = {image(event).get("id"): key.get("rowid") for key, event in nopk_rows if event["op"] in ("c", "r")}
    deleted = sorted({key.get("rowid") for key, event in nopk_rows if event["op"] == "d"}, key=str)
    report.check(step, "the delete of a row without a primary key has the key of its insert",
                 len(deleted) == 1 and deleted[0] is not None and deleted[0] == rowid_of.get(3), (deleted, rowid_of))
    snapshot = sorted({image(event).get("id") for _, event in nopk_rows if is_incremental(event)})
    report.check(step, "the incremental snapshot reads the rows of the table without a primary key", snapshot == [1, 2], snapshot)

    computed = [event for _, event in rows(consume(f"{PREFIX}.public.fid_computed"))]
    fields = sorted({tuple(sorted(image(event).keys())) for event in computed})
    report.check(step, "the stored computed column is captured and the virtual computed column is not",
                 fields == [("id", "price", "qty", "total")], fields)
    totals = [(event.get("after") or {}).get("total") for event in computed if event["op"] in ("c", "r", "u")]
    report.check(step, "the stored computed column has its values", totals[:1] == ["6.00"] and totals[-1:] == ["7.50"], totals)


def check_names(report):
    step = "21r"
    intermediate = f"{NAMES_PREFIX}.demodb.public.Order_u0020_Items"
    report.check(step, f"CockroachDB writes the events of the table \"Order Items\" to the topic {intermediate}",
                 intermediate in topics(), [name for name in topics() if "Order" in name])
    output = f"{NAMES_PREFIX}.public.Order_Items"
    values = sorted({image(event).get("v") for _, event in rows(consume(output)) if event["op"] in ("c", "r", "u")}, key=str)
    report.check(step, f"the rows of the table arrive on the topic {output}", values == ["first", "second"], values)


def micros(text):
    moment = datetime.datetime.strptime(text, "%Y-%m-%d %H:%M:%S.%f").replace(tzinfo=datetime.timezone.utc)
    return (moment - datetime.datetime(1970, 1, 1, tzinfo=datetime.timezone.utc)) // datetime.timedelta(microseconds=1)


def check_values(report):
    step = "21s"
    records = consume(f"{PREFIX}.public.fid_values")
    events = rows(records)
    changefeed = {}
    incremental = {}
    for key, event in events:
        if is_incremental(event):
            incremental[key.get("id")] = event.get("after") or {}
        elif event["op"] in ("c", "r", "u"):
            changefeed[key.get("id")] = event.get("after") or {}

    first, second, third = changefeed.get(1, {}), changefeed.get(2, {}), changefeed.get(3, {})
    report.check(step, "a JSONB string has its quotation marks (debezium/dbz#3248)", first.get("doc") == '"pending"', first.get("doc"))
    documents = []
    for row in (second, third):
        try:
            documents.append(json.loads(row.get("doc")))
        except (TypeError, ValueError):
            documents.append(row.get("doc"))
    report.check(step, "a JSONB object and a JSONB array are JSON text", documents == [{"state": "open"}, [1, "two"]], documents)

    days = (datetime.date(2026, 6, 8) - datetime.date(1970, 1, 1)).days
    expected = {"d": days, "ts": micros("2026-06-08 11:01:45.883123"), "tstz": "2026-06-08T09:01:45.883123Z",
                "t": 39705883123, "amount": "12.50"}
    seen = {name: first.get(name) for name in expected}
    report.check(step, "a row with common values has them", seen == expected, seen)

    # An infinite DATE stays null: the released JDBC sink fails at the value of the PostgreSQL connector.
    expected = {"d": None, "ts": 9223372036854775807, "tstz": "infinity", "t": 86399999999}
    seen = {name: second.get(name) for name in expected}
    report.check(step, "infinity has the values of the PostgreSQL connector, a DATE stays null (debezium/dbz#3253)", seen == expected, seen)
    expected = {"d": -2147472691, "ts": -9223372036854775808, "tstz": "-infinity", "t": 86400000000}
    seen = {name: third.get(name) for name in expected}
    report.check(step, "-infinity and 24:00:00 have the values of the PostgreSQL connector (debezium/dbz#3253)", seen == expected, seen)

    defaults = set()
    for _, value in records:
        schema = (value or {}).get("schema") or {}
        for field in schema.get("fields", []):
            if field.get("field") != "after":
                continue
            for column in field.get("fields", []):
                if column.get("field") == "raw":
                    defaults.add(column.get("default"))
    # The JSON converter writes bytes as base64: AQI= is 0x01 0x02.
    report.check(step, "the default of the BYTES column in the schema is its two bytes (debezium/dbz#3249)", defaults == {"AQI="}, sorted(map(str, defaults)))

    same = sorted(row for row in (1, 2, 3) if row in incremental and incremental[row] == changefeed.get(row))
    differences = {row: {name: (incremental[row].get(name), changefeed.get(row, {}).get(name))
                         for name in incremental[row] if incremental[row].get(name) != changefeed.get(row, {}).get(name)}
                   for row in incremental if row in (1, 2, 3) and incremental[row] != changefeed.get(row)}
    report.check(step, "the incremental snapshot reads every row with the values of its change event (debezium/dbz#3243)",
                 same == [1, 2, 3], differences if differences else sorted(incremental))

    long_amount = changefeed.get(4, {}).get("amount")
    report.check(step, "a DECIMAL of 1,100 digits arrives with every digit (debezium/dbz#3250)", long_amount == "1" + "2" * 1099,
                 "no event for the row" if long_amount is None else f"{len(str(long_amount))} characters: {str(long_amount)[:40]}")


def main():
    report = Report()
    for step, check in (("21q", check_keys), ("21r", check_names), ("21s", check_values)):
        try:
            check(report)
        except Exception as error:  # A record of an unexpected form is a finding of the step, not a crash.
            report.lines.append(f"MISS {step} the check could not be evaluated: {error!r}")
    print("\n".join(report.lines))


if __name__ == "__main__":
    sys.exit(main())
