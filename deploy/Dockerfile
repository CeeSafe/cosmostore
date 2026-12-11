# cosmostore's container (ADR-0159 §4), from a release deploy/build.sh packs (this file is copied into it). Stages
# from one base, so the binary is compiled against the libc it runs with (it links no OpenSSL since ADR-0187):
#   - `builder`: gcc and libc's headers. The release workflow compiles the release's C in it with `docker run`
#     (`sh compile.sh` in c/, then the binary moved to the release's root);
#   - `runtime`: the CA roots (webhooks and replication over https://, read by ceetls's trustSystem) and the binary. It is the image
#     published, and the last stage. The workflow builds it once; Dockerfile.check adds the smokes' tools on top of
#     that very image, and the image pushed is the one checked.
# A box names it in its compose file and gives `serve` or `node` its arguments as `command:`.
FROM ubuntu:26.04 AS builder
RUN apt-get update \
    && apt-get install -y --no-install-recommends gcc libc6-dev \
    && rm -rf /var/lib/apt/lists/*

FROM ubuntu:26.04 AS runtime
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/*
COPY cosmostore /usr/local/bin/cosmostore
COPY BUILD /usr/share/cosmostore/BUILD
# `serve` and `node` drain on SIGTERM (ADR-0151): requests in flight finish, a checkpoint is written, exit 0
STOPSIGNAL SIGTERM
ENTRYPOINT ["/usr/local/bin/cosmostore"]
CMD ["version"]
