# M44 exit review: a ranged GET that is never cut off (1 Dec 2026)

**M44 closed, 2 Dec 2026** (the owner: "Yes, I accept ADR-0153 and close M44"), with ADR-0153 accepted.
- **Slice 5:** ten CI runs of the load check in a row (45889d9 to c2b08ed and three reruns).
- **Slice 2:** a short answer's connection is closed, proved in CI (`tools/short_answer_check.sh`).
- **The cut-off's cause: not reproduced.** No cut-off was seen on `serve`, a cluster, a Linux shadow on hanan, or
  hanan itself (12 hours clean, 1 to 2 Dec). It closes as instrumented: the line stays in production, and one that
  names a cause starts a milestone of its own.

**M44's exit (ADR-0153):**
- a GET answer that ends short writes why;
- a reproduction of large ranged reads (`tools/range_check.sh`) runs in CI, on `serve` and through a cluster's
  fronts;
- the load check's elections are fixed: a node no longer hashes large peer bodies on its event loop.

## The review

An independent, read-only review of `7760507..73fe4a3`, against ADR-0153 and AGENTS.md. It found nothing important,
3 minor findings and 5 nits, and checked these as fine:
- the byte counts where a line is written;
- the HMAC, which is the same whether a body is hashed inline or on a blocking thread, and the same for signer and
  checker;
- the body borrows across `await`;
- replay protection: a nonce is still admitted only after its signature holds, under the lock;
- no rule of AGENTS.md broken;
- no secret in a line: the front cuts the query;
- the CI ports;
- the ADR's and the runbook's texts against the code.

| | Finding | Fixed |
|---|---|---|
| M1 | The peer handler hashed every body before any check, so unsigned large bodies sent to a peer port took blocking threads that ticks need | `peerPrecheck`: cluster, sender, time, and the form of nonce and signature, checked before the hash; refused with 403 as before |
| M2 | No line for a failed last flush (`Exchange.finish`) or for the inline object; `sent` counts bytes buffered, not delivered | `finishAnswer` on every GET path and the front's relay (`the last flush to the client failed`); the inline write reports; the ADR and runbook say what `sent` counts |
| M3 | A chunked shard answer's line said `of 0 bytes` | `planned` is optional: `of an undeclared number of bytes`; a test |
| N1 | A failed tick's line put its whole time in "before the loop went on" | `tickOf` sets `ended` on every return (`tickWork` inside it) |
| N2 | A copy read's line named its destination | `readTarget`: the `x-amz-copy-source` when there is one |
| N3 | `range_check.py` raised on a refused connection instead of counting it | counted as FAILED |
| N4 | A line of `range_check.py` over 120 columns | wrapped |
| N5 | `range_check.sh`'s EXIT trap does not run on a signal under dash | INT and TERM exit through it |

## How the fixes were checked

- `ceesafec check` and `fmt --check` are clean.
- `ceesafec test`: 588 passed, 0 failed.
- Against the build with the fixes:
  - the S3 smoke: all passed;
  - the cluster smoke (5) and cluster stream smoke (15);
  - the range check on `serve` (66 answers) and on a cluster of three (33), none short, no server line;
  - the cluster load check with 24 busy processes: 10 passed.
