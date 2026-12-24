#!/usr/bin/env bash
# INFRA-1867: credencial Jira por rol en el pod (una sola cuenta, 0400, strict; sin rol ninguna; INFRA-1916: el de
# cuenta maker monta además qa y architect),
# rol/cuenta fijados al crear (no se reutilizan pod ni PVC de otro rol) y envoltorio de gh (token
# de lectura para la puerta, de escritura solo para escribir en la PR, lanzar un workflow y la firma de un status del repo del pod).
# Sin clúster: kubectl de mentira y renders de pod_manifest/pvc_manifest.
set -uo pipefail
# Dentro de un pod de sesión vienen puestas GIT_*, ORCA_PODS_*, REPO_* y JIRA_AGENT_IDENTITY, que cambian lo que hacen
# receta y envoltorio: el test se relanza con el entorno vacío.
[ "${1:-}" = limpio ] || exec env -i HOME="$HOME" PATH="$PATH" bash "$0" limpio
HERE="$(cd "$(dirname "$0")" && pwd)"
R="$HERE/../chart/orca-pods/files/recipes"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
bad=0
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1: esperaba «$3», salió «$2»"; bad=$((bad+1)); fi; }

mkdir -p "$T/bin" "$T/proyecto/scripts/orca-vm"
git init -q "$T/repo"
cat > "$T/bin/kubectl" <<'K'
#!/bin/sh
echo "kubectl $*" >> "$FAKE_LOG"
case "$*" in
  *"get pvc"*metadata.name*) [ "${FAKE_PVC_EXISTE:-}" = 1 ] || exit 0; printf 'n1';;
  *"get pvc"*storageClassName*) if [ "${FAKE_PVC_EXISTE:-}" = 1 ]; then printf '%s' "${FAKE_PVC_CLASS:-replicada}"; else exit 1; fi;;
  *"get pvc"*jira-role*) printf '%s' "${FAKE_PVC_ROL:-}";;
  *"get pvc"*jira-cuenta*) printf '%s' "${FAKE_PVC_CUENTA:-}";;
  *"get pod"*Ready*) if [ "${FAKE_POD_EXISTE:-}" = 1 ]; then printf '%s' "${FAKE_POD_READY:-True}"; else exit 1; fi;;
  *"get pod"*jira-role*) printf '%s' "${FAKE_POD_ROL:-}";;
  *"get pod"*jira-cuenta*) printf '%s' "${FAKE_POD_CUENTA:-}";;
  *"get pod "*--ignore-not-found*) ;;
  *"get pod "*) [ "${FAKE_POD_EXISTE:-}" = 1 ] || exit 1;;
  *"get svc "*)
    if [ "${FAKE_SVC_API_ERR:-}" = 1 ]; then printf 'Unable to connect to the server: fake\n' >&2; exit 1; fi
    [ "${FAKE_SVC_EXISTE:-}" = 1 ] || exit 0
    if [ "${FAKE_SVC_SIN_ANOT:-}" = 1 ]; then
      printf '%s\n' '{"metadata":{"annotations":{}}}'
    else
      printf '{"metadata":{"annotations":{"orca-pods/jira-role":"%s","orca-pods/jira-cuenta":"%s"}}}\n' "${FAKE_SVC_ROL:-}" "${FAKE_SVC_CUENTA:-}"
    fi;;
  *"delete pod "*) ;;
  *"wait "*|*"wait="*) ;;
  *"apply -f -"*) cat >> "$FAKE_LOG";;
  *recipe.json*) printf '{"pairingCode":"orca://pair?code=x","projectRoot":"%s"}' "$FAKE_ROOT";;
  *"python3 -I -"*) while [ "$1" != python3 ]; do shift; done; "$@";;
esac
K
cat > "$T/bin/orca-ide" <<'O'
#!/bin/sh
case "$1" in status) exit 1;; esac
O
chmod +x "$T/bin/"*
cat > "$T/env.sh" <<'E'
ORCA_PODS_NAMESPACE=ns
ORCA_PODS_WORKSPACE_IMAGE=img
ORCA_PODS_WORKSPACE_SA=ws
ORCA_PODS_MANAGED_SETTINGS_CM=ms
ORCA_PODS_RECIPES_CM=rc
ORCA_PODS_WS_CPU=1
ORCA_PODS_WS_MEMORY=1Gi
ORCA_PODS_WS_MEMORY_LIMIT=2Gi
ORCA_PODS_JIRA_ACCOUNTS="maker:sec-maker:1 cto:sec-cto:0 qa:sec-qa:0 architect:sec-architect:1 security:sec-security:1 it:sec-it:1"
ORCA_PODS_JIRA_EXTRA_ACCOUNTS="maker=qa,architect"
ORCA_PODS_GIT_SECRET="sec-git"
ORCA_PODS_GIT_WRITE_SECRET="sec-gitw"
ORCA_PODS_GIT_WRITE_REPO="org/repo"
E
touch "$T/kubeconfig"
export ORCA_PODS_BIN="$T/sin-bin" PATH="$T/bin:$PATH" ORCA_PODS_KUBECONFIG="$T/kubeconfig" ORCA_PODS_ENV="$T/env.sh" FAKE_LOG="$T/log" FAKE_ROOT="$T/repo" ORCA_CLI_COMMAND="$T/bin/orca-ide"

manifest() { ( export ORCA_PODS_JIRA_ROLE="$1" ORCA_PODS_JIRA_CUENTA="$2"; . "$R/k8s-lib.sh"; exec 1>&3; pod_manifest n1 https://g/r main 6767 ws://x ) 2>&1; }
montadas() { manifest "$1" "$2" | awk '/mountPath: \/home\/orca\/.company\/jira\/roles\//{sub(".*/", ""); print}' | tr '\n' ' '; }
secretos() { manifest "$1" "$2" | awk '/secretName: sec-(maker|cto|qa|architect|security|it)$/{print $2}' | tr '\n' ' '; }
check "rol devops: monta exactamente maker, qa y architect" "$(montadas devops maker)" "maker qa architect "
check "rol devops: los tres Secrets y ninguno más" "$(secretos devops maker)" "sec-maker sec-qa sec-architect "
check "rol qa: una sola cuenta" "$(montadas qa qa)$(secretos qa qa)" "qa sec-qa "
check "rol cto: una sola cuenta" "$(montadas cto cto)$(secretos cto cto)" "cto sec-cto "
check "rol maker: cada cuenta readOnly, en su volumen con 0400" \
  "$(manifest devops maker | awk '/mountPath: .*jira\/roles\//{getline; if ($0 ~ /readOnly: true/) ro++} /- name: jira-cred/{v[$3]=1} /^    - name: /{j=/jira-cred/} j&&/defaultMode: 0400/{m++} END{for (i in v) n++; print ro+0, n+0, m+0}')" "3 3 3"
check "rol maker: ningún Secret Jira por env" "$(manifest devops maker | grep -A2 -E 'secretKeyRef|secretRef' | grep -cE 'name: sec-')" 0
check "cuenta extra sin Secret en jira.accounts: falla cerrado" \
  "$( ( export ORCA_PODS_JIRA_ROLE=devops ORCA_PODS_JIRA_CUENTA=maker; . "$R/k8s-lib.sh"; ORCA_PODS_JIRA_ACCOUNTS="maker:sec-maker:1"; exec 1>&3; pod_manifest n1 https://g/r main 6767 ws://x ) >/dev/null 2>&1 && echo acepta || echo rechaza)" rechaza
check "rol devops: Secret de su cuenta" "$(manifest devops maker | grep -A3 'name: jira-cred$' | grep 'secretName:' | awk '{print $2}')" sec-maker
check "rol devops: 0400, user/api.token/jira_url" \
  "$(manifest devops maker | awk '/name: jira-cred$/{j=1} j&&/defaultMode:/{m=$2} j&&/path: user/{u=1} j&&/path: api.token/{a=1} j&&/path: jira_url/{r=1} END{print m, u+a+r}')" "0400 3"
check "rol devops: strict para no caer al operador" "$(manifest devops maker | awk '/name: JIRA_AGENT_IDENTITY/{getline; print $2}')" '"strict"'
check "rol devops: sin env de token" "$(manifest devops maker | grep -cE 'name: (JIRA_API_TOKEN|JIRA_USER|JIRA_URL)$')" 0
check "volúmenes de token de git con 0400" \
  "$(manifest devops maker | awk '/name: git-token$/{g=1} g&&/defaultMode:/{m=$2} /name: git-write-token$/{w=1} w&&/defaultMode:/{m2=$2} END{print m, m2}')" "0400 0400"
check "rol qa: su cuenta qa, sin jira_url si el Secret no lo trae" \
  "$(manifest qa qa | awk '/name: jira-cred$/{j=1} j&&/mountPath:/{m=$2} END{print m, j-0}') $(manifest qa qa | grep -c 'path: jira_url')" "/home/orca/.company/jira/roles/qa 1 0"
check "rol cto: cuenta sin jira_url" "$(manifest cto cto | grep -c 'path: jira_url')" 0
check "otra cuenta no aparece en el pod" "$(manifest devops maker | grep -cE 'sec-cto|sec-security|sec-it|roles/(cto|security|it)')" 0
check "rol fuera de jira.accounts: falla cerrado" "$(manifest inventado inventado >/dev/null 2>&1 && echo acepta || echo rechaza)" rechaza
check "rol sin JIRA_CUENTA: falla con qué hacer" "$(manifest devops '' 2>&1 | grep -c 'llega sin JIRA_CUENTA')" 1
check "JIRA_CUENTA sin rol: falla" "$(manifest '' maker >/dev/null 2>&1 && echo acepta || echo rechaza)" rechaza
check "cuenta sin cuentas configuradas: falla en vez de ignorar" \
  "$( ( export ORCA_PODS_JIRA_ROLE=devops ORCA_PODS_JIRA_CUENTA=maker; . "$R/k8s-lib.sh"; ORCA_PODS_JIRA_ACCOUNTS=; exec 1>&3; pod_manifest n1 https://g/r main 6767 ws://x ) 2>&1 | grep -c 'no hay cuentas Jira configuradas')" 1
check "sin rol: sin credencial Jira ni strict" "$( ( . "$R/k8s-lib.sh"; exec 1>&3; pod_manifest n1 https://g/r main 6767 ws://x ) 2>/dev/null | grep -cE 'jira-cred|JIRA_AGENT_IDENTITY')" 0
check "pod anota rol y cuenta para no reutilizarlo con otro" \
  "$(manifest devops maker | grep -c 'orca-pods/jira-role: "devops"') $(manifest devops maker | grep -c 'orca-pods/jira-cuenta: "maker"')" "1 1"
check "PVC anota rol y cuenta para resume" \
  "$( ( export ORCA_PODS_JIRA_ROLE=devops ORCA_PODS_JIRA_CUENTA=maker; . "$R/k8s-lib.sh"; exec 1>&3; pvc_manifest n1 ) 2>/dev/null | grep -c 'orca-pods/jira-role: "devops"') $( ( export ORCA_PODS_JIRA_ROLE=devops ORCA_PODS_JIRA_CUENTA=maker; . "$R/k8s-lib.sh"; exec 1>&3; pvc_manifest n1 ) 2>/dev/null | grep -c 'orca-pods/jira-cuenta: "maker"')" "1 1"
check "PVC sin rol: sin anotación" "$( ( . "$R/k8s-lib.sh"; exec 1>&3; pvc_manifest n1 ) 2>/dev/null | grep -c 'orca-pods/jira-role')" 0
svcman() { ( export ORCA_PODS_JIRA_ROLE="$1" ORCA_PODS_JIRA_CUENTA="$2"; . "$R/k8s-lib.sh"; exec 1>&3; svc_manifest n1 6767 ) 2>&1; }
check "Service anota rol y cuenta" \
  "$(svcman devops maker | grep -c 'orca-pods/jira-role: "devops"') $(svcman devops maker | grep -c 'orca-pods/jira-cuenta: "maker"')" "1 1"
check "Service sin rol: anota la pareja vacía" \
  "$(svcman '' '' | grep -c 'orca-pods/jira-role: ""') $(svcman '' '' | grep -c 'orca-pods/jira-cuenta: ""')" "1 1"

echo '{"repoUrl":"https://g/r.git"}' > "$T/proyecto/scripts/orca-vm/k8s-state.json"
crea() { : > "$FAKE_LOG"; ( cd "$T/proyecto"; export ORCA_RECIPE_ID=k8s ORCA_VM_INSTANCE_ID=n1 ORCA_PODS_JIRA_ROLE="$1" ORCA_PODS_JIRA_CUENTA="$2" FAKE_SVC_EXISTE="${3:-0}" FAKE_SVC_SIN_ANOT="${4:-0}" FAKE_SVC_API_ERR="${FAKE_SVC_API_ERR:-0}" FAKE_SVC_ROL="$5" FAKE_SVC_CUENTA="$6" FAKE_PVC_EXISTE=0 FAKE_POD_EXISTE=0; bash "$R/k8s-create.sh" ) 2>&1; }
check "create: Service de otro rol falla con qué hacer" \
  "$(crea qa qa 1 0 devops maker | grep -c 'el Service orca-k8s-n1 es del rol devops (cuenta maker), no de qa (cuenta qa): ciérralo antes de abrirlo con otro rol')" 1
check "create: Service de otro rol no crea PVC ni pod" \
  "$(crea qa qa 1 0 devops maker >/dev/null; grep -cE 'PersistentVolumeClaim|kind: Pod|kind: Service' "$FAKE_LOG")" 0
check "create: Service sin anotaciones falla" \
  "$(crea qa qa 1 1 '' '' | grep -c 'no lleva las anotaciones orca-pods/jira-role y orca-pods/jira-cuenta')" 1
err="$(FAKE_SVC_API_ERR=1 crea qa qa 0 0 '' '')"
check "create: error de la API al leer el Service falla" \
  "$(printf '%s' "$err" | grep -c 'no se pudo leer el Service orca-k8s-n1: Unable to connect to the server: fake')" 1
check "create: error de la API no crea PVC, Service ni pod" \
  "$(grep -cE 'apply -f -|kind: (PersistentVolumeClaim|Service|Pod)' "$FAKE_LOG")" 0

# El rol y la cuenta quedan fijados al crear: PVC o pod de otro rol no se reutilizan.
prep() { ( export ORCA_PODS_JIRA_ROLE="$1" ORCA_PODS_JIRA_CUENTA="$2" FAKE_PVC_EXISTE=1 FAKE_PVC_CLASS=replicada FAKE_PVC_ROL="$3" FAKE_PVC_CUENTA="$4"; . "$R/k8s-lib.sh"; pvc_preparar n1 >/dev/null && echo ok >&3 ) 2>&1; }
check "PVC del mismo rol: se reutiliza" "$(prep devops maker devops maker)" ok
check "PVC de otro rol: falla con qué hacer" "$(prep qa qa devops maker | grep -c 'el PVC n1 es del rol devops (cuenta maker), no de qa (cuenta qa): ciérralo antes de abrirlo con otro rol')" 1
check "PVC de rol y petición sin rol: falla" "$(prep '' '' devops maker | grep -c 'del rol devops')" 1
check "PVC sin rol y petición con rol: falla" "$(prep devops maker '' '' | grep -c 'no de devops')" 1
reuse() { ( export ORCA_PODS_JIRA_ROLE="$1" ORCA_PODS_JIRA_CUENTA="$2" FAKE_POD_EXISTE=1 FAKE_POD_READY=True FAKE_POD_ROL="$3" FAKE_POD_CUENTA="$4"; . "$R/k8s-lib.sh"; reuse_or_recreate n1 && echo reutiliza >&3 ) 2>&1; }
check "pod Ready del mismo rol: se reutiliza" "$(reuse devops maker devops maker | tail -1)" reutiliza
check "pod Ready de otro rol: falla con qué hacer" "$(reuse qa qa devops maker | grep -c 'el pod n1 es del rol devops (cuenta maker), no de qa (cuenta qa): ciérralo con orca-pod.sh cerrar')" 1
check "pod Ready de rol y petición sin rol: falla" "$(reuse '' '' devops maker | grep -c 'del rol devops')" 1

# B1: el volumen en otro nodo no salta la comprobación del rol.
otro_nodo() { ( export ORCA_PODS_JIRA_ROLE=qa ORCA_PODS_JIRA_CUENTA=qa FAKE_PVC_EXISTE=1 FAKE_PVC_CLASS=local-path FAKE_PVC_ROL=devops FAKE_PVC_CUENTA=maker; . "$R/k8s-lib.sh"; es_clase_local() { return 0; }; pvc_preparar n1 ) 2>&1; }
check "PVC local en otro nodo y de otro rol: falla antes de tocarlo" \
  "$(otro_nodo | grep -c 'el PVC n1 es del rol devops') $(grep -c 'delete pvc n1' "$FAKE_LOG")" "1 0"

# B3: lo que pide el proyecto tiene máximo.
talla_de() { ( printf '{"resources":{"limits":{"memory":"%s"}}}' "$1" > "$T/talla.json"; . "$R/k8s-lib.sh"; STATE_FILE="$T/talla.json" ORCA_PODS_WS_MAX_MEMORY_LIMIT=16Gi; exec 1>&3; talla limits memory ORCA_PODS_WS_MEMORY_LIMIT ) 2>&1; }
check "talla dentro del máximo" "$(talla_de 16Gi)" 16Gi
check "talla por encima del máximo: se rechaza diciendo cuál es" \
  "$(talla_de 17000Mi | grep -c 'resources.limits.memory=17000Mi: el máximo de esta instalación es 16Gi')" 1

# Resume: la pareja rol/cuenta sale solo del Service (sobrevive al suspender en local-path).
resume() { : > "$FAKE_LOG"; ( cd "$T/proyecto"; export FAKE_SVC_EXISTE="$1" FAKE_SVC_SIN_ANOT="${2:-0}" FAKE_SVC_ROL="${3:-}" FAKE_SVC_CUENTA="${4:-}" FAKE_PVC_EXISTE="${5:-0}" FAKE_PVC_CLASS="${6:-replicada}" FAKE_PVC_ROL="${7:-}" FAKE_PVC_CUENTA="${8:-}" FAKE_POD_EXISTE=0; printf '{"recipeResult":{"userData":{"resourceId":"n1"}}}' | bash "$R/k8s-resume.sh" ) 2>"$T/resume.err"; }
echo '{"repoUrl":"https://g/r.git"}' > "$T/proyecto/scripts/orca-vm/k8s-state.json"
check "resume: recupera rol y cuenta del Service" \
  "$(resume 1 0 devops maker 1 replicada devops maker >/dev/null; grep -c 'mountPath: /home/orca/.company/jira/roles/maker' "$FAKE_LOG")" 1
check "resume: PVC ausente (local-path suspendido) recrea y monta la cuenta del Service" \
  "$(resume 1 0 devops maker 0 >/dev/null; grep -c 'mountPath: /home/orca/.company/jira/roles/maker' "$FAKE_LOG")" 1
check "resume: el env no pisa la pareja del Service" \
  "$( : > "$FAKE_LOG"; ( cd "$T/proyecto"; export ORCA_PODS_JIRA_ROLE=qa ORCA_PODS_JIRA_CUENTA=qa FAKE_SVC_EXISTE=1 FAKE_SVC_ROL=devops FAKE_SVC_CUENTA=maker FAKE_PVC_EXISTE=1 FAKE_PVC_CLASS=replicada FAKE_PVC_ROL=devops FAKE_PVC_CUENTA=maker FAKE_POD_EXISTE=0; printf '{"recipeResult":{"userData":{"resourceId":"n1"}}}' | bash "$R/k8s-resume.sh" >/dev/null ) 2>"$T/resume.err"; grep -c 'mountPath: /home/orca/.company/jira/roles/maker' "$FAKE_LOG")" 1
resume 0 0 '' '' 0 2>/dev/null; rc=$?
check "resume sin Service: falla" "$([ $rc -ne 0 ] && echo rechaza || echo acepta)" rechaza
check "resume sin Service: no crea nada" "$(grep -cE 'apply -f -|delete ' "$FAKE_LOG")" 0
check "resume sin Service: motivo" "$(grep -c 'no existe el Service n1' "$T/resume.err")" 1
resume 1 1 '' '' 0 2>/dev/null; rc=$?
check "resume con Service sin anotaciones: falla" "$([ $rc -ne 0 ] && echo rechaza || echo acepta)" rechaza
check "resume con Service sin anotaciones: no crea nada" "$(grep -cE 'apply -f -|delete ' "$FAKE_LOG")" 0
check "resume con Service sin anotaciones: motivo" "$(grep -c 'no lleva las anotaciones orca-pods/jira-role y orca-pods/jira-cuenta' "$T/resume.err")" 1

# orca-pod.sh abrir: --env JIRA_ROL + JIRA_CUENTA llegan a create y montan la credencial; sin rol, no.
echo '{"repoUrl":"https://g/r.git"}' > "$T/proyecto/scripts/orca-vm/k8s-state.json"
abrir() { : > "$FAKE_LOG"; export FAKE_PVC_EXISTE=0 FAKE_POD_EXISTE=0 FAKE_SVC_EXISTE=0; bash "$R/orca-pod.sh" abrir "$T/proyecto" "$@" >/dev/null 2>"$T/err"; }
abrir --id x --env JIRA_ROL=devops --env JIRA_CUENTA=maker --env COMPANY_AGENT=company-devops
check "abrir con rol y cuenta: el pod monta la credencial de devops" "$(grep -c 'mountPath: /home/orca/.company/jira/roles/maker' "$FAKE_LOG")" 1
abrir --id y --env COMPANY_AGENT=company-devops
check "abrir sin JIRA_ROL: sin credencial Jira" "$(grep -c 'jira-cred' "$FAKE_LOG")" 0
check "abrir con rol sin JIRA_CUENTA: falla" "$(abrir --id z --env JIRA_ROL=inventado >/dev/null 2>&1 && echo acepta || echo rechaza)" rechaza
check "abrir con rol desconocido: falla" "$( : > "$FAKE_LOG"; printf '{"repoUrl":"https://g/r.git"}' > "$T/proyecto/scripts/orca-vm/k8s-state.json"; abrir --id z --env JIRA_ROL=inventado --env JIRA_CUENTA=inventado >/dev/null 2>&1 && echo acepta || echo rechaza)" rechaza
check "abrir con JIRA_CUENTA sin rol: falla" "$(abrir --id z --env JIRA_CUENTA=maker >/dev/null 2>&1 && echo acepta || echo rechaza)" rechaza

# Local-path: suspend borra PVC y pod (solo sobrevive el Service con la pareja); create/suspend/resume
# seguidos con un kubectl falso que recuerda lo aplicado y borrado.
mkdir -p "$T/state-bin" "$T/state"
cat > "$T/state-bin/kubectl" <<'SK'
#!/usr/bin/env bash
set -u
echo "kubectl $*" >> "$FAKE_LOG"
if [ "${1:-}" = "-n" ]; then shift 2; fi
cmd="${1:-}"; sub="${2:-}"; name="${3:-}"
case "$cmd" in
  apply)
    tmp="$FAKE_STATE/.apply.$$"
    cat > "$tmp"
    kind="$(awk '/^kind:/{print $2; exit}' "$tmp")"
    nm="$(awk '/^metadata:/{f=1; next} f && /^  name:/{print $2; exit}' "$tmp")"
    case "$kind" in
      Pod) k=pod;; PersistentVolumeClaim) k=pvc;; Service) k=svc;; *) k=;;
    esac
    if [ -n "$k" ]; then mv "$tmp" "$FAKE_STATE/$k-$nm.yaml"; else rm -f "$tmp"; fi
    ;;
  get)
    case "$sub" in
      svc)
        f="$FAKE_STATE/svc-$name.yaml"; [ -f "$f" ] || exit 0
        if [[ "$*" == *"-o json"* ]]; then
          if grep -q 'orca-pods/jira-role:' "$f" && grep -q 'orca-pods/jira-cuenta:' "$f"; then
            rol="$(awk -F'"' '/orca-pods\/jira-role:/{print $2; exit}' "$f")"
            cnt="$(awk -F'"' '/orca-pods\/jira-cuenta:/{print $2; exit}' "$f")"
            per="$(awk -F'"' '/orca-pods\/persona:/{print $2; exit}' "$f")"
            printf '{"metadata":{"annotations":{"orca-pods/jira-role":"%s","orca-pods/jira-cuenta":"%s","orca-pods/persona":"%s"}}}\n' "$rol" "$cnt" "$per"
          else
            printf '{"metadata":{"annotations":{}}}\n'
          fi
        fi;;
      pvc)
        f="$FAKE_STATE/pvc-$name.yaml"; [ -f "$f" ] || exit 0
        case "$*" in
          *metadata.name*) printf '%s' "$name";;
          *storageClassName*) awk '/^  storageClassName:/{print $2; exit}' "$f";;
          *jira-role*) awk -F'"' '/orca-pods\/jira-role:/{print $2; exit}' "$f";;
          *jira-cuenta*) awk -F'"' '/orca-pods\/jira-cuenta:/{print $2; exit}' "$f";;
        esac;;
      pod)
        f="$FAKE_STATE/pod-$name.yaml"
        if [ ! -f "$f" ]; then [[ "$*" == *--ignore-not-found* ]] && exit 0; exit 1; fi
        case "$*" in
          *status.phase*) case "$name" in *-subir|*-reclamar|*-borrar) printf 'Succeeded';; *) printf 'Running';; esac;;
        esac;;
    esac
    ;;
  delete) rm -f "$FAKE_STATE/$sub-$name.yaml";;
  exec) case "$*" in *recipe.json*) printf '{"pairingCode":"orca://pair?code=x","projectRoot":"/home/orca/repo"}\n';; esac;;
  wait|logs|describe) ;;
esac
exit 0
SK
chmod +x "$T/state-bin/kubectl"
cp "$T/env.sh" "$T/env-state.sh"
cat >> "$T/env-state.sh" <<'E'
ORCA_PODS_STORAGE_CLASS=local-path
ORCA_PODS_WS_S3_BUCKET=b
ORCA_PODS_WS_S3_ENDPOINT=e
ORCA_PODS_WS_S3_REGION=r
ORCA_PODS_WS_S3_PREFIX=pfx/workspaces
ORCA_PODS_WS_S3_SECRET=s3
ORCA_PODS_WS_S3_MAX_BYTES=100
ORCA_PODS_WS_S3_PUT_TIMEOUT=1
ORCA_PODS_ESTADO_CM=estado
E
NAME=orca-k8s-mac1
estado() { ( cd "$T/proyecto"; export PATH="$T/state-bin:$PATH" ORCA_PODS_ENV="$T/env-state.sh" FAKE_STATE="$T/state" ORCA_RECIPE_ID=k8s ORCA_VM_INSTANCE_ID=mac1 FAKE_LOG="$FAKE_LOG"; "$@" ); }
rm -rf "$T/state"; mkdir -p "$T/state"; : > "$FAKE_LOG"
estado env ORCA_PODS_JIRA_ROLE=devops ORCA_PODS_JIRA_CUENTA=maker bash "$R/k8s-create.sh" >/dev/null 2>"$T/state.err"; rc=$?
check "local-path create: sale 0" "$rc" 0
check "local-path create: Service anota devops/maker" \
  "$(grep -c 'orca-pods/jira-role: "devops"' "$T/state/svc-$NAME.yaml") $(grep -c 'orca-pods/jira-cuenta: "maker"' "$T/state/svc-$NAME.yaml")" "1 1"
check "local-path create: pod monta roles/maker y strict" \
  "$(grep -c 'roles/maker' "$T/state/pod-$NAME.yaml") $(grep -c 'JIRA_AGENT_IDENTITY' "$T/state/pod-$NAME.yaml")" "1 1"
payload="{\"recipeResult\":{\"userData\":{\"resourceId\":\"$NAME\"}}}"
printf '%s' "$payload" | estado bash "$R/k8s-suspend.sh" >/dev/null 2>"$T/state.err"; rc=$?
check "local-path suspend: sale 0" "$rc" 0
check "local-path suspend: borra pod y PVC y conserva Service" \
  "$([ ! -f "$T/state/pod-$NAME.yaml" ] && echo nopod) $([ ! -f "$T/state/pvc-$NAME.yaml" ] && echo nopvc) $([ -f "$T/state/svc-$NAME.yaml" ] && echo svc)" "nopod nopvc svc"
: > "$FAKE_LOG"
out="$(estado env ORCA_PODS_JIRA_ROLE=qa ORCA_PODS_JIRA_CUENTA=qa bash "$R/k8s-create.sh" 2>&1)"; rc=$?
check "local-path suspendido: abrir como qa falla" "$([ $rc -ne 0 ] && echo rechaza || echo acepta)" rechaza
check "local-path suspendido: abrir como qa no crea nada" "$(ls "$T/state" | grep -cE '^(pod|pvc)-')" 0
check "local-path suspendido: motivo del Service" "$(printf '%s' "$out" | grep -c "el Service $NAME es del rol devops (cuenta maker), no de qa (cuenta qa)")" 1
cp "$T/state/svc-$NAME.yaml" "$T/svc.bak"
rm "$T/state/svc-$NAME.yaml"
: > "$FAKE_LOG"
printf '%s' "$payload" | estado bash "$R/k8s-resume.sh" >/dev/null 2>"$T/state.err"; rc=$?
check "local-path resume sin Service: falla" "$([ $rc -ne 0 ] && echo rechaza || echo acepta)" rechaza
check "local-path resume sin Service: no crea nada" "$(ls "$T/state" | grep -cE '^(pod|pvc)-')" 0
cp "$T/svc.bak" "$T/state/svc-$NAME.yaml"
sed '/orca-pods\/jira-/d' "$T/svc.bak" > "$T/state/svc-$NAME.yaml"
: > "$FAKE_LOG"
printf '%s' "$payload" | estado bash "$R/k8s-resume.sh" >/dev/null 2>"$T/state.err"; rc=$?
check "local-path resume con Service sin anotaciones: falla" "$([ $rc -ne 0 ] && echo rechaza || echo acepta)" rechaza
check "local-path resume con Service sin anotaciones: no crea nada" "$(ls "$T/state" | grep -cE '^(pod|pvc)-')" 0
cp "$T/svc.bak" "$T/state/svc-$NAME.yaml"
: > "$FAKE_LOG"
printf '%s' "$payload" | estado env ORCA_PODS_JIRA_ROLE=qa ORCA_PODS_JIRA_CUENTA=qa bash "$R/k8s-resume.sh" >/dev/null 2>"$T/state.err"; rc=$?
check "local-path resume: sale 0 y monta roles/maker y strict" \
  "$rc $(grep -c 'roles/maker' "$T/state/pod-$NAME.yaml") $(grep -c 'JIRA_AGENT_IDENTITY' "$T/state/pod-$NAME.yaml")" "0 1 1"
check "pod de ticket: sin la marca de persona" "$(grep -c 'ORCA_PODS_SESION_PERSONA' "$T/state/pod-$NAME.yaml")" 0
check "local-path resume: PVC anotado devops/maker" \
  "$(grep -c 'orca-pods/jira-role: "devops"' "$T/state/pvc-$NAME.yaml") $(grep -c 'orca-pods/jira-cuenta: "maker"' "$T/state/pvc-$NAME.yaml")" "1 1"
: > "$FAKE_LOG"
printf '{"recipeResult":{"userData":{"resourceId":"n1"}}}' | ( cd "$T/proyecto"; export FAKE_SVC_EXISTE=1; bash "$R/k8s-destroy.sh" ) >/dev/null 2>&1
check "destroy: el Service se borra al final" \
  "$(grep -oE 'delete (pod|pvc|svc) n1' "$FAKE_LOG" | tr '\n' ' ')" "delete pod n1 delete pvc n1 delete svc n1 "

# El pod nacido del chat de una persona no lleva las variables del rol, y el Service lo recuerda.
AJUSTES="$T/repo/.claude/settings.local.json"
rm -rf "$T/state" "$AJUSTES"; mkdir -p "$T/state"
estado env ORCA_PODS_JIRA_ROLE=cto ORCA_PODS_JIRA_CUENTA=cto ORCA_PODS_SESION_PERSONA=1 bash "$R/k8s-create.sh" >/dev/null 2>"$T/state.err"; rc=$?
check "pod de persona: se crea sin las variables del rol" "$rc $(cat "$AJUSTES" 2>/dev/null | grep -cE 'COMPANY_|JIRA_')" "0 0"
check "pod de persona: el contenedor orca lleva la marca" "$(grep -c 'name: ORCA_PODS_SESION_PERSONA' "$T/state/pod-$NAME.yaml")" 1
printf '%s' "$payload" | estado bash "$R/k8s-suspend.sh" >/dev/null 2>"$T/state.err"
printf '%s' "$payload" | estado bash "$R/k8s-resume.sh" >/dev/null 2>"$T/state.err"; rc=$?
check "pod de persona: al despertar sigue sin ellas" \
  "$rc $(cat "$AJUSTES" 2>/dev/null | grep -cE 'COMPANY_|JIRA_') $(grep -c 'orca-pods/persona: "true"' "$T/state/svc-$NAME.yaml")" "0 0 1"
check "pod de persona: al despertar conserva la marca" "$(grep -c 'name: ORCA_PODS_SESION_PERSONA' "$T/state/pod-$NAME.yaml")" 1

# Envoltorio de gh: copia en un dir con un gh.real de mentira que imprime el token recibido.
mkdir -p "$T/gh"
cp "$HERE/../image/gh-credencial.sh" "$T/gh/gh"
cat > "$T/gh/gh.real" <<'G'
#!/bin/sh
echo "$1 $2 ${GH_TOKEN:-}"
G
chmod +x "$T/gh/gh" "$T/gh/gh.real"
echo lectura > "$T/read"; echo escritura > "$T/write"
ghw() { env -i PATH="$PATH" GIT_TOKEN_FILE="$T/read" GIT_WRITE_TOKEN_FILE="$T/write" "$T/gh/gh" "$@"; }
check "gh auth status: token de lectura" "$(ghw auth status)" "auth status lectura"
check "gh pr checks: token de lectura" "$(ghw pr checks 7)" "pr checks lectura"
check "gh pr create: token de escritura" "$(ghw pr create --draft --title x)" "pr create escritura"
check "gh pr ready: token de escritura" "$(ghw pr ready 3)" "pr ready escritura"
check "gh -R o/r pr create: token de escritura" "$(ghw -R o/r pr create --draft)" "-R o/r escritura"
check "gh pr edit: token de escritura" "$(ghw pr edit 3 --title x)" "pr edit escritura"
check "gh pr comment: token de escritura" "$(ghw pr comment 3 --body x)" "pr comment escritura"
check "gh workflow run: token de escritura" "$(ghw workflow run build.yml)" "workflow run escritura"
check "gh run rerun: token de escritura" "$(ghw run rerun 7)" "run rerun escritura"
check "gh run view: token de lectura" "$(ghw run view 7)" "run view lectura"
check "gh workflow view: token de lectura" "$(ghw workflow view build.yml)" "workflow view lectura"
h=0123456789abcdef0123456789abcdef01234567
ghf() { env -i PATH="$PATH" GIT_TOKEN_FILE="$T/read" GIT_WRITE_TOKEN_FILE="$T/write" GIT_WRITE_REPO=org/repo "$T/gh/gh" "$@" | awk '{print $NF}'; }
check "gh api statuses del repo del pod: token de escritura" "$(ghf api "repos/org/repo/statuses/$h" --method POST -f state=success)" escritura
check "gh api statuses de otro repo: lectura" "$(ghf api "repos/org/otro/statuses/$h")" lectura
check "gh api statuses con ..: lectura" "$(ghf api "repos/org/repo/statuses/../../otro/statuses/$h")" lectura
check "gh api statuses con sha corto: lectura" "$(ghf api "repos/org/repo/statuses/0123abc")" lectura
check "gh api statuses con cola tras el sha: lectura" "$(ghf api "repos/org/repo/statuses/$h/x")" lectura
check "gh api con la ruta solo como valor de un campo: lectura" "$(ghf api repos/org/otro/issues -f "body=repos/org/repo/statuses/$h")" lectura
check "gh api con la ruta que no es el primer argumento: lectura" "$(ghf api -X POST "repos/org/repo/statuses/$h")" lectura
check "gh otro api: lectura" "$(ghf api "repos/org/repo/commits/$h/status")" lectura
check "gh pr merge en un pod de ticket: lectura" "$(ghf pr merge 3)" lectura
check "gh pr merge en el pod de una persona: escritura" \
  "$(env -i PATH="$PATH" GIT_TOKEN_FILE="$T/read" GIT_WRITE_TOKEN_FILE="$T/write" ORCA_PODS_SESION_PERSONA=1 "$T/gh/gh" pr merge 3 | awk '{print $NF}')" escritura
check "gh api statuses sin GIT_WRITE_REPO: lectura" "$(env -i PATH="$PATH" GIT_TOKEN_FILE="$T/read" GIT_WRITE_TOKEN_FILE="$T/write" "$T/gh/gh" api "repos//statuses/$h" | awk '{print $NF}')" lectura
check "gh sin tokens: falla" "$(env -i PATH="$PATH" "$T/gh/gh" auth status >/dev/null 2>&1 && echo acepta || echo rechaza)" rechaza
check "gh sin lectura, pr checks cae al de escritura" "$(env -i PATH="$PATH" GIT_WRITE_TOKEN_FILE="$T/write" "$T/gh/gh" pr checks 7)" "pr checks escritura"

# Chart: env.sh de values-test lleva las cuentas y ExternalSecrets de Jira, sin tabla rol->cuenta; values.yaml vacío no fija nada.
if command -v helm >/dev/null 2>&1; then
  envsh="$(helm template orca-pods-test "$HERE/../chart/orca-pods" -f "$HERE/../chart/orca-pods/values-test.yaml" -s templates/configmaps.yaml 2>/dev/null | awk '/ORCA_PODS_JIRA_ACCOUNTS=/{print}')"
  check "chart: ORCA_PODS_JIRA_ACCOUNTS con maker" "$(printf '%s\n' "$envsh" | grep -c 'ORCA_PODS_JIRA_ACCOUNTS="[^"]*maker:orca-pods-test-jira-maker:1')" 1
  check "chart: values-test da a maker qa y architect, y a nadie más" \
    "$(helm template orca-pods-test "$HERE/../chart/orca-pods" -f "$HERE/../chart/orca-pods/values-test.yaml" -s templates/configmaps.yaml 2>/dev/null | grep 'ORCA_PODS_JIRA_EXTRA_ACCOUNTS=' | sed 's/^[^=]*=//' | tr -d '"')" "maker=qa,architect"
  check "chart: sin extraAccounts nadie lleva cuentas extra" \
    "$(helm template x "$HERE/../chart/orca-pods" --set image.workspace.repository=i --set image.daemon.repository=i -s templates/configmaps.yaml 2>/dev/null | grep -c 'ORCA_PODS_JIRA_EXTRA_ACCOUNTS=""')" 1
  check "chart: sin ORCA_PODS_JIRA_ROLES (la resuelve abrir-sesion)" \
    "$(helm template orca-pods-test "$HERE/../chart/orca-pods" -f "$HERE/../chart/orca-pods/values-test.yaml" -s templates/configmaps.yaml 2>/dev/null | grep -c 'ORCA_PODS_JIRA_ROLES')" 0
  check "chart: los Secrets Jira quedan reservados al pod de rol" \
    "$(helm template orca-pods-test "$HERE/../chart/orca-pods" -f "$HERE/../chart/orca-pods/values-test.yaml" -s templates/configmaps.yaml 2>/dev/null | grep 'ORCA_PODS_RESERVED_SECRETS=' | grep -c 'orca-pods-test-jira-maker')" 1
fi
echo "failures: $bad"
exit $((bad > 0))
