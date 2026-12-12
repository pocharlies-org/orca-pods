#!/usr/bin/env bash
# Dentro del pod de workspace (como orca, uid 1000): prepara el repo y arranca el servidor de
# entorno de Orca. El JSON de la receta va a ~/.orca/recipe.json (stdout redirigido); los logs,
# a serve.log. Lo invoca el pod como command; las variables vienen del manifiesto del pod.
set -euo pipefail

: "${REPO_URL:?}" "${REPO_REF:?}" "${ORCA_PODS_PORT:?}" "${PAIRING_ADDRESS:?}"
mkdir -p "$HOME/.orca"
# El recipe.json de una ejecución anterior (PVC persistente) no debe leerse como el de esta.
rm -f "$HOME/.orca/recipe.json"

# El askpass vale para clone Y fetch: el PVC conserva el repo y el fetch de un privado también
# necesita credencial. El token nunca va en la URL ni en .git/config.
if [ -n "${GIT_TOKEN:-}" ]; then
  askpass="$(mktemp)"
  chmod 700 "$askpass"
  # x-access-token + el token por GIT_ASKPASS.
  printf '#!/bin/sh\ncase "$1" in\n  *sername*) printf %s x-access-token ;;\n  *) printf %%s "$GIT_TOKEN" ;;\nesac\n' > "$askpass"
  export GIT_ASKPASS="$askpass"
fi
if [ ! -d "$HOME/repo/.git" ]; then
  [ -n "${GIT_TOKEN:-}" ] || { echo "sin GIT_TOKEN: el clone de un repo privado fallará" >&2; }
  GIT_TERMINAL_PROMPT=0 git clone --branch "$REPO_REF" --single-branch "$REPO_URL" "$HOME/repo"
else
  GIT_TERMINAL_PROMPT=0 git -C "$HOME/repo" fetch --force origin "$REPO_REF" \
    && git -C "$HOME/repo" checkout -q -B "$REPO_REF" "origin/$REPO_REF"
fi
[ -n "${GIT_ASKPASS:-}" ] && rm -f "$GIT_ASKPASS"
unset GIT_TOKEN GIT_ASKPASS

exec orca-ide serve \
  --port "$ORCA_PODS_PORT" \
  --project-root "$HOME/repo" \
  --pairing-address "$PAIRING_ADDRESS" \
  --recipe-json >"$HOME/.orca/recipe.json" 2>"$HOME/.orca/serve.log"
