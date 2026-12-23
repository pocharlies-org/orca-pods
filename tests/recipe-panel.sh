#!/usr/bin/env bash
# INFRA-1873: el exportador de sesiones de un pod de workspace, sin clúster: lo que pinta pod_manifest y lo que arranca
# in-pod-setup.sh, con Orca y panel de mentira.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
R="$HERE/../chart/orca-pods/files/recipes"
T="$(mktemp -d)"; pids=()
trap 'for p in "${pids[@]}"; do kill -- "-$p" 2>/dev/null; done; rm -rf "$T"' EXIT
bad=0
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1: esperaba «$3», salió «$2»"; bad=$((bad+1)); fi; }

cat > "$T/env.sh" <<'E'
ORCA_PODS_NAMESPACE=ns
ORCA_PODS_WORKSPACE_IMAGE=img
ORCA_PODS_WORKSPACE_SA=ws
ORCA_PODS_RECIPES_CM=rc
ORCA_PODS_MANAGED_SETTINGS_CM=ms
E
touch "$T/kubeconfig"; echo '{}' > "$T/state.json"; echo compartido > "$T/token"; : > "$T/vacio"
export ORCA_PODS_KUBECONFIG="$T/kubeconfig" ORCA_PODS_ENV="$T/env.sh" ORCA_PODS_STATE_FILE="$T/state.json"
pod() { ( . "$R/k8s-lib.sh"; exec 1>&3; ORCA_PODS_PANEL_URL="$1" ORCA_PODS_PANEL_TOKEN_FILE="$2" pod_manifest n1 https://g/r main 6767 ws://x ) 2>/dev/null; }
check "sin panel: el pod no declara nada" "$(pod '' '' | grep -cE 'exportador|PANEL')" 0
check "readiness: cada 1 s, y 15 fallos antes de salir del Service (INFRA-1913)" \
  "$(pod '' '' | sed -n '/^      readinessProbe:$/,/^      livenessProbe:$/p' | grep -E 'periodSeconds|failureThreshold' | tr -d ' ' | paste -sd' ')" \
  "periodSeconds:1 failureThreshold:15"
pod http://panel:1 "$T/token" > "$T/pod"
check "con panel: el puerto por el que lo descubre" "$(grep -A1 'name: exportador$' "$T/pod" | tail -1 | tr -d ' ')" containerPort:19915
suyo="$(printf n1 | openssl dgst -sha256 -hmac compartido | sed 's/.* //')"
check "con panel: el SHA-256 de su token, que es el HMAC-SHA256 del compartido con el nombre del pod" \
  "$(grep -A1 'name: ORCA_PODS_PANEL_TOKEN_SHA256$' "$T/pod" | tail -1 | tr -d ' "' )" \
  "value:$(printf %s "$suyo" | sha256sum | cut -d' ' -f1)"
check "con panel: ni el compartido ni su token entran en el pod" "$(grep -cE "compartido|$suyo" "$T/pod")" 0
check "token vacío: rechazado" "$(pod http://panel:1 "$T/vacio" >/dev/null && echo acepta || echo rechaza)" rechaza
check "sin fichero de token: rechazado" "$(pod http://panel:1 '' >/dev/null && echo acepta || echo rechaza)" rechaza

# Orca de mentira: deja un «orcad» vivo, que es lo que espera in-pod-setup.sh. El exportador de mentira apunta cómo lo llaman.
mkdir -p "$T/bin" "$T/panel"
echo 'sleep 60; :' > "$T/orcad-server.js"
cat > "$T/bin/orca-ide" <<O
#!/bin/sh
bash "$T/orcad-server.js" --port "\$3" --recipe-json >/dev/null 2>&1 &
O
chmod +x "$T/bin/orca-ide"
cat > "$T/panel/exportador.py" <<'P'
import os, sys
with open(os.environ["VISTO"], "w") as f:
    print(*sys.argv[1:], os.environ["LISTEN_HOST"], os.environ["PORT"], os.environ["RC_TOKEN_SHA256"], repr(open(os.environ["RC_TOKEN_FILE"]).read()), file=f)
P
arranca() { # <casa> <url del panel>: in-pod-setup.sh en su grupo de procesos
  mkdir -p "$T/$1"
  HOME="$T/$1" PATH="$T/bin:$PATH" VISTO="$T/$1/visto" REPO_URL="" REPO_REF=main ORCA_PODS_PORT=6767 PAIRING_ADDRESS=ws://x \
    ORCA_PODS_PANEL_URL="$2" ORCA_PODS_PANEL_TOKEN_SHA256=huella setsid bash "$R/in-pod-setup.sh" >"$T/$1/log" 2>&1 &
  pids+=("$!")
}
espera() { for _ in $(seq 100); do grep -qs "$2" "$1" && return; sleep 0.1; done; cat "${1%/*}/log" >&2; }
setsid python3 -c 'import http.server, os, sys
os.chdir(sys.argv[1])
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), http.server.SimpleHTTPRequestHandler)
print(s.server_port, flush=True)
s.serve_forever()' "$T/panel" >"$T/puerto" 2>/dev/null &
panel=$!; pids+=("$panel")
espera "$T/puerto" .
arranca con "http://127.0.0.1:$(cat "$T/puerto")"
espera "$T/con/visto" .
check "el pod arranca el exportador que da el panel, solo con la huella de su token" "$(cat "$T/con/visto")" "--exportador 0.0.0.0 19915 huella ''"
kill "$panel"
arranca sin "http://127.0.0.1:$(cat "$T/puerto")"
espera "$T/sin/log" 'orcad corriendo'
check "panel caído: Orca arranca igual" "$(grep -c 'orcad corriendo' "$T/sin/log")" 1

echo "failures: $bad"
exit $((bad > 0))
