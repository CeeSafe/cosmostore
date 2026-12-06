# ADR-0180: M58 proposed

**Status:** decided, 6 Dec 2026: M58 is K, Java reads a deletion vector written here (the owner: "K."), designed in
ADR-0181. Proposed the same day, after M57 was closed (the owner: "proropose M58").

## Context

- **M52 to M57 closed** (ADR-0169 to 0179; `v0.6.0` to `v0.11.0`): every maintenance job takes tables Iceberg 1.10
  and 1.12 encrypt: compaction, snapshot expiry, the unreferenced-file sweep, and now replication. Left of that work:
  - **Java has not read a deletion vector written here** (M56's M2, ADR-0178 K): the 1.12 check's table never gives
    a rewrite.
  - **A replica's files are under its source's keys** (ADR-0179's revision): a reader of a replica's metadata can open
    the source's files that share them.
  - **Java 1.10's key-less deletion vectors** no reader opens; replication refuses them. Nothing to build: Iceberg's.
- **Production:**
  - both boxes run `0.4.0`; seven releases since (`0.5.0` to `0.11.0`) go there only by the owner's choice, through
    the deployment repository. None changes what the boxes use (they hold no tables), but each widens the gap a later
    deploy has to cross at once.
  - each backs up every night to the other, and mails the owner when a check fails (M48, M49). A copy has been
    restored once, by hand, on 3 Dec.
- **Still open, as in ADR-0178:** A, restore drills on a timer; B, a second route for the alerts; C,
  `ExistingObjectReplication`; D, a Glue Data Catalog; K, Java reads a deletion vector written here.
- **New since:** ADR-0179's revision, as L.

## Decision (proposed)

1. **M58 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | Restore drills on a timer | As ADR-0168 A: each box restores the newest copy it holds from the other every week, serves it on a loopback port, and compares 50 public objects byte for byte with what the other box serves now; a seventh `health.py` check fails on a failed or stale drill. **Done when:** CI runs the drill against a good backup and a damaged one, and, once the owner has it deployed, a drill on each box passes from its timer |
   | B | A second route for the alerts | As ADR-0164 B: a relay outside hanan or a dead-man's switch, the owner naming the service |
   | C | `ExistingObjectReplication` | As ADR-0162 B |
   | D | A Glue Data Catalog | As ADR-0158 C |
   | K | Java reads a deletion vector written here | As ADR-0178 K: the 1.12 check given a rewrite (a v2 table of Java's with Parquet position deletes, upgraded to v3, and a data file compaction leaves), whose deletion vector Java then reads, its rows as before. A check; no change to the server unless it finds one |
   | L | A replica with keys of its own | Each file a replica rewrites sealed under a key of the replica's, and a 1.12 replica's KEK wrapped under a KMS key the destination names in the replication configuration; a copy taken up, or the next commit's, reads the replica's keys from its live metadata and keeps them for files it already has. **Done when:** the replica's rewritten files do not open under its source's keys, nor the source's under the replica's, and Java reads each replica as M57's check does |

2. **The recommendation is A.**
   - **Why A:** the reasons of ADR-0164 to 0178 hold: a backup is only worth the restore it gives; eight releases
     (0.4.0 to 0.11.0) have changed the store since the one restore, by hand; and it is small.
   - **If the owner prefers to finish the encrypted tables, K:** it is small, needs no change to the server unless it
     finds one, and is the one piece of M56 Java has not read.
   - **Why not L now:** it costs a second set of keys to carry across every copy, for a gain only where a replica's
     readers must not read its source; no one has asked for that, and data files copied as they are share their keys
     either way, as Iceberg's own copies do.
   - **Why not B first:** it needs an outside service the owner chooses.
   - **Why not C or D:** no client has asked for C; D waits for a migration.
3. **For A, the questions the design ADR answers:** as ADR-0168 §3.

## For the owner to decide

- **Which item is M58:** A (recommended), B, C, D, K or L.
- **If B:** which outside service.
- **Apart from M58:** whether to deploy `v0.11.0` to the boxes, through the deployment repository.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:** each copy is proved to restore and to serve what production serves, every week.
- **If K is chosen:** each kind of file an encrypted table's maintenance writes here has been read by Java.
- **If L is chosen:** a replica's metadata opens only its own rewritten files.
