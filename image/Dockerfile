# Imagen de workspace (INFRA-1748): la imagen del daemon (servidor Orca) + Claude Code con versión
# fijada. Sin harness: el harness llega como plugin que Claude instala al arrancar desde su
# marketplace (managed-settings.json del chart). Ninguna credencial entra aquí.
#
# La base la fija la CI (ARG ORCA_BASE_IMAGE con digest). El npm global deja `claude` en
# /usr/local/bin. La autoactualización de Claude va apagada (versión fijada = la imagen);
# FORCE_AUTOUPDATE_PLUGINS mantiene el auto-update del plugin del harness (autoUpdate del marketplace).
# Default = la base que fija la CI (build.yml la pasa igual por --build-arg): sin default,
# buildkit avisa InvalidDefaultArgInFrom y un `docker build` suelto sin arg no arranca.
ARG ORCA_BASE_IMAGE=harbor.lan.e-dani.com/homelab/orca@sha256:7ad6610ea68c703379543df910e6d60afc4b891f5b2e19fe7e47ee42e1bc53e2
# INFRA-1923: sqlite3_rsync para la copia intermedia de las bases grandes (estado.py lo usa si está en el PATH). El
# binario oficial de sqlite.org pide una glibc más nueva que la de la base, así que se compila aquí. Con 3.47 no vale:
# toma el candado de escritura del origen toda la pasada.
FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c AS rsync
RUN apt-get update && apt-get install -y --no-install-recommends gcc libc6-dev python3 ca-certificates
COPY image/sqlite-fuentes.py /tmp/
RUN python3 -I /tmp/sqlite-fuentes.py /tmp/src \
    && gcc -O2 -DSQLITE_ENABLE_DBPAGE_VTAB -I/tmp/src /tmp/src/sqlite3_rsync.c /tmp/src/sqlite3.c \
       -o /usr/local/bin/sqlite3_rsync -lpthread -ldl -lm \
    && sqlite3_rsync --version

FROM ${ORCA_BASE_IMAGE}

ARG CLAUDE_CODE_VERSION
# La imagen base termina en USER 1000; el npm global escribe en /usr/local, así que root y se vuelve.
# --allow-scripts: el npm de la base bloquea los install-scripts de terceros, y el postinstall
# (`node install.cjs`) de claude-code es el que instala el binario `claude` (medido en run 49010222167:
# sin él, "claude: not found"). Es el paquete que fija la versión, no un script arbitrario.
USER root
# --prefix /usr/local: en esta base, `node` es un symlink a /opt/orca/runtimes/node-*/bin/node y npm
# deriva el prefijo global del execPath resuelto → sin --prefix, `claude` caería en
# /opt/orca/runtimes/node-*/bin (fuera del PATH) y el build fallaría con «claude: not found»
# (medido en run 49024430886; reproducido localmente: npm config get prefix sigue al execPath real).
RUN npm install -g --prefix /usr/local --omit=dev --allow-scripts=@anthropic-ai/claude-code "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
    && claude --version | grep -F "${CLAUDE_CODE_VERSION}"

# INFRA-1867: gh autenticado por el envoltorio que lee el token del Secret montado en el pod. El real
# queda en gh.real; company-aprobar busca /usr/local/bin/gh y así también pasa por el envoltorio.
RUN mv /usr/local/bin/gh /usr/local/bin/gh.real
COPY image/gh-credencial.sh /usr/local/bin/gh
RUN chmod 0755 /usr/local/bin/gh

COPY --from=rsync /usr/local/bin/sqlite3_rsync /usr/local/bin/sqlite3_rsync

# INFRA-1884: lo que las sesiones de proyecto usan hoy en el daemon. Solo los programas: kubectl no trae credencial.
# `orca` es el mismo programa que `orca-ide`, con el nombre con el que lo llaman las sesiones.
ARG TARGETARCH
RUN set -eu; \
    case "$TARGETARCH" in \
      amd64) rust=x86_64; \
        kubectl=1e9045ec32bea85da43de85f0065358529ea7c7a152eca78154fba5b58c27d82; \
        kustomize=cb9e31198d3f63b44848bd0afc4c8efc56e6cfef9c93a4a39a211940e6decd61; \
        uv=5ef099434875a9c9178db4c6d058b829f9b0619aaf9258ee38dec848acc216b9 ;; \
      arm64) rust=aarch64; \
        kubectl=c957eb8c4bea27a3bb35b269edd9082e27f027f7b76b20b5bf4afebc726c6d3e; \
        kustomize=9867b76482cfc6d25b546abc1d2b5a32bd137505aba640649b4b378f64f6d68f; \
        uv=8c02faed8eca1fba99194a9ee56c4795ff78d894bb28559cc2898257d7a88fef ;; \
      *) echo "arquitectura no soportada: $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    cd /tmp; \
    curl -fsSLo kubectl "https://dl.k8s.io/release/v1.36.2/bin/linux/$TARGETARCH/kubectl"; \
    curl -fsSLo kustomize.tgz "https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2Fv5.8.3/kustomize_v5.8.3_linux_$TARGETARCH.tar.gz"; \
    curl -fsSLo uv.tgz "https://github.com/astral-sh/uv/releases/download/0.14.0/uv-$rust-unknown-linux-gnu.tar.gz"; \
    printf '%s  %s\n' "$kubectl" kubectl "$kustomize" kustomize.tgz "$uv" uv.tgz | sha256sum -c -; \
    install -m 0755 kubectl /usr/local/bin/kubectl; \
    tar -xzf kustomize.tgz -C /usr/local/bin kustomize; \
    tar -xzf uv.tgz -C /usr/local/bin --strip-components=1; \
    rm kubectl kustomize.tgz uv.tgz; \
    ln -s /opt/orca/bin/orca-ide /usr/local/bin/orca

# Chromium sin pantalla y sus librerías, para que una sesión pruebe su propia interfaz en localhost.
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright
RUN npm install -g --prefix /usr/local --omit=dev playwright@1.64.1 \
    && playwright install --with-deps --only-shell chromium \
    && rm -rf /var/lib/apt/lists/* /root/.npm

ENV DISABLE_AUTOUPDATER=1 \
    FORCE_AUTOUPDATE_PLUGINS=1

USER 1000:1000
WORKDIR /home/orca
