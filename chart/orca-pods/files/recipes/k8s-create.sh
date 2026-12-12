#!/usr/bin/env bash
# Receta de entorno de Orca (create): levanta el pod del workspace, su PVC y su Service en el
# namespace del daemon, y devuelve el JSON de la receta (stdout; el resto, a stderr).
# Requiere: kubectl (lo aporta el chart al daemon), la SA del daemon con su Role del namespace,
# y GH_TOKEN/GITHUB_TOKEN o `gh auth token` para clonar el repo dentro del pod.
set -euo pipefail
# shellcheck source=k8s-lib.sh
. "$(dirname "$0")/k8s-lib.sh"

name="$(instance_name)"
repo_url="$(cfg repoUrl)"
[ -n "$repo_url" ] || die "repoUrl vacío: ponlo en $STATE_FILE (o en ORCA_PODS_REPOURL)"
repo_ref="$(cfg repoRef main)"
port="$(cfg port "${ORCA_PODS_PORT:-6767}")"
pairing="ws://${name}.${NS}.svc.cluster.local:${port}"
token="$(git_token)"
[ -n "$token" ] || echo "aviso: sin token de git; el clone de un repo privado fallará" >&2

echo "create: pod $name en $NS" >&2
pvc_manifest "$name" | kubectl -n "$NS" apply -f -
svc_manifest "$name" "$port" | kubectl -n "$NS" apply -f -
if ! reuse_or_recreate "$name"; then
  pod_manifest "$name" "$repo_url" "$repo_ref" "$port" "$pairing" "$token" | kubectl -n "$NS" apply -f -
  wait_ready "$name"
fi
emit_result "$(wait_recipe "$name")" "$name"
