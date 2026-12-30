#!/usr/bin/env bash
# INFRA-1871: cabida de los pods de sesión en la receta y el chart.
# C1: helm template muestra 1Gi de reserva, priorityClassName y limits.cpu de los values (probado con 1 y 1.5).
# C2/C5: nodo local no Mac (localNodes: local-path, con taint opcional role=edge:NoSchedule, copia a S3 al
#   suspender y restauración al reanudar), nodeSite de clúster (atlantic, Longhorn, sin copia) y Mac (label y
#   toleración dedicated=mac solo en el pod que sube su copia).
# C3: si la copia a S3 falla, no se borra el PVC y el error dice que el volumen se queda en el nodo.
# C4: tope de pods por nodo antes de crear nada, con cuántos hay y qué hacer.
# Sin clúster: kubectl de mentira y helm template.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
R="$HERE/../chart/orca-pods/files/recipes"
CHART="$HERE/../chart/orca-pods"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
bad=0
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1: esperaba «$3», salió «$2»"; bad=$((bad+1)); fi; }

mkdir -p "$T/bin"
cat > "$T/bin/kubectl" <<'K'
#!/bin/sh
echo "kubectl $*" >> "$FAKE_LOG"
case "$*" in
  *"get pvc"*) [ "${FAKE_PVC_API_ERR:-}" = 1 ] && { echo "Unable to connect to the server: fake" >&2; exit 1; } ;;
esac
case "$*" in
  *configmap*) printf '%s' "${FAKE_DESIRED:-}";;
  *"get node "*) printf True;;
  *"get pods"*) if [ -n "${FAKE_PODS:-}" ]; then printf '%s' "$FAKE_PODS"; else printf '{"items":[]}'; fi;;
  *"get svc"*orca-pods/creando*) printf '%s' "${FAKE_CREANDO:-}";;
  *"get svc"*) printf '%s' "${FAKE_SVC:-}";;
  *"get pvc"*metadata.name*) if [ -n "${FAKE_PVC_CLASS:-}" ] || [ -n "${FAKE_PVC_NODE:-}" ] || [ -n "${FAKE_PVC_ROL:-}" ] || [ -n "${FAKE_PVC_CUENTA:-}" ]; then printf 'n1'; fi;;
  *"get pvc"*storageClassName*) [ -n "${FAKE_PVC_CLASS:-}" ] || exit 1; printf '%s' "$FAKE_PVC_CLASS";;
  *"get pvc"*selected-node*) printf '%s' "${FAKE_PVC_NODE:-}";;
  *"get pvc"*jira-role*) printf '%s' "${FAKE_PVC_ROL:-}";;
  *"get pvc"*jira-cuenta*) printf '%s' "${FAKE_PVC_CUENTA:-}";;
  *"get pvc"*) exit 0;;
  *"get pod"*status.phase*) printf '%s' "${FAKE_FASE:-}";;
  *"get pod "*PodScheduled*) printf '%s' "${FAKE_SIN_SITIO:-}";;
  *"get pod "*) exit 1;;
  *"apply -f -"*) cat >> "$FAKE_LOG";;
  *recipe.json*) printf '{"pairingCode":"orca://pair?code=x","projectRoot":"/home/orca/repo"}\n';;
  *"wait "*PodScheduled*) [ -z "${FAKE_SIN_SITIO:-}" ] || exit 1 ;;
  *"wait "*Initialized*) [ -z "${FAKE_NO_ARRANCA:-}" ] || exit 1 ;;
  *"wait "*|*"wait -n"*) ;;
  *"delete pod "*|*"logs "*) ;;
  *"annotate service "*) [ "${FAKE_ANNOTATE_ERR:-}" != 1 ] || exit 1 ;;
esac
K
chmod +x "$T/bin/kubectl"
cat > "$T/env.sh" <<'E'
ORCA_PODS_NAMESPACE=ns
ORCA_PODS_WORKSPACE_IMAGE=img
ORCA_PODS_WORKSPACE_SA=ws
ORCA_PODS_STORAGE_CLASS=replicada
ORCA_PODS_NODE_SELECTOR=
ORCA_PODS_MACS_CONFIG_NS=
ORCA_PODS_MACS_CONFIG_CM=model-routing
ORCA_PODS_PVC_SIZE=1Gi
ORCA_PODS_WS_CPU=250m
ORCA_PODS_WS_MEMORY=1Gi
ORCA_PODS_WS_MEMORY_LIMIT=4Gi
ORCA_PODS_WS_CPU_LIMIT=1.5
ORCA_PODS_PRIORITY_CLASS=preemptible
ORCA_PODS_LOCAL_NODES="sauvage|local-path|role=edge:NoSchedule"
ORCA_PODS_MAX_PODS_PER_NODE=0
ORCA_PODS_MANAGED_SETTINGS_CM=ms
ORCA_PODS_RECIPES_CM=rc
ORCA_PODS_WS_S3_BUCKET=b
ORCA_PODS_WS_S3_ENDPOINT=e
ORCA_PODS_WS_S3_REGION=r
ORCA_PODS_WS_S3_PREFIX=pfx/workspaces
ORCA_PODS_WS_S3_SECRET=s3
ORCA_PODS_WS_S3_MAX_BYTES=100
ORCA_PODS_WS_S3_PUT_TIMEOUT=1
ORCA_PODS_WS_S3_THREADS=1
ORCA_PODS_WS_S3_RATE_LIMIT=20M
ORCA_PODS_ESTADO_CM=estado
ORCA_PODS_JIRA_ACCOUNTS="maker:sec-maker:1 devops:sec-maker:1"
ORCA_PODS_GIT_SECRET=""
E
# env_con <nombre> <línea>...: env.sh con líneas extra al final (las variables de env.sh se leen al hacer source,
# así que un override por entorno antes de sourcear no vale en los tests).
env_con() {
  local n="$1"; shift
  cp "$T/env.sh" "$T/env-$n.sh"
  printf '%s\n' "$@" >> "$T/env-$n.sh"
  printf '%s' "$T/env-$n.sh"
}
touch "$T/kubeconfig"
export PATH="$T/bin:$PATH" ORCA_PODS_KUBECONFIG="$T/kubeconfig" ORCA_PODS_ENV="$T/env.sh" \
  ORCA_PODS_STATE_FILE="$T/state.json" FAKE_LOG="$T/log"
: > "$T/state.json"

# --- C1: chart (env.sh que renderiza helm con values-test) ---
if command -v helm >/dev/null 2>&1; then
  cat > "$T/base.yaml" <<'V'
image:
  daemon: {repository: "registry.example.com/orca@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}
  workspace: {repository: "registry.example.com/orca-workspace@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}
  kubectl: {downloadUrl: "https://dl.k8s.io/release/v1.35.0/bin/linux/amd64/kubectl"}
V
  cm() { helm template t "$CHART" "$@" -s templates/configmaps.yaml 2>/dev/null; }
  envval() { grep -m1 -E "^    $1=" "$T/cm.yaml" | sed -E "s/^    $1=//; s/^\"//; s/\"$//"; }
  cm -f "$CHART/values-test.yaml" > "$T/cm.yaml"
  check "C1 values-test: reserva de memoria 1Gi" "$(envval ORCA_PODS_WS_MEMORY)" 1Gi
  check "C1 values-test: límite de memoria 4Gi sin cambiar" "$(envval ORCA_PODS_WS_MEMORY_LIMIT)" 4Gi
  check "C1 values-test: request de CPU 150m" "$(envval ORCA_PODS_WS_CPU)" 150m
  check "C1 values-test: priorityClassName resident" "$(envval ORCA_PODS_PRIORITY_CLASS)" resident
  check "C1 values-test: NODE_SELECTOR a atlantic" "$(envval ORCA_PODS_NODE_SELECTOR)" "kubernetes.io/hostname=atlantic,"
  check "C1 values-test: limits.cpu de los values" "$(envval ORCA_PODS_WS_CPU_LIMIT)" 2
  check "C1 values-test: pvcSize 10Gi" "$(envval ORCA_PODS_PVC_SIZE)" 10Gi
  check "C1 values-test: nodos locales atlantic y ubuntu (local-path, sin taint)" "$(envval ORCA_PODS_LOCAL_NODES)" "atlantic|local-path ubuntu|local-path"
  check "C1 values-test: tope por nodo" "$(envval ORCA_PODS_MAX_PODS_PER_NODE)" 16
  cm -f "$CHART/values-test.yaml" --set-string workspace.localNodes.atlantic.taint=role=edge:NoSchedule > "$T/cm.yaml"
  check "C1 chart: taint opcional, con taint se conserva" "$(envval ORCA_PODS_LOCAL_NODES)" "atlantic|local-path|role=edge:NoSchedule ubuntu|local-path"
  check "C1 values-test: copia de workspace con 1 proceso" "$(envval ORCA_PODS_WS_S3_THREADS)" 1
  check "C1 values-test: copia de workspace limitada a 20 MB/s" "$(envval ORCA_PODS_WS_S3_RATE_LIMIT)" 20M
  cm -f "$CHART/values-test.yaml" --set-string workspace.resources.limits.cpu=1 > "$T/cm.yaml"
  check "C1 limits.cpu paramétrico: 1" "$(envval ORCA_PODS_WS_CPU_LIMIT)" 1
  cm -f "$CHART/values-test.yaml" --set-string workspace.resources.limits.cpu=1.5 > "$T/cm.yaml"
  check "C1 limits.cpu paramétrico: 1.5" "$(envval ORCA_PODS_WS_CPU_LIMIT)" 1.5
  cm -f "$CHART/values-test.yaml" --set workspace.s3Threads=null --set workspace.s3RateLimit=null > "$T/cm.yaml"
  check "C1 por defecto (values.yaml): copia con 1 proceso" "$(envval ORCA_PODS_WS_S3_THREADS)" 1
  check "C1 por defecto (values.yaml): copia limitada a 20 MB/s" "$(envval ORCA_PODS_WS_S3_RATE_LIMIT)" 20M
  cm -f "$T/base.yaml" > "$T/cm.yaml"
  check "C1 por defecto: reserva de memoria 1Gi" "$(envval ORCA_PODS_WS_MEMORY)" 1Gi
  check "C1 por defecto: sin priorityClassName" "$(envval ORCA_PODS_PRIORITY_CLASS)" ""
  check "C1 por defecto: sin límite de CPU" "$(envval ORCA_PODS_WS_CPU_LIMIT)" ""
  check "C1 por defecto: sin nodos locales" "$(envval ORCA_PODS_LOCAL_NODES)" ""
  check "C1 por defecto: tope por nodo 0" "$(envval ORCA_PODS_MAX_PODS_PER_NODE)" 0
  if command -v helm >/dev/null 2>&1; then
    helm template t "$CHART" -f "$CHART/values-test.yaml" -s templates/daemon.yaml > "$T/daemon.yaml" 2>/dev/null
    check "C1 daemon sin ESTADO_HILOS ni ESTADO_LIMITE" "$(grep -c 'ESTADO_HILOS\|ESTADO_LIMITE' "$T/daemon.yaml")" 0
  fi
  helm lint "$CHART" -f "$CHART/values-test.yaml" >/dev/null 2>&1; check "C6 helm lint values-test" "$?" 0
  helm lint "$CHART" -f "$T/base.yaml" >/dev/null 2>&1; check "C6 helm lint values mínimos" "$?" 0
  helm template t "$CHART" -f "$CHART/values-test.yaml" >/dev/null 2>&1; check "C6 helm template values-test" "$?" 0
  helm template t "$CHART" -f "$T/base.yaml" >/dev/null 2>&1; check "C6 helm template values mínimos" "$?" 0
fi

# Variantes de env.sh (se leen al hacer source; los override van al final del fichero).
ENV_LOCAL_SEL="$(env_con lsel 'ORCA_PODS_NODE_SELECTOR=kubernetes.io/hostname=sauvage,')"
ENV_SIN_TAINT="$(env_con sintaint 'ORCA_PODS_LOCAL_NODES="atlantic|local-path"' 'ORCA_PODS_NODE_SELECTOR=kubernetes.io/hostname=atlantic,')"
ENV_NORMAL="$(env_con normal 'ORCA_PODS_NODE_SELECTOR=kubernetes.io/hostname=otro,')"
ENV_PANEL="$(env_con panel 'ORCA_PODS_MACS_CONFIG_NS=panel')"
ENV_TOPE1="$(env_con tope1 'ORCA_PODS_MAX_PODS_PER_NODE=1')"
ENV_SIN_PRIO="$(env_con sinprio 'ORCA_PODS_PRIORITY_CLASS=' 'ORCA_PODS_WS_CPU_LIMIT=')"
ENV_PRIO_MAL="$(env_con priomal 'ORCA_PODS_PRIORITY_CLASS="Mal Clase"')"
ENV_CPU_MAL="$(env_con cpumal 'ORCA_PODS_WS_CPU_LIMIT="1 cpu"')"

# --- pod_manifest: prioridad, límite de CPU y recursos (C1) ---
pod() { ( export ORCA_PODS_ENV="${1:-$ORCA_PODS_ENV}"; . "$R/k8s-lib.sh"; exec 1>&3; pod_manifest n1 https://g/r main 6767 ws://x ) 2>/dev/null; }
check "C1 pod: priorityClassName y límite de CPU de los values" \
  "$(pod | awk '/priorityClassName:/{p=$2} /limits:/{l=1} l&&/cpu:/{c=$2} l&&/memory:/{m=$2} END{print p, c, m}')" "preemptible 1.5 4Gi"
check "C1 pod: reserva 250m/1Gi sin cambiar" \
  "$(pod | awk '/requests:/{r=1} r&&/cpu:/{c=$2} r&&/memory:/{m=$2; exit} END{print c, m}')" "250m 1Gi"
check "C1 pod sin priorityClassName ni límite de CPU: no se ponen" \
  "$(pod "$ENV_SIN_PRIO" | awk '/priorityClassName/{p++} /limits:/{l=1} l&&/^          cpu:/{c++} END{print p+0, c+0}')" "0 0"
# INFRA-1913: el manifiesto sale de un heredoc sin comillas: una comilla invertida o un $(...) en un comentario se
# ejecuta. Con todo encendido (volumen local, S3, proxy, secretos, rol Jira, panel), generarlo no escribe en stderr.
ENV_TODO="$(env_con todo 'ORCA_PODS_NODE_SELECTOR="kubernetes.io/hostname=sauvage"' 'ORCA_PODS_AGENTGATEWAY_ENABLED=true' \
  'ORCA_PODS_AGENTGATEWAY_URL=u' 'ORCA_PODS_AGENTGATEWAY_TOKEN_URL=u' 'ORCA_PODS_AGENTGATEWAY_SECRET=ag' 'ORCA_PODS_AUTH_PROXY_CM=ap' \
  'ORCA_PODS_GIT_SECRET=g' 'ORCA_PODS_GIT_WRITE_SECRET=gw' 'ORCA_PODS_GIT_WRITE_REPO=o/r' 'ORCA_PODS_LITELLM_URL=u' \
  'ORCA_PODS_LITELLM_SECRET=ll' 'ORCA_PODS_TURNO_SECRET=tu' 'ORCA_PODS_FACHADA_URL=u' 'ORCA_PODS_ACTIVADOR_URL=u' \
  'ORCA_PODS_HARNESS_SETUP_REPO=o/r' 'ORCA_PODS_HINDSIGHT_SECRET=hs' 'ORCA_PODS_HINDSIGHT_CA_CM=ca' 'ORCA_PODS_PANEL_URL=u' \
  "ORCA_PODS_PANEL_TOKEN_FILE=$T/token" 'ORCA_PODS_JIRA_ROLE=devops' 'ORCA_PODS_JIRA_CUENTA=maker')"
echo compartido > "$T/token"
for e in "$ORCA_PODS_ENV" "$ENV_TODO"; do
  check "pod_manifest no escribe en stderr (${e##*/})" \
    "$( ( export ORCA_PODS_ENV="$e"; . "$R/k8s-lib.sh"; exec 1>&3; pod_manifest n1 https://github.com/o/r main 6767 ws://x ) 2>&1 >/dev/null )" ""
done
rechaza_pod() { ( export ORCA_PODS_ENV="$1"; . "$R/k8s-lib.sh"; pod_manifest n1 https://g/r main 6767 ws://x >/dev/null ) 2>/dev/null && echo acepta || echo rechaza; }
check "C1 pod de workspace: initContainer restaurar con 1 proceso y 20 MB/s" \
  "$( ( export ORCA_PODS_ENV="$ENV_LOCAL_SEL"; . "$R/k8s-lib.sh"; exec 1>&3; pod_manifest n1 https://g/r main 6767 ws://x ) 2>/dev/null | awk '/name: restaurar/{r=1} r&&/name: ESTADO_HILOS/{h=$0} r&&/name: ESTADO_LIMITE/{l=$0} END{print r+0, (h ~ /"1"/), (l ~ /"20M"/)}')" "1 1 1"
check "C1 priorityClassName con espacios: rechazado" "$(rechaza_pod "$ENV_PRIO_MAL")" rechaza
check "C1 límite de CPU no numérico: rechazado" "$(rechaza_pod "$ENV_CPU_MAL")" rechaza

# --- C2/C5: sitio del pod (nodo local, clúster declarado y Mac) ---
sitio() { ( export ORCA_PODS_ENV="${1:-$ORCA_PODS_ENV}"; . "$R/k8s-lib.sh"; sitio_resolver; exec 1>&3; printf '%s|%s|%s' "$NODO_OBJETIVO" "$SITIO_TIPO" "$SITIO_LOCAL" ) 2>/dev/null; }
pvc() { ( export ORCA_PODS_ENV="${1:-$ORCA_PODS_ENV}"; . "$R/k8s-lib.sh"; exec 1>&3; pvc_manifest n1 ) 2>/dev/null; }
echo '{"repoUrl":"x","nodeSite":"sauvage"}' > "$T/state.json"
check "C2 sitio: nodeSite sauvage es nodo local" "$(sitio)" "sauvage|local|local-path|role=edge:NoSchedule"
check "C2 PVC en nodo local: clase local-path" "$(pvc | awk '/storageClassName:/{print $2}')" local-path
check "C2 pod en nodo local: hostname, toleración role=edge y sin label de Mac" \
  "$(pod | awk '/kubernetes.io\/hostname:/{gsub(/"/,"",$2); n=$2} /key: role/{k=1} /value: edge/{v=1} /effect: NoSchedule/{e=1} /key: dedicated/{d=1} /orca-pods\/mac-workspace/{m=1} END{print n, k+v+e, d+0, m+0}')" "sauvage 3 0 0"
echo '{"repoUrl":"x"}' > "$T/state.json"
check "C2 sitio por nodeSelector: hostname sauvage también es nodo local" \
  "$(sitio "$ENV_LOCAL_SEL")" "sauvage|local|local-path|role=edge:NoSchedule"
check "C2 PVC por nodeSelector local: clase local-path" "$(pvc "$ENV_LOCAL_SEL" | awk '/storageClassName:/{print $2}')" local-path
check "C2 pod por nodeSelector local: toleración role=edge y sin label de Mac" \
  "$(pod "$ENV_LOCAL_SEL" | awk '/key: role/{k=1} /value: edge/{v=1} /key: dedicated/{d=1} /orca-pods\/mac-workspace/{m=1} END{print k+v, d+0, m+0}')" "2 0 0"
echo '{"repoUrl":"x","nodeSite":"atlantic"}' > "$T/state.json"
check "C2 sitio: nodo local sin taint" "$(sitio "$ENV_SIN_TAINT")" "atlantic|local|local-path"
check "C2 PVC en nodo local sin taint: clase local-path" "$(pvc "$ENV_SIN_TAINT" | awk '/storageClassName:/{print $2}')" local-path
check "C2 pod en nodo local sin taint: atlantic, sin tolerations ni label de Mac, con restaurar" \
  "$(pod "$ENV_SIN_TAINT" | awk '/kubernetes.io\/hostname:/{gsub(/"/,"",$2); n=$2} /tolerations:/{t=1} /key: role/{r=1} /key: dedicated/{d=1} /orca-pods\/mac-workspace/{m=1} /name: restaurar/{i=1} END{print n, t+0, r+0, d+0, m+0, i+0}')" "atlantic 0 0 0 0 1"
echo '{"repoUrl":"x"}' > "$T/state.json"
check "C5 nodeSelector de nodo normal: clúster, clase replicada, sin toleraciones" \
  "$( ( export ORCA_PODS_ENV="$ENV_NORMAL"; . "$R/k8s-lib.sh"; sitio_resolver; exec 1>&3; printf '%s|%s\n' "$NODO_OBJETIVO" "$SITIO_TIPO"; pvc_manifest n1; echo ---; pod_manifest n1 https://g/r main 6767 ws://x ) 2>/dev/null | awk '$0=="otro|"{print; next} /storageClassName:/{print "sc=" $2} /tolerations:/{t=1} END{print "tol=" (t?1:0)}')" \
  "otro|
sc=replicada
tol=0"
echo '{"repoUrl":"x","nodeSite":"atlantic"}' > "$T/state.json"
export FAKE_DESIRED='{"orca_macs":{"mac-air":{"enabled":true,"tope":2},"mac-casa":{"enabled":false,"tope":1}}}'
check "C5 nodeSite atlantic con panel de Macs: nodo de clúster" "$(sitio "$ENV_PANEL")" "atlantic|cluster|"
check "C5 atlantic: PVC de la clase replicada y pod sin toleración, label de Mac ni initContainer" \
  "$( ( export ORCA_PODS_ENV="$ENV_PANEL"; . "$R/k8s-lib.sh"; sitio_resolver; exec 1>&3; pvc_manifest n1; echo ---; pod_manifest n1 https://g/r main 6767 ws://x ) 2>/dev/null | awk '/storageClassName:/{print "sc=" $2} /hostname:/{gsub(/"/,"",$2); print "node=" $2} /tolerations:/{t=1} /orca-pods\/mac-workspace/{m=1} /initContainers:/{i=1} END{print "tol=" (t?1:0), "mac=" (m?1:0), "init=" (i?1:0)}')" \
  "sc=replicada
node=atlantic
tol=0 mac=0 init=0"
echo '{"repoUrl":"x","nodeSite":"mac-air"}' > "$T/state.json"
check "C5 Mac con S3: initContainer restaurar aunque el PVC ya exista (decide la marca del volumen)" \
  "$( ( export ORCA_PODS_ENV="$ENV_PANEL"; . "$R/k8s-lib.sh"; sitio_resolver; exec 1>&3; pod_manifest n1 https://g/r main 6767 ws://x ) 2>/dev/null | grep -c 'name: restaurar')" 1
echo '{"repoUrl":"x","nodeSite":"mac-air"}' > "$T/state.json"
check "C5 nodeSite mac-air: es Mac del panel, local-path con label y toleración de Mac" \
  "$( ( export ORCA_PODS_ENV="$ENV_PANEL"; . "$R/k8s-lib.sh"; sitio_resolver; exec 1>&3; printf '%s|%s\n' "$SITIO_TIPO" "$SITIO_LOCAL"; pvc_manifest n1; echo ---; pod_manifest n1 https://g/r main 6767 ws://x ) 2>/dev/null | awk '/^mac\|/{print; next} /storageClassName:/{print "sc=" $2} /key: dedicated/{k=1} /orca-pods\/mac-workspace/{m=1} END{print "dedicada=" (k?1:0), "mac=" (m?1:0)}')" \
  "mac|
sc=local-path
dedicada=1 mac=1"
check "panel con mapa vacío: nodeSite no local sigue siendo Mac (compatibilidad)" \
  "$( ( export FAKE_DESIRED=''; sitio "$ENV_PANEL" ) )" "mac-air|mac|"

# --- C2/C3: copia a S3 al suspender y liberación del PVC ---
copia() { local env="${COPA_ENV:-}"; : > "$FAKE_LOG"; ( [ -z "$env" ] || export ORCA_PODS_ENV="$env"; . "$R/k8s-lib.sh"; copiar_y_liberar n1 && echo ok >&3 ) 2>"$T/copia.err"; }
echo '{"repoUrl":"x","nodeSite":"sauvage"}' > "$T/state.json"
check "C2 copia local-path en sauvage: sale y borra el PVC" "$(FAKE_PVC_CLASS=local-path FAKE_PVC_NODE=sauvage FAKE_FASE=Succeeded copia)" ok
check "C2 copia: borra el PVC de n1" "$(grep -c 'delete pvc n1' "$FAKE_LOG")" 1
check "C2 pod de copia en sauvage: toleración role=edge, sin toleración ni label de Mac" \
  "$(awk '/name: n1-subir/{c=1} c&&/key: role/{k=1} c&&/value: edge/{v=1} c&&/effect: NoSchedule/{e=1} c&&/key: dedicated/{d=1} c&&/orca-pods\/mac-workspace/{m=1} c&&/estado.py", "subir"/{s=1} END{print k+v+e, d+0, m+0, s+0}' "$FAKE_LOG")" "3 0 0 1"
echo '{"repoUrl":"x","nodeSite":"mac-air"}' > "$T/state.json"
check "C2 pod de copia: copia a S3 con 1 proceso y 20 MB/s" \
  "$(FAKE_PVC_CLASS=local-path FAKE_PVC_NODE=sauvage FAKE_FASE=Succeeded copia; awk '/name: ESTADO_HILOS/{h=$0} /name: ESTADO_LIMITE/{l=$0} END{print (h ~ /"1"/), (l ~ /"20M"/)}' "$FAKE_LOG")" "ok
1 1"
check "C2 pod de copia en Mac: toleración dedicated=mac y label de Mac, sin role=edge" \
  "$(FAKE_PVC_CLASS=local-path FAKE_PVC_NODE=mac-air FAKE_FASE=Succeeded copia; awk '/name: n1-subir/{c=1} c&&/key: dedicated/{d=1} c&&/value: mac/{v=1} c&&/orca-pods\/mac-workspace: "true"/{m=1} c&&/key: role/{r=1} END{print d+v+m, r+0}' "$FAKE_LOG")" "ok
3 0"
check "C2 copia en nodo local sin taint: sale y borra el PVC" "$(COPA_ENV="$ENV_SIN_TAINT" FAKE_PVC_CLASS=local-path FAKE_PVC_NODE=atlantic FAKE_FASE=Succeeded copia)" ok
check "C2 pod de copia en nodo local sin taint: sin tolerations ni label de Mac" \
  "$(awk '/name: n1-subir/{c=1} c&&/tolerations:/{t=1} c&&/key: role/{r=1} c&&/orca-pods\/mac-workspace/{m=1} c&&/estado.py", "subir"/{s=1} END{print t+0, r+0, m+0, s+0}' "$FAKE_LOG")" "0 0 0 1"
check "C2 pod de borrado de copia: sin toleración ni label de Mac" \
  "$( : > "$FAKE_LOG"; ( . "$R/k8s-lib.sh"; borrar_copia n1 ) 2>/dev/null; awk '/name: n1-borrar/{c=1} c&&/key: dedicated/{d=1} c&&/orca-pods\/mac-workspace/{m=1} END{print d+0, m+0}' "$FAKE_LOG")" "0 0"
echo '{"repoUrl":"x","nodeSite":"sauvage"}' > "$T/state.json"
FAKE_PVC_CLASS=local-path FAKE_PVC_NODE=sauvage FAKE_FASE=Failed copia; rc=$?
check "C3 copia fallida: suspend falla" "$([ $rc -ne 0 ] && echo rechaza || echo acepta)" rechaza
check "C3 copia fallida: dice que la copia no salió y que el volumen se queda en el nodo" \
  "$(grep -c 'la copia de n1 a S3 no salió (Failed): su volumen se queda en el nodo sauvage y se reanuda allí' "$T/copia.err")" 1
check "C3 copia fallida: no borra el PVC" "$(grep -c 'delete pvc' "$FAKE_LOG")" 0
check "C3 se puede reintentar: con la copia arreglada sale y borra el PVC" \
  "$(FAKE_PVC_CLASS=local-path FAKE_PVC_NODE=sauvage FAKE_FASE=Succeeded copia) $(grep -c 'delete pvc n1' "$FAKE_LOG")" "ok 1"
prep() { : > "$FAKE_LOG"; ( export FAKE_PVC_CLASS="$1" FAKE_PVC_NODE="$2" FAKE_PVC_API_ERR="${3:-0}"; . "$R/k8s-lib.sh"; pvc_preparar n1 >/dev/null ) 2>&1; }
out="$(prep '' '')"; rc=$?
check "C3 pvc_preparar: sin PVC crea el suyo" "$rc $(grep -c 'kind: PersistentVolumeClaim' "$FAKE_LOG")" "0 1"
out="$(prep local-path sauvage)"; rc=$?
check "C3 pvc_preparar: PVC existente en su nodo no se recrea" "$rc $(grep -c 'apply -f -' "$FAKE_LOG")" "0 0"
out="$(prep '' '' 1)"; rc=$?
check "C3 pvc_preparar con error de la API: falla y no lo toma por inexistente" "$([ $rc -ne 0 ] && echo rechaza || echo acepta) $(grep -c 'no se pudo leer el PVC n1: Unable to connect to the server: fake' <<<"$out") $(grep -c 'apply -f -' "$FAKE_LOG")" "rechaza 1 0"
# Plazos: en volumen local wait_ready espera Initialized (3600 s) y después el contenedor de la sesión (300 s; el pod
# entero no, que espera a su copia: INFRA-1903); correr_estado 3600 s.
echo '{"repoUrl":"x","nodeSite":"sauvage"}' > "$T/state.json"
waitlog() { : > "$FAKE_LOG"; ( export ORCA_PODS_ENV="${1:-$ORCA_PODS_ENV}"; . "$R/k8s-lib.sh"; sitio_resolver; wait_ready n1 ) 2>/dev/null; }
waitlog
check "C3 wait_ready local: PodScheduled 60s, Initialized 3600s y después orca Ready 300s" "$(grep -oE -- '--for=(condition=[A-Za-z]*|jsonpath=.*orca.*ready\}=true) pod/n1 --timeout=[0-9]*s' "$FAKE_LOG" | sed 's/jsonpath=[^ ]*/orca/' | tr '\n' ' ' | sed 's/ $//')" "--for=condition=PodScheduled pod/n1 --timeout=60s --for=condition=Initialized pod/n1 --timeout=3600s --for=orca pod/n1 --timeout=300s"
echo '{"repoUrl":"x","nodeSite":"atlantic"}' > "$T/state.json"
waitlog "$ENV_PANEL"
check "C3 wait_ready clúster: PodScheduled 60s y Ready 300s" "$(grep -o -- '--for=condition=[A-Za-z]* pod/n1 --timeout=[0-9]*s' "$FAKE_LOG" | tr '\n' ' ' | sed 's/ $//')" "--for=condition=PodScheduled pod/n1 --timeout=60s --for=condition=Ready pod/n1 --timeout=300s"
echo '{"repoUrl":"x","nodeSite":"sauvage"}' > "$T/state.json"
: > "$FAKE_LOG"
fase="$( ( export FAKE_FASE=Succeeded; . "$R/k8s-lib.sh"; exec 1>&3; correr_estado n1 subir sauvage ) 2>/dev/null )"; rc=$?
check "C3 correr_estado: espera 3600s a la copia (no 900s)" "$rc $fase $(awk '/--timeout=3600s/{n=1} /--timeout=900s/{m=1} END{print (n?"si":"no"), m+0}' "$FAKE_LOG")" "0 Succeeded si 0"
check "C5 volumen Longhorn: suspender no copia ni borra" \
  "$(FAKE_PVC_CLASS=replicada FAKE_FASE=Succeeded copia; grep -c 'n1-subir\|delete pvc' "$FAKE_LOG")" "ok
0"

# --- C4: tope de pods por nodo ---
tope() { ( export ORCA_PODS_ENV="$2"; . "$R/k8s-lib.sh"; tope_nodo sauvage orca-k8s-n1 && echo ok >&3 ) 2>"$T/tope.err"; }
VIVO='{"items":[{"metadata":{"name":"otro"},"status":{"phase":"Running"}}]}'
check "C4 con tope 1 y un pod vivo en el nodo: no cabe" "$(FAKE_PODS="$VIVO" tope 1 "$ENV_TOPE1")" ""
check "C4 mensaje: cuántos hay y qué hacer" "$(grep -c 'no cabe otra sesión en el nodo sauvage: 1 de 1; duerme o cierra una' "$T/tope.err")" 1
check "C4 sin pods vivos en el nodo: cabe" "$(FAKE_PODS='{"items":[]}' tope 1 "$ENV_TOPE1")" ok
check "C4 la propia instancia no cuenta (reuse/resume)" "$(FAKE_PODS='{"items":[{"metadata":{"name":"orca-k8s-n1"},"status":{"phase":"Running"}}]}' tope 1 "$ENV_TOPE1")" ok
check "C4 pod terminado no cuenta" "$(FAKE_PODS='{"items":[{"metadata":{"name":"otro"},"status":{"phase":"Succeeded"}}]}' tope 1 "$ENV_TOPE1")" ok
check "C4 sin tope (0): no consulta" "$( : > "$FAKE_LOG"; FAKE_PODS="$VIVO" tope 0 "$ORCA_PODS_ENV"; grep -c 'get pods' "$FAKE_LOG")" "ok
0"
crea() { : > "$FAKE_LOG"; ( export ORCA_PODS_ENV="$ENV_TOPE1" ORCA_RECIPE_ID=k8s ORCA_VM_INSTANCE_ID=n1; cd "$T/proyecto"; bash "$R/k8s-create.sh" ) >/dev/null 2>"$T/create.err"; }
mkdir -p "$T/proyecto/scripts/orca-vm"
echo '{"repoUrl":"x","nodeSite":"sauvage"}' > "$T/proyecto/scripts/orca-vm/k8s-state.json"
echo '{"repoUrl":"x","nodeSite":"sauvage"}' > "$T/state.json"
export FAKE_PODS="$VIVO"
crea; rc=$?
check "C4 create con el nodo lleno: falla" "$([ $rc -ne 0 ] && echo rechaza || echo acepta)" rechaza
check "C4 create con el nodo lleno: motivo" "$(grep -c 'no cabe otra sesión en el nodo sauvage: 1 de 1; duerme o cierra una' "$T/create.err")" 1
check "C4 create con el nodo lleno: no crea PVC, Service ni pod" "$(grep -cE 'apply -f -|kind: (PersistentVolumeClaim|Pod|Service)' "$FAKE_LOG")" 0
export FAKE_PODS='{"items":[]}'
crea; rc=$?
check "C4 al liberar un pod, el siguiente sí cabe" "$rc $(grep -c 'kind: Pod' "$FAKE_LOG")" "0 1"
export FAKE_PODS='{"items":[{"metadata":{"name":"orca-k8s-n1"},"status":{"phase":"Running"}}]}'
crea; rc=$?
check "C4 create de la propia instancia (reuse) no se bloquea a sí misma" "$rc" 0
# resume: el tope se comprueba antes de recrear nada; la pareja rol/cuenta sale del Service.
FAKE_SVC_JSON='{"metadata":{"annotations":{"orca-pods/jira-role":"devops","orca-pods/jira-cuenta":"maker"}}}'
resume() { : > "$FAKE_LOG"; ( cd "$T/proyecto"; export ORCA_PODS_ENV="$ENV_TOPE1" FAKE_SVC="$FAKE_SVC_JSON" FAKE_PODS="$1"; printf '{"recipeResult":{"userData":{"resourceId":"orca-k8s-n1"}}}' | bash "$R/k8s-resume.sh" ) >/dev/null 2>"$T/resume.err"; }
resume "$VIVO"; rc=$?
check "C4 resume con el nodo lleno: falla antes de recrear" "$([ $rc -ne 0 ] && echo rechaza || echo acepta)" rechaza
check "C4 resume con el nodo lleno: motivo" "$(grep -c 'no cabe otra sesión en el nodo sauvage: 1 de 1' "$T/resume.err")" 1
check "C4 resume con el nodo lleno: no aplica nada" "$(grep -cE 'apply -f -|delete ' "$FAKE_LOG")" 0

# INFRA-1884: si el pod no cabe se sabe en 60 s y no queda un pod que arranque después sin nadie.
export FAKE_PODS='{"items":[]}' FAKE_SIN_SITIO='0/5 nodes are available: 5 Insufficient memory.'
retirado() { grep -oE 'delete (pod|service,pvc) orca-k8s-n1' "$FAKE_LOG" | sed 's/ orca-k8s-n1//' | tr '\n' ';'; }
FAKE_SVC="" crea; rc=$?
check "sin sitio en una apertura nueva: falla con el motivo del planificador" \
  "$([ $rc -ne 0 ] && grep -c 'no quedó PodScheduled: 0/5 nodes are available: 5 Insufficient memory' "$T/create.err")" 1
check "sin sitio en una apertura nueva: retira pod, Service y PVC" "$(retirado)" "delete pod;delete service,pvc;"
FAKE_PVC_CLASS=local-path FAKE_PVC_NODE=sauvage FAKE_SVC="" crea; rc=$?
check "sin sitio con un volumen que ya había: solo retira el pod" \
  "$([ $rc -ne 0 ] && echo rechaza) $(retirado)" "rechaza delete pod;"


# INFRA-1884: un create cortado por el reinicio del daemon se retoma; si vuelve a fallar no deja restos.
export FAKE_SIN_SITIO=''
FAKE_SVC="" crea
check "apertura nueva: el Service se marca y la marca se quita al terminar" \
  "$(grep -c 'orca-pods/creando: "true"' "$FAKE_LOG") $(grep -c 'annotate service orca-k8s-n1 orca-pods/creando-' "$FAKE_LOG")" "1 1"
ORCA_PODS_RETOMA=1 FAKE_NO_ARRANCA=1 FAKE_SVC="" crea; rc=$?
check "retomar un create que falla: retira pod, Service y PVC" "$([ $rc -ne 0 ] && echo falla) $(retirado)" "falla delete pod;delete service,pvc;"
MARCADO='{"metadata":{"annotations":{"orca-pods/jira-role":"","orca-pods/jira-cuenta":""}}}'
ORCA_PODS_RETOMA=1 FAKE_NO_ARRANCA=1 FAKE_SVC="$MARCADO" FAKE_CREANDO=true crea; rc=$?
check "retomar con el Service marcado: retira lo que creó el primer intento" "$([ $rc -ne 0 ] && echo falla) $(retirado)" "falla delete pod;delete service,pvc;"
ORCA_PODS_RETOMA=1 FAKE_NO_ARRANCA=1 FAKE_SVC="$MARCADO" crea; rc=$?
check "retomar sin marca: no destruye nada" "$([ $rc -ne 0 ] && echo falla) $(retirado)" "falla "
FAKE_PVC_CLASS=local-path FAKE_PVC_NODE=sauvage ORCA_PODS_RETOMA=1 FAKE_NO_ARRANCA=1 FAKE_SVC="" crea; rc=$?
check "retomar sobre un PVC que ya tenía datos: ni lo borra ni marca el Service" \
  "$([ $rc -ne 0 ] && echo falla) $(retirado) $(grep -c 'orca-pods/creando: "true"' "$FAKE_LOG")" "falla  0"
FAKE_NO_ARRANCA=1 FAKE_SVC="" crea; rc=$?
check "un fallo sin retomar conserva lo creado para reintentar" "$([ $rc -ne 0 ] && echo falla) $(retirado)" "falla "
FAKE_ANNOTATE_ERR=1 FAKE_SVC="" crea; rc=$?
check "si falla quitar la marca al final: conserva lo creado" "$([ $rc -ne 0 ] && echo falla) $(retirado)" "falla "
FAKE_SVC="$MARCADO" FAKE_CREANDO=true crea; rc=$?
check "el reintento termina y quita la marca" \
  "$rc $(grep -c 'annotate service orca-k8s-n1 orca-pods/creando-' "$FAKE_LOG")" "0 1"

echo "failures: $bad"
exit $((bad > 0))
