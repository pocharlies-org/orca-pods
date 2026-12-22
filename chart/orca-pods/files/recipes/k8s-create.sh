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
# INFRA-1867: valida rol y cuenta Jira antes de crear nada (falla cerrado si faltan o no están en jira.accounts).
jira_exigir
# INFRA-1867: el Service guarda la pareja rol/cuenta (sobrevive al suspender en local-path); si ya
# existe, se compara antes de crear PVC o pod.
set +e
svc_jira_anotaciones "$name"
svc_jira_estado=$?
set -e
case "$svc_jira_estado" in
  0)
    if [ "$SVC_JIRA_ROL" != "${ORCA_PODS_JIRA_ROLE:-}" ] || [ "$SVC_JIRA_CUENTA" != "${J_CUENTA:-}" ]; then
      die "el Service $name es del rol ${SVC_JIRA_ROL:-ninguno} (cuenta ${SVC_JIRA_CUENTA:-ninguna}), no de ${ORCA_PODS_JIRA_ROLE:-ninguno} (cuenta ${J_CUENTA:-ninguna}): ciérralo antes de abrirlo con otro rol"
    fi
    ;;
  2)
    die "el Service $name no lleva las anotaciones orca-pods/jira-role y orca-pods/jira-cuenta: ciérralo antes de abrirlo con orca-pod.sh cerrar"
    ;;
esac

echo "create: pod $name en $NS" >&2
restaurar="$(pvc_preparar "$name")"
svc_manifest "$name" "$port" | kubectl -n "$NS" apply -f -
if ! reuse_or_recreate "$name"; then
  pod_manifest "$name" "$repo_url" "$repo_ref" "$port" "$pairing" "$restaurar" | kubectl -n "$NS" apply -f -
  wait_ready "$name"
fi
emit_result "$(wait_recipe "$name")" "$name"
