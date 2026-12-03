# ADR-0158: M47 proposed

**Status:** decided, 3 Dec 2026: M47 is A (the owner: "A."), designed in ADR-0159. Proposed the same day, after M46
was closed (the owner: "Go ahead with M47").

## Context

- **M46 closed** (ADR-0157):
  - a long copy's early 200 carries the version id, the source's version and the encryption;
  - the recorded items of M38 to M41 are fixed, tested or kept with their reasons.
- **Production:**
  - hanan runs `26dfc94` (M45 and M46) since 3 Dec 2026;
  - binfadel runs `fd27d80` (M43), two milestones behind;
  - no cluster is in production.
- **How a release reaches a box today:**
  1. a session emits the C from a scratch workspace, with a downloaded compiler and a CeeSafe.Web clone;
  2. it copies a tarball to the box, compiles it there in `cosmostore-builder:26.04` and builds the image there;
  3. it changes the tag in the box's `docker-compose.yml`.

  Nothing records which compiler and which CeeSafe.Web built an image but the hand-written `BUILD` file, and each box
  builds its own image.
  - cee-proxy already does this differently. Its `deploy/build.sh` emits the C twice from pinned inputs and compares
    the two, and `.github/workflows/docker-publish.yml` publishes the image to Docker Hub on a `v*` tag. hanan runs
    cee-proxy from `vkuttyp/cee-proxy:<version>`. The owner pointed to that workflow on 3 Dec 2026.
- **Kept from M46, with their reasons** (not a milestone of their own):
  - M2, a rolling upgrade's older leader;
  - M3, a 503 for a source written between plan and prepare;
  - N2, the drop pass's stale `leads`;
  - four tests that need timing the tools cannot give.
- **Remaining from earlier milestones:**
  - Iceberg v3's remaining parts (ADR-0137's C). These still wait for an engine that writes them through a commit
    here.
  - A Glue Data Catalog (ADR-0141), the first half of S3 Tables' migrations.

## Decision (proposed)

1. **M47 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | A pinned, published release | `deploy/` as cee-proxy's: `build.sh` emits the C twice from a commit, with the compiler and CeeSafe.Web pinned, and compares them; a Dockerfile builds and runs it; a workflow publishes the image on a `v*` tag; `ceesafe.toml` gets a real version. **Done when:** a tag publishes an image that CI's smokes pass against, and hanan and binfadel run that image by its tag |
   | B | Iceberg v3's remaining parts | Compaction's position deletes as deletion vectors in a v3 table; multi-argument transforms; lineage on branches. **Done when:** Iceberg Java reads each, in CI |
   | C | A Glue Data Catalog | Glue's databases, tables and partitions, as a Hive table is registered, on `serve` and on a cluster. **Done when:** the CLI and boto3 register a Hive table of Parquet files and read it back. Migrations follow as their own milestone |

2. **The recommendation is A.**
   - **Why A:**
     - Production now holds binfadel's and hanan's ZATCA objects. Every deploy so far was put together by hand in a
       session's scratch directory, from inputs nothing pins.
     - Two boxes build two images, and binfadel is two milestones behind.
     - cee-proxy's build and workflow already show the way, so A is mostly to adapt them.
     - It makes every later milestone's deploy a tag and a pull.
   - **Why not B now:** it still waits for an engine that writes those v3 features.
   - **Why not C now:** it is large, and worth it only if migrations are wanted.
3. **For A, the questions the design ADR answers:**
   - **Pinning CeeSafe.Web:**
     - CosmoStore names CeeSafe.Web by path (`../../CeeSafe.Web/packages`), and CI checks out `CEESAFE_WEB_REF`.
     - The choice is git dependencies by commit with `dir` (CeeSafe ADR 0152, as cee-proxy pins its libraries), or
       `build.sh` checking out CI's ref beside the export.
   - **Pinning the compiler:** `ceesafe.toml`'s `ceesafec` exactly (`=0.95.46`) for a release, as cee-proxy's, or a
     floor kept with the release pinned in `deploy/pins.env`.
   - **The image's name:** `vkuttyp/cosmostore` on Docker Hub beside `vkuttyp/cee-proxy`, or GitHub's registry
     (`ghcr.io/ceesafe/cosmostore`), which needs no new secret.
     - The repository is `CeeSafe/cosmostore`; cee-proxy's Docker Hub secrets are its own.
     - Docker Hub would need the owner to add `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` to CosmoStore's
       repository.
   - **The version:** the first tag (`v0.1.0`), and whether the binary reports it (`cosmostore version`).
   - **The boxes:** moving each box to the published image is an operation, done with the owner's word per box,
     binfadel's first, since it is the further behind.

## For the owner to decide

- **Which item is M47:** A (recommended), B or C.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:**
  - a release is a tag;
  - its image is built once, from pinned inputs, by CI, and checked by the smokes before a box runs it;
  - the boxes stop building their own images.
