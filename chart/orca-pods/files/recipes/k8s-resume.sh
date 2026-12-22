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
# INFRA-1867: la pareja rol/cuenta Jira sale solo del Service, lo único que sobrevive al suspender
# un workspace local-path (allí se borra el PVC). Sin Service o sin sus anotaciones no se crea nada.
set +e
svc_jira_anotaciones "$name"
svc_jira_estado=$?
set -e
case "$svc_jira_estado" in
  0)
    ORCA_PODS_JIRA_ROLE="$SVC_JIRA_ROL"
    ORCA_PODS_JIRA_CUENTA="$SVC_JIRA_CUENTA"
    export ORCA_PODS_JIRA_ROLE ORCA_PODS_JIRA_CUENTA
    ;;
  1)
    die "resume: no existe el Service $name con las anotaciones del rol Jira: no se puede recuperar la pareja"
    ;;
  *)
    die "resume: el Service $name no lleva las anotaciones orca-pods/jira-role y orca-pods/jira-cuenta: no se puede recuperar la pareja"
    ;;
esac
jira_exigir

echo "resume: pod $name en $NS" >&2
# INFRA-1794: si se suspendió en un Mac, su volumen se borró tras copiarlo a S3: se crea donde caiga
# ahora y se restaura antes de Orca.
restaurar="$(pvc_preparar "$name")"
if [ "$restaurar" = 1 ] && [ -n "${ORCA_PODS_JIRA_ROLE:-}" ]; then
  kubectl -n "$NS" annotate --overwrite pvc "$name" \
    "orca-pods/jira-role=${ORCA_PODS_JIRA_ROLE}" "orca-pods/jira-cuenta=${ORCA_PODS_JIRA_CUENTA}" >&2
fi
kubectl -n "$NS" delete pod "$name" --ignore-not-found --wait=true
pod_manifest "$name" "$repo_url" "$repo_ref" "$port" "$pairing" "$restaurar" | kubectl -n "$NS" apply -f -
wait_ready "$name"
emit_result "$(wait_recipe "$name")" "$name"
