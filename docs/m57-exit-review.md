# M57 exit review: replication of encrypted tables (6 Dec 2026)

**M57's exit (ADR-0179, as revised):**
- **Tables their engine encrypts are replicated,** Iceberg 1.10's and 1.12's: data and equality delete files copied as
  they are, keys and all; position deletes, deletion vectors, manifests and 1.12's lists opened with their keys,
  rewritten to name the replica's paths, and sealed again under the same keys; 1.12 keys that state a length stating
  the replica's file's. Java 1.10's key-less deletion vectors refuse the copy.
- **The check:** both Java checks' encrypted tables replicated, and Java reads each replica as its source, in CI.

## The review

An independent, read-only review of `58e7ec7..f7f723c` against ADR-0179 and AGENTS.md. It found no important defect:
no path leaves a replica file unreadable or its sizes inconsistent. 2 minor findings and 6 nits.

**Checked and fine:**
- **Sizes and lengths:** sizes are the plaintext's, whatever the replica's own SSE; a fresh write and a copy taken up
  record the same; lists missing their sizes fail the copy before its metadata.
- **A copy taken up:** files already there were sealed under the same keys, so what the new metadata states agrees.
- **Nothing in the clear;** every failure leaves no replica record and a status; secrets in `SecretBytes`; the
  project's rules kept.
- **Nonces:** random per block or module; Parquet's `aad_file_unique` random per sealing.

| | Finding | Fixed |
|---|---|---|
| M1 | Streams re-sealed under their source's key and AAD prefix: a block of the source's manifest, list or deletion vector opened in the replica's at the same index, so a writer to the warehouse could splice the two | Each rewritten stream's AAD prefix is its own: the first 16 bytes of HMAC-SHA256, under its key, of its replica path (`replicaStreamKey`), stated in its key metadata. Deterministic, so a copy taken up agrees. Tested: the source's stream does not open under the replica's key |
| M2 | The 1.12 keyed deletion vector's rewrite had no unit test; the Java check would pass a Puffin footer still naming the source | Tested: the replica's deletion vector opens with its key, names the replica's path and no source path inside, and its key states its stored length |
| N1 | Two lists under one key id would have one key stating two lengths | The copy is refused |
| N2 | A manifest two lists name under different keys keeps the first's | Kept: Java writes a manifest's key once; the copy would fail reading it under the other |
| N3 | A snapshot without an id, or a list key without a length, is told as a key not held | Kept: both are keys that do not open here |
| N4 | Per-snapshot unwrapping, linear lookups | Kept: tables of thousands of snapshots expire them first |
| N5 | A replaced key's text not wiped | Kept, as compaction's records |
| N6 | The ADR's decision paragraphs contradicted its revision | Marked superseded |

## How the fixes were checked

- `ceesafec check` and `fmt --check` are clean, with ceesafec 0.95.50.
- The 672 tests pass, and so do the S3, backup and stop smokes.
- `iceberg_java_check.sh` passes: 192 checks in the clear, 195 with `ENCRYPTED=1`.

**Accepted** (6 Dec 2026, the owner: "Yes, I accept ADR-0179 and close M57"), with its revision. `v0.11.0` is tagged
after CI and published (`sha256:4f0b98cd…`). Its deploy to the boxes is the owner's call, through the deployment
repository, since they hold no tables.
