#!/usr/bin/env bash
# El credential helper que pod_manifest pone en el env del pod elige bien el token: el repo de
# git.write con el fichero de escritura y cualquier otra ruta con el de lectura. Lo comprueba git
# de verdad (`git credential fill`) con el env tal como lo deja el kubelet.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/env.sh" <<'EOF'
ORCA_PODS_NAMESPACE=t
ORCA_PODS_WORKSPACE_IMAGE=img
ORCA_PODS_WORKSPACE_SA=sa
ORCA_PODS_RECIPES_CM=r
ORCA_PODS_MANAGED_SETTINGS_CM=ms
ORCA_PODS_GIT_SECRET=leer
ORCA_PODS_GIT_WRITE_SECRET=escribir
ORCA_PODS_GIT_WRITE_REPO=pocharlies-org/orca-pods
EOF

touch "$tmp/kubeconfig"
manifest="$(ORCA_PODS_KUBECONFIG="$tmp/kubeconfig" ORCA_PODS_ENV="$tmp/env.sh" bash -c ". '$here/chart/orca-pods/files/recipes/k8s-lib.sh'; pod_manifest n u r 6767 ws://p" 2>&1)"
# Env del contenedor orca; la ruta del helper en el pod (ConfigMap de la receta) apunta al fichero del repo.
# Sin dependencias en el runner: cada env es `- name:` y en la línea siguiente un `value:` de una línea.
mapfile -t envs < <(printf '%s\n' "$manifest" | awk -v here="$here" '
  /- name: GIT_/ { n = $3; next }
  n != "" && /value:/ { v = $0; sub(/^ *value: */, "", v); gsub(/^["\x27]|["\x27]$/, "", v); gsub(/\$\$/, "$", v); sub(/^\/opt\/orca-pods\/recipes\//, here "/chart/orca-pods/files/recipes/", v); print n "=" v; n = "" }
  { n = "" }')

echo lectura >"$tmp/read"
echo escritura >"$tmp/write"
fill() {
  printf 'protocol=%s\nhost=%s\npath=%s\n\n' "${2:-https}" "${3:-github.com}" "$1" \
    | env -i PATH="$PATH" HOME="$tmp" "${envs[@]}" GIT_TOKEN_FILE="$tmp/read" GIT_WRITE_TOKEN_FILE="$tmp/write" \
        git credential fill | sed -n 's/^password=//p'
}
# Lo que contesta el helper directamente a un servidor u otro esquema: tiene que ser nada.
helper() {
  printf 'protocol=%s\nhost=%s\npath=pocharlies-org/orca-pods.git\n\n' "$1" "$2" \
    | env -i PATH="$PATH" HOME="$tmp" "${envs[@]}" GIT_TOKEN_FILE="$tmp/read" GIT_WRITE_TOKEN_FILE="$tmp/write" \
        bash "$here/chart/orca-pods/files/recipes/git-credencial.sh"
}

fail=0
check() {
  local got; got="$(fill "$1")"
  if [ "$got" = "$2" ]; then echo "ok   $1 -> $got"; else echo "FAIL $1 -> '$got' (esperado $2)"; fail=1; fi
}
check pocharlies-org/orca-pods.git escritura
check pocharlies-org/orca-pods escritura
check pocharlies-org/charlies-harness.git lectura
check pocharlies-org/orca-pods-otro.git lectura
check otra-org/orca-pods.git lectura
# INFRA-1868: otro servidor u otro esquema no recibe token.
check_host() {
  local got; got="$(helper "$1" "$2")"
  if [ -z "$got" ]; then echo "ok   $1 $2 -> sin token"; else echo "FAIL $1 $2 -> '$got' (esperado vacío)"; fail=1; fi
}
check_host https evil.example
check_host http github.com
check_host https github.com.evil.example
exit "$fail"
