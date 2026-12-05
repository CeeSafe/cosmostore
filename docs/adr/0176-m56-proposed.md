# ADR-0176: M56 proposed

**Status:** decided, 5 Dec 2026: M56 is H, keyed deletion vectors (the owner: "H."), designed in ADR-0177. Proposed
the same day, after M55 was closed (the owner: "Go ahead and propose M56").

## Context

- **M52 to M55 closed** (ADR-0169 to 0175; `v0.6.0` to `v0.9.0`): tables their engine encrypts, Iceberg 1.10's and
  1.12's, are compacted, expired and swept here as plain ones are. Two gaps are left for them:
  - **Keyed deletion vectors.** Iceberg 1.12 keeps a deletion vector's key in its entry, and Java reads its own; here a
    partition with one is left by compaction (ADR-0171's revision). So a v3 table 1.12 encrypts, the shape its engine
    writes for row-level deletes, is not compacted where it has deletes.
  - **Replication** still leaves every such table (M51).
- **As M55 found:** the data files compaction replaces are freed only once no kept snapshot's manifests name them,
  even as deleted entries, as for a plain table (ADR-0086); a manifest an engine carries forward unchanged keeps them
  named.
- **Production:**
  - both boxes run `0.4.0`; `0.5.0` to `0.9.0` go there only by the owner's choice, through the deployment
    repository;
  - each backs up every night to the other, and mails the owner when a check fails (M48, M49).
- **Still open, as in ADR-0174:**
  - **A, restore drills on a timer.** A copy has been restored once, by hand, on 3 Dec.
  - **B, a second route for the alerts** (the M49 exit review's I1).
  - **C, `ExistingObjectReplication`** (ADR-0077: NotImplemented).
  - **D, a Glue Data Catalog** (ADR-0141).
  - **H, keyed deletion vectors** (ADR-0174 H).
- **New since:** replication of encrypted tables, as J.
- **Kept from earlier milestones, with their reasons:** as ADR-0174, and M55's M4 and N1.

## Decision (proposed)

1. **M56 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | Restore drills on a timer | As ADR-0168 A: each box restores the newest copy it holds from the other every week, serves it on a loopback port, and compares 50 public objects byte for byte with what the other box serves now; a seventh `health.py` check fails on a failed or stale drill. **Done when:** CI runs the drill against a good backup and a damaged one, and, once the owner has it deployed, a drill on each box passes from its timer |
   | B | A second route for the alerts | As ADR-0164 B: a relay outside hanan or a dead-man's switch, the owner naming the service |
   | C | `ExistingObjectReplication` | As ADR-0162 B |
   | D | A Glue Data Catalog | As ADR-0158 C |
   | H | Keyed deletion vectors | As ADR-0174 H: a deletion vector whose entry has a key, as Iceberg 1.12 writes it, read with that key and applied in merges; a v3 table's rewrites write them keyed. **Done when:** in the Iceberg 1.12 check, Java deletes rows of an encrypted v3 table, compaction applies its deletion vectors, and Java reads the rows left |
   | J | Replication of encrypted tables | A table its engine encrypts replicated to another table bucket (ADR-0140) with its files as they are, encrypted, and its keys: entries' keys as they are, and for 1.12's, `encryption-keys` copied, its KEK wrapped by a KMS key the destination holds. **Done when:** a replica of each Java check's encrypted table reads in Java as the source does |

2. **The recommendation is A.**
   - **Why A:** the reasons of ADR-0164 to 0174 hold: a backup is only worth the restore it gives; six releases (0.4.0
     to 0.9.0) have changed the store since the one restore, by hand; and it is small.
   - **If the owner prefers a feature, H:** it is the last piece of what an engine on Iceberg 1.12 writes that
     compaction here does not take, and its parts are built (M53's reading and rewriting of deletion vectors, M52's
     streams). J needs a decision about whose KMS key a replica's keys hang from, which no client has asked for yet.
   - **Why not B first:** it needs an outside service the owner chooses.
   - **Why not C or D:** no client has asked for C; D waits for a migration.
3. **For A, the questions the design ADR answers:** as ADR-0168 §3.

## For the owner to decide

- **Which item is M56:** A (recommended), B, C, D, H or J.
- **If B:** which outside service.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:** each copy is proved to restore and to serve what production serves, every week.
- **If H is chosen:** compaction takes every table an engine on Iceberg 1.10 or 1.12 encrypts.
