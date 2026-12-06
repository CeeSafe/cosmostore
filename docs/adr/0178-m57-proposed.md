# ADR-0178: M57 proposed

**Status:** decided, 6 Dec 2026: M57 is J, replication of encrypted tables (the owner: "J."), designed in ADR-0179.
Proposed the same day, after M56 was closed (the owner: "Go ahead and propose M57").

## Context

- **M52 to M56 closed** (ADR-0169 to 0177; `v0.6.0` to `v0.10.0`): tables Iceberg 1.10 and 1.12 encrypt are
  compacted, expired and swept here, deletes and deletion vectors included. Left of that work:
  - **Replication** still leaves every such table (M51).
  - **Java has not read a deletion vector written here:** the 1.12 check's table never gives a rewrite (M56's M2).
- **Production:**
  - both boxes run `0.4.0`; six releases since (`0.5.0` to `0.10.0`) go there only by the owner's choice, through the
    deployment repository. None changes what the boxes use (they hold no tables), but each widens the gap a later
    deploy has to cross at once.
  - each backs up every night to the other, and mails the owner when a check fails (M48, M49).
- **Still open, as in ADR-0176:**
  - **A, restore drills on a timer.** A copy has been restored once, by hand, on 3 Dec.
  - **B, a second route for the alerts** (the M49 exit review's I1).
  - **C, `ExistingObjectReplication`** (ADR-0077: NotImplemented).
  - **D, a Glue Data Catalog** (ADR-0141).
  - **J, replication of encrypted tables** (ADR-0176 J).
- **New since:** M56's gap, as K.
- **Kept from earlier milestones, with their reasons:** as ADR-0176, and M56's M2, N1 and N2.

## Decision (proposed)

1. **M57 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | Restore drills on a timer | As ADR-0168 A: each box restores the newest copy it holds from the other every week, serves it on a loopback port, and compares 50 public objects byte for byte with what the other box serves now; a seventh `health.py` check fails on a failed or stale drill. **Done when:** CI runs the drill against a good backup and a damaged one, and, once the owner has it deployed, a drill on each box passes from its timer |
   | B | A second route for the alerts | As ADR-0164 B: a relay outside hanan or a dead-man's switch, the owner naming the service |
   | C | `ExistingObjectReplication` | As ADR-0162 B |
   | D | A Glue Data Catalog | As ADR-0158 C |
   | J | Replication of encrypted tables | As ADR-0176 J: a table its engine encrypts replicated with its files as they are, its entries' keys with them, and for 1.12's, its `encryption-keys` with its KEKs wrapped again under a KMS key the destination holds. **Done when:** a replica of each Java check's encrypted table reads in Java as its source does |
   | K | Java reads a deletion vector written here | The 1.12 check made to give a rewrite: a table of Java's whose position deletes become a deletion vector here (a v2 table with Parquet position deletes, upgraded to v3, and a data file compaction leaves), which Java then reads, its rows as before. A check, no change to the server unless it finds one |

2. **The recommendation is A.**
   - **Why A:** the reasons of ADR-0164 to 0176 hold: a backup is only worth the restore it gives; seven releases
     (0.4.0 to 0.10.0) have changed the store since the one restore, by hand; and it is small.
   - **If the owner prefers a feature, J:** the last maintenance job that leaves an encrypted table. Its one choice is
     whose KMS key a replica's keys hang from; the design ADR would make it the destination's, named in the
     replication configuration.
   - **K** is small, and could be done with either: it is evidence for M56, not a feature.
   - **Why not B first:** it needs an outside service the owner chooses.
   - **Why not C or D:** no client has asked for C; D waits for a migration.
3. **For A, the questions the design ADR answers:** as ADR-0168 §3.

## For the owner to decide

- **Which item is M57:** A (recommended), B, C, D, J or K.
- **If B:** which outside service.
- **Apart from M57:** whether to deploy `v0.10.0` to the boxes, through the deployment repository.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:** each copy is proved to restore and to serve what production serves, every week.
- **If J is chosen:** every maintenance job takes tables their engine encrypts.
