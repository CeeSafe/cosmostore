# cosmostore's container (ADR-0159 §4), from a release deploy/build.sh packs (this file is copied into it). Stages
# from one base, so the binary is compiled against the OpenSSL it runs with:
#   - `builder`: gcc and OpenSSL's headers. The release workflow compiles the release's C in it with `docker run`
#     (`sh compile.sh` in c/, then the binary moved to the release's root);
#   - `runtime`: OpenSSL, the CA roots (webhooks and replication over https://) and the binary;
#   - `check`: the runtime with what tools/s3_smoke.sh and tools/stop_smoke.sh need, which the workflow runs against
#     this image's own binary before it publishes;
#   - the last stage, the image published: the runtime.
# A box names it in its compose file and gives `serve` or `node` its arguments as `command:`.
FROM ubuntu:26.04 AS builder
RUN apt-get update \
    && apt-get install -y --no-install-recommends gcc libc6-dev libssl-dev \
    && rm -rf /var/lib/apt/lists/*

FROM ubuntu:26.04 AS runtime
RUN apt-get update \
    && apt-get install -y --no-install-recommends libssl3t64 ca-certificates \
    && rm -rf /var/lib/apt/lists/*
COPY cosmostore /usr/local/bin/cosmostore
COPY BUILD /usr/share/cosmostore/BUILD
# `serve` and `node` drain on SIGTERM (ADR-0151): requests in flight finish, a checkpoint is written, exit 0
STOPSIGNAL SIGTERM
ENTRYPOINT ["/usr/local/bin/cosmostore"]
CMD ["version"]

FROM runtime AS check
RUN apt-get update \
    && apt-get install -y --no-install-recommends bash python3 curl unzip lsof procps iproute2 \
    && rm -rf /var/lib/apt/lists/* \
    && curl -fsSL https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip -o /tmp/awscli.zip \
    && cd /tmp && unzip -q awscli.zip && ./aws/install && rm -rf /tmp/awscli.zip /tmp/aws && aws --version
ENTRYPOINT []
CMD ["bash"]

FROM runtime
