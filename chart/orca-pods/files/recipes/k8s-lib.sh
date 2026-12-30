# shellcheck shell=bash
# Compartido por los scripts de la receta k8s de orca-pods (INFRA-1748).
# La receta es de Orca: stdout reservado al JSON del resultado; todo lo demás va a stderr.
# Los valores del clúster vienen de env.sh (ConfigMap del chart) y del state file, salvo los de los nodos
# locales y los Macs: StorageClass local, taint (opcional en un nodo local; dedicated=mac en un Mac),
# label orca-pods/mac-workspace (INFRA-1794) y copia a S3 al suspender (INFRA-1871).

ORCA_PODS_ENV="${ORCA_PODS_ENV:-/opt/orca-pods/conf/env.sh}"
[ -f "$ORCA_PODS_ENV" ] || { echo "orca-pods: falta $ORCA_PODS_ENV (¿el daemon corre con el chart de orca-pods?)" >&2; exit 1; }
# shellcheck disable=SC1090
. "$ORCA_PODS_ENV"
# kubectl con la ServiceAccount del daemon, nunca con el ~/.kube/config del home (ConfigMap env del chart).
# Sin él, falla: el KUBECONFIG del entorno puede ser el system:masters del home.
ORCA_PODS_KUBECONFIG="${ORCA_PODS_KUBECONFIG:-/opt/orca-pods/conf/kubeconfig}"
[ -r "$ORCA_PODS_KUBECONFIG" ] || { echo "orca-pods: falta $ORCA_PODS_KUBECONFIG (kubeconfig de la ServiceAccount del daemon)" >&2; exit 1; }
export KUBECONFIG="$ORCA_PODS_KUBECONFIG"
# El kubectl que pone el chart: las terminales que abre Orca reescriben el PATH y lo pierden.
export PATH="${ORCA_PODS_BIN:-/opt/orca-pods/bin}:$PATH"
NS="${ORCA_PODS_NAMESPACE:?ORCA_PODS_NAMESPACE (lo aporta el ConfigMap env del chart)}"
STATE_FILE="${ORCA_PODS_STATE_FILE:-scripts/orca-vm/k8s-state.json}"

die() { echo "orca-pods: $*" >&2; exit 1; }
# El stdout de los scripts va a stderr (kubectl apply/wait/delete escriben en él); emit_result
# escribe el JSON en el stdout original, guardado en el fd 3.
exec 3>&1 1>&2

# Nombre DNS-1123 estable a partir del id de instancia de Orca.
sanitize() {
  echo "$1" | tr '[:upper:]_' '[:lower:]-' | sed -E 's/[^a-z0-9-]+/-/g; s/^-+//; s/-+$//' | cut -c1-58
}

# cfg <clave> [default]: variable de entorno ORCA_PODS_<CLAVE>, luego el state file, luego el default.
cfg() {
  local key="$1" default="${2:-}" ev
  ev="ORCA_PODS_$(echo "$key" | tr '[:lower:]' '[:upper:]')"
  if [ -n "${!ev:-}" ]; then printf '%s' "${!ev}"; return; fi
  if [ -f "$STATE_FILE" ]; then
    local v
    v="$(jq -r --arg k "$key" '.[$k] // empty' "$STATE_FILE" 2>/dev/null || true)"
    [ -n "$v" ] && { printf '%s' "$v"; return; }
  fi
  printf '%s' "$default"
}

# proyecto <clave> <VAR>: el valor del state file del proyecto si lo trae; si no, el de la instancia
# (env.sh). Al revés que cfg: aquí manda el proyecto, para dar a cada uno sus propios Secrets.
proyecto() {
  local v=""
  [ -f "$STATE_FILE" ] && v="$(jq -r --arg k "$1" '.[$k] // empty' "$STATE_FILE" 2>/dev/null || true)"
  [ -n "$v" ] && printf '%s' "$v" || printf '%s' "${!2:-}"
}

# talla <requests|limits> <cpu|memory> <VAR>: lo que pide el proyecto en `resources` de su state file; si no, lo de la
# instancia (env.sh).
talla() {
  local v="" max="${3/_WS_/_WS_MAX_}"
  [ -f "$STATE_FILE" ] && v="$(jq -r --arg g "$1" --arg k "$2" '.resources[$g][$k] // empty' "$STATE_FILE" 2>/dev/null || true)"
  [ -n "$v" ] || { printf '%s' "${!3:-}"; return; }
  max="${!max:-}"
  [ -z "$max" ] || jq -en --arg v "$v" --arg m "$max" '
    def q: [capture("^(?<n>[0-9]+(\\.[0-9]+)?)(?<u>m|Mi|Gi)?$") | (.n | tonumber) * ({"m":0.001,"Mi":1048576,"Gi":1073741824}[.u // ""] // 1)];
    ($v | q) as $a | ($a | length) == 1 and $a[0] <= ($m | q)[0]' >/dev/null 2>&1 \
    || die "k8s-state.json pide resources.$1.$2=$v: el máximo de esta instalación es $max"
  printf '%s' "$v"
}

# exigir_tallas: antes de crear o recrear nada, lo que pide el proyecto no pasa del máximo.
exigir_tallas() {
  talla requests cpu ORCA_PODS_WS_CPU >/dev/null
  talla requests memory ORCA_PODS_WS_MEMORY >/dev/null
  talla limits cpu ORCA_PODS_WS_CPU_LIMIT >/dev/null
  talla limits memory ORCA_PODS_WS_MEMORY_LIMIT >/dev/null
}

# INFRA-1867: credencial Jira del rol (una sola cuenta por pod, salvo las extra de abajo). El lanzador (abrir-sesion de
# charlies-harness) resuelve rol -> cuenta con registro_roles.cuentas() y pasa JIRA_CUENTA; la receta
# no duplica la tabla. ORCA_PODS_JIRA_ACCOUNTS es "cuenta:secret:0|1" (1 = el Secret trae jira_url).
# Deja en J_CUENTA, J_SECRET y J_URL la credencial de la cuenta; falla cerrado si no está en la
# matriz o el nombre no es DNS-1123. Sin argumento, la cuenta del pod.
jira_resolver() {
  local cuenta="${1:-${ORCA_PODS_JIRA_CUENTA:-}}" e rest
  J_CUENTA="" J_SECRET="" J_URL=""
  [[ "$cuenta" =~ ^[a-z][a-z0-9-]*$ ]] || die "cuenta Jira no válida: ${cuenta:-vacía}"
  [ -n "${ORCA_PODS_JIRA_ACCOUNTS:-}" ] || die "no hay cuentas Jira configuradas (jira.accounts): no se puede montar la credencial de la cuenta $cuenta"
  for e in ${ORCA_PODS_JIRA_ACCOUNTS:-}; do
    case "$e" in
      "$cuenta":*)
        rest="${e#*:}"; J_SECRET="${rest%%:*}"; J_URL="${rest#*:}"
        [ "$J_URL" != "$rest" ] || J_URL=0 ;;
    esac
  done
  [ -n "$J_SECRET" ] || die "la cuenta Jira $cuenta no tiene Secret en jira.accounts"
  [[ "$J_SECRET" =~ ^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$ ]] || die "nombre de Secret Jira no válido: $J_SECRET"
  case "$J_URL" in 0|1) ;; *) die "jiraUrl no válido para $cuenta: $J_URL" ;; esac
  J_CUENTA="$cuenta"
}

# jira_extra <cuenta>: las cuentas que el pod de esa cuenta monta además de la suya (INFRA-1916, values
# jira.extraAccounts; ORCA_PODS_JIRA_EXTRA_ACCOUNTS es "cuenta=extra,extra"). La policy de admisión del clúster
# solo admite qa y architect en el pod maker.
jira_extra() {
  local e
  for e in ${ORCA_PODS_JIRA_EXTRA_ACCOUNTS:-}; do
    case "$e" in "$1="*) e="${e#*=}"; printf '%s' "${e//,/ }" ;; esac
  done
}

# jira_exigir: valida la pareja rol/cuenta que llega al pod y deja J_CUENTA, J_SECRET y J_URL. Sin rol
# ni cuenta no hace nada (pod sin credencial). Un rol sin cuenta o al revés falla con qué hacer.
jira_exigir() {
  if [ -z "${ORCA_PODS_JIRA_ROLE:-}" ] && [ -z "${ORCA_PODS_JIRA_CUENTA:-}" ]; then
    J_CUENTA="" J_SECRET="" J_URL=""
    return 0
  fi
  [ -n "${ORCA_PODS_JIRA_ROLE:-}" ] || die "JIRA_CUENTA=${ORCA_PODS_JIRA_CUENTA} sin JIRA_ROL: la cuenta Jira va con su rol al abrir el pod"
  [[ "$ORCA_PODS_JIRA_ROLE" =~ ^[a-z][a-z0-9-]*$ ]] || die "rol no válido para credencial Jira: $ORCA_PODS_JIRA_ROLE"
  [ -n "${ORCA_PODS_JIRA_CUENTA:-}" ] || die "el rol $ORCA_PODS_JIRA_ROLE llega sin JIRA_CUENTA: abre con el abrir-sesion actualizado de charlies-harness (pasa la cuenta de registro_roles) o cierra el pod con orca-pod.sh cerrar y vuelve a abrirlo"
  jira_resolver
}

# INFRA-1868: <owner>/<repo> de un repoUrl de GitHub por https (con o sin .git) o falla. Otro
# servidor, otro esquema o más tramos no valen: el credential helper solo contesta a github.com.
repo_de_url() {
  local u="$1"
  case "$u" in
    https://github.com/*) u="${u#https://github.com/}" ;;
    *) return 1 ;;
  esac
  u="${u%.git}"
  [[ "$u" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
  printf '%s' "$u"
}

# proyecto_declarado <clave>: lo que trae el state file del proyecto (vacío si no la declara), sin
# heredar el valor de env.sh.
proyecto_declarado() {
  [ -f "$STATE_FILE" ] && jq -r --arg k "$1" '.[$k] // empty' "$STATE_FILE" 2>/dev/null || true
}

# guarda_secrets_proyecto <repo_url>
# INFRA-1868: la receta no crea el pod ni el PVC si un Secret que declara el state file del proyecto no
# cuadra con su repo. Un proyecto sin Secrets propios (sinRepo, OpenMontage) hereda los de la instancia
# y pasa; si declara alguno, exige:
#  - repoUrl == https://github.com/<workspace.repoOwner>/<repo>
#  - gitSecret == orca-ws-git-<repo>
#  - la escritura efectiva (declarada o heredada de env.sh): gitWriteRepo == <owner>/<repo> de repoUrl
#    y gitWriteSecret == orca-ws-gitw-<repo>
#  - litellmSecret/turnoSecret, si se piden, en la lista fija de la instancia (values workspace.fixedSecrets
#    -> ORCA_PODS_FIXED_*_SECRETS; la misma que fija k8s-orca-pocharlies en tests/test_render.py).
guarda_secrets_proyecto() {
  local repo_url="$1" gw gwr
  local dg dgw dgwr dll dtu repo="" nombre=""
  gw="$(proyecto gitWriteSecret ORCA_PODS_GIT_WRITE_SECRET)"
  gwr="$(proyecto gitWriteRepo ORCA_PODS_GIT_WRITE_REPO)"
  dg="$(proyecto_declarado gitSecret)"
  dgw="$(proyecto_declarado gitWriteSecret)"
  dgwr="$(proyecto_declarado gitWriteRepo)"
  dll="$(proyecto_declarado litellmSecret)"
  dtu="$(proyecto_declarado turnoSecret)"
  [ -n "$dg$dgw$dgwr$dll$dtu" ] || return 0
  repo="$(repo_de_url "$repo_url" || true)"
  [ -n "$repo" ] || die "repoUrl tiene que ser https://github.com/<dueño>/<repo> para declarar Secrets: $repo_url"
  [ -n "${ORCA_PODS_REPO_OWNER:-}" ] || die "workspace.repoOwner vacío: no se pueden validar Secrets declarados"
  [ "${repo%%/*}" = "$ORCA_PODS_REPO_OWNER" ] || die "dueño de repoUrl no es el de la instancia (${ORCA_PODS_REPO_OWNER}): $repo"
  nombre="${repo#*/}"
  if [ -n "$dg" ]; then
    [ "$dg" = "orca-ws-git-${nombre}" ] || die "gitSecret de $repo no es orca-ws-git-${nombre}: $dg"
  fi
  if [ -n "$gw$gwr$dgw$dgwr" ]; then
    [ "$gwr" = "$repo" ] || die "gitWriteRepo no es el repo de repoUrl ($repo): ${gwr:-vacío}"
    [ "$gw" = "orca-ws-gitw-${nombre}" ] || die "gitWriteSecret de $repo no es orca-ws-gitw-${nombre}: ${gw:-vacío}"
  fi
  if [ -n "$dll" ]; then
    [[ " ${ORCA_PODS_FIXED_LITELLM_SECRETS:-} " == *" ${nombre}=${dll} "* ]] \
      || die "litellmSecret no permitido para ${nombre:-sin repo}: $dll"
  fi
  if [ -n "$dtu" ]; then
    [[ " ${ORCA_PODS_FIXED_TURNO_SECRETS:-} " == *" ${nombre}=${dtu} "* ]] \
      || die "turnoSecret no permitido para ${nombre:-sin repo}: $dtu"
  fi
}

# El repoUrl del proyecto. Con sinRepo=true va vacío: el workspace es un repo vacío y la sesión clona lo que necesite.
url_del_repo() {
  [ "$(cfg sinRepo)" != true ] || return 0
  local url
  url="$(cfg repoUrl)"
  [ -n "$url" ] || die "repoUrl vacío: ponlo en $STATE_FILE (o en ORCA_PODS_REPOURL), o sinRepo"
  printf '%s' "$url"
}

instance_name() {
  local id="${ORCA_VM_INSTANCE_ID:?ORCA_VM_INSTANCE_ID (lo pone Orca)}"
  sanitize "orca-${ORCA_RECIPE_ID:-ws}-${id}"
}

# INFRA-1794/INFRA-1871: `nodeSite` (state file del proyecto de Orca, o ORCA_PODS_NODESITE) nombra el nodo
# donde va el workspace. Tres clases de sitio:
#  - local (workspace.localNodes, p. ej. sauvage): volumen de la clase local de ese nodo (local-path),
#    toleración de su taint si lo declara, copia a S3 al suspender y restauración al reanudar.
#  - Mac (INFRA-1794): nodos con taint dedicated=mac; el panel (desired.orca_macs) decide si está encendido y
#    con hueco, la ClusterPolicy mac-dedicated-only exige la label orca-pods/mac-workspace=true, y el volumen
#    es local-path con copia a S3.
#  - clúster (un nodeSite explícito que no es local ni Mac, p. ej. atlantic): clase replicada del chart, sin
#    toleración ni copia a S3.
# Sin nodeSite, el destino sale de workspace.nodeSelector; si su kubernetes.io/hostname es un nodo local se
# aplica el camino local.
node_site() { cfg nodeSite; }

# local_node_entry <nodo>: "clase" o "clase|taint" si el nodo está en ORCA_PODS_LOCAL_NODES (entradas
# "nodo|clase[|taint]" separadas por espacios, de workspace.localNodes); el taint es clave=valor:efecto y es
# opcional: sin él no hay toleración.
local_node_entry() {
  local n="${1:-}" e
  [ -n "$n" ] || return 1
  for e in ${ORCA_PODS_LOCAL_NODES:-}; do
    case "$e" in
      "$n|"*) printf '%s' "${e#"$n|"}"; return 0 ;;
    esac
  done
  return 1
}

# es_clase_local <clase>: local-path o la clase local de cualquier nodo de workspace.localNodes.
es_clase_local() {
  local c="${1:-}" e rest
  [ "$c" = "local-path" ] && return 0
  for e in ${ORCA_PODS_LOCAL_NODES:-}; do
    rest="${e#*|}"
    [ "$c" = "${rest%%|*}" ] && return 0
  done
  return 1
}

# es_mac <nodo>: 0 si <nodo> es un MacBook del panel (clave en desired.orca_macs). Con el panel configurado y
# su mapa de Macs no vacío, solo sus claves son Mac; si el mapa viene vacío (instalación sin Macs o panel sin
# ajuste todavía) cualquier nodeSite no local se trata como Mac, como antes de INFRA-1871.
es_mac() {
  local node="$1" desired mapa
  [ -n "$node" ] || return 1
  [ -n "${ORCA_PODS_MACS_CONFIG_NS:-}" ] || return 1
  desired="$(kubectl -n "$ORCA_PODS_MACS_CONFIG_NS" get configmap "${ORCA_PODS_MACS_CONFIG_CM:-model-routing}" -o jsonpath='{.data.desired}' 2>/dev/null)" \
    || die "no puedo leer el ajuste de los Macs (configmap ${ORCA_PODS_MACS_CONFIG_CM:-model-routing}): no se lanza en $node"
  mapa="$(printf '%s' "${desired:-{\}}" | jq -r '(.orca_macs // {}) | keys | length' 2>/dev/null || echo 0)"
  [ "${mapa:-0}" -gt 0 ] || return 0
  printf '%s' "${desired:-{\}}" | jq -e --arg n "$node" '(.orca_macs // {}) | has($n)' >/dev/null
}

# sitio_resolver: fija SITIO (nodeSite), NODO_OBJETIVO (nodo donde caerá el pod: nodeSite o el
# kubernetes.io/hostname de workspace.nodeSelector), SITIO_TIPO (local|mac|cluster, vacío si no hay nodo
# objetivo) y SITIO_LOCAL (clase|taint si es local). Llama al panel de Macs solo si hace falta y fuera de
# sustituciones de comando (es_mac puede morir).
sitio_resolver() {
  local p
  SITIO="$(node_site)"
  NODO_OBJETIVO="$SITIO"
  SITIO_TIPO="" SITIO_LOCAL=""
  if [ -n "$SITIO" ]; then
    if SITIO_LOCAL="$(local_node_entry "$SITIO")"; then
      SITIO_TIPO=local
    elif es_mac "$SITIO"; then
      SITIO_TIPO=mac
    else
      SITIO_TIPO=cluster
    fi
    return 0
  fi
  IFS=, read -ra pares <<< "${ORCA_PODS_NODE_SELECTOR:-}"
  for p in "${pares[@]}"; do
    if [ "${p%%=*}" = "kubernetes.io/hostname" ] && [ -n "${p#*=}" ]; then
      NODO_OBJETIVO="${p#*=}"
      break
    fi
  done
  if [ -n "$NODO_OBJETIVO" ] && SITIO_LOCAL="$(local_node_entry "$NODO_OBJETIVO")"; then
    SITIO_TIPO=local
  fi
}

# nodo_caido <nodo>: 0 si el nodo no está Ready o ya no existe. Un error de la API no es «caído»: muere.
nodo_caido() {
  local listo
  listo="$(kubectl get node "$1" --ignore-not-found -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>&1)" \
    || die "no se pudo leer el nodo $1: $listo"
  [ "$listo" != True ]
}

# elegir_nodo <nombre>: tras sitio_resolver, ajusta el nodo de una sesión en un nodo local (INFRA-1903). Manda el que
# tiene su volumen; si está caído, deja su nombre en VOLUMEN_CAIDO y la sesión va a otro de workspace.localNodes que
# esté Ready. Sin ninguno, muere. VOLUMEN_BORRANDOSE: su PVC ya está marcado para borrar, y eso no tiene vuelta atrás.
elegir_nodo() {
  local name="$1" pvc clase nodo e
  VOLUMEN_CAIDO="" VOLUMEN_BORRANDOSE=""
  [ "$SITIO_TIPO" = local ] || return 0
  pvc="$(kubectl -n "$NS" get pvc "$name" --ignore-not-found -o json 2>&1)" || die "no se pudo leer el PVC $name: $pvc"
  clase="$(jq -r '.spec.storageClassName // empty' <<<"$pvc")"
  nodo="$(jq -r '.metadata.annotations["volume.kubernetes.io/selected-node"] // empty' <<<"$pvc")"
  if es_clase_local "$clase" && local_node_entry "$nodo" >/dev/null; then
    if ! nodo_caido "$nodo"; then
      ir_a_nodo "$nodo"
      return 0
    fi
    VOLUMEN_CAIDO="$nodo"
    VOLUMEN_BORRANDOSE="$(jq -r '.metadata.deletionTimestamp // empty' <<<"$pvc")"
  fi
  nodo_caido "$NODO_OBJETIVO" || return 0
  for e in $ORCA_PODS_LOCAL_NODES; do
    nodo="${e%%|*}"
    [ "$nodo" != "$NODO_OBJETIVO" ] || continue
    if ! nodo_caido "$nodo"; then
      echo "el nodo $NODO_OBJETIVO no responde: $name va a $nodo" >&2
      ir_a_nodo "$nodo"
      return 0
    fi
  done
  die "el nodo $NODO_OBJETIVO no responde y no hay otro de workspace.localNodes en marcha: no se crea nada"
}

# ir_a_nodo <nodo>: como si el proyecto lo pidiera con nodeSite.
ir_a_nodo() {
  ORCA_PODS_NODESITE="$1"
  sitio_resolver
}

# objetivo_nodo: el nodo al que va el pod (NODO_OBJETIVO ya resuelto, o nodeSite, o el hostname del
# nodeSelector); vacío si el nodeSelector no fija un nodo concreto.
objetivo_nodo() {
  local n p
  if [ -n "${NODO_OBJETIVO:-}" ]; then printf '%s' "$NODO_OBJETIVO"; return; fi
  n="${SITIO:-$(node_site)}"
  [ -n "$n" ] && { printf '%s' "$n"; return; }
  IFS=, read -ra pares <<< "${ORCA_PODS_NODE_SELECTOR:-}"
  for p in "${pares[@]}"; do
    if [ "${p%%=*}" = "kubernetes.io/hostname" ] && [ -n "${p#*=}" ]; then printf '%s' "${p#*=}"; return; fi
  done
}

# sitio_tipo: el de sitio_resolver o, si la función se usa suelta (tests de render), el inferido sin API:
# local si el nodo objetivo está en localNodes; con nodeSite no local, mac; sin nodeSite y nodo no local, vacío.
sitio_tipo() {
  local n
  if [ -n "${SITIO_TIPO:-}" ]; then printf '%s' "$SITIO_TIPO"; return; fi
  n="${SITIO:-$(node_site)}"
  if [ -z "$n" ]; then
    n="$(objetivo_nodo)"
    [ -n "$n" ] || return 0
    local_node_entry "$n" >/dev/null && echo local
    return 0
  fi
  if local_node_entry "$n" >/dev/null; then echo local; else echo mac; fi
}

# mac_permite <nodo> <instancia>: el Mac encendido en el panel (desired.orca_macs de
# control-nexus/model-routing) y con menos workspaces vivos que su tope, sin contar la propia instancia
# (resume la recrea). Lo dice por stderr y sale con error si no.
mac_permite() {
  local node="$1" self="$2" desired enabled tope vivos
  [ -n "${ORCA_PODS_MACS_CONFIG_NS:-}" ] || die "nodeSite=$node pero esta instalación no lee el ajuste de los Macs (values macs.configNamespace)"
  [ -n "${ORCA_PODS_WS_S3_BUCKET:-}" ] || die "nodeSite=$node pero esta instalación no copia workspaces a S3 (daemon.state.mode=s3): un workspace de Mac se copia al suspenderlo"
  desired="$(kubectl -n "$ORCA_PODS_MACS_CONFIG_NS" get configmap "${ORCA_PODS_MACS_CONFIG_CM:-model-routing}" -o jsonpath='{.data.desired}' 2>/dev/null)" \
    || die "no puedo leer el ajuste de los Macs (configmap model-routing): no se lanza en $node"
  enabled="$(printf '%s' "${desired:-{\}}" | jq -r --arg n "$node" '(.orca_macs[$n].enabled // false) == true')"
  tope="$(printf '%s' "${desired:-{\}}" | jq -r --arg n "$node" '(.orca_macs[$n].tope // 0) | if type == "number" then . else 0 end')"
  [ "$enabled" = "true" ] || die "el Mac $node está apagado para Orca en /model-routing: enciéndelo allí para lanzar este workspace"
  vivos="$(kubectl -n "$NS" get pods -l orca-pods/mac-workspace=true --field-selector "spec.nodeName=$node" -o json \
    | jq --arg self "$self" '[.items[] | select(.metadata.name != $self and .metadata.deletionTimestamp == null)] | length')"
  [ "$vivos" -lt "$tope" ] || die "el Mac $node ya tiene $vivos de $tope workspaces de Orca: sube su tope en /model-routing o cierra uno"
}

# tope_nodo <nodo> <instancia>: tope de pods de workspace vivos por nodo (workspace.maxPodsPerNode; 0 o vacío
# = sin tope), patrón de mac_permite pero sin panel de Macs. No cuenta la propia instancia (reuse/resume la
# recrea) ni los pods de copia/borrado de S3. Falla antes de crear nada, con cuántos hay y qué hacer.
tope_nodo() {
  local nodo="$1" self="$2" tope="${ORCA_PODS_MAX_PODS_PER_NODE:-0}" vivos json
  [ -n "$nodo" ] || return 0
  [ "$tope" = "0" ] && return 0
  [[ "$tope" =~ ^[0-9]+$ ]] || die "workspace.maxPodsPerNode no es un número: $tope"
  json="$(kubectl -n "$NS" get pods -l 'app.kubernetes.io/name=orca-pods-workspace,!orca-pods/copia-de' \
      --field-selector "spec.nodeName=$nodo" -o json)" \
    || die "no pude contar los pods de workspace en $nodo"
  vivos="$(printf '%s' "$json" | jq --arg self "$self" '[.items[] | select(.metadata.name != $self and .metadata.deletionTimestamp == null) | select(.status.phase != "Succeeded" and .status.phase != "Failed")] | length')"
  [ "$vivos" -lt "$tope" ] || die "no cabe otra sesión en el nodo ${nodo}: ${vivos} de ${tope}; duerme o cierra una"
}

node_selector_yaml() {
  local site tipo e key val eff taint
  site="$(node_site)"
  tipo="$(sitio_tipo)"
  if [ -n "$site" ]; then
    echo "  nodeSelector:"
    echo "    kubernetes.io/hostname: \"${site}\""
  elif [ -n "${ORCA_PODS_NODE_SELECTOR:-}" ]; then
    echo "  nodeSelector:"
    echo "$ORCA_PODS_NODE_SELECTOR" | sed 's/,$//' | tr ',' '\n' | while IFS='=' read -r k v; do
      if [ -n "$k" ]; then echo "    ${k}: \"${v}\""; fi
    done
  fi
  case "$tipo" in
    local)
      e="$(local_node_entry "$(objetivo_nodo)")"
      case "$e" in
        *'|'*)
          taint="${e#*|}"
          if [ -n "$taint" ]; then
            val="${taint#*=}"; eff="${val#*:}"; val="${val%%:*}"; key="${taint%%=*}"
            echo "  tolerations:"
            echo "    - key: ${key}"
            echo "      operator: Equal"
            echo "      value: ${val}"
            echo "      effect: ${eff}"
          fi
          ;;
      esac
      ;;
    mac)
      echo "  tolerations:"
      echo "    - key: dedicated"
      echo "      operator: Equal"
      echo "      value: mac"
      echo "      effect: NoSchedule"
      ;;
  esac
}

# clase_volumen: storage class del PVC del workspace según el sitio. Un nodo local (no Mac) usa la clase de
# workspace.localNodes y un Mac local-path; un nodeSite del clúster (p. ej. atlantic) la replicada del chart.
clase_volumen() {
  case "$(sitio_tipo)" in
    local) local_node_entry "$(objetivo_nodo)" | cut -d'|' -f1 ;;
    mac) printf 'local-path' ;;
    *) printf '%s' "${ORCA_PODS_STORAGE_CLASS:-}" ;;
  esac
}

# volumen_local: 0 si el PVC del workspace es local de su nodo (local-path u otra clase de localNodes), que es
# cuando al suspender se copia a S3 y al arrancar restaura con el initContainer `restaurar`.
volumen_local() {
  es_clase_local "$(clase_volumen)"
}

pvc_manifest() {
  local name="$1" sc="" clase rol_ann="" e
  jira_exigir
  clase="$(clase_volumen)"
  [ -n "$clase" ] && sc="  storageClassName: ${clase}"
  # INFRA-1867: el rol y la cuenta viajan en el PVC para que abrir o reanudar con otro rol falle
  # en pvc_preparar.
  if [ -n "${ORCA_PODS_JIRA_ROLE:-}" ]; then
    rol_ann="  annotations:
    orca-pods/jira-role: \"${ORCA_PODS_JIRA_ROLE}\"
    orca-pods/jira-cuenta: \"${J_CUENTA}\"
"
  fi
  cat <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${name}
${rol_ann}  labels:
    app.kubernetes.io/name: orca-pods-workspace
    orca-pods/instance: "${name}"
spec:
  accessModes: ["ReadWriteOnce"]
${sc}
  resources:
    requests:
      storage: ${ORCA_PODS_PVC_SIZE:-20Gi}
EOF
}

# INFRA-1794/INFRA-1871: el volumen de un workspace en un nodo local (un Mac o un nodo de
# workspace.localNodes como sauvage) es local de ese nodo; al suspenderlo se copia a S3 y se borra (libera
# el disco del nodo), y al reanudarlo se restaura en el nodo donde caiga. Su anotación selected-node dice
# en qué nodo quedó; un volumen de clúster no se lleva a un nodo local.

# copia_confirmada <nombre>: 0 si su PVC quedó al dormir con la copia subida a S3 y ningún pod lo ha usado desde
# entonces (pvc_preparar quita la marca antes de crear uno).
copia_confirmada() {
  local marca
  marca="$(kubectl -n "$NS" get pvc "$1" -o jsonpath='{.metadata.annotations.orca-pods/copia-al-dia}' 2>&1)" \
    || die "no se pudo leer el PVC $1: $marca"
  [ -n "$marca" ]
}

# pvc_preparar <nombre>: crea el PVC si no existe; si ya existe, para si el destino no puede usarlo (un
# volumen local solo sirve en su nodo) o si es de otro rol. Un volumen en otro nodo con la copia confirmada se
# descarta y se crea otro, que restaura de S3. Si restaurar toca lo decide la marca dentro del volumen
# (estado.py restaurar), no la existencia del PVC.
pvc_preparar() {
  local name="$1" tipo nodo_obj nodo rol_pvc="" cuenta_pvc="" clase existe
  jira_exigir
  tipo="$(sitio_tipo)"
  nodo_obj="$(objetivo_nodo)"
  # Igual que svc_jira_anotaciones: un error de la API no es «no existe». Sin esto, un corte de la API
  # tras un suspend fallido (PVC conservado con datos buenos y copia vieja en S3) haría creer que no hay
  # PVC y resume restauraría la copia vieja encima de los datos del PVC.
  if ! existe="$(kubectl -n "$NS" get pvc "$name" --ignore-not-found -o jsonpath='{.metadata.name}' 2>&1)"; then
    die "no se pudo leer el PVC $name: $existe"
  fi
  if [ -n "$existe" ]; then
    if ! clase="$(kubectl -n "$NS" get pvc "$name" -o jsonpath='{.spec.storageClassName}' 2>&1)"; then
      die "no se pudo leer el PVC $name: $clase"
    fi
    if ! rol_pvc="$(kubectl -n "$NS" get pvc "$name" -o jsonpath='{.metadata.annotations.orca-pods/jira-role}' 2>&1)"; then
      die "no se pudo leer el PVC $name: $rol_pvc"
    fi
    if ! cuenta_pvc="$(kubectl -n "$NS" get pvc "$name" -o jsonpath='{.metadata.annotations.orca-pods/jira-cuenta}' 2>&1)"; then
      die "no se pudo leer el PVC $name: $cuenta_pvc"
    fi
    if [ "$rol_pvc" != "${ORCA_PODS_JIRA_ROLE:-}" ] || [ "$cuenta_pvc" != "${J_CUENTA:-}" ]; then
      die "el PVC $name es del rol ${rol_pvc:-ninguno} (cuenta ${cuenta_pvc:-ninguna}), no de ${ORCA_PODS_JIRA_ROLE:-ninguno} (cuenta ${J_CUENTA:-ninguna}): ciérralo antes de abrirlo con otro rol"
    fi
    if es_clase_local "$clase"; then
      if ! nodo="$(kubectl -n "$NS" get pvc "$name" -o jsonpath='{.metadata.annotations.volume\.kubernetes\.io/selected-node}' 2>&1)"; then
        die "no se pudo leer el PVC $name: $nodo"
      fi
      if [ -n "$nodo" ] && [ "$nodo" != "$nodo_obj" ]; then
        copia_confirmada "$name" \
          || die "el volumen de $name sigue en $nodo (su copia a S3 no salió al suspender): reanúdalo en $nodo"
        exigir_copia "$name"
        echo "el volumen de $name está en $nodo y la sesión va a $nodo_obj: se abre desde su copia en S3" >&2
        kubectl -n "$NS" delete pvc "$name" --wait=true --timeout=120s >&2 || die "el PVC $name no se borró: reintenta"
        pvc_manifest "$name" | kubectl -n "$NS" apply -f - >&2
        return 0
      fi
    elif [ "$tipo" = "mac" ] || [ "$tipo" = "local" ]; then
      die "el volumen de $name está en el clúster: llevar a $nodo_obj un workspace del clúster no está soportado"
    fi
    # Un pod va a escribir en él: la copia de S3 deja de constar como al día.
    kubectl -n "$NS" annotate pvc "$name" orca-pods/copia-al-dia- >&2
  else
    pvc_manifest "$name" | kubectl -n "$NS" apply -f - >&2
  fi
}

# Entorno de estado.py (modo workspace) para el workspace <nombre>: su copia en <prefijo>/<nombre>.
ws_s3_env() {
  cat <<EOF
        - {name: ESTADO_MODO_WORKSPACE, value: "1"}
        - {name: ESTADO_HOME, value: /home/orca}
        - {name: ESTADO_BUCKET, value: "${ORCA_PODS_WS_S3_BUCKET}"}
        - {name: ESTADO_ENDPOINT, value: "${ORCA_PODS_WS_S3_ENDPOINT}"}
        - {name: ESTADO_REGION, value: "${ORCA_PODS_WS_S3_REGION}"}
        - {name: ESTADO_PREFIJO, value: "${ORCA_PODS_WS_S3_PREFIX}/$1"}
        - {name: ESTADO_MAX_BYTES, value: "${ORCA_PODS_WS_S3_MAX_BYTES}"}
        - {name: ESTADO_PUT_TIMEOUT, value: "${ORCA_PODS_WS_S3_PUT_TIMEOUT}"}
        - {name: ESTADO_HILOS, value: "${ORCA_PODS_WS_S3_THREADS:-1}"}
        - {name: ESTADO_LIMITE, value: "${ORCA_PODS_WS_S3_RATE_LIMIT:-20M}"}
        - {name: ESTADO_EXCLUIR, value: "${ORCA_PODS_WS_S3_EXCLUDE:-}"}
        - {name: ESTADO_RESTAURAR_HILOS, value: "1"}
        - name: LITESTREAM_ACCESS_KEY_ID
          valueFrom: {secretKeyRef: {name: "${ORCA_PODS_WS_S3_SECRET}", key: LITESTREAM_ACCESS_KEY_ID}}
        - name: LITESTREAM_SECRET_ACCESS_KEY
          valueFrom: {secretKeyRef: {name: "${ORCA_PODS_WS_S3_SECRET}", key: LITESTREAM_SECRET_ACCESS_KEY}}
EOF
}

# estado_pod_manifest <nombre> <subir|reclamar|borrar> [nodo]: pod de una vez con estado.py sobre la copia del
# workspace en S3. `subir` monta el home de un workspace ya parado (sus bases cerradas) para llevar a S3 lo que el
# sidecar `copiar` no llegó a subir, y corre en el nodo del volumen (lo fija el PV local): en un nodo local tolera su
# taint si lo tiene y NO lleva la toleración ni la label de Mac (la ClusterPolicy mac-dedicated-only las rechaza); en un Mac, al
# revés. `reclamar` (comprueba que la copia está entera y la firma) y `borrar` no montan nada y corren en cualquier nodo del clúster.
estado_pod_manifest() {
  local name="$1" orden="$2" nodo="${3:-}" e="" taint key val eff home_mount="" home_vol="" mac_label="" tolera=""
  if [ "$orden" = subir ]; then
    home_mount="        - {name: home, mountPath: /home/orca}"
    home_vol="    - name: home
      persistentVolumeClaim:
        claimName: ${name}"
    if [ -n "$nodo" ] && e="$(local_node_entry "$nodo")"; then
      case "$e" in
        *'|'*)
          taint="${e#*|}"
          if [ -n "$taint" ]; then
            val="${taint#*=}"; eff="${val#*:}"; val="${val%%:*}"; key="${taint%%=*}"
            tolera="  tolerations:
    - {key: ${key}, operator: Equal, value: ${val}, effect: ${eff}}"
          fi
          ;;
      esac
    else
      mac_label='    orca-pods/mac-workspace: "true"'
      tolera="  tolerations:
    - {key: dedicated, operator: Equal, value: mac, effect: NoSchedule}"
    fi
  fi
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${name}-${orden}
  labels:
    app.kubernetes.io/name: orca-pods-workspace
${mac_label}
    orca-pods/copia-de: "${name}"
spec:
  serviceAccountName: ${ORCA_PODS_WORKSPACE_SA}
  automountServiceAccountToken: false
  enableServiceLinks: false
  restartPolicy: Never
${tolera}
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 1000
    fsGroup: 1000
    fsGroupChangePolicy: OnRootMismatch
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: ${orden}
      image: ${ORCA_PODS_WORKSPACE_IMAGE}
      command: ["python3", "-I", "/opt/orca-pods/estado/estado.py", "${orden}"]
      env:
$(ws_s3_env "$name")
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: [ALL]
      volumeMounts:
${home_mount}
        - {name: estado, mountPath: /opt/orca-pods/estado, readOnly: true}
  volumes:
${home_vol}
    - name: estado
      configMap:
        name: ${ORCA_PODS_ESTADO_CM}
EOF
}

# correr_estado <nombre> <subir|reclamar|borrar> [nodo]: lanza el pod de estado, espera a que acabe y lo borra;
# imprime su fase (Succeeded si salió).
correr_estado() {
  local name="$1" orden="$2" c="$1-$2" t a b fase
  # 3600 s: un home grande a 20 MB/s tarda mucho más que PUT_TIMEOUT+600; vuelve en cuanto el pod acaba.
  t=3600
  kubectl -n "$NS" delete pod "$c" --ignore-not-found --wait=true >&2
  estado_pod_manifest "$name" "$orden" "${3:-}" | kubectl -n "$NS" apply -f - >&2
  # Acabe bien o mal, el primer `wait` que vuelve decide (watch de la API, sin sondeo).
  kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$c" --timeout="${t}s" >/dev/null 2>&1 & a=$!
  kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Failed "pod/$c" --timeout="${t}s" >/dev/null 2>&1 & b=$!
  wait -n "$a" "$b" || true
  kill "$a" "$b" 2>/dev/null || true
  fase="$(kubectl -n "$NS" get pod "$c" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  kubectl -n "$NS" logs "$c" >&2 || true
  kubectl -n "$NS" delete pod "$c" --ignore-not-found --wait=false >&2
  printf '%s' "$fase"
}

# copiar_y_liberar <nombre> [conservar]: con el pod parado, si su volumen es local (Mac o nodo local como sauvage)
# lo sube a S3 y, solo si la subida sale, borra el PVC. Si falla, no lo borra: con local-path (reclaim Delete)
# borrarlo destruiría los datos; el volumen se queda en el nodo y el workspace se reanuda allí. Con conservar=true
# (dormido por inactividad) en un nodo que no es un Mac, se sube y el PVC se queda, marcado.
copiar_y_liberar() {
  local name="$1" conservar="${2:-false}" fase clase nodo=""
  clase="$(kubectl -n "$NS" get pvc "$name" -o jsonpath='{.spec.storageClassName}' 2>/dev/null || true)"
  es_clase_local "$clase" || return 0
  [ -n "${ORCA_PODS_WS_S3_BUCKET:-}" ] || die "el volumen de $name es local (${clase:-sin clase}) y esta instalación no copia a S3: se queda en el nodo"
  nodo="$(kubectl -n "$NS" get pvc "$name" -o jsonpath='{.metadata.annotations.volume\.kubernetes\.io/selected-node}' 2>/dev/null || true)"
  [ -n "$nodo" ] || nodo="$(objetivo_nodo)"
  fase="$(correr_estado "$name" subir "$nodo")"
  [ "$fase" = "Succeeded" ] || die "la copia de $name a S3 no salió (${fase:-sin fase}): su volumen se queda en el nodo${nodo:+ $nodo} y se reanuda allí"
  if [ "$conservar" = true ] && local_node_entry "$nodo" >/dev/null; then
    kubectl -n "$NS" annotate pvc "$name" "orca-pods/copia-al-dia=$(date +%s)" --overwrite >&2
    echo "suspend: $name copiado a S3; su volumen se queda en $nodo para despertar sin restaurar" >&2
    return 0
  fi
  kubectl -n "$NS" delete pvc "$name" --wait=false
  echo "suspend: $name copiado a S3 y su volumen${nodo:+ de $nodo} liberado" >&2
}

# exigir_copia <nombre>: muere si la copia en S3 no está entera, antes de crear o borrar nada. Si lo está, la firma: un
# sidecar que siga vivo con el volumen de antes ya no puede publicar en ella, ni siquiera que ese volumen se borra.
exigir_copia() {
  local name="$1" fase
  fase="$(correr_estado "$name" reclamar)"
  [ "$fase" = "Succeeded" ] || die "no hay una copia entera de $name en S3 (${fase:-sin fase}): no se crea nada${VOLUMEN_CAIDO:+; su volumen sigue en $VOLUMEN_CAIDO, espera a que vuelva ese nodo}"
}

# exigir_al_dia <nombre>: muere si no consta que la copia tiene lo último de un volumen cuyo nodo no responde. La única
# prueba que vale es el pod de la sesión en ese nodo con `copiar` Ready: su último estado queda en la API aunque el nodo
# caiga. Sin pod (un suspend que no acabó de copiar, o que murió a medias), sin estado o sin Ready, ese volumen puede
# tener lo que no está en ningún otro sitio.
exigir_al_dia() {
  local name="$1" pod listo por="iba atrasada o no se sabe"
  pod="$(kubectl -n "$NS" get pod "$name" --ignore-not-found -o json 2>&1)" || die "no se pudo leer el pod $name: $pod"
  [ -n "$pod" ] || por="ya no tiene pod: se suspendió sin acabar de copiarse"
  listo="$(jq -r --arg n "$VOLUMEN_CAIDO" 'select(.spec.nodeName == $n) | .status.initContainerStatuses[]? | select(.name == "copiar") | .ready' <<<"$pod")" || listo=""
  [ "$listo" = true ] || die "el nodo $VOLUMEN_CAIDO no responde y no consta que la copia de $name en S3 esté al día ($por): puede haber trabajo que solo está en su volumen. No se borra nada: espera a que vuelva $VOLUMEN_CAIDO"
}

# descartar_volumen_caido <nombre> (INFRA-1903): el volumen está en un nodo que no responde. Solo si consta que la copia en
# S3 está al día y está entera se borran su PVC y su pod, para que la sesión se restaure en otro nodo. El PVC se marca
# primero: el pod es la prueba, y sin él un reintento a medias no sabría que ya se decidió.
descartar_volumen_caido() {
  local name="$1"
  [ -n "$VOLUMEN_CAIDO" ] || return 0
  [ -n "$VOLUMEN_BORRANDOSE" ] || copia_confirmada "$name" || exigir_al_dia "$name"
  exigir_copia "$name"
  echo "el nodo $VOLUMEN_CAIDO no responde: se descarta el volumen de $name y se abre desde su copia en S3" >&2
  kubectl -n "$NS" delete pvc "$name" --ignore-not-found --wait=false
  kubectl -n "$NS" delete pod "$name" "$name-subir" --ignore-not-found --force --grace-period=0
  kubectl -n "$NS" delete pvc "$name" --ignore-not-found --wait=true --timeout=120s \
    || die "el PVC $name no se borró: reintenta"
}

# borrar_copia <nombre> (destroy, Dani 15-12): borra su copia en S3, si esta instalación copia; si no, un
# workspace nuevo con el mismo id restauraría la vieja.
borrar_copia() {
  local name="$1" fase
  [ -n "${ORCA_PODS_WS_S3_BUCKET:-}" ] || return 0
  fase="$(correr_estado "$name" borrar)"
  [ "$fase" = "Succeeded" ] || die "la copia de $name en S3 no se borró (${fase:-sin fase}): queda en ${ORCA_PODS_WS_S3_PREFIX}/$name"
  echo "destroy: copia de $name en S3 borrada" >&2
}

# escribir_env_pod <pod> <projectRoot> <json>: variables de la sesión en .claude/settings.local.json del pod, que es
# de donde las lee la guarda del rol (INFRA-1835). No pisa un fichero versionado ni sigue enlaces.
escribir_env_pod() {
  local pod="$1" root="$2" env_json="$3"
  kubectl -n "$NS" exec -i "$pod" -c orca -- python3 -I - "$root" "$env_json" <<'PY'
import json, os, subprocess, sys, tempfile
root, env = sys.argv[1], json.loads(sys.argv[2])
rel = ".claude/settings.local.json"
git = lambda *a: subprocess.run(["git", "-C", root, *a], capture_output=True, text=True)
if git("ls-files", "--error-unmatch", "--", rel).returncode == 0:
    sys.exit(f"el repo versiona {rel}: no se pisa")
path = os.path.join(root, rel)
if os.path.islink(os.path.dirname(path)) or os.path.islink(path):
    sys.exit(f"{rel} es un enlace: no se escribe")
os.makedirs(os.path.dirname(path), exist_ok=True)
data = json.load(open(path)) if os.path.exists(path) else {}
data.setdefault("env", {}).update(env)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path))   # 0600, y no sigue un enlace puesto de antemano
with os.fdopen(fd, "w") as out:
    json.dump(data, out, indent=2)
os.replace(tmp, path)
exclude = os.path.join(root, git("rev-parse", "--git-path", "info/exclude").stdout.strip())
os.makedirs(os.path.dirname(exclude), exist_ok=True)
with open(exclude, "a+") as out:
    out.seek(0)
    if rel not in out.read().splitlines():
        out.write(f"\n{rel}\n")
PY
}

# preparar_rol_pod <pod> <projectRoot> (INFRA-1884): con rol, el pod queda listo antes de que nadie abra un chat en
# él: la credencial Jira de su cuenta, gh y git y, en un pod de ticket, las cuatro variables del rol. El pod que nace
# del chat de una persona (ORCA_PODS_SESION_PERSONA) no las lleva: ese chat es una sesión en vivo, como en el daemon.
# Si falta algo, la receta falla y dice qué.
preparar_rol_pod() {
  local pod="$1" root="$2" env_json falta variables=""
  [ -n "${ORCA_PODS_JIRA_ROLE:-}" ] || return 0
  if [ -z "${ORCA_PODS_SESION_PERSONA:-}" ]; then
    variables="JIRA_ROL JIRA_CUENTA COMPANY_AGENT COMPANY_SESION"
    env_json="$(jq -cn --arg rol "$ORCA_PODS_JIRA_ROLE" --arg cuenta "$J_CUENTA" \
      '{JIRA_ROL: $rol, JIRA_CUENTA: $cuenta, COMPANY_AGENT: ("company-" + $rol), COMPANY_SESION: "1"}')"
    escribir_env_pod "$pod" "$root" "$env_json" || die "falta en el pod: las variables del rol (no se pudo escribir $root/.claude/settings.local.json)"
  fi
  falta="$(kubectl -n "$NS" exec "$pod" -c orca -- sh -c '
    for programa in gh git; do command -v "$programa" >/dev/null 2>&1 || printf "%s " "$programa"; done
    for variable in $3; do
      jq -e --arg v "$variable" ".env[\$v] // empty" "$1/.claude/settings.local.json" >/dev/null 2>&1 || printf "%s " "$variable"
    done
    test -s "$HOME/.company/jira/roles/$2/api.token" || printf "Secret-de-Jira-de-la-cuenta-%s " "$2"
  ' sh "$root" "$J_CUENTA" "$variables")" || die "falta en el pod: no se pudo comprobar su preparación"
  [ -z "$falta" ] || die "falta en el pod: ${falta% }"
}

# svc_jira_anotaciones <nombre>: la pareja rol/cuenta que el Service guarda (sobrevive al suspender en
# local-path). 0 = existe con las dos claves (aunque estén vacías), 1 = no existe, 2 = existe sin ambas.
# Un error de la API no es «no existe»: muere para que create/resume no sigan a ciegas.
svc_jira_anotaciones() {
  local name="$1" json
  if ! json="$(kubectl -n "$NS" get svc "$name" --ignore-not-found -o json 2>&1)"; then
    die "no se pudo leer el Service $name: $json"
  fi
  [ -n "$json" ] || return 1
  jq -e '(.metadata.annotations // {}) | (has("orca-pods/jira-role") and has("orca-pods/jira-cuenta"))' >/dev/null <<<"$json" || return 2
  SVC_JIRA_ROL="$(jq -r '.metadata.annotations["orca-pods/jira-role"]' <<<"$json")"
  SVC_JIRA_CUENTA="$(jq -r '.metadata.annotations["orca-pods/jira-cuenta"]' <<<"$json")"
  SVC_PERSONA="$(jq -r '.metadata.annotations["orca-pods/persona"] // empty' <<<"$json")"
  return 0
}

svc_manifest() {
  local name="$1" port="$2" creando="${3:-}" jira_ann
  jira_exigir
  jira_ann="  annotations:
    orca-pods/jira-role: \"${ORCA_PODS_JIRA_ROLE:-}\"
    orca-pods/jira-cuenta: \"${J_CUENTA:-}\"
"
  [ -z "$creando" ] || jira_ann+="    orca-pods/creando: \"true\"
"
  [ -z "${ORCA_PODS_SESION_PERSONA:-}" ] || jira_ann+="    orca-pods/persona: \"true\"
"
  cat <<EOF
apiVersion: v1
kind: Service
metadata:
  name: ${name}
${jira_ann}  labels:
    app.kubernetes.io/name: orca-pods-workspace
    orca-pods/instance: "${name}"
spec:
  type: ClusterIP
  # El pod no está Ready mientras su copia va atrasada: la sesión sigue atendiendo (INFRA-1903).
  publishNotReadyAddresses: true
  selector:
    orca-pods/instance: "${name}"
  ports:
    - name: ws
      port: ${port}
      targetPort: ws
EOF
}

# Pod del workspace: su PVC en /home/orca (clon, worktree y ~/.claude), managed settings de Claude
# en /etc/claude-code/managed-settings.json (fichero por subPath, solo lectura), y el sidecar del proxy de AgentGateway si está activado.
# Uso: pod_manifest <nombre> <repo_url> <repo_ref> <puerto> <pairing_address>
pod_manifest() {
  local name="$1" repo_url="$2" repo_ref="$3" port="$4" pairing="$5"
  local sc_yaml env_extra="" sidecar="" sidecar_vol="" git_mount="" git_vol="" init="" init_vol="" init_mount="" plazo=30 jira_ann=""
  local prio="${ORCA_PODS_PRIORITY_CLASS:-}" cpu_lim cpu mem mem_lim prio_yaml="" cpu_lim_yaml="" t
  cpu_lim="$(talla limits cpu ORCA_PODS_WS_CPU_LIMIT)"
  cpu="$(talla requests cpu ORCA_PODS_WS_CPU)"
  mem="$(talla requests memory ORCA_PODS_WS_MEMORY)"
  mem_lim="$(talla limits memory ORCA_PODS_WS_MEMORY_LIMIT)"
  cpu="${cpu:-250m}" mem="${mem:-1Gi}" mem_lim="${mem_lim:-4Gi}"
  jira_exigir
  # INFRA-1871: prioridad y techo de CPU salen de los values (vacío = no se pone).
  [ -z "$prio" ] || [[ "$prio" =~ ^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$ ]] || die "priorityClassName no válido: $prio"
  [ -z "$cpu_lim" ] || [[ "$cpu_lim" =~ ^[0-9]+(\.[0-9]+)?m?$ ]] || die "límite de CPU no válido: $cpu_lim"
  [[ "$cpu" =~ ^[0-9]+(\.[0-9]+)?m?$ ]] || die "CPU no válida: $cpu"
  for t in "$mem" "$mem_lim"; do
    [[ "$t" =~ ^[0-9]+(Mi|Gi)$ ]] || die "memoria no válida: $t"
  done
  [ -z "$prio" ] || prio_yaml="  priorityClassName: ${prio}
"
  [ -z "$cpu_lim" ] || cpu_lim_yaml="
          cpu: ${cpu_lim}"
  # El `gh` del pod de una persona fusiona con el token de escritura; el de un ticket, no.
  [ -z "${ORCA_PODS_SESION_PERSONA:-}" ] || env_extra+="
        - name: ORCA_PODS_SESION_PERSONA
          value: \"1\""

  # Secrets de git, LiteLLM y /orca/turno: los del proyecto (state file) o los de la instancia (env.sh), para el
  # mínimo privilegio por proyecto. Los locales sombrean las de env.sh solo dentro de esta función.
  local g gw gwr ll tu
  g="$(proyecto gitSecret ORCA_PODS_GIT_SECRET)"
  gw="$(proyecto gitWriteSecret ORCA_PODS_GIT_WRITE_SECRET)"
  gwr="$(proyecto gitWriteRepo ORCA_PODS_GIT_WRITE_REPO)"
  ll="$(proyecto litellmSecret ORCA_PODS_LITELLM_SECRET)"
  tu="$(proyecto turnoSecret ORCA_PODS_TURNO_SECRET)"
  # El state file lo escribe quien declara el proyecto: estos valores van tal cual al YAML del pod.
  local v
  for v in "$g" "$gw" "$ll" "$tu"; do
    [ -z "$v" ] || [[ "$v" =~ ^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$ ]] || die "nombre de Secret no válido (DNS-1123): $v"
    # Los del daemon (lista del chart en env.sh) no llegan a un workspace.
    [ -z "$v" ] || [[ " ${ORCA_PODS_RESERVED_SECRETS:-} " != *" $v "* ]] || die "Secret reservado del daemon: $v"
  done
  [ -z "$gwr" ] || [[ "$gwr" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "gitWriteRepo no es <owner>/<repo>: $gwr"
  for v in "$repo_url" "$repo_ref"; do
    [[ "$v" != *[\"\\\$\`$'\n'$'\r']* ]] || die "repoUrl/repoRef con comillas, barras, \$, \` o saltos de línea"
  done
  # INFRA-1884: un chat abierto desde un espacio trabaja en la rama y el commit de ese espacio. Van tal cual al YAML.
  local rama="${ORCA_REPO_BRANCH:-}" commit="${ORCA_REPO_COMMIT:-}"
  if [ -n "$commit" ]; then
    [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "ORCA_REPO_COMMIT no es un commit"
    [[ -z "$rama" || "$rama" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || die "rama con caracteres no admitidos: $rama"
    env_extra+="
        - name: REPO_COMMIT
          value: \"${commit}\"
        - name: REPO_RAMA
          value: \"${rama}\""
  fi
  # INFRA-1868: ata los Secrets del proyecto a su repo y a la lista fija de la instancia.
  guarda_secrets_proyecto "$repo_url"
  local ORCA_PODS_GIT_SECRET="$g" ORCA_PODS_GIT_WRITE_SECRET="$gw" ORCA_PODS_GIT_WRITE_REPO="$gwr" ORCA_PODS_LITELLM_SECRET="$ll" ORCA_PODS_TURNO_SECRET="$tu"
  local h_mount h_vol p_env p_port
  hindsight_pod_vars
  panel_pod_vars "$name"
  sc_yaml="$(node_selector_yaml)"
  local mac_label=""
  [ "$(sitio_tipo)" = "mac" ] && mac_label='    orca-pods/mac-workspace: "true"'
  # INFRA-1867: el pod lleva su rol y su cuenta para que reuse_or_recreate no reutilice el de otro.
  jira_ann="  annotations:
    orca-pods/jira-role: \"${ORCA_PODS_JIRA_ROLE:-}\"
    orca-pods/jira-cuenta: \"${J_CUENTA:-}\"
"

  if [ -n "${ORCA_PODS_GIT_SECRET:-}" ]; then
    # Token de git como volumen, no como env: si el Secret se renueva (un generador de
    # ExternalSecrets lo rota cada hora), el kubelet actualiza el fichero y el pod lee el vigente.
    # El credential helper (git-credencial.sh, del ConfigMap de la receta) va en el env del pod para
    # que cualquier shell del contenedor lo tenga: sesiones, `kubectl exec` y `orca vm env doctor`.
    # Claude Code apaga GIT_ASKPASS, por eso helper.
    env_extra="${env_extra}
        - name: GIT_TOKEN_FILE
          value: /var/run/orca-pods/git/${ORCA_PODS_GIT_SECRET_KEY:-token}
        - name: GIT_CONFIG_COUNT
          value: \"2\"
        - name: GIT_CONFIG_KEY_0
          value: credential.helper
        - name: GIT_CONFIG_VALUE_0
          value: /opt/orca-pods/recipes/git-credencial.sh
        - name: GIT_CONFIG_KEY_1
          value: credential.useHttpPath
        - name: GIT_CONFIG_VALUE_1
          value: \"true\""
    git_mount="
        - name: git-token
          mountPath: /var/run/orca-pods/git
          readOnly: true"
    git_vol="
    - name: git-token
      secret:
        secretName: ${ORCA_PODS_GIT_SECRET}
        optional: true
        defaultMode: 0400"
    if [ -n "${ORCA_PODS_GIT_WRITE_SECRET:-}" ]; then
      env_extra="${env_extra}
        - name: GIT_WRITE_REPO
          value: \"${ORCA_PODS_GIT_WRITE_REPO:?ORCA_PODS_GIT_WRITE_REPO (git.write.repo del chart)}\"
        - name: GIT_WRITE_TOKEN_FILE
          value: /var/run/orca-pods/git-write/${ORCA_PODS_GIT_WRITE_SECRET_KEY:-token}"
      git_mount="${git_mount}
        - name: git-write-token
          mountPath: /var/run/orca-pods/git-write
          readOnly: true"
      git_vol="${git_vol}
    - name: git-write-token
      secret:
        secretName: ${ORCA_PODS_GIT_WRITE_SECRET}
        optional: true
        defaultMode: 0400"
    fi
  fi
  if [ -n "${ORCA_PODS_TURNO_SECRET:-}" ]; then
    # Token propio de /orca/turno de la fachada (INFRA-1776 P4): volumen, no env, como el de git.
    env_extra="${env_extra}
        - name: FACHADA_URL
          value: \"${ORCA_PODS_FACHADA_URL:?ORCA_PODS_FACHADA_URL (turno.fachadaUrl del chart)}\"
        - name: ORCA_TURNO_TOKEN_FILE
          value: /var/run/orca-pods/turno/${ORCA_PODS_TURNO_SECRET_KEY:-token}"
    git_mount="${git_mount}
        - name: turno-token
          mountPath: /var/run/orca-pods/turno
          readOnly: true"
    git_vol="${git_vol}
    - name: turno-token
      secret:
        secretName: ${ORCA_PODS_TURNO_SECRET}
        optional: true
        defaultMode: 0400"
  fi
  # INFRA-1867: rol del pod (ORCA_PODS_JIRA_ROLE y JIRA_CUENTA, salen de --env al abrir). Solo recibe la
  # credencial de la cuenta Jira de su rol (y las extra de esa cuenta, INFRA-1916: el maker lanza a qa y
  # architect, que firman con la suya), cada una montada readOnly 0400 en roles/<cuenta>; strict para que
  # un --rol sin credencial montada falle en vez de caer al operador. Sin rol, ninguna; con rol y sin
  # cuenta o sin cuentas configuradas, falla cerrado.
  if [ -n "${ORCA_PODS_JIRA_ROLE:-}" ]; then
    env_extra="${env_extra}
        - name: JIRA_AGENT_IDENTITY
          value: \"strict\"
        - name: ORCA_PODS_ROL
          value: \"${ORCA_PODS_JIRA_ROLE}\"
        - name: ORCA_PODS_CUENTA
          value: \"${J_CUENTA}\""
    local cuenta vol propia="$J_CUENTA"
    for cuenta in "$propia" $(jira_extra "$propia"); do
      jira_resolver "$cuenta"
      vol=jira-cred
      [ "$cuenta" = "$propia" ] || vol="jira-cred-$cuenta"
      git_mount="${git_mount}
        - name: ${vol}
          mountPath: /home/orca/.company/jira/roles/${J_CUENTA}
          readOnly: true"
      git_vol="${git_vol}
    - name: ${vol}
      secret:
        secretName: ${J_SECRET}
        defaultMode: 0400
        items:
          - {key: username, path: user}
          - {key: api_token, path: api.token}"
      [ "$J_URL" = 0 ] || git_vol="${git_vol}
          - {key: jira_url, path: jira_url}"
    done
  fi
  if [ -n "${ORCA_PODS_ACTIVADOR_URL:-}" ]; then
    env_extra="${env_extra}
        - name: ACTIVADOR_URL
          value: \"${ORCA_PODS_ACTIVADOR_URL}\""
  fi
  if [ -n "${ORCA_PODS_LITELLM_URL:-}" ]; then
    env_extra="${env_extra}
        - name: ANTHROPIC_BASE_URL
          value: \"${ORCA_PODS_LITELLM_URL}\""
  fi
  if [ -n "${ORCA_PODS_LITELLM_SECRET:-}" ]; then
    env_extra="${env_extra}
        - name: ANTHROPIC_AUTH_TOKEN
          valueFrom:
            secretKeyRef:
              name: ${ORCA_PODS_LITELLM_SECRET}
              key: ${ORCA_PODS_LITELLM_SECRET_KEY:-LITELLM_API_KEY}
              optional: true
        - name: LITELLM_API_KEY
          valueFrom:
            secretKeyRef:
              name: ${ORCA_PODS_LITELLM_SECRET}
              key: ${ORCA_PODS_LITELLM_SECRET_KEY:-LITELLM_API_KEY}
              optional: true"
  fi

  if [ -n "${ORCA_PODS_HARNESS_SETUP_REPO:-}" ]; then
    env_extra="${env_extra}
        - name: HARNESS_SETUP_REPO
          value: \"${ORCA_PODS_HARNESS_SETUP_REPO}\"
        - name: HARNESS_SETUP_REF
          value: \"${ORCA_PODS_HARNESS_SETUP_REF:-main}\"
        - name: HARNESS_SETUP_SCRIPT
          value: \"${ORCA_PODS_HARNESS_SETUP_SCRIPT:-alta.sh}\""
  fi

  if [ "${ORCA_PODS_AGENTGATEWAY_ENABLED:-false}" = "true" ]; then
    # args, no command: con el tini de la imagen. node como PID 1 no atiende SIGTERM y gastaría el plazo del pod, que es
    # el que tiene el sidecar `copiar` para la última subida (INFRA-1903).
    sidecar="
    - name: auth-proxy
      image: ${ORCA_PODS_WORKSPACE_IMAGE}
      args: [\"node\", \"/opt/orca-pods/proxy/agentgateway-auth-proxy.js\"]
      env:
        - name: PROXY_PORT
          value: \"${ORCA_PODS_AGENTGATEWAY_PORT:-8790}\"
        - name: GATEWAY_URL
          value: \"${ORCA_PODS_AGENTGATEWAY_URL}\"
        - name: KEYCLOAK_TOKEN_URL
          value: \"${ORCA_PODS_AGENTGATEWAY_TOKEN_URL}\"
        - name: KC_CLIENT_ID
          value: \"${ORCA_PODS_AGENTGATEWAY_CLIENT_ID:-agentgateway-mcp}\"
        - name: KC_CLIENT_SECRET
          valueFrom:
            secretKeyRef:
              name: ${ORCA_PODS_AGENTGATEWAY_SECRET}
              key: ${ORCA_PODS_AGENTGATEWAY_SECRET_KEY:-KC_CLIENT_SECRET}
      livenessProbe:
        exec:
          command: [\"curl\", \"-fsS\", \"-m\", \"2\", \"-o\", \"/dev/null\", \"http://127.0.0.1:${ORCA_PODS_AGENTGATEWAY_PORT:-8790}/healthz\"]
        initialDelaySeconds: 10
        periodSeconds: 20
        failureThreshold: 3
      resources:
        requests:
          cpu: 10m
          memory: 64Mi
        limits:
          memory: 256Mi
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: [ALL]
      volumeMounts:
        - name: auth-proxy
          mountPath: /opt/orca-pods/proxy
          readOnly: true"
    sidecar_vol="
    - name: auth-proxy
      configMap:
        name: ${ORCA_PODS_AUTH_PROXY_CM}"
  fi

  # Volumen local y S3: antes de Orca, estado.py restaurar deja el home entero si el volumen no tiene la marca
  # de restaurado (PVC nuevo, o restauración cortada que se repite) y no toca nada si ya la tiene. Sin S3 o en
  # un volumen del clúster (Longhorn) no hay initContainer.
  # Después, el sidecar `copiar` (INFRA-1903) sube cada cambio mientras la sesión trabaja. Arranca antes que Orca y para
  # después: el plazo del pod cubre la parada de Orca y la última subida. La credencial de S3 no llega al contenedor de
  # la sesión, que tampoco ve la carpeta del índice y de la marca: la tapa el ConfigMap `estado`, porque la política de
  # admisión del clúster (orca-pods-workspace-create) no deja poner un emptyDir.
  if [ -n "${ORCA_PODS_WS_S3_BUCKET:-}" ] && volumen_local; then
    init="
  initContainers:
    - name: restaurar
      image: ${ORCA_PODS_WORKSPACE_IMAGE}
      command: [\"python3\", \"-I\", \"/opt/orca-pods/estado/estado.py\", \"restaurar\"]
      env:
$(ws_s3_env "$name")
      resources:
        limits:
          memory: 512Mi
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: [ALL]
      volumeMounts:
        - {name: home, mountPath: /home/orca}
        - {name: estado, mountPath: /opt/orca-pods/estado, readOnly: true}
    - name: copiar
      image: ${ORCA_PODS_WORKSPACE_IMAGE}
      restartPolicy: Always
      command: [\"python3\", \"-I\", \"/opt/orca-pods/estado/estado.py\", \"vigilar\"]
      env:
$(ws_s3_env "$name")
      resources:
        requests:
          cpu: ${ORCA_PODS_WS_S3_CPU:-5m}
          memory: ${ORCA_PODS_WS_S3_MEMORY:-64Mi}
        limits:
          memory: ${ORCA_PODS_WS_S3_MEMORY_LIMIT:-512Mi}
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: [ALL]
      # Ready = la copia está al día. Lo pregunta el kubelet, y queda en la API para cuando el nodo no conteste.
      readinessProbe:
        exec:
          command: [\"sh\", \"-c\", \"read -r h < /home/orca/.orca-pods-estado/al-dia-hasta && [ \$h -gt \$(date +%s) ]\"]
        periodSeconds: 20
        timeoutSeconds: 5
        failureThreshold: 1
      volumeMounts:
        - {name: home, mountPath: /home/orca}
        - {name: estado, mountPath: /opt/orca-pods/estado, readOnly: true}"
    init_vol="
    - name: estado
      configMap:
        name: ${ORCA_PODS_ESTADO_CM}"
    init_mount="
        - {name: estado, mountPath: /home/orca/.orca-pods-estado, readOnly: true}"
    plazo=120
  fi

  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${name}
${jira_ann}  labels:
    app.kubernetes.io/name: orca-pods-workspace
    app.kubernetes.io/instance: ${name}
    orca-pods/instance: "${name}"
${mac_label}
spec:
  serviceAccountName: ${ORCA_PODS_WORKSPACE_SA}
  automountServiceAccountToken: false
  enableServiceLinks: false
${prio_yaml}${sc_yaml}
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 1000
    fsGroup: 1000
    fsGroupChangePolicy: OnRootMismatch
    seccompProfile:
      type: RuntimeDefault
  terminationGracePeriodSeconds: ${plazo}${init}
  containers:
    - name: orca
      image: ${ORCA_PODS_WORKSPACE_IMAGE}
      # args, no command: se conserva la ENTRYPOINT de la imagen (tini), que adopta y reapea el orcad
      # que el lanzador de serve deja desligado.
      args: ["/bin/bash", "/opt/orca-pods/recipes/in-pod-setup.sh"]
      env:
        - name: HOME
          value: /home/orca
        - name: REPO_URL
          value: "${repo_url}"
        - name: REPO_REF
          value: "${repo_ref}"
        - name: ORCA_PODS_PORT
          value: "${port}"
        - name: PAIRING_ADDRESS
          value: "${pairing}"${env_extra}${p_env}
      ports:
        - name: ws
          containerPort: ${port}${p_port}
      # INFRA-1913: cada segundo desde el arranque: wait_ready sigue en cuanto Orca escucha. Con 15 fallos, un pod
      # ocupado aguanta los mismos 15 s sin contestar antes de salir del Service.
      readinessProbe:
        tcpSocket:
          port: ws
        periodSeconds: 1
        failureThreshold: 15
      livenessProbe:
        tcpSocket:
          port: ws
        initialDelaySeconds: 120
        periodSeconds: 30
        failureThreshold: 6
      resources:
        requests:
          cpu: ${cpu}
          memory: ${mem}
        limits:
          memory: ${mem_lim}${cpu_lim_yaml}
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: [ALL]
      volumeMounts:
        - name: home
          mountPath: /home/orca
        - name: recipes
          mountPath: /opt/orca-pods/recipes
          readOnly: true
        - name: managed-settings
          mountPath: /etc/claude-code/managed-settings.json
          subPath: managed-settings.json
          readOnly: true
        - name: modelos
          mountPath: /var/run/orca-pods/modelos
          readOnly: true${git_mount}${h_mount}${init_mount}${sidecar}
  volumes:
    - name: home
      persistentVolumeClaim:
        claimName: ${name}
    - name: recipes
      configMap:
        name: ${ORCA_PODS_RECIPES_CM}
        defaultMode: 0755
    - name: managed-settings
      configMap:
        name: ${ORCA_PODS_MANAGED_SETTINGS_CM}
    # DGX-2449: el plugin harness lee con este token el ConfigMap control-nexus/model-routing, con el modelo de cada
    # subagente. Su Role (dgx-infra) solo da \`get\` de ese objeto; el automount sigue apagado.
    - name: modelos
      projected:
        sources:
          - serviceAccountToken: {path: token, expirationSeconds: 3600}
          - configMap: {name: kube-root-ca.crt, items: [{key: ca.crt, path: ca.crt}]}${git_vol}${h_vol}${sidecar_vol}${init_vol}
EOF
}

# atiende <nombre>: con volumen local, el pod tiene en marcha los contenedores de la sesión aunque `copiar` no esté Ready.
# Su copia va atrasada, y borrarlo sería cortar una sesión que funciona.
atiende() {
  volumen_local || return 1
  kubectl -n "$NS" get pod "$1" -o json | jq -e '.metadata.deletionTimestamp == null and (.status.containerStatuses // [] | length > 0 and all(.ready))' >/dev/null
}

# El pod ya existe: si atiende se deja (create es idempotente); si no, se borra para recrearlo.
reuse_or_recreate() {
  local name="$1" rol_pod="" cuenta_pod=""
  jira_exigir
  if kubectl -n "$NS" get pod "$name" >/dev/null 2>&1; then
    if [ "$(kubectl -n "$NS" get pod "$name" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = "True" ] || atiende "$name"; then
      rol_pod="$(kubectl -n "$NS" get pod "$name" -o jsonpath='{.metadata.annotations.orca-pods/jira-role}' 2>/dev/null || true)"
      cuenta_pod="$(kubectl -n "$NS" get pod "$name" -o jsonpath='{.metadata.annotations.orca-pods/jira-cuenta}' 2>/dev/null || true)"
      if [ "$rol_pod" != "${ORCA_PODS_JIRA_ROLE:-}" ] || [ "$cuenta_pod" != "${J_CUENTA:-}" ]; then
        die "el pod $name es del rol ${rol_pod:-ninguno} (cuenta ${cuenta_pod:-ninguna}), no de ${ORCA_PODS_JIRA_ROLE:-ninguno} (cuenta ${J_CUENTA:-ninguna}): ciérralo con orca-pod.sh cerrar antes de abrirlo con otro rol"
      fi
      echo "el pod $name ya está Ready; se reutiliza" >&2
      return 0
    fi
    kubectl -n "$NS" delete pod "$name" --wait=true
  fi
  return 1
}

# Pod, Service y PVC de un create que no terminó. La copia en S3 no se toca.
retirar_a_medias() {
  echo "create: se retira lo que quedó a medias de $1" >&2
  kubectl -n "$NS" delete pod "$1" --ignore-not-found --wait=true >&2
  kubectl -n "$NS" delete service,pvc "$1" --ignore-not-found --wait=false >&2
}

# Lo que el contenedor de la sesión dejó dicho al morir (in-pod-setup.sh), para el error de la receta.
motivo_arranque() {
  local motivo
  motivo="$(kubectl -n "$NS" get pod "$1" -o jsonpath='{.status.containerStatuses[?(@.name=="orca")].lastState.terminated.message}' 2>/dev/null)" || return 0
  [ -z "$motivo" ] || printf ': %s' "$motivo"
}

# wait_ready <pod> [apertura nueva: lo que creó esta ejecución se retira si el pod no cabe]
wait_ready() {
  local name="$1" nuevo="${2:-}" init_timeout="${ORCA_PODS_INIT_TIMEOUT:-3600}" ready_timeout="${ORCA_PODS_READY_TIMEOUT:-300}" contenedores=orca c motivo
  # Primero que el pod quepa (Pending no llega nunca a Initialized). Un pod que cabe se coloca en segundos.
  kubectl -n "$NS" wait --for=condition=PodScheduled "pod/$name" --timeout="${ORCA_PODS_SCHEDULED_TIMEOUT:-60}s" || {
    motivo="$(kubectl -n "$NS" get pod "$name" -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].message}' 2>/dev/null)" || motivo=""
    kubectl -n "$NS" describe "pod/$name" >&2
    # Sin borrarlo arrancaría solo cuando hubiera sitio, sin nadie esperándolo.
    kubectl -n "$NS" delete pod "$name" --ignore-not-found --wait=true
    [ -z "$nuevo" ] || kubectl -n "$NS" delete service,pvc "$name" --ignore-not-found --wait=false
    die "el pod $name no quedó PodScheduled${motivo:+: $motivo}"
  }
  # Un volumen local restaura la copia de S3 en el initContainer `restaurar`: a 20 MB/s un home grande tarda
  # mucho más que el plazo de Ready. Initialized con su plazo y después los contenedores con el de siempre.
  if volumen_local; then
    kubectl -n "$NS" wait --for=condition=Initialized "pod/$name" --timeout="${init_timeout}s" || {
      kubectl -n "$NS" describe "pod/$name" >&2
      die "el pod $name no quedó Initialized (restauración desde S3)"
    }
    # Ready de todo el pod no: `copiar` no lo está hasta tener la copia al día, y con S3 caído la sesión abre igual.
    [ "${ORCA_PODS_AGENTGATEWAY_ENABLED:-}" != true ] || contenedores="orca auth-proxy"
    for c in $contenedores; do
      kubectl -n "$NS" wait --for=jsonpath="{.status.containerStatuses[?(@.name==\"$c\")].ready}"=true "pod/$name" --timeout="${ready_timeout}s" || {
        kubectl -n "$NS" describe "pod/$name" >&2
        die "el contenedor $c del pod $name no quedó Ready$(motivo_arranque "$name")"
      }
    done
    return 0
  fi
  kubectl -n "$NS" wait --for=condition=Ready "pod/$name" --timeout="${ready_timeout}s" || {
    kubectl -n "$NS" describe "pod/$name" >&2
    die "el pod $name no quedó Ready$(motivo_arranque "$name")"
  }
}

# Espera el JSON que `orca serve --recipe-json` escribe en ~/.orca/recipe.json dentro del pod.
wait_recipe() {
  local name="$1" deadline=$(( $(date +%s) + ${ORCA_PODS_RECIPE_TIMEOUT:-600} )) json
  while :; do
    if json="$(kubectl -n "$NS" exec "$name" -c orca -- cat /home/orca/.orca/recipe.json 2>/dev/null)" \
      && printf '%s' "$json" | jq -e '.pairingCode and .projectRoot' >/dev/null 2>&1; then
      printf '%s' "$json"
      return 0
    fi
    [ "$(date +%s)" -lt "$deadline" ] || {
      echo "--- logs del pod ---" >&2
      kubectl -n "$NS" logs "$name" -c orca --tail=50 >&2 || true
      kubectl -n "$NS" exec "$name" -c orca -- cat /home/orca/.orca/serve.log 2>/dev/null >&2 || true
      die "orca serve no escribió el JSON de la receta en $name"
    }
    sleep 1
  done
}

# INFRA-1869: credencial de Hindsight en el pod de workspace (nota-security-identidad.md §5): la misma
# credencial compartida de las mesas por subPath en ~/.hindsight-hooks.env (0440 root:1000: los hooks
# solo leen el fichero) y la CA pública en ~/.hindsight-ca-bundle.pem. La credencial trae
# SSL_CERT_FILE=/home/dibanez/.hindsight-ca-bundle.pem (ruta del home de las mesas): la CA va también
# ahí para que los hooks que hacen `. "$ENV_FILE"` y usan curl la encuentren; no se pone SSL_CERT_FILE
# en el env del contenedor porque sustituiría el almacén de CAs de todo el pod (jira_rest.py y demás
# hablan con CAs públicas). Sin ORCA_PODS_HINDSIGHT_SECRET no monta nada. Deja h_mount/h_vol en el
# llamante (pod_manifest las declara locales).
hindsight_pod_vars() {
  h_mount="" h_vol=""
  local sec="${ORCA_PODS_HINDSIGHT_SECRET:-}" key="${ORCA_PODS_HINDSIGHT_SECRET_KEY:-hindsight_hooks_env}" ca="${ORCA_PODS_HINDSIGHT_CA_CM:-}"
  [ -n "$sec" ] || return 0
  [[ "$sec" =~ ^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$ ]] || die "nombre de Secret no válido (DNS-1123): $sec"
  [[ "$key" =~ ^[-._a-zA-Z0-9]+$ ]] || die "clave de Secret no válida: $key"
  h_mount="
        - name: hindsight-hooks-env
          mountPath: /home/orca/.hindsight-hooks.env
          subPath: ${key}
          readOnly: true"
  h_vol="
    - name: hindsight-hooks-env
      secret:
        secretName: ${sec}
        items:
          - key: ${key}
            path: ${key}
        defaultMode: 0440"
  if [ -n "$ca" ]; then
    [[ "$ca" =~ ^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$ ]] || die "nombre de ConfigMap no válido (DNS-1123): $ca"
    h_mount="${h_mount}
        - name: hindsight-ca
          mountPath: /home/orca/.hindsight-ca-bundle.pem
          subPath: hindsight-ca-bundle.pem
          readOnly: true
        - name: hindsight-ca
          mountPath: /home/dibanez/.hindsight-ca-bundle.pem
          subPath: hindsight-ca-bundle.pem
          readOnly: true"
    h_vol="${h_vol}
    - name: hindsight-ca
      configMap:
        name: ${ca}
        defaultMode: 0440"
  fi
}

# panel_pod_vars <nombre>
# INFRA-1873: con ORCA_PODS_PANEL_URL el pod sirve sus sesiones al panel de la casa en el puerto `exportador`
# (in-pod-setup.sh), que es por el que el panel lo descubre. Su token solo abre este pod: HMAC-SHA256 del compartido con el
# nombre del pod. Ninguno de los dos sale del daemon: el pod lleva el SHA-256 del suyo, que no abre nada (INFRA-1909).
# Deja p_env/p_port en el llamante (pod_manifest las declara locales).
panel_pod_vars() {
  p_env="" p_port=""
  [ -n "${ORCA_PODS_PANEL_URL:-}" ] || return 0
  local huella
  huella="$(python3 -I -c 'import hashlib, hmac, sys
clave = open(sys.argv[1]).read().strip().encode() or sys.exit("token vacío")
token = hmac.new(clave, sys.argv[2].encode(), "sha256").hexdigest()
print(hashlib.sha256(token.encode()).hexdigest())' "${ORCA_PODS_PANEL_TOKEN_FILE:-}" "$1")" \
    || die "sin el token del panel (panel.tokenFile): ${ORCA_PODS_PANEL_TOKEN_FILE:-vacío}"
  p_env="
        - name: ORCA_PODS_PANEL_URL
          value: \"${ORCA_PODS_PANEL_URL}\"
        - name: ORCA_PODS_PANEL_TOKEN_SHA256
          value: \"${huella}\""
  p_port="
        - name: exportador
          containerPort: 19915"
}

# userData de la receta: identifica el recurso para suspend/resume/destroy.
emit_result() {
  local json="$1" name="$2"
  printf '%s' "$json" | jq --arg name "$name" --arg ns "$NS" \
    '. + {userData: ((.userData // {}) + {provider: "kubernetes", resourceId: $name, namespace: $ns, pvcName: $name})}' >&3
}
