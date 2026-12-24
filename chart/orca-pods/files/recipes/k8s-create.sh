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
# INFRA-1871: resuelve el sitio del pod (nodeSite o hostname del nodeSelector): nodo local, Mac o clúster.
sitio_resolver
elegir_nodo "$name"
case "$SITIO_TIPO" in
  mac) mac_permite "$SITIO" "$name" ;;
  local)
    [ -n "${ORCA_PODS_WS_S3_BUCKET:-}" ] \
      || die "nodeSite=${SITIO:-$NODO_OBJETIVO} pero esta instalación no copia workspaces a S3 (daemon.state.mode=s3): un workspace allí se copia al suspenderlo"
    ;;
esac
# INFRA-1867: valida rol y cuenta Jira antes de crear nada (falla cerrado si faltan o no están en jira.accounts).
jira_exigir
exigir_tallas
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
    # Cómo nació el pod no cambia al volver a abrirlo.
    ORCA_PODS_SESION_PERSONA="$SVC_PERSONA"
    ;;
  2)
    die "el Service $name no lleva las anotaciones orca-pods/jira-role y orca-pods/jira-cuenta: ciérralo antes de abrirlo con orca-pod.sh cerrar"
    ;;
esac

# INFRA-1871: tope de pods de workspace por nodo, antes de crear nada (ni PVC, ni Service, ni pod).
tope_nodo "$NODO_OBJETIVO" "$name"

# Sin Service ni PVC no hay nada de antes que conservar (un suspendido deja su Service).
nuevo=""
if [ "$svc_jira_estado" = 1 ]; then
  pvc_previo="$(kubectl -n "$NS" get pvc "$name" --ignore-not-found -o jsonpath='{.metadata.name}' 2>&1)" || die "no se pudo leer el PVC $name: $pvc_previo"
  [ -n "$pvc_previo" ] || nuevo=1
elif [ "$(kubectl -n "$NS" get svc "$name" -o jsonpath='{.metadata.annotations.orca-pods/creando}')" = true ]; then
  # La marca la puso un create que no llegó a terminar: lo que hay de ese nombre lo creó él.
  nuevo=1
fi
# El daemon retoma un create que cortó su reinicio: si vuelve a fallar, no deja restos (solo lo marcado).
if [ -n "$nuevo" ] && [ -n "${ORCA_PODS_RETOMA:-}" ]; then
  trap 'trap - EXIT; exit 143' INT TERM
  trap '[ $? = 0 ] || retirar_a_medias "$name"' EXIT
fi

echo "create: pod $name en $NS" >&2
descartar_volumen_caido "$name"
# El Service va antes que el PVC: es quien lleva la marca de lo que aún no ha terminado de crearse.
svc_manifest "$name" "$port" "$nuevo" | kubectl -n "$NS" apply -f -
pvc_preparar "$name"
if ! reuse_or_recreate "$name"; then
  pod_manifest "$name" "$repo_url" "$repo_ref" "$port" "$pairing" | kubectl -n "$NS" apply -f -
  wait_ready "$name" "$nuevo"
fi
receta="$(wait_recipe "$name")"
preparar_rol_pod "$name" "$(printf '%s' "$receta" | jq -er .projectRoot)"
[ -z "$nuevo" ] || kubectl -n "$NS" annotate service "$name" orca-pods/creando- >&2
emit_result "$receta" "$name"
