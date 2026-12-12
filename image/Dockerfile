# Imagen de workspace (INFRA-1748): la imagen del daemon (servidor Orca) + Claude Code con versión
# fijada. Sin harness: el harness llega como plugin que Claude instala al arrancar desde su
# marketplace (managed-settings.json del chart). Ninguna credencial entra aquí.
#
# La base la fija la CI (ARG ORCA_BASE_IMAGE con digest). El npm global deja `claude` en
# /usr/local/bin. La autoactualización de Claude va apagada (versión fijada = la imagen);
# FORCE_AUTOUPDATE_PLUGINS mantiene el auto-update del plugin del harness (autoUpdate del marketplace).
ARG ORCA_BASE_IMAGE
FROM ${ORCA_BASE_IMAGE}

ARG CLAUDE_CODE_VERSION
# La imagen base termina en USER 1000; el npm global escribe en /usr/local, así que root y se vuelve.
USER root
RUN npm install -g --omit=dev "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
    && claude --version | grep -F "${CLAUDE_CODE_VERSION}"

ENV DISABLE_AUTOUPDATER=1 \
    FORCE_AUTOUPDATE_PLUGINS=1

USER 1000:1000
WORKDIR /home/orca
