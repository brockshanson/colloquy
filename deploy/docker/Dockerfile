# syntax=docker/dockerfile:1

FROM debian:bookworm-slim AS dist

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

WORKDIR /src
COPY . .

# hadolint ignore=DL3008
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends make python3; \
    { ./bin/colloquy doctor --preflight --json || [ "$?" -eq 1 ]; } \
      | python3 -c 'import json, sys; print("\n".join(row["name"] for row in json.load(sys.stdin)["data"] if row["class"] != "optional"))' \
      | xargs apt-get install -y --no-install-recommends; \
    make dist; \
    version="$(tr -d '[:space:]' < VERSION)"; \
    mkdir -p /unpacked /stage; \
    tar -xzf "dist/colloquy-${version}.tar.gz" -C /unpacked; \
    make -C "/unpacked/colloquy-${version}" install PREFIX=/usr/local DESTDIR=/stage; \
    rm -rf /var/lib/apt/lists/*

FROM debian:bookworm-slim

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

COPY --from=dist /stage/ /

# hadolint ignore=DL3008
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends python3; \
    { /usr/local/bin/colloquy doctor --preflight --json || [ "$?" -eq 1 ]; } \
      | python3 -c 'import json, sys; print("\n".join(row["name"] for row in json.load(sys.stdin)["data"] if row["class"] != "optional"))' \
      | xargs apt-get install -y --no-install-recommends; \
    /usr/local/bin/colloquy doctor --preflight; \
    COLLOQUY_HTTP=http://127.0.0.1:7777 /usr/local/bin/colloquy doctor --preflight; \
    groupadd --gid 10001 colloquy; \
    useradd --uid 10001 --gid 10001 --no-create-home --home-dir /var/lib/colloquy --shell /usr/sbin/nologin colloquy; \
    install -d -m 0750 -o 10001 -g 10001 /var/lib/colloquy; \
    rm -rf /var/lib/apt/lists/*

ENV COLLOQUY_HOME=/var/lib/colloquy \
    COLLOQUY_DB=/var/lib/colloquy/messages.db \
    COLLOQUY_HTTP_HOST=0.0.0.0 \
    COLLOQUY_HTTP_PORT=7777 \
    COLLOQUY_HTTP_UNSAFE_BIND=1 \
    PYTHONUNBUFFERED=1

VOLUME ["/var/lib/colloquy"]
EXPOSE 7777
USER 10001:10001

HEALTHCHECK --interval=2s --timeout=2s --start-period=3s --retries=15 \
  CMD ["python3", "-c", "import os, sys, urllib.request as u; port = os.environ.get('COLLOQUY_HTTP_PORT') or '7777'; body = u.build_opener(u.ProxyHandler({})).open('http://127.0.0.1:' + port + '/health', timeout=2).read(); sys.exit(0 if body.startswith(b'ok') else 1)"]

CMD ["colloquy", "serve"]
