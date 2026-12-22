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

ENV DISABLE_AUTOUPDATER=1 \
    FORCE_AUTOUPDATE_PLUGINS=1

USER 1000:1000
WORKDIR /home/orca
