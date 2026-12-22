#!/usr/bin/env bash
# Receta de entorno de Orca (resume): recrea el pod sobre su PVC (el scheduler lo pone en cualquier
# nodo con el volumen disponible; el de un Mac, sobre uno nuevo restaurado de S3) y re-emite el JSON de
# la receta con la dirección de emparejamiento actual.
# Lee el payload de ciclo de vida de Orca por stdin.
set -euo pipefail
# shellcheck source=k8s-lib.sh
. "$(dirname "$0")/k8s-lib.sh"

payload="$(cat)"
name="$(printf '%s' "$payload" | jq -r '.recipeResult?.userData?.resourceId // empty' 2>/dev/null || true)"
[ -n "$name" ] || name="$(instance_name)"

repo_url="$(url_del_repo)"
repo_ref="$(cfg repoRef main)"
# INFRA-1868: guarda de Secrets antes de crear PVC, Service o pod.
guarda_secrets_proyecto "$repo_url"
port="$(cfg port "${ORCA_PODS_PORT:-6767}")"
pairing="ws://${name}.${NS}.svc.cluster.local:${port}"
mac="$(mac_node)"
[ -z "$mac" ] || mac_permite "$mac" "$name"
# INFRA-1867: el rol del pod para remontar su credencial Jira sale de la anotación del PVC.
if [ -z "${ORCA_PODS_JIRA_ROLE:-}" ]; then
  ORCA_PODS_JIRA_ROLE="$(kubectl -n "$NS" get pvc "$name" -o jsonpath='{.metadata.annotations.orca-pods/jira-role}' 2>/dev/null || true)"
  export ORCA_PODS_JIRA_ROLE
fi

echo "resume: pod $name en $NS" >&2
# INFRA-1794: si se suspendió en un Mac, su volumen se borró tras copiarlo a S3: se crea donde caiga
# ahora y se restaura antes de Orca.
restaurar="$(pvc_preparar "$name")"
kubectl -n "$NS" delete pod "$name" --ignore-not-found --wait=true
pod_manifest "$name" "$repo_url" "$repo_ref" "$port" "$pairing" "$restaurar" | kubectl -n "$NS" apply -f -
wait_ready "$name"
emit_result "$(wait_recipe "$name")" "$name"
