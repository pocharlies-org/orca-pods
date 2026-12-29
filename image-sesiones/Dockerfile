# prueba de PR desde fork INFRA-2380
# INFRA-2028: imagen del pod de sesiones que no corre ningún servidor Orca (daemon.sshd): Debian con las herramientas de
# las sesiones y openssh-server. Los agentes (claude, codex) y el harness viven en el home; el servidor que un Orca
# instala por ssh, también. Ninguna credencial ni clave de host entra aquí.
FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e AS descargas
ARG GH_VERSION=2.103.2
ARG GH_SHA256=62ccf747115ddc61237efffdde66a3c8f70ba249433dc64f70801089b59c59c8
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl gcc libc6-dev python3
WORKDIR /descargas
RUN set -eu; \
    curl -fsSL --retry 3 -o gh.tar.gz "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_amd64.tar.gz"; \
    echo "${GH_SHA256}  gh.tar.gz" | sha256sum -c -; \
    tar xzf gh.tar.gz; \
    install -m 0755 "gh_${GH_VERSION}_linux_amd64/bin/gh" /usr/local/bin/gh
# INFRA-1923: sqlite3_rsync para la copia intermedia de las bases grandes, como en image/Dockerfile.
COPY image/sqlite-fuentes.py /tmp/
RUN python3 -I /tmp/sqlite-fuentes.py /tmp/src \
    && gcc -O2 -DSQLITE_ENABLE_DBPAGE_VTAB -I/tmp/src /tmp/src/sqlite3_rsync.c /tmp/src/sqlite3.c \
       -o /usr/local/bin/sqlite3_rsync -lpthread -ldl -lm \
    && sqlite3_rsync --version

# node 24 (hooks .ts de las sesiones, auth-proxy) con npm, sobre bookworm.
FROM node:24.23.0-bookworm-slim@sha256:f3690d9da7fcdea20facb2f14f08cbd0f6e442164d8b4bae44f11e850597b48f
# build-essential: el servidor que Orca instala y los repos compilan módulos nativos. El resto, lo que las sesiones ya
# tenían: python3 para los hooks, ffmpeg, fuentes y bibliotecas de Chromium para producir y capturar, poppler para PDF.
RUN apt-get update && apt-get upgrade -y --no-install-recommends \
    && apt-get install -y --no-install-recommends ca-certificates git openssh-client openssh-server tini ripgrep procps less \
       curl jq unzip python3 python3-yaml build-essential bubblewrap ffmpeg libnss3 fontconfig fonts-dejavu-core \
       fonts-liberation fonts-noto-color-emoji poppler-utils libatk1.0-0 libatk-bridge2.0-0 libcups2 libxcomposite1 \
       libxdamage1 libatspi2.0-0 \
    && rm -rf /var/lib/apt/lists/* /etc/ssh/ssh_host_* \
    && userdel -r node \
    && groupadd -g 1000 orca && useradd -u 1000 -g 1000 -m -d /home/orca -s /bin/bash orca
COPY --from=descargas /usr/local/bin/gh /usr/local/bin/gh
COPY --from=descargas /usr/local/bin/sqlite3_rsync /usr/local/bin/sqlite3_rsync
RUN node --version && npm --version && gh --version && python3 -c 'import yaml' && sqlite3_rsync --version && test -x /usr/sbin/sshd

USER 1000:1000
ENV HOME=/home/orca
WORKDIR /home/orca
ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["sleep", "infinity"]
