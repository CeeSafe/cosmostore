# M53 exit review: deletes in tables their engine encrypts (5 Dec 2026)

**M53's exit (ADR-0171):**
- **A table Iceberg Java 1.10 encrypts has its deletes applied here.** Its Parquet position and equality delete files,
  each under a key in its entry, are read with those keys and applied in merges. In a v2 table, position deletes are
  rewritten as one file under a new key. Everything compaction writes is encrypted.
- **Joins** run in such a table: each input opened with its key, its row groups' pages sealed again under the bin's
  new key without being decoded.
- **Java's deletion vectors** in such a table are AES-GCM streams whose keys Java keeps nowhere, so no reader can read
  them, Java included. Their partitions are left, and the run's status says why.
- **The check:** Iceberg Java's own engine writes deletes in encrypted v2 and v3 tables through the REST catalog.
  After compaction, Java, reading as Spark does, reads the rows left, in CI.

## The review

An independent, read-only review of `7363065..68ac0d6` against ADR-0171 and AGENTS.md. It found no important bug: no
path writes in the clear, records the wrong key, or merges, joins or rewrites data while a delete is left unapplied.
It found 4 minor findings and 4 nits.

**Checked and fine:**
- **Every write path sealed:** merges, sealed joins and rewrites each under a new key; a template entry's key replaced
  by the new file's, for data files and rewrites alike.
- **No deleted row comes back:** a keyed delete that does not open fails its merge, and the join fallback is barred
  when a delete applies and in v3. Unread deletes block their partitions at planning.
- **`joinSealed`:** offsets (base 0 over the decrypted file), ordinals across inputs, dictionary and v2 pages, the
  footer rebuilt from the first input's, rows summed with overflow checked.
- **Delete rewrite:** only in v2, every input opened with its own key, its output `PARE` with an encrypted footer.
- **Bounds, secrets, and the project's rules:** as required.

| | Finding | Fixed |
|---|---|---|
| M1 | A delete file whose key does not open it, or is 24 bytes or does not parse, left its partition with no word in the status | The run's status says so (`DELETE_KEYS_NOT_READ`): at planning for a key not read here, and from the merge for one that does not open (`deleteKeyFailed`, through the async runner and the test harness alike). Tested for a wrong key and a 24-byte one |
| M2 | The deletion-vector status was set for any key-less Puffin entry not read in an encrypted table, whatever the cause | `deleteFileOf` gives its reason. The status names deletion vectors only when the stored size is not the stated one and the object, opened with the server's keys, begins `AGS1` |
| M3 | A plain input over 128 MiB whose pages do not read could be planned into a sealed join, which reads inputs whole, and its bin would fail every run | In a table its engine encrypts, a file whose pages do not read is planned only up to `ENCRYPTED_INPUT_MAX_BYTES`, plain or not |
| M4 | Test gaps | **Added:** (a) an encrypted bin with keyed deletes and a broken page is neither merged nor joined (`compactionDoesNotJoinWithDeletes`); (c) a sealed join of an encrypted file and a plain one; (d) a 24-byte delete key; (e) the key-less deletion vector's entry with its blob's fields, as a v3 manifest holds them. **Kept:** (b) a join planned so (pages that do not read) rather than by the fallback, since both reach `joinSealed` the same way; (f) the ADR's "the plain join's bytes": a sealed join drops page CRCs and indexes, so its decrypted bytes are not the plain join's; the test checks the rows and ordinals instead, and the ADR is corrected; (g) a join or a rewrite read by parquet-java: both write through `sealRowGroup` and `sealedParquetTail`, which M52's Java check reads in merged files of several row groups, and Java's three small files give neither a join nor a rewrite |
| N1 | The Java check's "every delete file left with a key" held when none was left | `deletes-keyed` is `none` when there are none, and the count left is printed |
| N2 | A sealed join's `column_sizes` were the inputs' sums, which sealing changes | Left out, as for a merge |
| N3 | A sealed join holds an input's stored and decrypted bytes and one sealed row group: about 3 × 128 MiB at most | Kept, and bounded by M3's fix |
| N4 | A second clear of the rewrite's columns; the plain rewrite now stores row group ordinals; keys copied into entries' JSON not wiped | The clear removed. The ordinals kept (parquet-java writes them). The JSON copies are M52's pattern, kept |

## How the fixes were checked

- `ceesafec check` and `fmt --check` are clean, with ceesafec 0.95.50.
- The 652 tests pass, and so do the S3, backup and stop smokes.
- `iceberg_java_check.sh` passes: 152 checks in the clear, 155 with `ENCRYPTED=1`. In `engdel2` and `engdel3`, the
  deletes the merge applied are removed with the files they named: no delete file is left.

**Accepted** (5 Dec 2026, the owner: "Ye, I accept ADR-0171 and close M53."). `v0.7.0` is tagged after CI. Its
deploy to the boxes is the owner's call, through the deployment repository, since they hold no tables.
