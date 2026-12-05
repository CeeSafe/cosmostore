# M54 exit review: KMS-wrapped keys (5 Dec 2026)

**M54's exit (ADR-0173):**
- **`serve` is a KMS for its own keys:** AWS KMS's `Encrypt` and `Decrypt` over `--kms-key-file`, as Iceberg's
  `AwsKeyManagementClient` calls them.
- **Compaction reads and writes tables with KMS-wrapped keys as Iceberg 1.12 writes them:** the key-encryption key
  unwrapped here, the manifest list opened through it, and a new list committed under a new key sealed under the
  same KEK (or a new one after 730 days), every key stating its file's length.
- **The check:** Iceberg 1.12's own engine, its KMS client pointed at this server, writes such a table through the
  REST catalog; after compaction Java reads the same rows and row ids through the new keys, in CI.

## The review

An independent, read-only review of `0c72efd..b3d9525` against ADR-0173, AGENTS.md and Iceberg 1.12.0's sources. It
found 1 important bug, 4 minor findings and 4 nits.

**Checked and fine:**
- **The KMS blob:** a name of at most 32 bytes, its bounds, its AAD (the length-prefixed name and the sorted context)
  opening only under its key and context, no overlap with SSE's envelopes' AAD, the body's hash signed, anonymous
  callers refused, retiring keys only opening.
- **Unwrapping:** the KEK's `encrypted-by-id` must be the table's key and its blob this server's under that key.
- **The commit:** the KEK's entry before the list key's, both in the snapshot's commit; the KEK's AAD its stamp's
  text; the list key's stated length its stream's, as Java's `storedLength`; data, delete and manifest keys stating
  their stored lengths.
- **The key metadata parser:** 1.10's two fields, 1.12's three; negative lengths and trailing bytes refused.
- **The catalog:** taking a key wrapped by the table's own key matches Iceberg, which does no such check itself.
- **Other jobs** unchanged; **the project's rules** kept.

| | Finding | Fixed |
|---|---|---|
| I1 | A KEK's `KEY_TIMESTAMP` past `i64`'s largest became negative, and the run's KEK age overflowed, which panics. Anyone who may commit to such a table and wrap a key could set one up | A KEK's stamp must be a decimal within `i64` (`kekStamp`), or the table's keys do not open and it is left with its status; the age is compared without overflow (`kekYoung`; a stamp after the run's time is young, as Java's subtraction makes it). Tested with three stamps |
| M1 | The KMS API let any signed caller, a narrow user or session too, decrypt any blob or encrypt under any key: the ADR's "as for SSE-KMS" did not hold, since SSE-KMS reaches a key only after S3's authorization | The account's own keys may call; a user, or a role's session, needs its identity policies to allow `kms:Encrypt` or `kms:Decrypt` on the key's ARN, as S3 Tables decides an identity (`kmsAllowed`); a revoked key may not. Identity policies now take `kms:` actions and keys' ARNs (`arn:aws:kms:<r>:<a>:key/<name>`, kept as `kms:<name>`; tested). The S3 smoke: a user refused, then allowed `kms:Decrypt` on `orders`, and still refused `kms:Encrypt` |
| M2 | A table with wrapped keys whose entries held no key yet would have had its new files and manifests written in the clear | In such a table the key length is the table's (`encryption.data-key-length`) whatever its entries hold, or it is left with `ENGINE_KEY_LENGTH` |
| M3 | A KEK due to be replaced while its KMS key is being removed: every run merged everything, then failed at the commit | Checked at planning (`kekNotReplaceable`): the table is left before any work, with `KEK_NOT_REPLACED`. A young KEK under a retiring key is still used. Tested |
| M4 | The KMS API left the key it wrapped, and the key it unwrapped, in buffers not wiped | The body is a `SecretBytes`; Encrypt's `Plaintext` is moved out of the parsed body into one; Decrypt's answer is written straight into one |
| N1 | A body over 64 KiB was answered as S3's XML error | A `ValidationException` in KMS's shape |
| N2 | A 24-byte KEK, and an encrypted table without a snapshot, were told "not held here" | A 24-byte KEK gets `ENGINE_KEY_LENGTH`; a table without a snapshot has nothing to compact and is left without a status, as any other |
| N3 | `alias/orders`, and an ARN of any region or account, name the key `orders` | Kept: it is how SSE-KMS names this server's keys already (`kmsKeyNameOf`); the server has one account and no aliases |
| N4 | Test gaps | **Added:** the stamps of I1, a retiring key with an old KEK and with a young one, a file length read and a negative one refused. **Kept:** a table with wrapped keys whose entries have none (M2's path, which 1.12 does not write); Java reading a KEK this server made (the rotation after 730 days), which the unit test covers and the Java check cannot reach without moving Java's clock |

**CI:** slice 1's run failed once in a cluster smoke ("a write while beta's leader (node 3) is replaced, one try"), in
code M54 does not touch; slice 2's run, of the same tree plus the KMS API, passed it.

## How the fixes were checked

- `ceesafec check` and `fmt --check` are clean, with ceesafec 0.95.50.
- The 662 tests pass, and so do the S3, backup and stop smokes.
- `iceberg_java_check.sh` passes: 171 checks in the clear, 174 with `ENCRYPTED=1`.
- **Found while checking M1's fix:** identity policies took no `kms:` actions, nor a KMS key's ARN, so no user could be
  allowed; both are taken now. The smoke waits 3 seconds after putting the user's policy, as its other IAM checks do.

**Accepted** (5 Dec 2026, the owner: "I accept ADR-0173 and close M54."). `v0.8.0` is tagged after CI and published
(`sha256:1f10608e…`). Its deploy to the boxes is the owner's call, through the deployment repository, since they hold no
tables.
