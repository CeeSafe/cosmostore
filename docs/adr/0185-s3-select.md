# ADR-0185: S3 Select (M59)

**Status:** rejected, 6 Dec 2026 (the owner: "We will not be implementing it."). Not built; S3 Select stays unsupported,
as on AWS for new customers. Kept for the record of what it would take. It had been proposed the same day: asked for the
AWS services CosmoStore lacks, the owner chose S3 Select to build first, over web-identity federation, Batch Operations
and the bucket metrics/analytics configurations.

## Context

- **What it is.** `SelectObjectContent` (`POST /<bucket>/<key>?select&select-type=2`) runs one SQL expression over one
  object, CSV, JSON or Parquet, and streams back the records it selects, CSV or JSON, in AWS's binary event stream.
  The SQL is a subset: one `SELECT … FROM S3Object … WHERE … LIMIT`, with no joins, no `GROUP BY`, and aggregates over
  the whole object only.
- **Who calls it.** The AWS CLI (`aws s3api select-object-content`), every SDK (boto3's `select_object_content`, the Go,
  Java, JavaScript and .NET SDKs), and engines that push filters down to S3 (Presto/Trino's S3 Select pushdown, Spark's
  `s3selectCSV`). AWS closed S3 Select to new customers on 25 July 2024; accounts that used it keep it, so clients and
  tools still have it, and an S3-compatible store is where a team leaving AWS takes it.
- **What CosmoStore has to build on:**
  - Parquet's footer and pages read, every common encoding, and the SNAPPY, GZIP and ZSTD codecs
    (`parquet.cee`, `parquet_pages.cee`, ADR-0112);
  - a JSON value model (`json.cee`), though it parses whole documents;
  - lib/std's `Gzip` and `Crc32`;
  - GET's object read, with its SSE-S3, SSE-KMS and SSE-C (ADR-0135), and its storage-class checks (archived objects
    are refused until restored).
- **What it lacks:** an SQL parser and evaluator, CSV, streaming JSON, the event stream, and bzip2 (lib/std has no
  `Bzip2`: recorded in `CEESAFE_GAPS.md`).

## Decision (proposed, not adopted)

1. **The request.** `POST ?select&select-type=2` on an object, authorized as `s3:GetObject`. Its XML body, as AWS's:
   - `Expression` and `ExpressionType` (`SQL`, the only one);
   - `InputSerialization`:
     - `CompressionType` `NONE` or `GZIP`. `BZIP2` answers `NotImplemented` until lib/std has it.
     - `CSV`, with every AWS field: `FileHeaderInfo` (`USE`, `IGNORE`, `NONE`), `Comments`, `QuoteEscapeCharacter`,
       `RecordDelimiter`, `FieldDelimiter`, `QuoteCharacter`, `AllowQuotedRecordDelimiter`.
     - `JSON` (`Type` `DOCUMENT` or `LINES`).
     - `Parquet`. Its pages carry their own codecs, so `CompressionType` must be `NONE`.
   - `OutputSerialization`, CSV (`QuoteFields` `ALWAYS` or `ASNEEDED`, and the delimiters and quotes) or JSON
     (`RecordDelimiter`);
   - `RequestProgress` (`Enabled`) and `ScanRange` (`Start`, `End`: uncompressed CSV and JSON LINES only, as AWS).

   The SSE-C headers apply as on GET. An object in an archived class not restored is `InvalidObjectState`.
2. **The answer** is `200` and an event stream (`application/vnd.amazon.eventstream`, AWS's framing):
   - **Framing:** each message is a prelude (total and header lengths, and their CRC32), string headers, a payload,
     and a CRC32 of the whole.
   - **Events:**
     - `Records`: up to 64 KiB of output each;
     - `Cont` every few seconds while nothing else is sent, so a selective scan keeps its connection alive;
     - `Progress`, when asked;
     - `Stats`;
     - `End`.
   - **Errors:** an error found before the first event is an ordinary S3 error answer. After it, a message
     `:message-type error` with AWS's error code ends the stream.
3. **The SQL** is S3 Select's dialect, as AWS documents it:
   - **Statement:** `SELECT *` or a list of expressions with aliases. `FROM S3Object` with an alias, and for JSON a
     path (`S3Object[*].a.b`). Then `WHERE` and `LIMIT`.
   - **Names:** CSV columns are `_1`, `_2`…, or the header's names with `USE`. An unquoted name matches without regard
     to case; a quoted one exactly.
   - **Operators:**
     - comparison and arithmetic, and `||`;
     - `AND`, `OR` and `NOT`;
     - `LIKE … ESCAPE`, `BETWEEN`, `IN`, and `IS [NOT] NULL` and `IS [NOT] MISSING`;
     - `CASE`.
   - **Functions:**
     - `CAST` to `BOOL`, `INT`/`INTEGER`, `FLOAT`, `DECIMAL`, `STRING` and `TIMESTAMP`;
     - `COALESCE` and `NULLIF`;
     - `LOWER`, `UPPER`, `TRIM`, `SUBSTRING` and `CHAR_LENGTH`/`CHARACTER_LENGTH`;
     - `DATE_ADD`, `DATE_DIFF`, `EXTRACT`, `TO_STRING`, `TO_TIMESTAMP` and `UTCNOW`;
     - `COUNT`, `SUM`, `AVG`, `MIN` and `MAX` over the whole object.
   - **Values:** CSV's are strings until cast. JSON's and Parquet's keep their types.
   - **Where AWS's documentation is silent** (comparing a string with a number, say), the choice made is written in
     `docs/compatibility.md` and pinned by a test.
4. **Streaming, with bounds.** The object is read in chunks, as GET reads it, and records are evaluated as they come.
   CSV and JSON never hold more than one record; JSON `DOCUMENT` gets a streaming tokenizer, not `json.cee`'s
   whole-document parse. Parquet is read a row group at a time, only the columns the expression names. AWS's limits
   hold:
   - an expression of at most 256 KB;
   - a record, in or out, of at most 1 MiB (`OverMaxRecordSize`);
   - Parquet row groups bounded, since a row group's selected columns are held decoded while it is evaluated.

   The decoding and evaluation run on `Async.blocking`'s pool, a chunk at a time, so the event loop never blocks
   (N0295).
5. **On `serve`;** a cluster answers `NotImplemented` for now. The cluster's front would have to stream an evaluation
   from the shard's leader: a later item.
6. **Checks:**
   - unit tests of the parser, the evaluator, each format and the framing (each message's CRCs);
   - `tools/s3_smoke.sh` runs `aws s3api select-object-content` over CSV, JSON and Parquet objects;
   - the Go SDK matrix and boto3 read the event stream with their own decoders: the framing's independent check;
   - Parquet files written by pyarrow (as the Iceberg checks do).

   There is no AWS to compare with, so the expected answers are written from AWS's SQL reference.
7. **Slices:**
   1. the request, the event stream, CSV in and out, and the core SQL (projection, `WHERE`, `LIMIT`, comparison,
      logic, arithmetic, `LIKE`, `IN`, `BETWEEN`, `IS NULL`), GZIP;
   2. JSON in and out, `DOCUMENT` and `LINES`, and paths;
   3. `CAST`, `CASE`, the string and date functions, and the aggregates;
   4. Parquet;
   5. `ScanRange`, `Progress` and `Cont`, SSE-C, the size limits, and the SDK checks;
   6. the exit review; version 0.13.0.

## Consequences

- **Clients and tools that use S3 Select** work against CosmoStore unchanged, for CSV, JSON and Parquet.
- **One more parser of untrusted input,** the SQL, beside the formats. Each gets fuzz tests, as Parquet's pages have.
- **Not done:**
  - BZIP2, until lib/std has a decoder;
  - S3 Select on a cluster;
  - Parquet's nested `LIST` and `MAP` columns (structs by path are read);
  - Glacier Select (`RestoreObject` with a `SelectParameters` output), which AWS also closed to new customers.
