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
# Con --recipe-json el lanzador deja orcad-server desligado (lo adopta tini, PID 1) y sale con 0
# (medido en orca-pods-test, 13-12). El contenedor vive lo que viva orcad: tail --pid lo sigue y
# de paso saca serve.log a los logs del contenedor; un TERM del kubelet se le pasa a orcad.
orca-ide serve \
  --port "$ORCA_PODS_PORT" \
  --project-root "$HOME/repo" \
  --pairing-address "$PAIRING_ADDRESS" \
  --recipe-json >"$HOME/.orca/recipe.json" 2>"$HOME/.orca/serve.log"
orcad_pid=""
for p in /proc/[0-9]*; do
  # argv[1] es el script (node .../orcad-server.js); el resto, sus flags. Solo así casa orcad y no
  # cualquier proceso que mencione esas palabras en su línea de comando.
  { IFS= read -r -d '' _ && IFS= read -r -d '' script; } <"$p/cmdline" 2>/dev/null || continue
  case "$script" in *orcad-server.js) ;; *) continue ;; esac
  case "$(tr '\0' ' ' <"$p/cmdline")" in
    *"--port $ORCA_PODS_PORT "*) orcad_pid="${p#/proc/}"; break ;;
  esac
done
[ -n "$orcad_pid" ] || { echo "orcad no quedó corriendo tras serve" >&2; cat "$HOME/.orca/serve.log" >&2; exit 1; }
echo "serve: orcad corriendo (pid $orcad_pid)" >&2
trap 'kill -TERM "$orcad_pid" 2>/dev/null' TERM INT
tail --pid="$orcad_pid" -n +1 -f "$HOME/.orca/serve.log" &
tailer=$!
wait "$tailer" || wait "$tailer"
