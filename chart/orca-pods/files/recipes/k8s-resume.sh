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
    ORCA_PODS_SESION_PERSONA="$SVC_PERSONA"
    ;;
  1)
    die "resume: no existe el Service $name con las anotaciones del rol Jira: no se puede recuperar la pareja"
    ;;
  *)
    die "resume: el Service $name no lleva las anotaciones orca-pods/jira-role y orca-pods/jira-cuenta: no se puede recuperar la pareja"
    ;;
esac
jira_exigir
exigir_tallas
# INFRA-1871: tope de pods de workspace por nodo antes de recrear nada.
tope_nodo "$NODO_OBJETIVO" "$name"

# INFRA-1884: un pod que ya corre se reutiliza (un suspend fallido no lo apaga): recrearlo cortaría su trabajo.
vivo=""
if [ -z "$VOLUMEN_CAIDO" ]; then
  pod="$(kubectl -n "$NS" get pod "$name" --ignore-not-found -o json 2>&1)" || die "no se pudo leer el pod $name: $pod"
  vivo="$(jq -r 'select(.metadata.deletionTimestamp == null) | .status.containerStatuses[]? | select(.name == "orca" and .state.running != null) | "si"' <<<"$pod")"
fi

if [ -n "$vivo" ]; then
  echo "resume: el pod $name ya está en marcha: se reutiliza" >&2
else
  echo "resume: pod $name en $NS" >&2
  # INFRA-1794: si se suspendió en un nodo local, su volumen se borró tras copiarlo a S3: se crea donde caiga
  # ahora y estado.py restaurar deja el home si el volumen no tiene la marca de restaurado. INFRA-1903: también si el
  # volumen se perdió o su nodo está caído. Sin una copia entera, reanudar sería empezar de cero: falla.
  if [ -n "$VOLUMEN_CAIDO" ]; then
    descartar_volumen_caido "$name"
  elif volumen_local; then
    pvc="$(kubectl -n "$NS" get pvc "$name" --ignore-not-found -o name 2>&1)" || die "no se pudo leer el PVC $name: $pvc"
    [ -n "$pvc" ] || exigir_copia "$name"
  fi
  pvc_preparar "$name"
  # El de una sesión anterior a INFRA-1903 deja de servir si el pod no está Ready.
  svc_manifest "$name" "$port" | kubectl -n "$NS" apply -f -
  kubectl -n "$NS" delete pod "$name" --ignore-not-found --wait=true
  pod_manifest "$name" "$repo_url" "$repo_ref" "$port" "$pairing" | kubectl -n "$NS" apply -f -
fi
wait_ready "$name"
emit_result "$(wait_recipe "$name")" "$name"
