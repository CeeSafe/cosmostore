# M47 exit review: a pinned, published release (3 Dec 2026)

**M47 closed, 3 Dec 2026** (the owner: "Yes, I accept ADR-0159 and close M47"), with ADR-0159 accepted.

**M47's exit (ADR-0159):**
- **CeeSafe.Web is pinned by commit** in `ceesafe.toml`, and `ceesafe.lock` holds its hash. `deploy/pins.env` pins
  the release's ceesafec exactly.
- **`cosmostore version`** prints the version, `0.1.0`.
- **A release is a tag.**
  - `deploy/build.sh` emits the C twice from the commit and compares the two.
  - `.github/workflows/release.yml` builds the image once and runs the S3 and stop smokes against it on Linux. Then
    it publishes that image as `ghcr.io/ceesafe/cosmostore:<version>`, which is public.
- **Both boxes run `ghcr.io/ceesafe/cosmostore:0.1.0`:** binfadel from `fd27d80`, hanan from `26dfc94`.

## The review

An independent, read-only review of `2c0f97d..733d6ad`, against ADR-0159 and AGENTS.md, with cee-proxy's `deploy/`
and `docker-publish.yml` as the reference.

- **It found:** no important finding (nothing that published code it should not have), 7 minor findings and 7 nits.
- **It checked these as fine:**
  - **Shell:** both scripts parse; `set -e` holds through the command substitutions; the version extraction works;
    tar's `--no-xattrs` on BSD and GNU.
  - **The image:** the Dockerfile's last stage is the runtime, with `STOPSIGNAL SIGTERM`, bash for the boxes'
    `/dev/tcp` healthcheck, the CA roots and libssl.
  - **The pins:** the tag, version and `VERSION` checks; the lock's 10 packages all at `b14efab`; `BUILD`'s
    extraction.
  - **The perf gate:** its base logic is right for bases pinned by path and by commit.
  - **The rest:** the smoke's `md5sum` fallback; README and AGENTS.md.

| | Finding | Fixed |
|---|---|---|
| M1 | The image pushed was a second build: `build-push-action` rebuilt the runtime with buildx, re-running `apt-get` on `ubuntu:26.04`, so its OpenSSL layer was not the one the smokes ran on | The runtime is built once (`cosmostore:candidate`). `deploy/Dockerfile.check` (new) adds the smokes' tools on top of that image, and that same image is tagged and pushed with `docker push`. buildx and the metadata action are gone; the labels are set at the build |
| M2 | The job's token (`packages: write`) was reachable from the check container: `checkout` left it in `.git/config`, the whole workspace was mounted, and the AWS CLI was fetched unpinned and unchecked | `persist-credentials: false`; only `tools/` is mounted, read-only; the AWS CLI is 2.43.2, its archive checked against a SHA-256 taken from two downloads |
| M3 | "Emit twice and compare" emitted both times into one directory. The Mac's digest (`7930673…`) differs from CI's (`d5c794c…`) for the same commit, against `linkmanifest.py`'s "the same on every machine" | Checked: two emits in two directories give the same C, which holds no paths, so the difference is the platform's, since ceesafec emits for its host. The second emit now goes to another directory. `BUILD` names the platform with the digest, and the runbook and `linkmanifest.py` say the published digest is Linux x64's |
| M4 | The lock was not enforced: a build that re-resolved it would go unnoticed, and `BUILD` was read from the lock after the build | After each emit, `build.sh` compares the lock with the committed one and refuses a difference |
| M5 | A tag could publish a commit CI never passed: the release runs the smokes, not `check` or `test` | On a tag, the release first requires a successful `ci` run for the commit (`gh run list --status success`; `actions: read`) |
| M6 | A manual run pointed at a tag published, against the runbook and the ADR | Publishing needs `github.event_name == 'push'` as well as a `v*` tag (`PUBLISH`) |
| M7 | The `[patch]` check missed `  [ patch ]` and `[patch.x]` | One pattern in `build.sh` and CI: `^[[:space:]]*\[[[:space:]]*patch([].]|[[:space:]])`. It matches all three and not `[patches]` or a comment |
| N1 | `build.sh` took an empty version | Refused |
| N2 | `latest` was pushed for any tag | Not for a prerelease (`*-*`) |
| N3 | CI never checked `pins.env`'s SHA-256; only a release found a wrong one | CI's pins step checks the Linux archive's SHA-256 |
| N4 | ADR-0159 promised a test of `cosmostore version` | Kept: CI checks `VERSION` against the manifest, and the release runs `cosmostore version` against the tag's version. ADR-0159 says so |
| N5 | A perf base older than `d509388`, which had no `CEESAFE_WEB_REF`, now gets no CeeSafe.Web clone | Kept: such a base is months old, and the perf gate compares a push with the commit before it |
| N6 | The actions are pinned to major tags, a major behind cee-proxy's | Kept for `checkout` and `upload-artifact`, as in `ci.yml`. Fixing M1 removed the three Docker actions |
| N7 | The runtime runs as root | Kept: the store's volume on both boxes is root's, and cee-proxy's image runs so too |

## How the fixes were checked

- `bash -n` passes on every `run:` of both workflows, and `sh -n` on `build.sh`.
- `build.sh`, run on a scratch clone:
  - its two emits, in two directories, give one digest;
  - its lock check passes;
  - it refuses a manifest with `  [ patch ]`.
- A manual release run on `dbbb841` (run 47083553052) passed. It built the runtime image once, the S3 smoke and the
  stop smoke passed against its binary, and it skipped the CI gate and the push, as a manual run does. The tag
  path, with its CI gate and push, is first exercised by the next release.
