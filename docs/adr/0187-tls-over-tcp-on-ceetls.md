# ADR-0187: TLS over TCP on ceetls, HTTP/3 still on OpenSSL

**Status:** proposed, 11 Dec 2026, from a trial (below). The owner asked for a study of how to move CosmoStore to ceetls,
after cee-proxy moved (cee-proxy decision 0005, accepted 11 Dec 2026: "use ceetls in production").

## Context

- CosmoStore's TLS is CeeSafe.Web's `web_tls`: OpenSSL 3 through its C shim (ADR-0016). It covers:
  - the S3 port over TLS (`serve --tls-cert/--tls-key`, HTTP/1.1 and h2 by ALPN, ADR-0183), with reloads;
  - a cluster's front and peer ports (ADR-0186), the peer client trusting the cluster's CA (`trustPem`);
  - the HTTPS client of webhooks, replication, inventory and the admin CLI (`deliveryConnector`, the system's roots);
  - HTTP/3's TLS (`serve --http3`, ADR-0184): `web_quic` over ngtcp2 takes a `web_tls.TlsConfig` (`QuicTls.of`).
- **ceetls** (github.com/CeeSafe/ceetls) is TLS 1.2 and 1.3 in CeeSafe, with no C. Its `ceetls_web` package has
  `web_tls`'s API (TlsConfig, TlsAcceptor, TlsConnector, reload, setAlpn, trustPem, trustSystem). cee-proxy 0.1.18
  runs it in production on binfadel, hanan and kinan (TCP only; HTTP/3 stays on web_quic and OpenSSL).
- It has had no outside review. cee-proxy's owner took that risk; this ADR asks the same for CosmoStore.
- **In production, CosmoStore serves no TLS of its own:** on every box it listens in plain HTTP behind cee-proxy
  (`cosmostore:9000`, `127.0.0.1:9200`), and cee-proxy already terminates TLS with ceetls. What changes on the boxes
  is only the client side (webhooks; none configured today) and one C library less on any TLS path.

## Decision (proposed)

1. **`ceetls_web` in place of `web_tls` for TCP**, pinned by commit as cee-proxy pins it (ceetls 8c3e03a, `dir = "web"`).
2. **HTTP/3 stays on `web_quic` and OpenSSL.** `ceetls_http3` cannot share a binary with `web_quic` (the same ngtcp2
   symbols, cee-proxy 0005 §3); moving QUIC means replacing `web_quic` whole, a later decision. OpenSSL stays linked.
3. **The toolchain moves together:** ceesafec 0.95.77 (ceetls's floor) and CeeSafe.Web 63dbf26, the revision
   `ceetls_web` shares `web_core` and `web_transport` with (cee-proxy's pin). CI's `CEESAFE_VERSION` and
   `deploy/pins.env` with it (ADR-0159).
4. **The delivery client's configuration is made on a blocking thread.** `trustSystem` reads the system's roots in
   CeeSafe now, where OpenSSL's C hid the read from the checker, so calling it from async code is N0295. The system's
   roots are kept (operators' own CAs), rather than ceetls's `trustMozilla` (ceetls PR #30, which reads no file).

## The trial (11 Dec 2026, a scratch copy of main at 5d5d9a4, macOS arm64)

The changes, 8 files:

- `ceesafe.toml`: the floor 0.95.77, every CeeSafe.Web `rev` to 63dbf26, `ceetls_web` added.
- `import web_tls` → `import ceetls_web` in `s3/notifications.cee`, `s3/admin.cee`, `cluster/node.cee`,
  `cluster/cluster_file.cee` and two test files. No API was missing.
- `s3/serve.cee` imports both: the TCP listener's configuration, acceptor, watch and reload are `ceetls_web`'s;
  `quicConfig`, `CertWatch.quic` and a `reloadQuicCertificate` of their own are `web_tls`'s.
- `s3/notifications.cee`: `deliveryConfig()` (TlsConfig.client, trustSystem, ALPN http/1.1), and `deliveryConnector`
  async, `await Async.blocking(() => deliveryConfig())`; its five callers `await` it. Without that, `ceesafec check`
  reported N0295 eleven times, every one through `deliveryConnector` → `trustSystem` → ceetls's `readSmallFile`.

Results:

- `ceesafec check`: clean. `ceesafec build`: 3 min 6 s; libssl and libcrypto still linked (web_quic).
- `ceesafec test`: 677 passed, 0 failed.
- `tools/tls_smoke.sh`: all passed (TLS, refusals, stop with a PUT in flight, h2 by ALPN, presigned, multipart, reload,
  HTTP/3 and alt-svc, a reload reaching QUIC).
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
- The Linux build in the release image (deploy/Dockerfile) and CI on the new pins.
- ROADMAP.md, CLAUDE.md's toolchain section and ADR-0016's note on TLS, when it lands.
