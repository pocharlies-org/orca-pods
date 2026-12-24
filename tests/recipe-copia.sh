#!/usr/bin/env bash
# INFRA-1903: la copia continua a S3 de una sesión en un nodo local. Sin clúster: un kubectl de mentira que recuerda lo
# aplicado y borrado, con el estado de los nodos y de la copia que diga cada caso.
# - El pod: sidecar `copiar` tras `restaurar`, la credencial de S3 fuera del contenedor de la sesión, plazo para acabar.
# - Reanudar sin el volumen o con su nodo caído: solo con una copia entera; sin ella no se crea ni se borra nada.
# - Un volumen en un nodo caído solo se descarta si consta en la API que su copia está al día.
# - El chart: exclusiones en values y permiso de leer solo los nodos locales. in-pod-setup no mueve la rama de la sesión.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
R="$HERE/../chart/orca-pods/files/recipes"
CHART="$HERE/../chart/orca-pods"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
bad=0
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1: esperaba «$3», salió «$2»"; bad=$((bad+1)); fi; }

mkdir -p "$T/bin" "$T/estado" "$T/proyecto/scripts/orca-vm"
cat > "$T/bin/kubectl" <<'K'
#!/usr/bin/env bash
E="$FAKE_ESTADO"
echo "$*" >> "$FAKE_LOG"
[ "$1" = -n ] && shift 2
case "$1 $2" in
  "apply -f")
    y="$(cat)"
    k="$(awk '/^kind:/{print $2; exit}' <<<"$y")" n="$(awk '/^  name:/{print $2; exit}' <<<"$y")"
    echo "aplica $k $n" >> "$FAKE_LOG"
    printf '%s\n' "$y" | tee "$E/$k-$n" > "$E-visto-$k-$n"
    # El volumen queda en el nodo donde cae el pod que lo estrena.
    [ "$k" = Pod ] && [ -f "$E/PersistentVolumeClaim-$n" ] && [ ! -f "$E/nodo-$n" ] \
      && awk -F'"' '/kubernetes.io\/hostname:/{print $2; exit}' <<<"$y" > "$E/nodo-$n";;
  "get node")
    [ "${FAKE_NODO_ERR:-}" = 1 ] && { echo "Forbidden: fake" >&2; exit 1; }
    case " ${FAKE_CAIDOS:-} " in *" $3 "*) printf Unknown;; *) printf True;; esac;;
  "get svc") printf '{"metadata":{"annotations":{"orca-pods/jira-role":"devops","orca-pods/jira-cuenta":"maker"}}}';;
  "get pvc")
    f="$E/PersistentVolumeClaim-$3"; [ -f "$f" ] || exit 0
    nodo="$(cat "$E/nodo-$3" 2>/dev/null)"
    case "$* " in
      *"-o json "*) printf '{"metadata":{"annotations":{"volume.kubernetes.io/selected-node":"%s"}%s},"spec":{"storageClassName":"local-path"}}' "$nodo" "${FAKE_BORRANDOSE:+,\"deletionTimestamp\":\"x\"}";;
      *selected-node*) printf '%s' "$nodo";;
      *copia-al-dia*) cat "$E/marca-$3" 2>/dev/null;;
      *storageClassName*) printf local-path;;
      *jira-role*) awk -F'"' '/jira-role:/{print $2}' "$f";;
      *jira-cuenta*) awk -F'"' '/jira-cuenta:/{print $2}' "$f";;
      *) printf '%s' "$3";;
    esac;;
  "get pod")
    case "$*" in
      *status.phase*) printf '%s' "$FAKE_COPIA";;
      # Con --ignore-not-found un pod que no está no es un error.
      *"-o name --ignore-not-found"*) [ ! -f "$E/Pod-$3" ] || echo "pod/$3";;
      *"-o json")
        [ "${FAKE_POD_ERR:-}" = 1 ] && { echo "Unable to connect: fake" >&2; exit 1; }
        [ -f "$E/Pod-$3" ] || exit 0
        # FAKE_COPIADO: el ready de `copiar` (vacío: el pod no llegó a tener estado).
        printf '{"metadata":{},"spec":{"nodeName":"%s"},"status":{"containerStatuses":[{"name":"orca","ready":true%s}]%s}}' \
          "$(cat "$E/nodo-$3")" "${FAKE_VIVO:+,\"state\":{\"running\":{\}\}}" "${FAKE_COPIADO:+,\"initContainerStatuses\":[{\"name\":\"restaurar\",\"ready\":true\},{\"name\":\"copiar\",\"ready\":$FAKE_COPIADO\}]}";;
      *Ready*) [ "${FAKE_COPIADO:-}" = true ] && printf True || printf False;;
      *jira-role*) awk -F'"' '/jira-role:/{print $2}' "$E/Pod-$3";;
      *jira-cuenta*) awk -F'"' '/jira-cuenta:/{print $2}' "$E/Pod-$3";;
      *) [ -f "$E/Pod-$3" ];;
    esac; exit;;
  "annotate pvc")
    case "$4" in *-) rm -f "$E/marca-$3";; *) echo marcado > "$E/marca-$3";; esac;;
  "delete pod"|"delete pvc")
    [ "$2" = pvc ] && rm -f "$E/PersistentVolumeClaim-$3" "$E/nodo-$3" "$E/marca-$3" || rm -f "$E/Pod-$3"
    [ -z "${FAKE_MUERE:-}" ] || kill -9 "$FAKE_PID";;
  exec*) case "$*" in *sperar-puerta*) echo "${FAKE_ESPERA:-0}";; *recipe.json*) printf '{"pairingCode":"orca://pair?code=x","projectRoot":"/home/orca/repo"}\n';; esac;;
esac
exit 0
K
chmod +x "$T/bin/kubectl"
cat > "$T/env.sh" <<'E'
ORCA_PODS_NAMESPACE=ns
ORCA_PODS_WORKSPACE_IMAGE=img
ORCA_PODS_WORKSPACE_SA=ws
ORCA_PODS_STORAGE_CLASS=replicada
ORCA_PODS_NODE_SELECTOR=kubernetes.io/hostname=uno,
ORCA_PODS_LOCAL_NODES="uno|local-path|role=edge:NoSchedule dos|local-path|role=edge:NoSchedule"
ORCA_PODS_MANAGED_SETTINGS_CM=ms
ORCA_PODS_RECIPES_CM=rc
ORCA_PODS_WS_S3_BUCKET=b
ORCA_PODS_WS_S3_ENDPOINT=e
ORCA_PODS_WS_S3_REGION=r
ORCA_PODS_WS_S3_PREFIX=pfx/workspaces
ORCA_PODS_WS_S3_SECRET=s3
ORCA_PODS_WS_S3_MAX_BYTES=100
ORCA_PODS_WS_S3_PUT_TIMEOUT=1
ORCA_PODS_WS_S3_EXCLUDE="node_modules,/.npm"
ORCA_PODS_WS_S3_CPU=7m
ORCA_PODS_WS_S3_MEMORY=70Mi
ORCA_PODS_WS_S3_MEMORY_LIMIT=700Mi
ORCA_PODS_ESTADO_CM=estado
ORCA_PODS_JIRA_ACCOUNTS="maker:sec-maker:1"
ORCA_PODS_AGENTGATEWAY_ENABLED=true
ORCA_PODS_AGENTGATEWAY_URL=https://g
ORCA_PODS_AGENTGATEWAY_TOKEN_URL=https://t
ORCA_PODS_AGENTGATEWAY_SECRET=ag
ORCA_PODS_AUTH_PROXY_CM=ap
E
touch "$T/kubeconfig"
export PATH="$T/bin:$PATH" ORCA_PODS_KUBECONFIG="$T/kubeconfig" ORCA_PODS_ENV="$T/env.sh" FAKE_LOG="$T/log" \
  FAKE_ESTADO="$T/estado" ORCA_RECIPE_ID=k8s ORCA_VM_INSTANCE_ID=n1 FAKE_COPIA=Succeeded FAKE_COPIADO=true
echo '{"repoUrl":"https://g/r"}' > "$T/proyecto/scripts/orca-vm/k8s-state.json"
N=orca-k8s-n1

# --- el pod ---
pod() { ( cd "$T/proyecto"; . "$R/k8s-lib.sh"; exec 1>&3; pod_manifest "$N" https://g/r main 6767 ws://x ) 2>/dev/null; }
pod > "$T/pod.yaml"
# contenedor <nombre>: su trozo del manifiesto.
contenedor() { awk -v n="    - name: $1" '$0 == n {c=1; print; next} c && (/^    - name: / || /^  [a-z]/) {exit} c' "$T/pod.yaml"; }
check "el sidecar va después de restaurar y antes de Orca" "$(grep -E '^    - name: (restaurar|copiar|orca)$' "$T/pod.yaml" | awk '{print $3}' | tr '\n' ' ')" "restaurar copiar orca "
check "copiar: estado.py vigilar como sidecar nativo" "$(contenedor copiar | grep -cE 'restartPolicy: Always|estado.py", "vigilar"')" 2
check "copiar: su prefijo, las exclusiones y sus recursos" \
  "$(contenedor copiar | grep -cE 'pfx/workspaces/orca-k8s-n1"|ESTADO_EXCLUIR, value: "node_modules,/.npm"|cpu: 7m$|memory: 70Mi$|memory: 700Mi$')" 5
check "restaurar excluye lo mismo" "$(contenedor restaurar | grep -c 'value: "node_modules,/.npm"')" 1
check "la credencial de S3, en restaurar y copiar" "$(contenedor restaurar | grep -c 'name: "s3"') $(contenedor copiar | grep -c 'name: "s3"')" "2 2"
check "ni la credencial ni el entorno de S3 en la sesión ni en el proxy" \
  "$( (contenedor orca; contenedor auth-proxy) | grep -cE '"s3"|LITESTREAM|ESTADO_')" 0
check "la sesión no comparte procesos con el sidecar" "$(grep -c shareProcessNamespace "$T/pod.yaml")" 0
check "la carpeta del índice y de la marca, tapada en la sesión" \
  "$(contenedor orca | grep -c 'name: estado, mountPath: /home/orca/.orca-pods-estado, readOnly: true')" 1
check "sin emptyDir ni hostPath: la política de admisión del clúster los rechaza" "$(grep -cE 'emptyDir|hostPath' "$T/pod.yaml")" 0
check "plazo para la última subida" "$(grep -c 'terminationGracePeriodSeconds: 120$' "$T/pod.yaml")" 1
check "auth-proxy arranca con el tini de la imagen: atiende SIGTERM" "$(contenedor auth-proxy | grep -cE '^      command:') $(contenedor auth-proxy | grep -c '^      args: \["node"')" "0 1"
# El probe, tal cual va en el pod, sobre lo que escribe estado.py.
sonda() { contenedor copiar | sed -n 's/^ *command: \(.*al-dia-hasta.*\)/\1/p' | jq -r '.[2]' | sed "s#/home/orca/.orca-pods-estado/al-dia-hasta#$T/al-dia#" > "$T/sonda"; sh "$T/sonda" 2>/dev/null && echo si || echo no; }
rm -f "$T/al-dia"; r="$(sonda)"
echo $(( $(date +%s) - 1 )) > "$T/al-dia"; r="$r $(sonda)"
echo $(( $(date +%s) + 40 )) > "$T/al-dia"; r="$r $(sonda)"
: > "$T/al-dia"; r="$r $(sonda)"
echo 1099511627776 > "$T/al-dia"; r="$r $(sonda)"
check "copiar está Ready solo con la copia al día: sin fichero, vencida, vigente, vacío y sin nada pendiente" "$r" "no no si no si"
check "el Service sigue sirviendo si el sidecar falla" \
  "$( ( . "$R/k8s-lib.sh"; exec 1>&3; svc_manifest n1 6767 ) 2>/dev/null | grep -c '^  publishNotReadyAddresses: true')" 1
sed 's/^ORCA_PODS_LOCAL_NODES=.*/ORCA_PODS_LOCAL_NODES=/' "$T/env.sh" > "$T/env-replicada.sh"
ORCA_PODS_ENV="$T/env-replicada.sh" pod > "$T/pod.yaml"
check "volumen replicado: ni sidecar ni carpeta tapada, y el plazo de siempre" \
  "$(grep -cE 'name: (copiar|restaurar)|mountPath: /home/orca/.orca-pods-estado' "$T/pod.yaml") $(grep -c 'terminationGracePeriodSeconds: 30$' "$T/pod.yaml")" "0 1"

# --- INFRA-1884: el tamaño que pide el proyecto ---
echo '{"repoUrl":"https://g/r","resources":{"requests":{"cpu":"3"},"limits":{"memory":"16Gi","cpu":"6"}}}' > "$T/proyecto/scripts/orca-vm/k8s-state.json"
pod > "$T/pod.yaml"
check "tamaño: el del proyecto, y lo que no dice, el de la instancia"   "$(contenedor orca | grep -cE '^          (cpu: 3|memory: 1Gi|memory: 16Gi|cpu: 6)$')" 4
echo '{"repoUrl":"https://g/r","resources":{"limits":{"memory":"16Gi\n    x: y"}}}' > "$T/proyecto/scripts/orca-vm/k8s-state.json"
check "tamaño que no es una cantidad: no se crea el pod" "$(pod | grep -c .)" 0
echo '{"repoUrl":"https://g/r"}' > "$T/proyecto/scripts/orca-vm/k8s-state.json"

# --- reanudar ---
abre() { ( cd "$T/proyecto"; ORCA_PODS_JIRA_ROLE=devops ORCA_PODS_JIRA_CUENTA=maker bash "$R/k8s-create.sh" ) >/dev/null 2>"$T/err"; }
reanuda() { : > "$FAKE_LOG"; ( cd "$T/proyecto"; printf '{"recipeResult":{"userData":{"resourceId":"%s"}}}' "$N" | bash "$R/k8s-resume.sh" ) >/dev/null 2>"$T/err"; }
nueva() { rm -f "$T/estado/"*; : > "$FAKE_LOG"; abre; }
nodo() { cat "$T/estado/nodo-$N" 2>/dev/null; }
hechos() { grep -oE "^aplica [A-Za-z]+ $N(-[a-z]+)?\$|delete (pod|pvc) $N .*" "$FAKE_LOG" | sed -E "s/$N/n1/; /^delete/s/ n1 .*(--force).*/ n1 \1/; /^delete/s/ n1 --(ignore|wait).*/ n1/" | tr '\n' ';'; }

nueva; rc=$?
check "abrir en su nodo, sin comprobar copia: es nueva" "$rc $(nodo) $(grep -c reclamar "$FAKE_LOG")" "0 uno 0"
reanuda; rc=$?
check "reanudar con su volumen y su nodo: sin comprobar ni descartar" "$rc $(hechos)" "0 aplica Service n1;delete pod n1;aplica Pod n1;"

rm -f "$T/estado/"*
reanuda; rc=$?
check "sin pod ni PVC: comprueba la copia y abre desde ella" "$rc $(hechos)" \
  "0 aplica Pod n1-reclamar;aplica PersistentVolumeClaim n1;aplica Service n1;delete pod n1;aplica Pod n1;"
check "sin pod ni PVC: con el rol y la cuenta de Jira de antes" \
  "$(grep -c 'orca-pods/jira-role: "devops"' "$T/estado/Pod-$N") $(grep -c 'roles/maker$' "$T/estado/Pod-$N") $(grep -c 'orca-pods/jira-cuenta: "maker"' "$T/estado/PersistentVolumeClaim-$N")" "1 1 1"
check "el pod que comprueba no monta el home" "$(grep -c 'claimName' "$T/estado-visto-Pod-$N-reclamar")" 0
rm -f "$T/estado/"*
FAKE_COPIA=Failed reanuda; rc=$?
check "sin PVC y sin copia entera: falla y no crea nada" "$rc $(hechos)" "1 aplica Pod n1-reclamar;"
check "sin copia entera: lo dice" "$(grep -c "no hay una copia entera de $N en S3 (Failed): no se crea nada" "$T/err")" 1

nueva
FAKE_CAIDOS=uno reanuda; rc=$?
DESCARTA="aplica Pod n1-reclamar;delete pvc n1;delete pod n1 --force;delete pvc n1;aplica PersistentVolumeClaim n1;aplica Service n1;delete pod n1;aplica Pod n1;"
check "nodo caído y copia al día: comprueba, descarta y abre en otro nodo permitido" "$rc $(nodo) $(hechos)" "0 dos $DESCARTA"
FAKE_CAIDOS="" reanuda; rc=$?
check "el nodo de siempre vuelve: la sesión sigue donde está su volumen" "$rc $(nodo) $(hechos)" "0 dos aplica Service n1;delete pod n1;aplica Pod n1;"
nueva
FAKE_CAIDOS=uno FAKE_COPIA=Failed reanuda; rc=$?
check "nodo caído y copia no válida: no borra ni crea nada" "$rc $(nodo) $(hechos)" "1 uno aplica Pod n1-reclamar;"
check "nodo caído y copia no válida: dice dónde sigue su volumen" "$(grep -c 'no se crea nada; su volumen sigue en uno, espera a que vuelva ese nodo' "$T/err")" 1
FAKE_CAIDOS="uno dos" reanuda; rc=$?
check "ningún nodo permitido en marcha: no toca nada y lo dice" "$rc $(hechos) $(grep -c 'no hay otro de workspace.localNodes en marcha' "$T/err")" "1  1"
FAKE_NODO_ERR=1 reanuda; rc=$?
check "error al leer el nodo: no es un nodo caído" "$rc $(hechos) $(grep -c 'no se pudo leer el nodo uno: Forbidden' "$T/err")" "1  1"
: > "$FAKE_LOG"; FAKE_CAIDOS=uno abre; rc=$?
check "abrir otra vez la misma sesión con su nodo caído: también desde la copia" "$rc $(nodo) $(grep -c 'aplica Pod orca-k8s-n1-reclamar' "$FAKE_LOG")" "0 dos 1"
rm -f "$T/estado/"*; FAKE_CAIDOS=uno abre; rc=$?
check "abrir una sesión nueva con el nodo de siempre caído: va al otro" "$rc $(nodo)" "0 dos"

# --- nodo caído con datos sin copiar: no se borra ni el pod, ni el PVC, ni se firma la copia ---
suspende() { : > "$FAKE_LOG"; printf '{"recipeResult":{"userData":{"resourceId":"%s"}}}' "$N" | ( cd "$T/proyecto"; bash -c 'export FAKE_PID=$$; exec bash "$0"' "$R/k8s-suspend.sh" ) >/dev/null 2>"$T/err"; }
queda() { ls "$T/estado" | grep -E "^(Pod|PersistentVolumeClaim)-$N\$" | sed 's/-.*//' | tr '\n' ' '; }
# niega <texto del error>: resume y create se niegan sin tocar nada.
niega() {
  local antes r=""
  antes="$(queda)"
  FAKE_CAIDOS=uno reanuda && r="resume sale bien"
  r="$r$(hechos)"; grep -q "no se borra\|No se borra\|no se pudo leer" "$T/err" && grep -q "$1" "$T/err" || r="$r resume no lo dice"
  : > "$FAKE_LOG"; FAKE_CAIDOS=uno abre && r="$r create sale bien"
  r="$r$(hechos)"; grep -q "$1" "$T/err" || r="$r create no lo dice"
  [ "$(queda)" = "$antes" ] || r="$r queda $(queda)"
  echo "$r"
}
nueva; FAKE_COPIA=Failed suspende; rc=$?
check "suspender sin poder subir: falla y se queda el PVC" "$([ $rc -ne 0 ] && echo falla) $(queda)" "falla PersistentVolumeClaim "
pendiente() { grep -c 'ya no está y su copia quedó pendiente' "$T/err"; }
check "suspender que falla con el pod ya borrado: lo dice" "$(pendiente)" 1
check "suspendida sin copiar y nodo caído: no se descarta" "$(niega 'espera a que vuelva uno')" ""
reanuda; rc=$?
check "suspendida sin copiar y su nodo vuelve: se reanuda allí" "$rc $(nodo) $(hechos)" "0 uno aplica Service n1;delete pod n1;aplica Pod n1;"
nueva; FAKE_MUERE=1 suspende 2>/dev/null; rc=$?
check "suspender que muere tras borrar el pod: se queda el PVC" "$rc $(queda)" "137 PersistentVolumeClaim "
check "suspendida a medias y nodo caído: no se descarta" "$(niega 'ya no tiene pod')" ""
nueva; FAKE_ESPERA=1 suspende; rc=$?
check "suspender que no llega a borrar el pod: no lo da por ido" "$([ $rc -ne 0 ] && echo falla) $(pendiente) $(queda)" "falla 0 PersistentVolumeClaim Pod "
FAKE_VIVO=1 reanuda; rc=$?
check "reanudar un pod en marcha: lo reutiliza, sin borrarlo" "$rc $(hechos) $(queda)" "0  PersistentVolumeClaim Pod "
reanuda; rc=$?
check "reanudar un pod en Failed: lo rehace sobre su disco" "$rc $(nodo) $(hechos)" "0 uno aplica Service n1;delete pod n1;aplica Pod n1;"
rm -f "$T/estado/Pod-$N"
reanuda; rc=$?
check "reanudar un pod que ya no existe: lo crea sobre su disco" "$rc $(nodo) $(hechos)" "0 uno aplica Service n1;delete pod n1;aplica Pod n1;"
nueva
check "copiador atrasado y nodo caído: no se descarta" "$(FAKE_COPIADO=false niega 'espera a que vuelva uno')" ""
check "pod sin estado de copiar y nodo caído: no se descarta" "$(FAKE_COPIADO='' niega 'espera a que vuelva uno')" ""
check "no se puede leer el pod: no se descarta" "$(FAKE_POD_ERR=1 niega 'no se pudo leer el pod')" ""
FAKE_CAIDOS=uno reanuda; rc=$?
check "la misma sesión con la copia al día: se descarta y abre en el otro" "$rc $(nodo) $(hechos)" "0 dos $DESCARTA"
nueva; rm "$T/estado/Pod-$N"
FAKE_BORRANDOSE=1 FAKE_CAIDOS=uno reanuda; rc=$?
check "descarte cortado a medias (PVC ya marcado, sin pod): el reintento acaba" "$rc $(nodo)" "0 dos"

# --- INFRA-1884: dormido por inactividad, el disco se queda ---
duerme() { : > "$FAKE_LOG"; printf '{"idle":true,"recipeResult":{"userData":{"resourceId":"%s"}}}' "$N" | ( cd "$T/proyecto"; bash "$R/k8s-suspend.sh" ) >/dev/null 2>"$T/err"; }
marca() { [ -f "$T/estado/marca-$N" ] && echo si || echo no; }
nueva; duerme; rc=$?
check "dormir por inactividad: sube, se queda el PVC y lo marca" "$rc $(queda)$(marca) $(grep -c 'aplica Pod orca-k8s-n1-subir' "$FAKE_LOG")" "0 PersistentVolumeClaim si 1"
reanuda; rc=$?
check "despertar en su disco: ni reclamar ni restaurar aparte, y la marca se quita" "$rc $(hechos) $(marca)" "0 aplica Service n1;delete pod n1;aplica Pod n1; no"
nueva; duerme; suspende; rc=$?
check "cerrar un pod ya dormido: su disco se libera" "$rc $(queda)$(marca)" "0 no"
nueva; duerme; FAKE_CAIDOS=uno reanuda; rc=$?
check "dormido y su nodo caído: descarta el disco y abre en otro desde la copia" "$rc $(nodo) $(grep -c "delete pvc $N" "$FAKE_LOG" | grep -c '^[1-9]')" "0 dos 1"
nueva; duerme; echo tres > "$T/estado/nodo-$N"; reanuda; rc=$?
check "dormido y la sesión va a otro nodo: descarta el disco y crea otro" "$rc $(grep -c "aplica Pod $N-reclamar" "$FAKE_LOG") $(grep -c "aplica PersistentVolumeClaim $N" "$FAKE_LOG")" "0 1 1"
nueva; echo tres > "$T/estado/nodo-$N"; reanuda; rc=$?
check "disco en otro nodo sin copia confirmada: no se toca" "$([ $rc -ne 0 ] && echo falla) $(queda)$(grep -c 'su copia a S3 no salió al suspender' "$T/err")" "falla PersistentVolumeClaim Pod 1"

# --- el pod sin Ready por ir atrasada su copia: la sesión sigue ---
nueva; : > "$FAKE_LOG"; FAKE_COPIADO=false abre; rc=$?
check "abrir otra vez una sesión con la copia atrasada: se reutiliza, no se corta" "$rc $(hechos)" "0 aplica Service n1;"
nueva
check "abrir espera a los contenedores de la sesión, no a todo el pod" \
  "$(grep -c 'wait --for=condition=Ready' "$FAKE_LOG") $(grep -oE 'name=="[a-z-]+"\)\].ready\}=true' "$FAKE_LOG" | cut -d'"' -f2 | tr '\n' ' ')" "0 orca auth-proxy "

# --- el chart ---
if command -v helm >/dev/null 2>&1; then
  h() { helm template t "$CHART" -f "$CHART/values-test.yaml" "$@" 2>/dev/null; }
  check "chart: leer solo los nodos locales, y solo get" \
    "$(h -s templates/rbac.yaml | awk '/kind: ClusterRole$/{c=1} c&&/resourceNames:/{r=$0} c&&/verbs:/{print r $0; exit}' | tr -s ' ')" ' resourceNames: ["atlantic","ubuntu"] verbs: ["get"]'
  check "chart: el permiso, también para el daemon de recipeClient" \
    "$(h -s templates/rbac.yaml --set recipeClient.namespace=otro,recipeClient.serviceAccount=cliente | awk '/kind: ClusterRoleBinding/{c=1} c&&/name: cliente/{s=1} c&&/namespace: otro/{n=1} END{print s+n}')" 2
  check "chart: sin nodos locales, ningún ClusterRole" "$(h -s templates/rbac.yaml --set workspace.localNodes=null | grep -c 'kind: ClusterRole')" 0
  check "chart: exclusiones y recursos del sidecar en env.sh" \
    "$(h -s templates/configmaps.yaml --set 'workspace.s3Exclude={node_modules,/.npm}' --set workspace.s3Resources.requests.cpu=9m | grep -cE 'ORCA_PODS_WS_S3_EXCLUDE="node_modules,/.npm"|ORCA_PODS_WS_S3_CPU="9m"')" 2
  check "chart: node_modules y cachés excluidos por defecto" "$(h -s templates/configmaps.yaml | grep -cE 'ORCA_PODS_WS_S3_EXCLUDE="node_modules,.*,/.cache,/.npm,')" 1
fi

# --- in-pod-setup: el repo de una sesión reanudada ---
g() { git -c user.name=t -c user.email=t@t -c init.defaultBranch=main "$@"; }
export LEFTHOOK=0
g init -q "$T/origen"; echo uno > "$T/origen/f"; g -C "$T/origen" add f; g -C "$T/origen" commit -qm uno
printf '#!/bin/sh\nexit 9\n' > "$T/bin/orca-ide"; chmod +x "$T/bin/orca-ide"
arranca() { env -u ORCA_PODS_PANEL_URL HOME="$T/home" REPO_URL="file://$T/origen" REPO_REF=main ORCA_PODS_PORT=1 PAIRING_ADDRESS=x HARNESS_SETUP_REPO= bash "$R/in-pod-setup.sh" >/dev/null 2>"$T/err"; }
mkdir -p "$T/home"; arranca; rc=$?
check "primer arranque: clona y llega a Orca" "$rc $(cat "$T/home/repo/f")" "9 uno"
g -C "$T/home/repo" checkout -qb mi-rama; echo mio > "$T/home/repo/f"
echo dos > "$T/origen/f"; g -C "$T/origen" commit -qam dos
arranca; rc=$?
check "reanudar: misma rama, cambios sin commit y main del remoto al día" \
  "$rc $(g -C "$T/home/repo" branch --show-current) $(cat "$T/home/repo/f") $(g -C "$T/home/repo" log -1 --format=%s origin/main)" "9 mi-rama mio dos"
mv "$T/origen" "$T/origen-caido"; arranca; rc=$?
check "reanudar sin remoto: la sesión abre igual" "$rc $(cat "$T/home/repo/f")" "9 mio"
mv "$T/origen-caido" "$T/origen"

# --- in-pod-setup: la rama del espacio desde el que se abrió el chat ---
antes=$(g -C "$T/origen" rev-parse HEAD~1)
espacio() { env -u ORCA_PODS_PANEL_URL HOME="$T/$1" REPO_URL="file://$T/origen" REPO_REF=main REPO_COMMIT="$2" REPO_RAMA="$3" ORCA_PODS_PORT=1 PAIRING_ADDRESS=x HARNESS_SETUP_REPO= bash "$R/in-pod-setup.sh" >/dev/null 2>"$T/err"; }
mkdir -p "$T/h2" "$T/h3"; espacio h2 "$antes" nueva; rc=$?
check "rama nueva sin publicar: en su commit, no en el de main" \
  "$rc $(g -C "$T/h2/repo" branch --show-current) $(g -C "$T/h2/repo" rev-parse HEAD)" "9 nueva $antes"
espacio h3 0000000000000000000000000000000000000000 nueva; rc=$?
check "commit que origin no tiene: no arranca Orca sobre otro código" "$([ "$rc" != 9 ] && echo no-arranca)" no-arranca

echo "failures: $bad"
exit $((bad > 0))
