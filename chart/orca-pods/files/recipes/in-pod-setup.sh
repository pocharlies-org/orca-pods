#!/usr/bin/env bash
# Dentro del pod de workspace (como orca, uid 1000): prepara el repo y arranca el servidor de
# entorno de Orca. El JSON de la receta va a ~/.orca/recipe.json (stdout redirigido); los logs,
# a serve.log. Lo invoca el pod como command; las variables vienen del manifiesto del pod.
set -euo pipefail

: "${REPO_URL?}" "${REPO_REF:?}" "${ORCA_PODS_PORT:?}" "${PAIRING_ADDRESS:?}"
mkdir -p "$HOME/.orca"
# El recipe.json de una ejecución anterior (PVC persistente) no debe leerse como el de esta.
rm -f "$HOME/.orca/recipe.json"

# Harness: en cada arranque del pod (create y resume), idempotente; ninguna sesión lo instala.
# INFRA-1913: a la vez que el repo (no comparten ficheros); Orca no arranca hasta que el alta sale bien.
bash "$(dirname "${BASH_SOURCE[0]}")/harness-alta.sh" &
alta=$!

# Credencial de git: el credential helper viene en el env del pod (k8s-lib.sh, pod_manifest) y lee
# el fichero del Secret montado en cada uso; el token nunca va en la URL, en .git/config ni en el PVC.
export GIT_TERMINAL_PROMPT=0
if [ -z "$REPO_URL" ]; then
  # sinRepo: un repo vacío con un commit, que Orca puede registrar como proyecto.
  if ! git -C "$HOME/repo" rev-parse -q --verify HEAD >/dev/null 2>&1; then
    git init -q -b "$REPO_REF" "$HOME/repo"
    git -C "$HOME/repo" -c user.name=orca -c user.email=orca@localhost commit -q --allow-empty -m "workspace sin repo"
  fi
elif [ ! -d "$HOME/repo/.git" ]; then
  [ -s "${GIT_TOKEN_FILE:-/nonexistent}" ] || echo "sin token de git: el clone de un repo privado fallará" >&2
  git clone --branch "$REPO_REF" --single-branch "$REPO_URL" "$HOME/repo"
else
  # Una sesión reanudada sigue en su rama y con sus cambios sin commit: solo se trae lo nuevo del remoto (INFRA-1903).
  git -C "$HOME/repo" fetch --force origin "$REPO_REF" || echo "sin poder traer $REPO_REF de origin: sigo con lo que hay" >&2
fi

# INFRA-1884: la rama y el commit del espacio desde el que se abrió el chat. Una vez: después la rama es de la sesión.
# Sin el commit no arranca: el chat trabajaría sobre otro código sin decirlo.
if [ -n "${REPO_COMMIT:-}" ] && [ ! -e "$HOME/.orca/rama-puesta" ]; then
  git -C "$HOME/repo" cat-file -e "$REPO_COMMIT^{commit}" 2>/dev/null || git -C "$HOME/repo" fetch -q origin "$REPO_COMMIT"
  if [ -n "${REPO_RAMA:-}" ]; then
    git -C "$HOME/repo" checkout -q -B "$REPO_RAMA" "$REPO_COMMIT"
    # La rama puede no existir en origin (nueva, sin commits propios): entonces queda sin upstream.
    if git -C "$HOME/repo" fetch -q origin "+refs/heads/$REPO_RAMA:refs/remotes/origin/$REPO_RAMA" 2>/dev/null; then
      [ "$REPO_RAMA" = "$REPO_REF" ] || git -C "$HOME/repo" remote set-branches --add origin "$REPO_RAMA"
      git -C "$HOME/repo" branch -q --set-upstream-to "origin/$REPO_RAMA"
    fi
  else
    git -C "$HOME/repo" checkout -q --detach "$REPO_COMMIT"
  fi
  touch "$HOME/.orca/rama-puesta"
fi

wait "$alta"
# INFRA-1884: con rol, Orca solo arranca si la cuenta Jira es la que el registro del harness da a ese rol.
no_arranca() {
  echo "cuenta Jira: $1" >&2
  { echo "cuenta Jira: $1" >/dev/termination-log; } 2>/dev/null || true
  exit 1
}
if [ -n "${ORCA_PODS_ROL:-}" ]; then
  esperada="$(python3 -I - "$HOME/.claude/plugins/known_marketplaces.json" "$ORCA_PODS_ROL" <<'PY'
import json, sys

with open(sys.argv[1]) as f:
    clon = json.load(f)["charlies-harness"]["installLocation"]
# SC-9052: el plugin no lleva programas, están en `bin/` de su repo; una ref anterior los tiene en `plugin/bin/`
sys.path[:0] = [clon + "/bin", clon + "/plugin/bin"]
import registro_roles

print(registro_roles.cuentas().get(sys.argv[2], ""))
PY
)" || no_arranca "no se pudo leer el registro de roles del harness para el rol $ORCA_PODS_ROL"
  [ -n "$esperada" ] || no_arranca "el registro de roles del harness no conoce el rol $ORCA_PODS_ROL"
  [ "$esperada" = "${ORCA_PODS_CUENTA:-}" ] \
    || no_arranca "el rol $ORCA_PODS_ROL usa la cuenta $esperada, no ${ORCA_PODS_CUENTA:-ninguna}"
fi
# Sin estos dos, un Claude recién instalado se para en el primer arranque y ningún worker recibe su tarea.
claude_json="$HOME/.claude.json"
[ -s "$claude_json" ] || echo '{}' >"$claude_json"
jq --arg d "$HOME/repo" '.hasCompletedOnboarding = true | .projects[$d].hasTrustDialogAccepted = true' \
  "$claude_json" >"$claude_json.tmp"
mv "$claude_json.tmp" "$claude_json"
# Los workers arrancan con --dangerously-skip-permissions y el aviso los pararía. Solo con harness (INFRA-1835). Desde
# SC-9052 (Dani 30-12) el harness no lleva guarda: en ese modo nada juzga una llamada; el límite es lo que el pod monta.
if [ -n "${HARNESS_SETUP_REPO:-}" ]; then
  settings="$HOME/.claude/settings.json"
  mkdir -p "$HOME/.claude"
  [ -s "$settings" ] || echo '{}' >"$settings"
  tmp="$(mktemp "$settings.XXXXXX")"   # mktemp: 0600
  jq '.skipDangerousModePermissionPrompt = true' "$settings" >"$tmp"
  mv "$tmp" "$settings"
fi
# INFRA-1873: las sesiones de este pod, para el panel de la casa. El programa lo da el propio panel, así hablan la misma
# versión. En segundo plano: si el panel no contesta, la sesión arranca igual y el pod sale en él cuando conteste.
if [ -n "${ORCA_PODS_PANEL_URL:-}" ]; then
  (
    d="$(mktemp -d)"
    curl -fsS --retry 1000 --retry-delay 10 --retry-all-errors -o "$d/exportador.py" "$ORCA_PODS_PANEL_URL/exportador.py"
    export LISTEN_HOST=0.0.0.0 PORT=19915 RC_TOKEN_SHA256="$ORCA_PODS_PANEL_TOKEN_SHA256" RC_TOKEN_FILE=/dev/null RC_CACHE_DIR="$d/cache"
    while :; do
      python3 -I "$d/exportador.py" --exportador || echo "exportador salió ($?); reintento en 5 s" >&2
      sleep 5
    done
  ) &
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
