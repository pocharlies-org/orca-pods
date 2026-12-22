#!/usr/bin/env bash
# Receta de entorno de Orca (create): levanta el pod del workspace, su PVC y su Service en el
# namespace del daemon, y devuelve el JSON de la receta (stdout; el resto, a stderr).
# Requiere: kubectl (lo aporta el chart al daemon) y la SA del daemon con su Role del namespace.
# El token de git no pasa por aquí: el pod monta el Secret `git.secretName` del chart.
set -euo pipefail
# shellcheck source=k8s-lib.sh
. "$(dirname "$0")/k8s-lib.sh"

name="$(instance_name)"
repo_url="$(url_del_repo)"
repo_ref="$(cfg repoRef main)"
# INFRA-1868: guarda de Secrets antes de crear PVC, Service o pod.
guarda_secrets_proyecto "$repo_url"
port="$(cfg port "${ORCA_PODS_PORT:-6767}")"
pairing="ws://${name}.${NS}.svc.cluster.local:${port}"
mac="$(mac_node)"
[ -z "$mac" ] || mac_permite "$mac" "$name"
# INFRA-1867: valida el rol antes de crear nada (falla cerrado si no está en la matriz).
[ -z "${ORCA_PODS_JIRA_ROLE:-}" ] || [ -z "${ORCA_PODS_JIRA_ROLES:-}" ] || jira_resolver "$ORCA_PODS_JIRA_ROLE"

echo "create: pod $name en $NS" >&2
restaurar="$(pvc_preparar "$name")"
svc_manifest "$name" "$port" | kubectl -n "$NS" apply -f -
if ! reuse_or_recreate "$name"; then
  pod_manifest "$name" "$repo_url" "$repo_ref" "$port" "$pairing" "$restaurar" | kubectl -n "$NS" apply -f -
  wait_ready "$name"
fi
emit_result "$(wait_recipe "$name")" "$name"
