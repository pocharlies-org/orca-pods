#!/usr/bin/env bash
# INFRA-1794: un workspace en un Mac. Sin clúster: un kubectl de mentira devuelve el ajuste del panel y
# los pods vivos. Comprueba la colocación (nodeSelector, toleración, label, local-path) y el permiso
# (encendido y bajo tope, sin contarse a sí mismo).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
R="$HERE/../chart/orca-pods/files/recipes"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
cat > "$T/bin/kubectl" <<'K'
#!/bin/sh
case "$*" in *configmap*) printf '%s' "$FAKE_DESIRED";; *"get pods"*) printf '%s' "$FAKE_PODS";; esac
K
chmod +x "$T/bin/kubectl"
cat > "$T/env.sh" <<'E'
ORCA_PODS_NAMESPACE=ns
ORCA_PODS_WORKSPACE_IMAGE=img
ORCA_PODS_STORAGE_CLASS=replicada
ORCA_PODS_NODE_SELECTOR=kubernetes.io/hostname=otro,
ORCA_PODS_WORKSPACE_SA=ws
ORCA_PODS_MACS_CONFIG_NS=panel
ORCA_PODS_PORT=6767
ORCA_PODS_PVC_SIZE=1Gi
ORCA_PODS_WS_CPU=1
ORCA_PODS_WS_MEMORY=1Gi
ORCA_PODS_WS_MEMORY_LIMIT=2Gi
ORCA_PODS_MANAGED_SETTINGS_CM=ms
ORCA_PODS_RECIPES_CM=rc
E
export PATH="$T/bin:$PATH" ORCA_PODS_ENV="$T/env.sh" ORCA_PODS_STATE_FILE="$T/state.json" ORCA_VM_INSTANCE_ID=abc
bad=0
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1: esperaba «$3», salió «$2»"; bad=$((bad+1)); fi; }
render() { ( . "$R/k8s-lib.sh"; exec 1>&3; pvc_manifest n1; echo ---; pod_manifest n1 https://g/r main 6767 ws://x ) 2>/dev/null; }
# Una línea con lo que importa del render: clase del PVC, nodo, toleración y label del Mac.
campos() { awk '
  /storageClassName:/ {sc=$2}
  /kubernetes.io\/hostname:/ {gsub(/"/,"",$2); nodo=$2}
  /key: dedicated/ {tol="tolera"}
  /orca-pods\/mac-workspace:/ {gsub(/"/,"",$2); lab=$2}
  END {print sc, nodo, (tol?tol:"-"), (lab?lab:"-")}'; }
permite() { ( export FAKE_DESIRED="$1" FAKE_PODS="$2"; . "$R/k8s-lib.sh"; mac_permite mac-air n1 && echo ok >&3 ) 2>/dev/null || echo no; }

echo '{"repoUrl":"x"}' > "$T/state.json"
check "sin nodeSite: el clúster de siempre" "$(render | campos)" "replicada otro - -"
echo '{"repoUrl":"x","nodeSite":"mac-air"}' > "$T/state.json"
check "nodeSite: al Mac, con toleración, label y local-path" "$(render | campos)" "local-path mac-air tolera true"
P0='{"items":[]}' P1='{"items":[{"metadata":{"name":"otro"}}]}' PS='{"items":[{"metadata":{"name":"n1"}}]}'
check "Mac apagado: no" "$(permite '{"orca_macs":{"mac-air":{"enabled":false,"tope":3}}}' "$P0")" no
check "sin ajuste: no" "$(permite '' "$P0")" no
check "encendido con tope 0: no" "$(permite '{"orca_macs":{"mac-air":{"enabled":true,"tope":0}}}' "$P0")" no
check "encendido y cabe: sí" "$(permite '{"orca_macs":{"mac-air":{"enabled":true,"tope":2}}}' "$P1")" ok
check "encendido y lleno: no" "$(permite '{"orca_macs":{"mac-air":{"enabled":true,"tope":1}}}' "$P1")" no
check "resume no se cuenta a sí mismo" "$(permite '{"orca_macs":{"mac-air":{"enabled":true,"tope":1}}}' "$PS")" ok
echo "failures: $bad"
exit $((bad > 0))
