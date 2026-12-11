# ADR-0187: TLS on ceetls, HTTP/3 included: no OpenSSL

**Status:** proposed, 11 Dec 2026, from a trial (below). The owner asked for a study of how to move CosmoStore to ceetls,
after cee-proxy moved (cee-proxy decision 0005, accepted 11 Dec 2026: "use ceetls in production"; HTTP/3 followed
the same day: "Move HTTP/3 to ceetls").

## Context

- CosmoStore's TLS is CeeSafe.Web's `web_tls`: OpenSSL 3 through its C shim (ADR-0016). It covers:
  - the S3 port over TLS (`serve --tls-cert/--tls-key`, HTTP/1.1 and h2 by ALPN, ADR-0183), with reloads;
  - a cluster's front and peer ports (ADR-0186), the peer client trusting the cluster's CA (`trustPem`);
  - the HTTPS client of webhooks, replication, inventory and the admin CLI (`deliveryConnector`, the system's roots);
  - HTTP/3's TLS (`serve --http3`, ADR-0184): `web_quic` over ngtcp2 takes a `web_tls.TlsConfig` (`QuicTls.of`).
- **ceetls** (github.com/CeeSafe/ceetls) is TLS 1.2 and 1.3 in CeeSafe, with no C. Its `ceetls_web` package has
  `web_tls`'s API (TlsConfig, TlsAcceptor, TlsConnector, reload, setAlpn, trustPem, trustSystem). cee-proxy 0.1.18
  runs it in production on binfadel, hanan and kinan; its main moved HTTP/3 to ceetls_quic and ceetls_http3 the same day.
- It has had no outside review. cee-proxy's owner took that risk; this ADR asks the same for CosmoStore.
- **In production, CosmoStore serves no TLS of its own:** on every box it listens in plain HTTP behind cee-proxy
  (`cosmostore:9000`, `127.0.0.1:9200`), and cee-proxy already terminates TLS with ceetls. What changes on the boxes
  is only the client side (webhooks; none configured today) and one C library less on any TLS path.

## Decision (proposed)

1. **ceetls in place of OpenSSL for all of CosmoStore's TLS**, pinned by commit (ceetls f57159e, its main of 11 Dec; cee-proxy pins f86f388):
   - `ceetls_web` in place of `web_tls`: the S3 port, a cluster's ports, the delivery client;
   - `ceetls_quic` and `ceetls_http3` in place of `web_quic` and `web_http3`, for `serve --http3`. The two QUIC stacks
     cannot share a binary (the same ngtcp2 symbols), so they move together; ceetls PR #29 (f86f388) makes a server's
     `QuicTls` follow its `TlsConfig`, so a reload reaches QUIC as it did.
   - With that, **OpenSSL leaves the build**: the binary links no libssl or libcrypto. ngtcp2 and nghttp3 stay, as
     vendored C (CeeSafeLibs), for HTTP/3.
2. **The toolchain moves together:** ceesafec 0.95.77 (ceetls's floor) and CeeSafe.Web 63dbf26, the revision ceetls
   shares `web_core` and `web_transport` with (cee-proxy's pin). CI's `CEESAFE_VERSION` and `deploy/pins.env` with it
   (ADR-0159); the release image no longer needs `libssl3t64` (deploy/Dockerfile), nor OpenSSL's headers to compile.
3. **The delivery client's configuration is made on a blocking thread.** `trustSystem` reads the system's roots in
   CeeSafe now, where OpenSSL's C hid the read from the checker, so calling it from async code is N0295. The system's
   roots are kept (operators' own CAs), rather than ceetls's `trustMozilla` (ceetls PR #30, which reads no file).

(A first trial kept HTTP/3 on web_quic and OpenSSL, as cee-proxy 0.1.18 first did; it passed the same checks. It
needed both `TlsConfig` types in serve.cee. The step below is simpler: serve.cee only changes its imports.)

## The trial (11 Dec 2026, a scratch copy of main at 5d5d9a4, macOS arm64)

The changes (branch `ceetls-trial`, not pushed):

- `ceesafe.toml`: the floor 0.95.77, every CeeSafe.Web `rev` to 63dbf26; `web_tls`, `web_quic` and `web_http3` out,
  `ceetls_web`, `ceetls_quic` and `ceetls_http3` in.
- Imports only, in `s3/serve.cee`, `s3/notifications.cee`, `s3/admin.cee`, `cluster/node.cee`,
  `cluster/cluster_file.cee` and two test files. No API was missing. `--http3`'s start-up message no longer names
  OpenSSL 3.5.
- `s3/notifications.cee`: `deliveryConfig()` (TlsConfig.client, trustSystem, ALPN http/1.1), and `deliveryConnector`
  async, `await Async.blocking(() => deliveryConfig())`; its five callers `await` it. Without that, `ceesafec check`
  reported N0295 eleven times, every one through `deliveryConnector` → `trustSystem` → ceetls's `readSmallFile`.

Results (macOS arm64, ceesafec 0.95.77):

- `ceesafec check`: clean; `fmt --check`: clean. `otool -L out/cosmostore`: libSystem only.
- `ceesafec test`: 677 passed, 0 failed (both trials).
- `tools/tls_smoke.sh`: all passed (TLS, refusals, stop with a PUT in flight, h2 by ALPN, presigned, multipart, reload,
  HTTP/3 with curl, alt-svc, a reload reaching QUIC).
- `tools/cluster_tls_smoke.sh`: 40 passed, 0 failed (front and peer TLS, the peer certificate's address checked,
  SSE-C, reloads).

## Differences to know (from cee-proxy 0005 and ceetls)

- Keys with explicit curve parameters are refused (RFC 5480). The smokes' keys are named curves (OpenSSL 3's default).
- As a client, ceetls requires a TLS 1.2 server's extended master secret, with no switch: a webhook endpoint on an
  old TLS 1.2 stack without EMS would fail where OpenSSL connected. TLS 1.3 endpoints are unaffected.
- The server side: TLS 1.2 clients without EMS are refused unless `setRequireExtendedMasterSecret(false)`; cee-proxy
  turned it off for old Windows and LibreSSL clients. CosmoStore's S3 clients (AWS SDKs, rclone, curl) all send EMS,
  so this proposal keeps ceetls's default (required) unless the owner wants cee-proxy's choice.
- Suites: TLS 1.3, and ECDHE with AES-GCM or ChaCha20 for TLS 1.2, which `web_tls` allowed too.

## Still to do before acceptance

- A benchmark against OpenSSL on Linux (binfadel, as cee-proxy's `ceetls_ab`): handshakes, PUT/GET over HTTP/1.1
  and h2.
- The Linux build in the release image (deploy/Dockerfile without libssl, deploy/build.sh and linkmanifest.py without
  OpenSSL) and CI on the new pins (brew's openssl@3 no longer needed but for curl's HTTP/3).
- ROADMAP.md, CLAUDE.md's toolchain section and ADR-0016's note on TLS, when it lands.
