#!/usr/bin/env bash
# Dentro del pod de workspace (como orca, uid 1000): prepara el repo y arranca el servidor de
# entorno de Orca. El JSON de la receta va a ~/.orca/recipe.json (stdout redirigido); los logs,
# a serve.log. Lo invoca el pod como command; las variables vienen del manifiesto del pod.
set -euo pipefail

: "${REPO_URL:?}" "${REPO_REF:?}" "${ORCA_PODS_PORT:?}" "${PAIRING_ADDRESS:?}"
mkdir -p "$HOME/.orca"
# El recipe.json de una ejecución anterior (PVC persistente) no debe leerse como el de esta.
rm -f "$HOME/.orca/recipe.json"

# Credencial de git por credential helper, no por GIT_ASKPASS: Claude Code apaga askpass al clonar
# un marketplace privado. El helper lee el fichero del Secret montado en cada uso, así que un token
# renovado vale sin reiniciar el pod; nunca va en la URL, en .git/config ni en el PVC. Vale para
# clone, fetch, el alta del harness y el git de las sesiones.
export GIT_TERMINAL_PROMPT=0
if [ -n "${GIT_TOKEN_FILE:-}" ]; then
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.helper
  # shellcheck disable=SC2016  # $GIT_TOKEN_FILE se lee cuando git llama al helper, no aquí
  export GIT_CONFIG_VALUE_0='!f() { echo username=x-access-token; printf "password=%s\n" "$(cat "$GIT_TOKEN_FILE")"; }; f'
fi
if [ ! -d "$HOME/repo/.git" ]; then
  [ -s "${GIT_TOKEN_FILE:-/nonexistent}" ] || echo "sin token de git: el clone de un repo privado fallará" >&2
  git clone --branch "$REPO_REF" --single-branch "$REPO_URL" "$HOME/repo"
else
  git -C "$HOME/repo" fetch --force origin "$REPO_REF" \
    && git -C "$HOME/repo" checkout -q -B "$REPO_REF" "origin/$REPO_REF"
fi

# Harness: corre en cada arranque del pod (create y resume) el script de alta del repo del harness.
# El alta es idempotente: instala el plugin en el ~/.claude del PVC si falta y, si ya está, solo lo
# actualiza cuando el marketplace publica versión nueva. Ninguna sesión lo instala ni lo reinstala.
if [ -n "${HARNESS_SETUP_REPO:-}" ]; then
  harness_src="$(mktemp -d)"
  git clone --quiet --depth 1 --branch "${HARNESS_SETUP_REF:-main}" "$HARNESS_SETUP_REPO" "$harness_src"
  CLAUDE_CODE_PLUGIN_PREFER_HTTPS=1 sh "$harness_src/${HARNESS_SETUP_SCRIPT:-alta.sh}"
  rm -rf "$harness_src"
fi
exec orca-ide serve \
  --port "$ORCA_PODS_PORT" \
  --project-root "$HOME/repo" \
  --pairing-address "$PAIRING_ADDRESS" \
  --recipe-json >"$HOME/.orca/recipe.json" 2>"$HOME/.orca/serve.log"
