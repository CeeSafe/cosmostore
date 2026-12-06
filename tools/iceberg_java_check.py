#!/usr/bin/env python3
"""Iceberg Java's v3 table compacted here (ADR-0122 slice 6).

Iceberg Java (tools/iceberg_java, V3Check) upgrades a v2 table to v3 (its next row id from 0), then makes a v3 table
through the REST catalog, appends three files and commits
a deletion vector of the first file's positions 0 and 1, written by its own `BaseDVFileWriter`. Compaction then
merges the table. After it:
- the merged file holds each live row with the `_row_id` it had before (its file's first row id plus its position);
- Iceberg Java reads the same rows, with no delete left;
- the table is still v3, its snapshot a replace with a first row id, and its next row id advanced.
A table its engine encrypts as Iceberg Java 1.10 does (ADR-0169) is compacted too: its files read with the keys in its
entries, the merged file and manifests written encrypted, and Java reads the same rows and row ids back.
With ENCRYPTED=1 the table bucket is sealed under the KMS key `orders` (ADR-0126 §5): every phase then runs on an
encrypted table, and at the end every file of its warehouse (Java's, PyIceberg's, the catalog's and compaction's) is
sealed under that key in the store.

usage: tools/iceberg_java_check.py ENDPOINT DAY_SECONDS CLASSPATH   against `serve --tables-day-seconds DAY_SECONDS`,
       with AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY set (needs a JDK, pyiceberg, pyarrow and boto3)
"""
import io
import os
import subprocess
import sys
import time

import boto3
import pyarrow.parquet as pq
from botocore.config import Config
from pyiceberg.catalog import load_catalog

endpoint, day, classpath = sys.argv[1], float(sys.argv[2]), sys.argv[3]
failed = False


def check(name, got, want):
    global failed
    if got == want:
        print("ok   " + name)
    else:
        failed = True
        print("FAIL %s: expected [%s], got [%s]" % (name, want, got))


region = "us-east-1"
cfg = Config(retries={"max_attempts": 1})
tables = boto3.client("s3tables", endpoint_url=endpoint, region_name=region, config=cfg)
s3 = boto3.client("s3", endpoint_url=endpoint, region_name=region, config=cfg)
encrypted = os.environ.get("ENCRYPTED") == "1"
KMS_KEY = "arn:aws:kms:us-east-1:000000000000:key/orders"
if encrypted:
    arn = tables.create_table_bucket(name="java-check", encryptionConfiguration={"sseAlgorithm": "aws:kms",
                                                                               "kmsKeyArn": KMS_KEY})["arn"]
else:
    arn = tables.create_table_bucket(name="java-check")["arn"]


def java(phase, bucket=None):
    if os.environ.get("CALL_TRACES") and phase == "calls":
        trace = subprocess.run(["java", "--enable-native-access=ALL-UNNAMED", "-cp", classpath, "V3Check", endpoint, arn,
                                "calls"], capture_output=True, text=True, timeout=300)
        print("\n".join(l for l in trace.stderr.splitlines() if not l.startswith("WARNING"))[:6000])
    run = subprocess.run(["java", "--enable-native-access=ALL-UNNAMED", "-cp", classpath, "V3Check", endpoint,
                          bucket or arn, phase], capture_output=True, text=True, timeout=300)
    if run.returncode != 0:
        print(run.stdout[-3000:])
        print(run.stderr[-3000:])
        check("Iceberg Java's %s" % phase, run.returncode, 0)
        sys.stdout.flush()
        os._exit(1)
    out = {}
    rows = []
    ids = []
    for line in run.stdout.splitlines():
        parts = line.split()
        if parts and parts[0] == "row":
            rows.append((int(parts[1]), int(parts[2])))
        elif parts and parts[0] == "id":
            ids.append(int(parts[1]))
        elif len(parts) == 2:
            out[parts[0]] = parts[1]
    return out, rows, ids


# The table made, and its compaction disabled before anything is appended (it is enabled by default, as on S3 Tables).
made, _, _ = java("create")
check("Java made a v3 table", made.get("format"), "3")
tables.put_table_maintenance_configuration(tableBucketARN=arn, namespace="javans", name="v3", type="icebergCompaction",
    value={"status": "disabled", "settings": {"icebergCompaction": {"targetFileSizeMB": 1, "strategy": "binpack"}}})
upgraded, _, _ = java("upgrade")
check("a v2 table upgraded by Java", (upgraded.get("before"), upgraded.get("format")), ("2", "3"))
check("its next row id from 0", upgraded.get("next-row-id"), "0")
check("its first v3 append's rows given ids", (upgraded.get("first-row-id"), upgraded.get("after-append")), ("0", "5"))
# An engine's CREATE TABLE AS SELECT and CREATE OR REPLACE TABLE AS SELECT (ADR-0124): Iceberg Java's create, replace and
# create-or-replace transactions.
ctas, _, _ = java("ctas")
check("CTAS: the table made with its rows", (ctas.get("ctas-rows"), ctas.get("ctas-snapshots")), ("7", "1"))
rtas, _, _ = java("rtas")
check("RTAS: its rows replaced, its schema the new one", (rtas.get("rtas-rows"), rtas.get("rtas-columns")), ("3", "3"))
check("RTAS: its history kept", rtas.get("rtas-snapshots"), "2")
check("create-or-replace, both ways: the second's rows", rtas.get("cor-rows"), "2")
# Each other catalog call Iceberg Java's client makes (ADR-0124 §3).
calls, _, _ = java("calls")
# Refused by design, as S3 Tables does (Java's client sees no such endpoint in the catalog's config):
# - a namespace's properties are its `owner` alone, set at its create;
# - a table is not registered from a metadata file: two tables would share a warehouse, and one's drop would purge the
#   other's files.
refused = {"set-namespace-properties", "remove-namespace-properties", "register-table"}
for name, result in sorted(calls.items()):
    if name.startswith("call-"):
        if name[5:] in refused:
            check("Java's %s refused" % name[5:], result.startswith("UnsupportedOperationException"), True)
        else:
            check("Java's %s" % name[5:], result, "ok")
# Views and nested namespaces (ADR-0134), by Iceberg Java's own builder.
views, _, _ = java("views")
check("Java's view made, its SQL read back", views.get("view-sql"), "select_id_from_javans.v3")
check("Java's view replaced: a second version, current", (views.get("view-versions"), views.get("view-current")),
      ("2", "2"))
check("Java's view keeps one schema", views.get("view-schemas"), "1")
check("Java's view expires versions past its history size: 2 kept, the 4th current", views.get("view-kept"), "2_4")
check("Java's views listed", views.get("views-listed"), "1")
check("Java's view renamed", views.get("view-renamed"), "true")
check("Java's view dropped", views.get("view-dropped"), "true")
check("Java's table in a nested namespace, its rows", views.get("nested-rows"), "3")
check("Java's nested namespace listed under its parent", views.get("nested-listed"), "1")
# Lineage on branches (ADR-0165 §3): main and branch b appended in turns; no two data files' row ids overlap.
def refs(phase):
    run = subprocess.run(["java", "--enable-native-access=ALL-UNNAMED", "-cp", classpath, "V3Check", endpoint, arn,
                          phase], capture_output=True, text=True, timeout=300)
    if run.returncode != 0:
        print(run.stdout[-3000:])
        print(run.stderr[-3000:])
        check("Iceberg Java's %s" % phase, run.returncode, 0)
        sys.stdout.flush()
        os._exit(1)
    ids = {"main": [], "b": []}
    files = {"main": [], "b": []}
    for line in run.stdout.splitlines():
        parts = line.split()
        if parts and parts[0] == "ref-id":
            ids[parts[1]].append(int(parts[2]))
        elif parts and parts[0] == "ref-file":
            files[parts[1]].append((int(parts[2]), int(parts[3])))
    return ids, files


branch_ids, branch_files = refs("branches")
check("main's rows", sorted(branch_ids["main"]), list(range(0, 5)) + list(range(10, 13)))
check("branch b's rows", sorted(branch_ids["b"]), list(range(0, 5)) + list(range(100, 107)) + [110, 111])
spans = sorted(set(branch_files["main"]) | set(branch_files["b"]))
check("every data file has a first row id", all(first >= 0 for first, _ in spans), True)
check("no two files' row ids overlap, across refs",
      all(spans[i][0] + spans[i][1] <= spans[i + 1][0] for i in range(len(spans) - 1)), True)
before, rows, _ = java("write")
check("still v3 after its appends", before.get("format"), "3")
check("its deletion vector committed", before.get("deletes"), "1")
check("28 live rows of 30", len(rows), 28)
next_before = int(before["next-row-id"])
check("its rows given ids", next_before >= 30, True)
# Table replication (ADR-0138 §6): the v3 table with its deletion vector replicated, its replica read by Iceberg Java
# with the same rows (its Puffin footer's data file, and its manifests' paths, the replica's own).
# A v2 table's position deletes written by Iceberg Java (ADR-0140 §4, M36's B7), replicated with the v3 table below.
java("v2pos")
tables.put_table_maintenance_configuration(tableBucketARN=arn, namespace="javans", name="v2pos",
                                           type="icebergCompaction", value={"status": "disabled"})
v2pos, _, v2ids = java("v2pos-delete")
check("Java's position deletes: 8 live rows of 10", (sorted(v2ids), v2pos.get("deletes")),
      ([1, 2, 4, 5, 6, 7, 8, 9], "1"))
if encrypted:
    replica_arn = tables.create_table_bucket(name="java-replica", encryptionConfiguration={"sseAlgorithm": "aws:kms",
                                                                                           "kmsKeyArn": KMS_KEY})["arn"]
else:
    replica_arn = tables.create_table_bucket(name="java-replica")["arn"]
tables.put_table_bucket_replication(tableBucketARN=arn, configuration={
    "role": "arn:aws:iam::000000000000:role/replicator",
    "rules": [{"destinations": [{"destinationTableBucketARN": replica_arn}]}]})
source_arn = tables.get_table(tableBucketARN=arn, namespace="javans", name="v3")["tableARN"]
# Asked by the configuration's next commit, or by the next maintenance pass: a property set asks now.
tables_status = None
for _ in range(90):
    tables_status = tables.get_table_replication_status(tableArn=source_arn)["destinations"][0]
    if tables_status["replicationStatus"] == "completed":
        break
    time.sleep(1)
check("the v3 table replicated", (tables_status["replicationStatus"], tables_status.get("failureMessage")),
      ("completed", None))
replicated, _, replica_ids = java("read", replica_arn)
check("Iceberg Java reads its replica: the same rows", sorted(replica_ids), sorted(r[0] for r in rows))
check("its replica keeps the deletion vector", replicated.get("deletes"), "1")
check("and is v3", replicated.get("format"), "3")
v2_arn = tables.get_table(tableBucketARN=arn, namespace="javans", name="v2pos")["tableARN"]
for _ in range(90):
    v2_status = tables.get_table_replication_status(tableArn=v2_arn)["destinations"][0]
    if v2_status["replicationStatus"] == "completed":
        break
    time.sleep(1)
check("the v2 table replicated", (v2_status["replicationStatus"], v2_status.get("failureMessage")), ("completed", None))
v2read, _, v2replica = java("read-v2pos", replica_arn)
check("Iceberg Java reads its replica, its position deletes applied", sorted(v2replica), sorted(v2ids))
check("its replica keeps the delete file", v2read.get("deletes"), "1")
tables.delete_table_bucket_replication(tableBucketARN=arn, versionToken=tables.get_table_bucket_replication(
    tableBucketARN=arn)["versionToken"])
# A copy under way when its replication was removed (the source's own compaction asks for one) writes no replica;
# one that had just finished may have made it again, so the replica goes until it stays gone.
from botocore.exceptions import ClientError
for _ in range(20):
    for t in ("v3", "v2pos"):
        try:
            tables.delete_table(tableBucketARN=replica_arn, namespace="javans", name=t)
        except ClientError:
            pass
    try:
        tables.delete_namespace(tableBucketARN=replica_arn, namespace="javans")
        break
    except ClientError:
        time.sleep(1)
for _ in range(20):
    try:
        tables.delete_table_bucket(tableBucketARN=replica_arn)
        break
    except ClientError:
        for t in ("v3", "v2pos"):
            try:
                tables.delete_table(tableBucketARN=replica_arn, namespace="javans", name=t)
            except ClientError:
                pass
        try:
            tables.delete_namespace(tableBucketARN=replica_arn, namespace="javans")
        except ClientError:
            pass
        time.sleep(1)

catalog = load_catalog("cosmo", **{
    "type": "rest", "uri": endpoint + "/iceberg", "warehouse": arn, "rest.sigv4-enabled": "true",
    "rest.signing-name": "s3tables", "rest.signing-region": region, "s3.endpoint": endpoint, "s3.region": region,
    "s3.access-key-id": os.environ["AWS_ACCESS_KEY_ID"], "s3.secret-access-key": os.environ["AWS_SECRET_ACCESS_KEY"],
    "s3.force-virtual-addressing": "false"})
check("PyIceberg reads the v3 table, its deletion vector applied",
      sorted(catalog.load_table("javans.v3").scan().to_arrow().column("id").to_pylist()), sorted(r[0] for r in rows))
# PyIceberg's staged create (ADR-0124): its create transaction, rows appended in it, the table made at its commit.
import pyarrow as pa
pyschema = pa.schema([pa.field("id", pa.int64(), nullable=False), pa.field("data", pa.string())])
with catalog.create_table_transaction("javans.pytx", schema=pyschema) as tx:
    tx.append(pa.table({"id": [1, 2, 3], "data": ["a", "b", "c"]}, schema=pyschema))
check("PyIceberg's create transaction: the table made with its rows",
      sorted(catalog.load_table("javans.pytx").scan().to_arrow().column("id").to_pylist()), [1, 2, 3])
tables.put_table_maintenance_configuration(tableBucketARN=arn, namespace="javans", name="v3", type="icebergCompaction",
    value={"status": "enabled", "settings": {"icebergCompaction": {"targetFileSizeMB": 1, "strategy": "binpack"}}})


def data_files():
    t = catalog.load_table("javans.v3")
    s = t.current_snapshot()
    return [e.data_file.file_path for m in s.manifests(t.io) if m.content == 0
            for e in m.fetch_manifest_entry(t.io, discard_deleted=True)]


end = time.time() + 4 * day
while time.time() < end and len(data_files()) != 1:
    time.sleep(0.5)
files = data_files()
check("compacted to one file", len(files), 1)
bucket, key = files[0][5:].split("/", 1)
merged = pq.read_table(io.BytesIO(s3.get_object(Bucket=bucket, Key=key)["Body"].read()))
check("the merged file holds _row_id", "_row_id" in merged.column_names, True)
check("and _last_updated_sequence_number", "_last_updated_sequence_number" in merged.column_names, True)
got = sorted(zip(merged.column("id").to_pylist(), merged.column("_row_id").to_pylist()))
check("each row's _row_id as before, the deleted rows gone", got, sorted(rows))

check("PyIceberg reads the same rows after", sorted(catalog.load_table("javans.v3").scan().to_arrow().column("id")
                                                    .to_pylist()), sorted(r[0] for r in rows))
after, _, ids = java("read")
check("Java reads the same rows", sorted(ids), sorted(r[0] for r in rows))
check("no delete left", after.get("deletes"), "0")
check("still v3", after.get("format"), "3")
check("a replace", after.get("operation"), "replace")
check("its first row id the table's next before", after.get("first-row-id"), str(next_before))
check("the next row id advanced", int(after["next-row-id"]) > next_before, True)
# Lineage on branches after main's compaction: b reads as before, main's rows the same. main's compaction is waited
# for, so that the check is not of a table left as it was (the M50 exit review's 3).
end = time.time() + 4 * day
while time.time() < end and catalog.load_table("javans.branched").current_snapshot().summary.operation.value != "replace":
    time.sleep(0.5)
check("branched's main compacted", catalog.load_table("javans.branched").current_snapshot().summary.operation.value,
      "replace")
after_ids, after_files = refs("branches-read")
check("after compaction, main's rows the same", sorted(after_ids["main"]), sorted(branch_ids["main"]))
check("after compaction, branch b's rows the same", sorted(after_ids["b"]), sorted(branch_ids["b"]))
check("branch b's files as they were", sorted(after_files["b"]), sorted(branch_files["b"]))

# Deletion vectors written by compaction (ADR-0165 §1, §4): a v2 table's position deletes upgraded to v3, with a vector
# added for c, which already had a position delete file. v3's readers apply only c's vector (its 3; its position
# delete of 1 not). c is too large for compaction to take; compaction merges a and b, and replaces c's two delete
# files with one vector of its own positions.
made_dv, _, _ = java("dvmerge-create")
check("the table to upgrade made as v2", made_dv.get("format"), "2")
tables.put_table_maintenance_configuration(tableBucketARN=arn, namespace="javans", name="dvmerge",
                                           type="icebergCompaction", value={"status": "disabled"})
written, _, written_ids = java("dvmerge-write")
want_ids = sorted(list(range(1, 10)) + list(range(100, 110)) + [200, 201, 202] + list(range(204, 210)))
check("Java's rows before: a's 0 and c's 3 deleted (c's vector, not its position delete)", sorted(written_ids),
      want_ids)
check("before: Java plans c with its vector alone (no file with two deletes, one vector)",
      (written.get("most-deletes-a-file"), written.get("vectors")), ("1", "1"))
tables.put_table_maintenance_configuration(tableBucketARN=arn, namespace="javans", name="dvmerge",
    type="icebergCompaction",
    value={"status": "enabled", "settings": {"icebergCompaction": {"targetFileSizeMB": 1, "strategy": "binpack"}}})


def dv_state():
    t = catalog.load_table("javans.dvmerge")
    s = t.current_snapshot()
    kinds = []
    for m in s.manifests(t.io):
        for e in m.fetch_manifest_entry(t.io, discard_deleted=True):
            kinds.append((m.content, str(e.data_file.file_format)))
    return kinds


end = time.time() + 4 * day
while time.time() < end and any(c == 1 and "PARQUET" in f for c, f in dv_state()):
    time.sleep(0.5)
check("compaction ran: no Parquet position delete file left",
      [k for k in dv_state() if k[0] == 1 and "PARQUET" in k[1]], [])
merged_dv, _, merged_ids = java("dvmerge-read")
check("after: Java reads the same rows", sorted(merged_ids), want_ids)
check("after: one vector, no position delete file", (merged_dv.get("vectors"), merged_dv.get("parquet-deletes")),
      ("1", "0"))
check("after: at most one delete a data file", merged_dv.get("most-deletes-a-file"), "1")
check("after: a replace, its vector counted as added-dvs",
      (merged_dv.get("operation"), merged_dv.get("added-dvs")), ("replace", "1"))
check("after: still v3", merged_dv.get("format"), "3")
check("PyIceberg reads the same rows", sorted(catalog.load_table("javans.dvmerge").scan().to_arrow().column("id")
                                              .to_pylist()), want_ids)

# Multi-argument transforms' fields (ADR-0165 §2): `source-ids` taken in a v3 table's spec and sort order, returned as
# given, and refused in a v2 table. Iceberg Java 1.10 and PyIceberg 0.12 read only `source-id`, so the table is read
# as the REST catalog returns it.
import json
import urllib.request
from botocore.auth import SigV4Auth
from botocore.awsrequest import AWSRequest
from botocore.credentials import Credentials

creds = Credentials(os.environ["AWS_ACCESS_KEY_ID"], os.environ["AWS_SECRET_ACCESS_KEY"])


def rest(method, path, body=None):
    url = endpoint + "/iceberg" + path
    data = json.dumps(body).encode() if body is not None else None
    req = AWSRequest(method=method, url=url, data=data, headers={"Content-Type": "application/json"} if data else {})
    SigV4Auth(creds, "s3tables", region).add_auth(req)
    r = urllib.request.Request(url, data=data, method=method, headers=dict(req.headers))
    try:
        with urllib.request.urlopen(r, timeout=30) as resp:
            return resp.status, json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as e:
        return e.code, None


import urllib.parse
config_status, config = rest("GET", "/v1/config?warehouse=" + urllib.parse.quote(arn, safe=""))
prefix = (config or {}).get("overrides", {}).get("prefix", "")
multi_schema = {"type": "struct", "schema-id": 0, "fields": [
    {"id": 1, "name": "a", "required": True, "type": "long"}, {"id": 2, "name": "b", "required": True, "type": "string"}]}
for version, want in (("3", 200), ("2", 400)):
    status, made_multi = rest("POST", "/v1/%s/namespaces/javans/tables" % prefix, {
        "name": "multi" + version, "schema": multi_schema,
        "partition-spec": {"spec-id": 0, "fields": [{"source-ids": [1, 2], "transform": "zorder", "name": "ab"}]},
        "write-order": {"order-id": 1, "fields": [{"source-ids": [1, 2], "transform": "zorder", "direction": "asc",
                                                    "null-order": "nulls-first"}]},
        "properties": {"format-version": version}})
    check("a v%s table's create with source-ids" % version, status, want)
status, loaded = rest("GET", "/v1/%s/namespaces/javans/tables/multi3" % prefix)
meta = (loaded or {}).get("metadata", {})
spec_fields = [f for s in meta.get("partition-specs", []) for f in s.get("fields", [])]
order_fields = [f for o in meta.get("sort-orders", []) for f in o.get("fields", [])]
check("its spec's field read back as given", [(f.get("source-ids"), f.get("transform")) for f in spec_fields],
      [([1, 2], "zorder")])
check("its order's field read back as given", [(f.get("source-ids"), f.get("transform")) for f in order_fields],
      [([1, 2], "zorder")])

# Iceberg v3's encryption keys (ADR-0167): kept by the catalog, a key in use not removed, and the table left alone by
# compaction, whose status says why. Iceberg Java 1.10's REST catalog encrypts no file itself, so the keys and the
# snapshot naming one are committed by its own metadata builder.
keyed, _, _ = java("enckeys")
check("Java's keys kept, k2 wrapped by k1", keyed.get("keys"), "k1:-,k2:k1")
check("the snapshot's key-id kept", keyed.get("snapshot-key"), "k2")
check("a key a snapshot uses not removed: a 400", keyed.get("remove-k2"), "refused")
check("a key that wraps another not removed: a 400", keyed.get("remove-k1"), "refused")
check("both keys still there", keyed.get("keys-after"), "k1,k2")
check("its rows read", keyed.get("rows"), "5")
end = time.time() + 4 * day
enc_status = {}
while time.time() < end:
    enc_status = tables.get_table_maintenance_job_status(tableBucketARN=arn, namespace="javans", name="enc")["status"]
    if enc_status.get("icebergCompaction", {}).get("status") == "Failed":
        break
    time.sleep(0.5)
compaction_status = enc_status.get("icebergCompaction", {})
check("compaction leaves it, saying why", (compaction_status.get("status"),
      "encrypted by its engine" in compaction_status.get("failureMessage", "")), ("Failed", True))
try:
    catalog.load_table("javans.enc")
    py_enc = "loads"
except Exception as e:
    py_enc = "cannot load: " + type(e).__name__
print("note PyIceberg 0.12 and a table with encryption keys: " + py_enc)

# A table its engine encrypts as Iceberg Java 1.10 does (ADR-0169): Java's engine writes three small files, each
# Parquet AES_GCM_V1 under a 16-byte key of its own, its manifests AES-GCM streams, each key in the entry naming the
# file. Compaction merges them, reading with those keys and writing the merged file and its manifests encrypted under
# new ones. Java then reads the same rows, with the same row ids, from one file; and nothing in the table's warehouse
# is in the clear but the manifest lists and the metadata, as Java writes them.
def table_objects(table_name):
    tid = [t for t in tables.list_tables(tableBucketARN=arn, namespace="javans")["tables"]
           if t["name"] == table_name][0]["tableARN"].rsplit("/", 1)[1]
    found, token = [], None
    while True:
        page = s3.list_objects_v2(Bucket="java-check--table-s3", Prefix=tid + "/",
                                  **({"ContinuationToken": token} if token else {}))
        found += [o["Key"] for o in page.get("Contents", [])]
        token = page.get("NextContinuationToken")
        if not token:
            return found


def heads(table_name):
    """Each data file's and manifest's first 4 bytes, as stored, by kind; and any other object but the metadata."""
    out = {"data": [], "manifest": [], "vector": [], "other": []}
    for k in table_objects(table_name):
        name = k.rsplit("/", 1)[1]
        if name.endswith(".metadata.json") or (name.startswith("snap-") and name.endswith(".avro")):
            continue
        first = s3.get_object(Bucket="java-check--table-s3", Key=k, Range="bytes=0-3")["Body"].read()
        if name.endswith(".parquet"):
            out["data"].append(first)
        elif name.endswith(".avro"):
            out["manifest"].append(first)
        elif name.endswith(".puffin"):
            out["vector"].append(first)
        else:
            out["other"].append(name)
    return out


compacted_rows = {}


def encrypted_table(name, files, rows):
    """A table Java's engine encrypts: written, checked in the store, compacted, and read back by Java."""
    tables.put_table_maintenance_configuration(tableBucketARN=arn, namespace="javans", name=name,
                                               type="icebergCompaction", value={"status": "disabled"})
    wrote, wrote_rows, wrote_ids = java(name + "-write")
    check("%s: Java's engine wrote %d files, every manifest with a key" % (name, files),
          (wrote.get("files"), wrote.get("manifests-keyed")), (str(files), "true"))
    want = sorted(f * 100000 + i for f in range(files) for i in range(rows))
    check("%s: Java reads its %d rows" % (name, len(want)), sorted(wrote_ids), want)
    before = heads(name)
    check("%s before: every data file Parquet's modular encryption (PARE)" % name, sorted(set(before["data"])),
          [b"PARE"])
    check("%s before: every manifest an AES-GCM stream (AGS1)" % name, sorted(set(before["manifest"])), [b"AGS1"])
    tables.put_table_maintenance_configuration(tableBucketARN=arn, namespace="javans", name=name,
        type="icebergCompaction",
        value={"status": "enabled", "settings": {"icebergCompaction": {"targetFileSizeMB": 64, "strategy": "binpack"}}})
    end = time.time() + 4 * day
    status = {}
    while time.time() < end:
        status = tables.get_table_maintenance_job_status(tableBucketARN=arn, namespace="javans",
                                                         name=name)["status"].get("icebergCompaction", {})
        if status.get("status") in ("Successful", "Failed"):
            break
        time.sleep(0.5)
    check("%s: compaction succeeded" % name, (status.get("status"), status.get("failureMessage", "")),
          ("Successful", ""))
    read, read_rows, read_ids = java(name + "-read")
    check("%s after: one file, its key in its entry, every manifest with a key" % name,
          (read.get("files"), read.get("manifests-keyed")), ("1", "true"))
    check("%s after: Java reads the same rows" % name, sorted(read_ids), want)
    check("%s after: each row its row id, as before (the merged file's _row_id)" % name, sorted(read_rows),
          sorted(wrote_rows))
    check("%s after: a replace, still v3" % name, (read.get("operation"), read.get("format")), ("replace", "3"))
    after = heads(name)
    check("%s after: every data file, the merged one too, encrypted (PARE)" % name, sorted(set(after["data"])),
          [b"PARE"])
    check("%s after: every manifest, compaction's too, an AES-GCM stream" % name, sorted(set(after["manifest"])),
          [b"AGS1"])
    check("%s after: no object but data files, manifests, lists and metadata" % name, after["other"], [])
    check("%s after: compaction wrote files" % name, len(after["data"]) > len(before["data"]), True)
    compacted_rows[name] = (sorted(read_rows), sorted(read_ids))
    return read


made_engenc, _, _ = java("engenc-create")
check("the encrypted tables made as v3", made_engenc.get("format"), "3")
# 16-byte keys (Iceberg's default), and files enough that the merged one has several row groups of 1 MB: Java reads
# each, by the ordinal its footer stores (the M52 exit review's I1).
big = encrypted_table("engenc", 3, 40000)
check("engenc after: its merged file's keys 16 bytes", big.get("key-length"), "16")
check("engenc after: its merged file of several row groups", int(big.get("most-row-groups", "0")) > 1, True)
# 32-byte keys: what compaction writes under them, read by Java.
small = encrypted_table("engenc32", 3, 10)
check("engenc32 after: its merged file's keys 32 bytes", small.get("key-length"), "32")

# Deletes in tables their engine encrypts (ADR-0171): Java's engine writes three files and then deletes rows, each
# delete file Parquet AES_GCM_V1 under a key in its entry. Compaction reads them with those keys, applies them in its
# merge, and writes everything encrypted. Java then reads the rows left, as Spark reads them: each delete file opened
# with its key (Iceberg's generic reader opens one by its path alone, so it cannot).
def wait_compaction(name, target_mb=64):
    tables.put_table_maintenance_configuration(tableBucketARN=arn, namespace="javans", name=name,
        type="icebergCompaction",
        value={"status": "enabled", "settings": {"icebergCompaction": {"targetFileSizeMB": target_mb,
                                                                        "strategy": "binpack"}}})
    end = time.time() + 4 * day
    status = {}
    while time.time() < end:
        status = tables.get_table_maintenance_job_status(tableBucketARN=arn, namespace="javans",
                                                         name=name)["status"].get("icebergCompaction", {})
        if status.get("status") in ("Successful", "Failed"):
            return status
        time.sleep(0.5)
    return status


def encrypted_deletes(name, deleted, row_ids):
    tables.put_table_maintenance_configuration(tableBucketARN=arn, namespace="javans", name=name,
                                               type="icebergCompaction", value={"status": "disabled"})
    wrote, wrote_rows, wrote_ids = java(name + "-write")
    want = sorted(f * 100000 + i for f in range(3) for i in range(10) if f * 100000 + i not in deleted)
    check("%s: Java's engine wrote 3 files and its deletes, every delete file and manifest with a key" % name,
          (wrote.get("files"), wrote.get("deletes-keyed"), wrote.get("manifests-keyed")), ("3", "true", "true"))
    check("%s: Java reads its rows less those deleted" % name, sorted(wrote_ids), want)
    before = heads(name)
    check("%s before: every data and delete file encrypted (PARE)" % name, sorted(set(before["data"])), [b"PARE"])
    check("%s before: every manifest an AES-GCM stream" % name, sorted(set(before["manifest"])), [b"AGS1"])
    status = wait_compaction(name)
    check("%s: compaction succeeded" % name, (status.get("status"), status.get("failureMessage", "")),
          ("Successful", ""))
    read, read_rows, read_ids = java(name + "-read")
    check("%s after: one data file, every manifest with a key" % name, (read.get("files"), read.get("manifests-keyed")),
          ("1", "true"))
    # The deletes the merge applied are removed with the files they named; any left has its key (the review's N1).
    print("note %s after: %s delete files left" % (name, read.get("delete-files")))
    check("%s after: every delete file left with a key" % name, read.get("deletes-keyed") in ("none", "true"), True)
    check("%s after: Java reads the same rows, the deletes applied" % name, sorted(read_ids), want)
    if row_ids:
        check("%s after: each row its row id, as before" % name, sorted(read_rows), sorted(wrote_rows))
    check("%s after: a replace" % name, read.get("operation"), "replace")
    after = heads(name)
    check("%s after: every data and delete file encrypted (PARE)" % name, sorted(set(after["data"])), [b"PARE"])
    check("%s after: every manifest an AES-GCM stream" % name, sorted(set(after["manifest"])), [b"AGS1"])
    check("%s after: no object but data and delete files, manifests, lists and metadata" % name, after["other"], [])
    return read


made_del, _, _ = java("engdel-create")
check("the encrypted tables with deletes made", made_del.get("made"), "true")
# v2: two position delete files (rows 1 and 3 of the first file, row 2 of the second) and an equality delete (200005).
encrypted_deletes("engdel2", {1, 3, 100002, 200005}, False)
# v3: an equality delete (ids 5 and 100007); each row keeps its row id.
encrypted_deletes("engdel3", {5, 100007}, True)
# v3 with a deletion vector, as Java 1.10's engine writes one in an encrypted table: an AES-GCM stream whose key it
# keeps nowhere, so that Java does not read its own table. Compaction leaves it as it is, and its status says why.
tables.put_table_maintenance_configuration(tableBucketARN=arn, namespace="javans", name="engdv",
                                           type="icebergCompaction", value={"status": "disabled"})
dv_wrote, _, _ = java("engdv-write")
check("engdv: Java's deletion vector has no key, and Java does not read its table",
      (dv_wrote.get("deletes-keyed"), "read-fails" in dv_wrote), ("false", True))
dv_status = wait_compaction("engdv")
check("engdv: compaction leaves it, its status saying why",
      (dv_status.get("status"), "deletion vectors" in dv_status.get("failureMessage", "")), ("Successful", True))
dv_read, _, _ = java("engdv-read")
check("engdv after: its 3 files and its deletion vector as they were", (dv_read.get("files"), dv_read.get("delete-files")),
      ("3", "1"))

# KMS-wrapped keys (ADR-0173): Iceberg 1.12's engine encrypts a v3 table, its key-encryption key wrapped through this
# server's KMS API under its key `orders` by Iceberg's own AwsKeyManagementClient, its manifest lists AES-GCM streams
# whose keys are sealed under that KEK. Compaction unwraps the KEK here, merges, and commits a new manifest list under
# a new key sealed under the same KEK. Java then reads the same rows and row ids through the new keys.
def java12(phase, bucket=None):
    run = subprocess.run(["java", "--enable-native-access=ALL-UNNAMED", "-cp", os.environ["JAVA12_CLASSPATH"],
                          "WrappedCheck", endpoint, bucket or arn, phase], capture_output=True, text=True,
                         timeout=300)
    if run.returncode != 0:
        print(run.stdout[-3000:])
        print(run.stderr[-3000:])
        check("Iceberg Java 1.12's %s" % phase, run.returncode, 0)
        sys.stdout.flush()
        os._exit(1)
    out, rows, ids = {}, [], []
    for line in run.stdout.splitlines():
        parts = line.split()
        if parts and parts[0] == "row":
            rows.append((int(parts[1]), int(parts[2])))
        elif parts and parts[0] == "id":
            ids.append(int(parts[1]))
        elif len(parts) == 2:
            out[parts[0]] = parts[1]
    return out, rows, ids


def list_head(location):
    key = location.split("java-check--table-s3/", 1)[1]
    return s3.get_object(Bucket="java-check--table-s3", Key=key, Range="bytes=0-3")["Body"].read()


made_wrapped, _, _ = java12("wrapped-create")
check("wrapped: Java 1.12 made a v3 table with an encryption key id", made_wrapped.get("format"), "3")
tables.put_table_maintenance_configuration(tableBucketARN=arn, namespace="javans", name="wrapped",
                                           type="icebergCompaction", value={"status": "disabled"})
wrote_w, wrote_w_rows, wrote_w_ids = java12("wrapped-write")
want_w = sorted(f * 100000 + i for f in range(3) for i in range(10) if f * 100000 + i not in (2, 4, 5, 100007))
check("wrapped: Java's engine wrote 3 files, an equality delete and a deletion vector, every file and manifest with "
      "a key",
      (wrote_w.get("files"), wrote_w.get("deletes-keyed"), wrote_w.get("manifests-keyed")), ("3", "true", "true"))
check("wrapped: one key-encryption key, wrapped by this server's KMS key",
      bool(wrote_w.get("keks")) and "," not in wrote_w.get("keks"), True)
check("wrapped: the snapshot's key-id names a key of the table", wrote_w.get("snapshot-key-named"), "true")
check("wrapped: its manifest list an AES-GCM stream", list_head(wrote_w.get("manifest-list", "")), b"AGS1")
check("wrapped: Java reads its rows less those deleted", sorted(wrote_w_ids), want_w)
check("wrapped: its deletes, a deletion vector among them, each with its key",
      (wrote_w.get("delete-files"), wrote_w.get("deletes-keyed")), ("2", "true"))
before_w = heads("wrapped")
check("wrapped before: every data and delete file encrypted (PARE)", sorted(set(before_w["data"])), [b"PARE"])
check("wrapped before: every manifest an AES-GCM stream", sorted(set(before_w["manifest"])), [b"AGS1"])
status_w = wait_compaction("wrapped")
check("wrapped: compaction succeeded", (status_w.get("status"), status_w.get("failureMessage", "")), ("Successful", ""))
read_w, read_w_rows, read_w_ids = java12("wrapped-read")
check("wrapped after: one data file, every manifest with a key, its deletes applied and gone",
      (read_w.get("files"), read_w.get("manifests-keyed"), read_w.get("delete-files")), ("1", "true", "0"))
check("wrapped after: Java reads the same rows through the new keys", sorted(read_w_ids), want_w)
check("wrapped after: each row its row id, as before", sorted(read_w_rows), sorted(wrote_w_rows))
check("wrapped after: the key-encryption key Java made, used again", read_w.get("keks"), wrote_w.get("keks"))
check("wrapped after: the new snapshot names its new key, one more", (read_w.get("snapshot-key-named"),
      int(read_w.get("keys", "0")) - int(wrote_w.get("keys", "0"))), ("true", 1))
check("wrapped after: its new manifest list an AES-GCM stream", list_head(read_w.get("manifest-list", "")), b"AGS1")
check("wrapped after: a replace", read_w.get("operation"), "replace")
after_w = heads("wrapped")
check("wrapped after: every data file encrypted (PARE)", sorted(set(after_w["data"])), [b"PARE"])
check("wrapped after: every manifest an AES-GCM stream", sorted(set(after_w["manifest"])), [b"AGS1"])
check("wrapped after: no object but data files, deletion vectors, manifests, lists and metadata", after_w["other"], [])
check("wrapped: its deletion vectors AES-GCM streams, before and after", sorted(set(before_w["vector"] + after_w["vector"])),
      [b"AGS1"])

# Java reads a deletion vector written here (ADR-0181): `encupgraded`, written by Java 1.12 as v2 in the clear with a
# Parquet position delete file in partition `a`, then upgraded to v3, given its encryption key and appended to
# encrypted. Compaction merges partition `b` and turns `a`'s delete file into a keyed deletion vector; Java reads the
# same rows and row ids, the delete now a deletion vector with its key.
made_up, _, _ = java12("upgraded-create")
check("upgraded: Java 1.12 made a v2 table", made_up.get("format"), "2")
tables.put_table_maintenance_configuration(tableBucketARN=arn, namespace="javans", name="encupgraded",
                                           type="icebergCompaction", value={"status": "disabled"})
wrote_up, wrote_up_rows, wrote_up_ids = java12("upgraded-write")
want_up = sorted([i for i in range(10) if i not in (2, 4)] + [b + i for b in (100, 200, 300) for i in range(10)])
check("upgraded: v3, encrypted since its upgrade, its snapshot's key named",
      (wrote_up.get("format"), bool(wrote_up.get("keks")) and "," not in wrote_up.get("keks"),
       wrote_up.get("snapshot-key-named")), ("3", True, "true"))
# Each row a row id of its own (the M58 exit review's M1): the v3 append's list gives the v2-era manifests theirs.
check("upgraded: every row with a row id", (len(wrote_up_rows), any(r[1] < 0 for r in wrote_up_rows)), (38, False))
check("upgraded: its delete a Parquet position delete file, from before its key",
      (wrote_up.get("delete-formats"), wrote_up.get("deletes-keyed")), ("PARQUET", "false"))
check("upgraded: Java reads its rows less those deleted", sorted(wrote_up_ids), want_up)
# At 1 MB, so that partition a's file of about 2 MB stays with its delete.
status_up = wait_compaction("encupgraded", 1)
check("upgraded: compaction succeeded", (status_up.get("status"), status_up.get("failureMessage", "")),
      ("Successful", ""))
read_up, read_up_rows, read_up_ids = java12("upgraded-read")
check("upgraded after: its delete a deletion vector with its key",
      (read_up.get("delete-formats"), read_up.get("deletes-keyed"), read_up.get("delete-files")),
      ("PUFFIN", "true", "1"))
check("upgraded after: partition a's data file as it was, b's merged and keyed",
      (wrote_up.get("files-a", "none") != "none", read_up.get("files-a"), read_up.get("files"),
       read_up.get("files-b-keyed")), (True, wrote_up.get("files-a"), "2", "true"))
check("upgraded after: Java reads the same rows through the deletion vector", sorted(read_up_ids), want_up)
check("upgraded after: each row its row id, as before", sorted(read_up_rows), sorted(wrote_up_rows))
check("upgraded after: its new manifest list an AES-GCM stream", list_head(read_up.get("manifest-list", "")), b"AGS1")
check("upgraded: its deletion vectors AES-GCM streams", sorted(set(heads("encupgraded")["vector"])), [b"AGS1"])

# Maintenance of encrypted tables (ADR-0175): after their compaction, `engenc` (Iceberg 1.10's, keys in its entries) and
# `wrapped` (1.12's, wrapped keys) have their old snapshots expired, the 1.12 table's keys of those snapshots removed
# with them, and their unreferenced files removed: manifests read with their keys, and each 1.12 list with its own.
def snapshot_count(name):
    status, loaded = rest("GET", "/v1/%s/namespaces/javans/tables/%s" % (prefix, name))
    return len((loaded or {}).get("metadata", {}).get("snapshots", []))


def lists_of(name):
    return sorted(k for k in table_objects(name) if "/metadata/snap-" in k)


for name in ("engenc", "wrapped"):
    tables.put_table_maintenance_configuration(tableBucketARN=arn, namespace="javans", name=name,
        type="icebergSnapshotManagement",
        value={"status": "enabled", "settings": {"icebergSnapshotManagement": {"minSnapshotsToKeep": 1,
                                                                                "maxSnapshotAgeHours": 1}}})
for name in ("engenc", "wrapped"):
    end = time.time() + 4 * day
    while time.time() < end and snapshot_count(name) != 1:
        time.sleep(0.5)
    check("%s: snapshot management expired its old snapshots" % name, snapshot_count(name), 1)
expired_w, _, _ = java12("wrapped-read")
check("wrapped: the expired snapshots' keys removed, the KEK kept",
      (int(expired_w.get("keys", "0")) < int(read_w.get("keys", "0")), expired_w.get("keks")),
      (True, read_w.get("keks")))
lists_before = {name: lists_of(name) for name in ("engenc", "wrapped")}


def manifests_of(name):
    return [k for k in table_objects(name) if "/metadata/" in k and k.endswith(".avro") and "/metadata/snap-" not in k]


manifests_before = {name: len(manifests_of(name)) for name in ("engenc", "wrapped")}
tables.put_table_bucket_maintenance_configuration(tableBucketARN=arn, type="icebergUnreferencedFileRemoval",
    value={"status": "enabled", "settings": {"icebergUnreferencedFileRemoval": {"unreferencedDays": 1,
                                                                                 "nonCurrentDays": 1}}})
for name in ("engenc", "wrapped"):
    end = time.time() + 4 * day
    while time.time() < end and len(lists_of(name)) != 1:
        time.sleep(0.5)
    check("%s: unreferenced file removal removed the expired snapshots' lists" % name,
          (len(lists_before[name]) > 1, len(lists_of(name))), (True, 1))
    removal = tables.get_table_maintenance_job_status(tableBucketARN=arn, namespace="javans",
                                                      name=name)["status"].get("icebergUnreferencedFileRemoval", {})
    check("%s: unreferenced file removal Successful" % name, removal.get("status"), "Successful")
    check("%s: the manifests only expired snapshots named removed too" % name,
          len(manifests_of(name)) < manifests_before[name], True)
    kept = heads(name)
    check("%s after removal: every data file encrypted, every manifest a stream" % name,
          (sorted(set(kept["data"])), sorted(set(kept["manifest"]))), ([b"PARE"], [b"AGS1"]))
engenc_after, engenc_rows, engenc_ids = java("engenc-read")
check("engenc after maintenance: Java reads the same rows and row ids",
      (sorted(engenc_rows), sorted(engenc_ids)), compacted_rows["engenc"])
wrapped_after, wrapped_rows, wrapped_ids = java12("wrapped-read")
check("wrapped after maintenance: Java reads the same rows and row ids through its keys",
      (sorted(wrapped_rows), sorted(wrapped_ids)), (sorted(read_w_rows), sorted(read_w_ids)))

# Replicas of encrypted tables (ADR-0179): `engenc` (Iceberg 1.10's) and `wrapped` (1.12's, with its deletes, its
# deletion vector and its wrapped keys) replicated to another table bucket. Java reads each replica's rows and row ids as
# its source's, through the keys its files are under.
if encrypted:
    enc_replica_arn = tables.create_table_bucket(name="java-enc-replica", encryptionConfiguration={
        "sseAlgorithm": "aws:kms", "kmsKeyArn": KMS_KEY})["arn"]
else:
    enc_replica_arn = tables.create_table_bucket(name="java-enc-replica")["arn"]
for name in ("engenc", "wrapped"):
    table_arn = tables.get_table(tableBucketARN=arn, namespace="javans", name=name)["tableARN"]
    tables.put_table_replication(tableArn=table_arn, configuration={
        "role": "arn:aws:iam::000000000000:role/replicator",
        "rules": [{"destinations": [{"destinationTableBucketARN": enc_replica_arn}]}]})
    replica_status = {}
    for _ in range(120):
        replica_status = tables.get_table_replication_status(tableArn=table_arn)["destinations"][0]
        if replica_status["replicationStatus"] in ("completed", "failed"):
            break
        time.sleep(1)
    check("%s replicated" % name, (replica_status["replicationStatus"], replica_status.get("failureMessage")),
          ("completed", None))
engenc_replica, engenc_replica_rows, engenc_replica_ids = java("engenc-read", enc_replica_arn)
check("engenc's replica: Java reads the same rows and row ids", (sorted(engenc_replica_rows), sorted(engenc_replica_ids)),
      (sorted(engenc_rows), sorted(engenc_ids)))
check("engenc's replica: every manifest with its key", engenc_replica.get("manifests-keyed"), "true")
wrapped_replica, wrapped_replica_rows, wrapped_replica_ids = java12("wrapped-read", enc_replica_arn)
check("wrapped's replica: Java reads the same rows and row ids through its keys",
      (sorted(wrapped_replica_rows), sorted(wrapped_replica_ids)), (sorted(wrapped_rows), sorted(wrapped_ids)))
check("wrapped's replica: its manifests keyed, its keys its source's KEK",
      (wrapped_replica.get("manifests-keyed"), wrapped_replica.get("keks")), ("true", wrapped_after.get("keks")))

if encrypted:
    # Every file of the warehouse sealed under the table's KMS key: data, deletes, manifests, lists and metadata,
    # whoever wrote them; and the stored bytes are not the plaintext (a GET opens them).
    # Each table's files, by its id's prefix (the warehouse's root is the catalog's, not S3's to list).
    keys = []
    for t in tables.list_tables(tableBucketARN=arn)["tables"]:
        token = None
        while True:
            page = s3.list_objects_v2(Bucket="java-check--table-s3", Prefix=t["tableARN"].rsplit("/", 1)[1] + "/",
                                      **({"ContinuationToken": token} if token else {}))
            keys += [o["Key"] for o in page.get("Contents", [])]
            token = page.get("NextContinuationToken")
            if not token:
                break
    check("the warehouse has files", len(keys) > 10, True)
    sealed = [k for k in keys
              if (lambda h: (h.get("ServerSideEncryption"), h.get("SSEKMSKeyId", "").rsplit("/", 1)[-1]))(
                  s3.head_object(Bucket="java-check--table-s3", Key=k)) == ("aws:kms", "orders")]
    check("every file sealed under the table's KMS key", sorted(set(keys) - set(sealed)), [])
    check("compaction's merged file among them", key in sealed, True)
sys.stdout.flush()
os._exit(1 if failed else 0)
