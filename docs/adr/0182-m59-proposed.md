# ADR-0182: M59 proposed

**Status:** proposed, 6 Dec 2026, after M58 was closed (the owner: "Go ahead and propose M59").

## Context

- **M52 to M58 closed** (ADR-0169 to 0181; `v0.6.0` to `v0.11.0`): tables Iceberg 1.10 and 1.12 encrypt are
  compacted, expired, swept and replicated here, and Java has read every kind of file that maintenance writes into
  them. Left of that work:
  - **A replica's files are under its source's keys** (ADR-0179's revision, ADR-0180 L).
  - **Java 1.10's key-less deletion vectors** no reader opens; replication refuses them. Nothing to build: Iceberg's.
- **Production:**
  - both boxes run `0.4.0`; seven releases since (`0.5.0` to `0.11.0`) go there only by the owner's choice, through
    the deployment repository. None changes what the boxes use (they hold no tables), but each widens the gap a later
    deploy has to cross at once.
  - each backs up every night to the other, and mails the owner when a check fails (M48, M49). A copy has been
    restored once, by hand, on 3 Dec.
- **Still open, as in ADR-0180:** A, restore drills on a timer; B, a second route for the alerts; C,
  `ExistingObjectReplication`; D, a Glue Data Catalog; L, a replica with keys of its own.
- **Kept from earlier milestones, with their reasons:** as ADR-0180, and M58's N3.

## Decision (proposed)

1. **M59 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | Restore drills on a timer | As ADR-0168 A: each box restores the newest copy it holds from the other every week, serves it on a loopback port, and compares 50 public objects byte for byte with what the other box serves now; a seventh `health.py` check fails on a failed or stale drill. **Done when:** CI runs the drill against a good backup and a damaged one, and, once the owner has it deployed, a drill on each box passes from its timer |
   | B | A second route for the alerts | As ADR-0164 B: a relay outside hanan or a dead-man's switch, the owner naming the service |
   | C | `ExistingObjectReplication` | As ADR-0162 B |
   | D | A Glue Data Catalog | As ADR-0158 C |
   | L | A replica with keys of its own | As ADR-0180 L |

2. **The recommendation is A.**
   - **Why A:** the reasons of ADR-0164 to 0180 hold: a backup is only worth the restore it gives; eight releases
     (0.4.0 to 0.11.0) have changed the store since the one restore, by hand; and it is small. With M58, the work on
     encrypted tables has reached its end: A is the next thing production lacks.
   - **Why not L:** as ADR-0180: a second set of keys across every copy, for a gain only where a replica's readers must
     not read its source, which no one has asked for.
   - **Why not B first:** it needs an outside service the owner chooses.
   - **Why not C or D:** no client has asked for C; D waits for a migration.
3. **For A, the questions the design ADR answers:** as ADR-0168 §3.

## For the owner to decide

- **Which item is M59:** A (recommended), B, C, D or L.
- **If B:** which outside service.
- **Apart from M59:** whether to deploy `v0.11.0` to the boxes, through the deployment repository. A's drill runs on
  the boxes only once a release holding it is deployed there.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:** each copy is proved to restore and to serve what production serves, every week.
- **If L is chosen:** a replica's metadata opens only its own rewritten files.
