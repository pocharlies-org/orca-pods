#!/usr/bin/env bash
# INFRA-1794: un workspace en un Mac. Sin clúster: un kubectl de mentira devuelve el ajuste del panel y
# los pods vivos. Comprueba la colocación (nodeSelector, toleración, label, local-path) y el permiso
# (encendido y bajo tope, sin contarse a sí mismo). Y la copia a S3 (opción 2 de Dani): el volumen de un
# Mac se sube al suspender y solo se borra si sale; al reanudar, PVC nuevo = restaurar antes de Orca.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
R="$HERE/../chart/orca-pods/files/recipes"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
cat > "$T/bin/kubectl" <<'K'
#!/bin/sh
echo "kubectl $*" >> "$FAKE_LOG"
case "$*" in
  *configmap*) printf '%s' "$FAKE_DESIRED";;
  *"get pods"*) printf '%s' "$FAKE_PODS";;
  *"get pvc"*metadata.name*) [ -n "${FAKE_PVC_CLASS:-}" ] || exit 0; printf 'n1';;
  *"get pvc"*storageClassName*) [ -n "${FAKE_PVC_CLASS:-}" ] || exit 1; printf '%s' "$FAKE_PVC_CLASS";;
  *"get pvc"*selected-node*) printf '%s' "${FAKE_PVC_NODE:-}";;
  *"get pod"*status.phase*) printf '%s' "${FAKE_FASE:-}";;
  *"apply -f -"*) cat >> "$FAKE_LOG";;
esac
K
chmod +x "$T/bin/kubectl"
cat > "$T/env.sh" <<'E'
ORCA_PODS_NAMESPACE=ns
ORCA_PODS_WORKSPACE_IMAGE=img
ORCA_PODS_STORAGE_CLASS=replicada
ORCA_PODS_NODE_SELECTOR=kubernetes.io/hostname=otro,
ORCA_PODS_WORKSPACE_SA=ws
ORCA_PODS_MACS_CONFIG_NS=panel
ORCA_PODS_PVC_SIZE=1Gi
ORCA_PODS_WS_CPU=1
ORCA_PODS_WS_MEMORY=1Gi
ORCA_PODS_WS_MEMORY_LIMIT=2Gi
ORCA_PODS_MANAGED_SETTINGS_CM=ms
ORCA_PODS_RECIPES_CM=rc
ORCA_PODS_WS_S3_BUCKET=b
ORCA_PODS_WS_S3_ENDPOINT=e
ORCA_PODS_WS_S3_REGION=r
ORCA_PODS_WS_S3_PREFIX=pfx/workspaces
ORCA_PODS_WS_S3_SECRET=s3
ORCA_PODS_WS_S3_MAX_BYTES=100
ORCA_PODS_WS_S3_PUT_TIMEOUT=1
ORCA_PODS_ESTADO_CM=estado
E
touch "$T/kubeconfig"
export PATH="$T/bin:$PATH" ORCA_PODS_KUBECONFIG="$T/kubeconfig" ORCA_PODS_ENV="$T/env.sh" ORCA_PODS_STATE_FILE="$T/state.json" FAKE_LOG="$T/log"
bad=0
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1: esperaba «$3», salió «$2»"; bad=$((bad+1)); fi; }
render() { ( . "$R/k8s-lib.sh"; exec 1>&3; pvc_manifest n1; echo ---; pod_manifest n1 https://g/r main 6767 ws://x ) 2>/dev/null; }
# Una línea con lo que importa del render: clase del PVC, nodo, toleración y label del Mac.
campos() { awk '
  /storageClassName:/ {sc=$2}
  /kubernetes.io\/hostname:/ {gsub(/"/,"",$2); nodo=$2}
  /key: dedicated/ {tol="tolera"}
  /orca-pods\/mac-workspace:/ {gsub(/"/,"",$2); lab=$2}
  END {print sc, nodo, (tol?tol:"-"), (lab?lab:"-")}'; }
permite() { ( export FAKE_DESIRED="$1" FAKE_PODS="$2"; . "$R/k8s-lib.sh"; mac_permite mac-air n1 && echo ok >&3 ) 2>/dev/null || echo no; }

echo '{"repoUrl":"x"}' > "$T/state.json"
check "sin nodeSite: el clúster de siempre" "$(render | campos)" "replicada otro - -"
echo '{"repoUrl":"x","nodeSite":"mac-air"}' > "$T/state.json"
check "nodeSite: al Mac, con toleración, label y local-path" "$(render | campos)" "local-path mac-air tolera true"
P0='{"items":[]}' P1='{"items":[{"metadata":{"name":"otro"}}]}' PS='{"items":[{"metadata":{"name":"n1"}}]}'
check "Mac apagado: no" "$(permite '{"orca_macs":{"mac-air":{"enabled":false,"tope":3}}}' "$P0")" no
check "sin ajuste: no" "$(permite '' "$P0")" no
check "encendido con tope 0: no" "$(permite '{"orca_macs":{"mac-air":{"enabled":true,"tope":0}}}' "$P0")" no
check "encendido y cabe: sí" "$(permite '{"orca_macs":{"mac-air":{"enabled":true,"tope":2}}}' "$P1")" ok
check "encendido y lleno: no" "$(permite '{"orca_macs":{"mac-air":{"enabled":true,"tope":1}}}' "$P1")" no
check "resume no se cuenta a sí mismo" "$(permite '{"orca_macs":{"mac-air":{"enabled":true,"tope":1}}}' "$PS")" ok
check "sin copias a S3 (daemon en modo pvc): el Mac no se usa" \
  "$( ( export FAKE_DESIRED='{"orca_macs":{"mac-air":{"enabled":true,"tope":2}}}' FAKE_PODS="$P0"; . "$R/k8s-lib.sh"; ORCA_PODS_WS_S3_BUCKET=; mac_permite mac-air n1 && echo ok >&3 ) 2>/dev/null || echo no)" no

# pvc_preparar: crea el PVC si no existe; si existe lo reutiliza; para si el destino no puede usarlo.
prep() { : > "$T/log"; ( export FAKE_PVC_CLASS="$1" FAKE_PVC_NODE="$2"; . "$R/k8s-lib.sh"; pvc_preparar n1 >/dev/null ) 2>/dev/null && echo ok || echo para; }
echo '{"repoUrl":"x","nodeSite":"mac-air"}' > "$T/state.json"
check "PVC nuevo en el Mac: se crea" "$(prep '' '')" ok
check "PVC nuevo: kind PersistentVolumeClaim aplicado" "$(grep -c 'kind: PersistentVolumeClaim' "$T/log")" 1
check "volumen en este mismo Mac: se reutiliza sin crear" "$(prep local-path mac-air) $(grep -c 'kind: PersistentVolumeClaim' "$T/log")" "ok 0"
check "volumen en otro Mac (copia fallida): para" "$(prep local-path mac-casa)" para
check "volumen del clúster hacia un Mac: para" "$(prep replicada '')" para
echo '{"repoUrl":"x"}' > "$T/state.json"
check "volumen de un Mac reanudado en el clúster: para" "$(prep local-path mac-air)" para
check "volumen del clúster en el clúster: se reutiliza" "$(prep replicada '') ok" "ok ok"

# copiar_y_liberar: sube con un pod de copia en el Mac; el PVC se borra solo si la copia sale.
copia() { : > "$T/log"; ( export FAKE_PVC_CLASS="$1" FAKE_FASE="$2"; . "$R/k8s-lib.sh"; copiar_y_liberar n1 && echo ok >&3 ) 2>/dev/null || echo para; }
check "copia que sale: ok" "$(copia local-path Succeeded)" ok
check "copia que sale: borra el PVC" "$(grep -c 'delete pvc n1' "$T/log")" 1
check "pod de copia admitido en el Mac (labels y toleración)" \
  "$(awk '/name: n1-subir/{c=1} c&&/orca-pods\/mac-workspace: "true"/{l=1} c&&/key: dedicated/{t=1} c&&/estado.py", "subir"/{s=1} END{print l+t+s}' "$T/log")" 3
check "copia que falla: para" "$(copia local-path Failed)" para
check "copia que falla: el PVC se queda" "$(grep -c 'delete pvc' "$T/log")" 0
check "volumen del clúster: ni copia ni borrado" "$(copia replicada Succeeded; grep -c 'n1-subir\|delete pvc' "$T/log")" "ok
0"

# borrar_copia (destroy, Dani 15-12): un pod sin volumen borra la copia en S3; si no sale, para.
borra() { : > "$T/log"; ( export FAKE_FASE="$1"; . "$R/k8s-lib.sh"; borrar_copia n1 && echo ok >&3 ) 2>/dev/null || echo para; }
check "destroy: borra la copia" "$(borra Succeeded)" ok
check "pod de borrado: estado.py borrar, prefijo propio y sin home" \
  "$(awk '/name: n1-borrar/{c=1} c&&/estado.py", "borrar"/{o=1} c&&/value: "pfx\/workspaces\/n1"/{p=1} c&&/name: home/{h=1} END{print o+p, h+0}' "$T/log")" "2 0"
check "pod de borrado: no pide un Mac, que solo se admite al daemon de su namespace" "$(grep -c 'mac-workspace\|dedicated' "$T/log")" 0
check "destroy: borrado que falla, para" "$(borra Failed)" para
check "sin copias a S3: destroy no lanza pod" \
  "$( : > "$T/log"; ( . "$R/k8s-lib.sh"; ORCA_PODS_WS_S3_BUCKET=; borrar_copia n1 ) 2>/dev/null; grep -c 'n1-borrar' "$T/log")" 0

# pod_manifest: en volumen local y con S3, initContainer que restaura (la marca del volumen decide si toca);
# en el clúster (sin volumen local) no hay initContainer.
echo '{"repoUrl":"x","nodeSite":"mac-air"}' > "$T/state.json"
pod() { ( . "$R/k8s-lib.sh"; exec 1>&3; pod_manifest n1 https://g/r main 6767 ws://x ) 2>/dev/null; }
check "Mac con S3: initContainer restaurar con su prefijo" \
  "$(pod | awk '/- name: restaurar/{r=1} /ESTADO_PREFIJO, value: "pfx\/workspaces\/n1"/{p=1} /name: estado$/{v=1} END{print r+p+v}')" 3
check "Mac con S3: restaurar también con el PVC ya creado" "$(pod | grep -c 'initContainers')" 1
check "INFRA-1899: restaurar de workspace con 1 proceso y límite de 512Mi" \
  "$(pod | sed -n '/- name: restaurar$/,/- name: copiar$/p' | grep -cE 'ESTADO_RESTAURAR_HILOS, value: "1"|memory: 512Mi$')" 2
echo '{"repoUrl":"x"}' > "$T/state.json"
check "volumen del clúster: sin initContainer restaurar" "$(pod | grep -c 'initContainers')" 0

# INFRA-1776: secretos por proyecto. El state file del proyecto manda sobre los de la instancia (env.sh).
cat >> "$T/env.sh" <<'E'
ORCA_PODS_GIT_SECRET=git-instancia
ORCA_PODS_GIT_WRITE_SECRET=gitw-instancia
ORCA_PODS_GIT_WRITE_REPO=org/instancia
ORCA_PODS_LITELLM_SECRET=litellm-instancia
ORCA_PODS_FIXED_LITELLM_SECRETS="r=litellm-p"
ORCA_PODS_FIXED_TURNO_SECRETS="r=turno-p"
ORCA_PODS_REPO_OWNER=pocharlies-org
E
secretos() { ( . "$R/k8s-lib.sh"; exec 1>&3; pod_manifest n1 https://github.com/pocharlies-org/r.git main 6767 ws://x ) 2>/dev/null \
  | awk '/secretName:/{print $2} /- name: ANTHROPIC_AUTH_TOKEN/{a=1} a&&/name: litellm/{print $2; a=0} /- name: GIT_WRITE_REPO$/{w=1} w&&/value:/{gsub(/"/,"",$2); print $2; w=0}' | sort -u | tr '\n' ' '; }
echo '{"repoUrl":"x"}' > "$T/state.json"
check "sin override: los Secrets de la instancia" "$(secretos)" "git-instancia gitw-instancia litellm-instancia org/instancia "
echo '{"repoUrl":"https://github.com/pocharlies-org/r.git","gitSecret":"orca-ws-git-r","gitWriteSecret":"orca-ws-gitw-r","gitWriteRepo":"pocharlies-org/r","litellmSecret":"litellm-p"}' > "$T/state.json"
check "override del proyecto: sus Secrets, ninguno de la instancia" "$(secretos)" "litellm-p orca-ws-git-r orca-ws-gitw-r pocharlies-org/r "
# Lo del state file va tal cual al YAML del pod: nombres DNS-1123, <owner>/<repo>, sin comillas ni saltos.
rechaza() { echo "$1" > "$T/state.json"; ( . "$R/k8s-lib.sh"; pod_manifest n1 "${2:-https://g/r}" main 6767 ws://x >/dev/null ) 2>/dev/null && echo acepta || echo rechaza; }
check "Secret con mayúsculas o comillas: rechazado" "$(rechaza '{"gitSecret":"Git\"x"}')" rechaza
check "gitWriteRepo sin <owner>/<repo>: rechazado" "$(rechaza '{"gitWriteRepo":"org/p\nmal: 1"}')" rechaza
check "repoUrl con comillas: rechazado" "$(rechaza '{}' 'https://g/r"x')" rechaza
check "repoUrl con salto de línea: rechazado" "$(rechaza '{}' "$(printf 'https://g/r\nx: 1')")" rechaza
echo 'ORCA_PODS_RESERVED_SECRETS="orca-home claves-ssh"' >> "$T/env.sh"
check "Secret reservado del daemon: rechazado" "$(rechaza '{"litellmSecret":"orca-home"}')" rechaza
check "valores válidos: aceptados" \
  "$(rechaza '{"repoUrl":"https://github.com/pocharlies-org/p.x-y.git","gitSecret":"orca-ws-git-p.x-y","gitWriteSecret":"orca-ws-gitw-p.x-y","gitWriteRepo":"pocharlies-org/p.x-y"}' 'https://github.com/pocharlies-org/p.x-y.git')" acepta
# Token de /orca/turno: solo el proyecto que lo pide, como fichero, con FACHADA_URL; sin URL, no arranca.
turno() { echo "$1" > "$T/state.json"; ( . "$R/k8s-lib.sh"; exec 1>&3; ORCA_PODS_FACHADA_URL="$2" pod_manifest n1 https://github.com/pocharlies-org/r.git main 6767 ws://x ) 2>/dev/null; }
check "sin turnoSecret: ni volumen ni token" "$(turno '{}' http://f:1 | grep -c 'turno')" 0
check "turnoSecret: volumen, fichero y FACHADA_URL" \
  "$(turno '{"turnoSecret":"turno-p","gitWriteSecret":"orca-ws-gitw-r","gitWriteRepo":"pocharlies-org/r"}' http://f:1 | awk '/secretName: turno-p/{s=1} /value: \/var\/run\/orca-pods\/turno\/token/{f=1} /value: "http:\/\/f:1"/{u=1} /mountPath: \/var\/run\/orca-pods\/turno/{m=1} END{print s+f+u+m}')" 4
check "turnoSecret sin fachadaUrl: rechazado" "$(turno '{"turnoSecret":"turno-p","gitWriteSecret":"orca-ws-gitw-r","gitWriteRepo":"pocharlies-org/r"}' '' >/dev/null && echo acepta || echo rechaza)" rechaza
activador() { ( . "$R/k8s-lib.sh"; exec 1>&3; ORCA_PODS_ACTIVADOR_URL="$1" pod_manifest n1 https://g/r main 6767 ws://x ) 2>/dev/null | grep -A1 'name: ACTIVADOR_URL$' | tail -1 | tr -d ' '; }
echo '{}' > "$T/state.json"
check "activador.url: el pod la lleva como ACTIVADOR_URL" "$(activador http://a:1)" 'value:"http://a:1"'
check "sin activador.url: el pod no la lleva" "$(activador '')" ""
check "turnoSecret reservado: rechazado" "$(rechaza '{"turnoSecret":"claves-ssh"}')" rechaza
check "sin el kubeconfig de la SA: la receta no arranca" "$( ( ORCA_PODS_KUBECONFIG="$T/no-existe"; . "$R/k8s-lib.sh"; echo arranca ) 2>/dev/null || echo para)" para
# INFRA-1869: credencial de Hindsight en el pod (dictamen security §5): por subPath en ~/.hindsight-hooks.env
# (0440 root:1000) y la CA pública en ~/.hindsight-ca-bundle.pem y en la ruta del SSL_CERT_FILE de la credencial.
check "sin Hindsight en la instancia: ni fichero ni CA" "$(pod 0 | grep -ci hindsight)" 0
cat >> "$T/env.sh" <<'E'
ORCA_PODS_HINDSIGHT_SECRET=hindsight-sec
ORCA_PODS_HINDSIGHT_SECRET_KEY=hindsight_hooks_env
ORCA_PODS_HINDSIGHT_CA_CM=hindsight-ca
E
echo '{"repoUrl":"x"}' > "$T/state.json"
hs() { ( . "$R/k8s-lib.sh"; exec 1>&3; pod_manifest n1 https://g/r main 6767 ws://x ) 2>/dev/null; }
check "Hindsight: credencial por subPath en ~/.hindsight-hooks.env, 0440" \
  "$(hs | awk '/mountPath: \/home\/orca\/.hindsight-hooks.env/{m=1} /subPath: hindsight_hooks_env/{s=1} /secretName: hindsight-sec/{n=1} /defaultMode: 0440/{d=1} END{print m+s+n+d}')" 4
check "Hindsight: CA en el home y en la ruta del SSL_CERT_FILE de la credencial" \
  "$(hs | awk '/mountPath: \/home\/orca\/.hindsight-ca-bundle.pem/{a=1} /mountPath: \/home\/dibanez\/.hindsight-ca-bundle.pem/{b=1} /name: hindsight-ca$/{c=1} END{print a+b+c}')" 3
sed 's/^ORCA_PODS_HINDSIGHT_SECRET=.*/ORCA_PODS_HINDSIGHT_SECRET=Mal-Sec/' "$T/env.sh" > "$T/env-malo.sh"
check "Hindsight: nombre de Secret no DNS-1123: rechazado" \
  "$(ORCA_PODS_ENV="$T/env-malo.sh" bash -c ". \"$R/k8s-lib.sh\"; pod_manifest n1 https://g/r main 6767 ws://x >/dev/null" 2>/dev/null && echo acepta || echo rechaza)" rechaza

echo "failures: $bad"
exit $((bad > 0))
