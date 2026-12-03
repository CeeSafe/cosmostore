# M46 exit review: a long copy's answer whole, and the recorded items of M38 to M41 (3 Dec 2026)

**M46 closed, 3 Dec 2026** (the owner: "Yes, I accept ADR-0157 and close M46"), with ADR-0157 accepted.

**M46's exit (ADR-0157):**
- **A long copy's early 200** carries what a 200 within the time carries: the new version's id, the source's version,
  the encryption.
  - On `serve`, the version id is drawn before the copy.
  - On a cluster, a plan step before the copy decides the head.
  - An error within the time carries none of them, and an `<Error>` after the 200 names its request (M41 B3, B2, B5).
- **A kept-alive answer's write is never cancelled mid-flush** (M41 B1).
- **Space and prepared copies:**
  - prepared copies reserve their space (M40 B2);
  - they are dropped when they expire or the node stops leading (M40 B5);
  - an old leader's whole answer is bounded overall (M38 B1).
- **The tests not written of M38 to M41** are written, or kept with their reasons. Writing them found a part of an
  aborted upload answered `InvalidPart`, which is fixed.

## The review

An independent, read-only review of `8017619..e409f4b`, against ADR-0157 and AGENTS.md. It found 1 important
finding, 3 minor ones and 3 nits, and checked these as fine:
- **Injection:** a client's `x-cosmo-*` fields are dropped by the front unless the node's stamp holds, and the facts
  field is only in the stamped list. On `serve`, the plan's fields are never read.
- **The plan's authorization:**
  - the destination is authorized before `copyObject` and `uploadPartCopy`;
  - the source by `authorizeSource`, or by its own shard;
  - the plan runs after the leader's `leads` check, outside the gate.
- **Version ids:** every commit path goes through `versionIdOf`; `VersionTaken` discards; a prepared copy keeps its
  preset.
- **The gate:** its two-flag protocol is sound, with no deadlock on `serve` or at the front, and the head is set once.
- **Lock order:** the prepared list's lock is let go before the store's is taken, everywhere.
- **Reservations:** released once (`unreserve` saturates), and the space accounting stays consistent.
- **The rest:** `readToEndWithin`'s bound; `putPartWith`'s order (only the order of errors changes); request ids;
  the tools' refactor and the smokes' timing.

| | Finding | Fixed |
|---|---|---|
| I1 | Versioning enabled during a long copy: the copy's null id, drawn before, replaced the key's null version at its commit, the history versioning was turned on to keep. ADR-0157's "as a PUT already under way" was wrong: a PUT decides its id at its commit | `versionIdOf` writes a drawn id only while the bucket's versioning is still Enabled and the id is not null; otherwise it draws as any write does. The early 200's id is then not the one written, which loses nothing. A store test: the null version stays, a drawn id is written, and the same id again is `VersionTaken` |
| M1 | A prepare's reservation, and its spared extents, leaked on a failure between its copy and its listing: parsing the plan's id, allocations, the prepared list's lock | The plan's id is read before the reservation. `preparedParts` makes the rest before it is kept, and a failure releases them. `keepPrepared` releases them on any failure before the copy is listed |
| M2 | In a rolling upgrade, a leader change to an older node between the plan and the copy: that node ignores the plan's id, so the early 200's id is not the one written | Kept, as a limitation of the upgrade's window: the copy is whole and its result is right, only the early head's id differs. No cluster runs mixed versions in production |
| M3 | A new 503: a versioned source written between the plan and the prepare fails the copy (`checkPinnedSource`), where it copied the latest before | Kept, recorded in ADR-0157: the window is milliseconds (or a facts read), the client tries again, and the alternative is a head naming a source version that was not copied |
| N1 | `keepCopyAlive` returned with `writing` set on an allocation failure in the head | `startAnswer` makes the head inside one result, so `endWrite` always follows |
| N2 | The drop pass reads `leads` before it takes the prepared list: a copy prepared just after leadership came back may be dropped, and its commit answers 503 | Kept: the window is one upkeep tick at a change of leader, and the client tries again |
| N3 | A part's plan read the upload's envelope without checking the upload is the request's bucket's and key's | `findUpload` first |

## How the fixes were checked

- `ceesafec check` and `fmt --check` are clean (ceesafec 0.95.46, CeeSafe.Web `b14efab`).
- `ceesafec test`: 604 passed, 0 failed, with the new store test for I1.
- Against the build with the fixes, these pass:
  - the S3 smoke and the cluster S3 smoke (266);
  - the cluster smoke (6) and the cluster stream smoke (17);
  - the stop smoke (28).
