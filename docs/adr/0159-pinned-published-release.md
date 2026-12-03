# ADR-0159: a pinned, published release (M47)

**Status:** accepted, 3 Dec 2026 (the owner: "Yes, I accept ADR-0159 and close M47"). Proposed 3 Dec 2026; its
defaults taken by the owner ("Go ahead with these defaults."). M47 is ADR-0158's item A (the owner: "A.").

## Context

- **How a release reaches a box today** (ADR-0158):
  1. a session emits the C in a scratch workspace, from a downloaded ceesafec and a CeeSafe.Web clone at CI's
     `CEESAFE_WEB_REF`;
  2. it copies the C to the box, which compiles it in `cosmostore-builder:26.04` and builds `cosmostore:<commit>`;
  3. the image's tag is changed in the box's compose file (hanan's and binfadel's `/data/cee-proxy/docker-compose.yml`).
  - Only a hand-written `BUILD` file says what built an image, and each box builds its own.
  - hanan runs `26dfc94`; binfadel runs `fd27d80`.
- **CeeSafe.Web is used by path** (`../../CeeSafe.Web/packages/...`), so a build reads whatever checkout sits there.
  - CI clones it at `CEESAFE_WEB_REF`.
  - The lock names only paths, not commits.
- **The compiler** is a floor: `ceesafec = ">=0.95.46"`. CI installs the release `CEESAFE_VERSION` names.
- **cee-proxy's release** (`deploy/` and `.github/workflows/docker-publish.yml`):
  - its libraries are pinned by commit, as git dependencies with `dir` (CeeSafe ADR 0152);
  - `build.sh` emits the C twice from a `git archive` of HEAD and refuses a difference;
  - `linkmanifest.py` copies the packages' C (`web_tls`'s shim) and writes `compile.sh`;
  - the Dockerfile has a `builder` stage and a runtime stage on Ubuntu 26.04;
  - on a `v*` tag, the workflow publishes `vkuttyp/cee-proxy:<version>` and `latest`.
- **CeeSafe's `[patch]`** (ADR 0174, `spec/tooling.md` §4) lets the root manifest point a package at a local path for
  one build. Lockstep work in CeeSafe.Web, as G45's was, still works by adding one.
- **The repository is public** (`CeeSafe/cosmostore`), as CeeSafe.Web is.
- **`cosmostore` has no `version` command;** a running server cannot say what it is.

## Decision (proposed; the defaults are marked)

1. **CeeSafe.Web is pinned by commit** *(default)*. Its six packages become
   `{ git = "https://github.com/CeeSafe/CeeSafe.Web.git", rev = "<b14efab…>", dir = "packages/<name>" }`, as
   cee-proxy's are, and `ceesafe.lock` holds each one's commit and hash.
   - CI drops its clone and `CEESAFE_WEB_REF`: ceesafec fetches the commit.
     - The mixed-version job's old node (`c9d2f0b`) keeps its own pins.
   - Work across both repositories adds a `[patch]` to `../../CeeSafe.Web` while it lasts. `build.sh` and CI refuse a
     manifest with a `[patch]`.
   - Moving CeeSafe.Web is an edit of the `rev`s, then `ceesafec fetch`, with `check`, `test` and the smokes, as
     AGENTS.md says today of `CEESAFE_WEB_REF`.
   - *The other way:* keep the path, and have `build.sh` check out CI's ref beside the export. It is smaller, but a
     build outside `build.sh` would still read whatever checkout is there.
2. **The compiler:**
   - `ceesafe.toml` keeps its floor, so a session or a newer install can still check and test. *(default)*
   - `deploy/pins.env` pins the release exactly: `CEESAFE_VERSION=0.95.46` and the SHA-256 of its
     `ceesafec-linux-x64.tar.gz`, as its `SHA256SUMS` lists it.
   - `build.sh` refuses a ceesafec of another version.
   - CI's `CEESAFE_VERSION` moves with `pins.env`, and a check in CI keeps the two the same.
   - *The other way:* `ceesafec = "=0.95.46"` as cee-proxy's, which makes every local build find that exact compiler.
3. **A version:**
   - `ceesafe.toml`'s version becomes `0.1.0`; the first tag is `v0.1.0`.
   - `cosmostore version` prints `cosmostore 0.1.0`, from a constant in `src/main.cee`.
   - CI checks that the constant and the manifest agree, and the release workflow checks the tag too.
   - The image's `BUILD` file holds:
     - the commit;
     - ceesafec's version;
     - each pinned repository's commit, from the lock;
     - the C's SHA-256.
4. **`deploy/`, adapted from cee-proxy's:**
   - **`build.sh`:**
     - it refuses a dirty tree and a `[patch]`;
     - it emits the C twice from `git archive HEAD` and compares them;
     - it copies the packages' C, through `linkmanifest.py`, and writes `compile.sh`;
     - it packs `out/release/cosmostore-<version>-<commit>.tar.gz` with the `Dockerfile` and `BUILD`.
   - **`Dockerfile`:**
     - `builder` (gcc, OpenSSL's headers), then a runtime on Ubuntu 26.04 (OpenSSL 3, CA roots);
     - `STOPSIGNAL SIGTERM`, since `serve` and `node` drain on it (ADR-0151);
     - `ENTRYPOINT ["/usr/local/bin/cosmostore"]`, `CMD ["version"]`.
     - The boxes' `command:` lines (`serve <dir> <addr> <credentials>`) stay as they are.
   - **The release runs on linux/amd64 only** *(default)*. Both boxes are x86-64.
5. **The image is published to GitHub's registry, `ghcr.io/ceesafe/cosmostore`** *(default)*.
   - **The workflow:** a new `.github/workflows/release.yml`.
     - It runs on a `v*` tag, which publishes `<version>` and `latest`, and on a manual run, which builds and checks
       and pushes nothing.
     - It logs in with the run's own `GITHUB_TOKEN` (`packages: write`), so it needs no new secret.
   - **For the owner, once:** after the first publish, set the package's visibility to public in GitHub's settings,
     as the repository is. Otherwise each box logs in with a read-only token.
   - *The other way:* Docker Hub as `vkuttyp/cosmostore`, beside cee-proxy's. That needs the owner to add
     `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` to this repository.
6. **An image is checked before it is published.** A `check` stage from the runtime adds the AWS CLI and Python, and
   the workflow runs these against the image's own binary, on Linux:
   - the S3 smoke (`tools/s3_smoke.sh`);
   - the stop smoke (`tools/stop_smoke.sh`), since a box stops the container with SIGTERM;
   - `cosmostore version`.
   It pushes only if all of them pass.
   - CI on macOS stays as it is. This is the first run of the smokes on Linux in CI.
7. **The boxes** *(operations, each with the owner's word for that box)*. The image line in that box's
   `/data/cee-proxy/docker-compose.yml` becomes `ghcr.io/ceesafe/cosmostore:<version>`:
   - binfadel first, since it is the further behind (`fd27d80`);
   - then hanan;
   - a backup of the file beside it, the same checks as today's deploys (health, open time, HEAD and GET, an invoice
     link, ZATCA's errors), and the old local image kept for a rollback.
   - Once both run the published image, `cosmostore-builder:26.04` and the old local images can go, with the owner's
     word.
   - `docs/runbooks.md` gains "Releases and deploys": a tag, the workflow, the compose line, a rollback.

## Slices

1. **The pins and the version:**
   - CeeSafe.Web by commit, and the lock;
   - CI without its clone, and its check of `pins.env` against `CEESAFE_VERSION`;
   - `ceesafe.toml` 0.1.0 and `cosmostore version`, with its test;
   - AGENTS.md's toolchain notes.
2. **`deploy/`:** `build.sh`, `pins.env`, `linkmanifest.py`, the Dockerfile with its `check` stage. **Checked:** two
   runs of `build.sh` give the same C's SHA-256, and the image's smokes pass in a local Docker build.
3. **`release.yml`,** first by a manual run. Then the tag `v0.1.0`: the published image's `BUILD` names its commit,
   pins and C's SHA-256.
4. **The boxes,** with the owner's word for each: binfadel, then hanan, and the runbook.
5. **The exit review** (`docs/m47-exit-review.md`).

## For the owner to decide

- **The defaults:**
  - CeeSafe.Web by commit;
  - the compiler's floor kept, with the release pinned in `pins.env`;
  - `0.1.0`;
  - GitHub's registry;
  - linux/amd64 only;
  - binfadel before hanan.
- **Or changes to them.**

## Consequences

- **A release is a tag:**
  - its image is built once, by CI, from pinned inputs;
  - it is checked by the S3 and stop smokes on Linux before it is published;
  - it is named by its version on both boxes.
- **What built an image is recorded in it:** the commit, the compiler, CeeSafe.Web's commit and the C's SHA-256.
- **A local build no longer depends on a checkout beside the repository,** and a scratch workspace needs no
  CeeSafe.Web clone. Lockstep work with CeeSafe.Web adds a `[patch]` for its duration.
- **If the package stays private,** each box needs a read-only token to pull it.

## As built

- **Slice 1:**
  - `ceesafe.toml`'s six CeeSafe.Web packages are git dependencies at `b14efab` with `dir`. `ceesafe.lock` holds the
    ten packages the build reaches, each with its commit and hash.
  - `deploy/pins.env` pins ceesafec 0.95.46 and its Linux archive's SHA-256, from the release's `SHA256SUMS`.
  - `cosmostore version` prints `cosmostore 0.1.0`, from `VERSION` in `src/main.cee`; `ceesafe.toml` says 0.1.0.
  - **CI:**
    - no CeeSafe.Web clone and no `CEESAFE_WEB_REF`;
    - a step that refuses a `[patch]`, and checks `pins.env` against `CEESAFE_VERSION` and `VERSION` against the
      manifest;
    - the perf gate's base clones CeeSafe.Web only when its own `ci.yml` still names a `CEESAFE_WEB_REF`;
    - the mixed-version job's old node (`c9d2f0b`) is unchanged, with its own pins.
  - README's build steps and AGENTS.md's toolchain notes say so.
- **Slice 2:**
  - **`deploy/build.sh`:**
    - it refuses a ceesafec other than `pins.env`'s, a dirty tree and a `[patch]`;
    - it emits the C twice from `git archive HEAD` and compares the two digests;
    - it packs `out/release/cosmostore-<version>-<commit>.tar.gz` with `c/`, the Dockerfile and `BUILD`. `BUILD`
      holds the version, the commit, ceesafec's version, CeeSafe.Web's commit (from the lock) and the C's SHA-256.
  - **`deploy/linkmanifest.py`** copies web_tls's shim into `c/c/` and writes `compile.sh`. It refuses a package C
    file that needs its checkout's directories, since the release has no place for one yet.
  - **`deploy/Dockerfile`:** `builder`, `runtime`, `check` (bash, Python, curl, lsof, iproute2 and the AWS CLI v2),
    then the runtime as the last stage, the one published.
  - **Checked here:**
    - two emits gave one digest (`7930673…`, 2 min 53 s for both);
    - `compile.sh` built the release with clang and Homebrew's OpenSSL, and `cosmostore version` answered.
  - **Docker is not on this machine,** so the image's stages are first built and checked by slice 3's manual run, on
    GitHub's Linux runner.
- **Slice 3:**
  - **`.github/workflows/release.yml`** runs on a `v*` tag, or by hand without pushing. It checks the tag against
    `ceesafe.toml` and `VERSION`, installs the pinned ceesafec with its archive's SHA-256 checked, and runs
    `build.sh`. It then compiles in `builder` and runs `cosmostore version`, the S3 smoke and the stop smoke in
    `check` against the image's binary, with the smoke's host names added. Only then does it build the runtime and,
    on a tag, push `ghcr.io/ceesafe/cosmostore:<version>` and `latest`, labelled with the C's SHA-256.
  - **The first manual run** found one check of the S3 smoke that was not portable: the multipart copy's ETag check
    used macOS's `md5 -q` with no `md5sum` fallback, as every other check has. It is fixed (`209200c`).
  - **The second manual run passed:**
    - `cosmostore 0.1.0`;
    - S3 smoke: all passed;
    - stop smoke: 28 passed.
    These are the first runs of both smokes on Linux in CI.
  - **Slice 1's CI edit** broke the perf gate's base step, with an apostrophe inside `${…:-…}`. It is fixed
    (`92ba5f7`), and every `run:` of both workflows now passes `bash -n`.
  - **`v0.1.0`** (`e66b6da`): its run passed every step and published `ghcr.io/ceesafe/cosmostore:0.1.0` and
    `latest`. The package is public as published: an anonymous token pulls its manifest (200). §5's step for the
    owner is not needed.
- **Slice 4** (the owner: "Go ahead and switch both"):
  - **binfadel,** from `fd27d80`, at 09:55:45Z:
    - healthy in about 8 s; journal replayed 0 records; opened in 0.28 s;
    - `cosmostore version` answers 0.1.0, and `BUILD` names `e66b6da`, ceesafec 0.95.46, CeeSafe.Web `b14efab` and
      the C's SHA-256 `d5c794c…`;
    - HEAD 300/300 and GET 50/50 answered 200, at p50 0.18 ms and 0.44 ms (0.14 ms and 0.73 ms just before);
    - an invoice link through `s3.binfadel` answered 200, and zatca logged no storage errors.
  - **hanan,** from `26dfc94`, at 09:56:12Z:
    - healthy in about 8 s; journal replayed 0 records; opened in 2.84 s;
    - HEAD 300/300 and GET 50/50 answered 200, at p50 0.12 ms and 0.40 ms;
    - an invoice link through `s3.hanan` answered 200, and zatca logged no storage errors.
  - **On each box:** the old container's log was saved, and the compose file backed up
    (`docker-compose.yml.bak-20261203-cosmostore-<old>`). The image is `ghcr.io/ceesafe/cosmostore:0.1.0`, the label
    `cosmostore.release=0.1.0`. The comment that cosmostore installs no SIGTERM handler, stale since M43, now says
    it drains.
  - **The old local images** (`cosmostore:<commit>`, `cosmostore-builder:26.04`) stay for a rollback, until the owner
    says otherwise.
  - **`docs/runbooks.md`** gains "Releases and deploys". Its cluster section no longer says a long copy's early 200
    lacks `x-amz-version-id` (stale since M46).
- **Slice 5, the exit review** (`docs/m47-exit-review.md`): no important finding; 7 minor findings, all fixed.
  - **The image pushed is now the one checked** (M1): the runtime is built once. `deploy/Dockerfile.check` adds the
    smokes' tools on top of that image, which is then pushed with `docker push`. This replaces §4's `check` stage
    and §5's buildx publish.
  - **The token is out of the check container's reach** (M2): `persist-credentials: false`, only `tools/` mounted,
    the AWS CLI pinned with its SHA-256.
  - **The two emits use two directories** (M3). The C's digest is the host platform's, and `BUILD` names the
    platform: the published one is Linux x64's.
  - **The lock is enforced** (M4).
  - **A tag publishes only a commit CI passed** (M5), and **a manual run never publishes** (M6).
  - **One `[patch]` pattern** catches every spelling (M7).
  - **Nits:** an empty version refused; no `latest` for a prerelease; CI checks `pins.env`'s SHA-256. The rest are
    kept with their reasons.
