#!/usr/bin/env bash
# INFRA-1867: credencial Jira por rol en el pod (una sola cuenta, 0400, strict; sin rol ninguna) y
# envoltorio de gh (token de lectura para la puerta, de escritura solo para pr create/ready).
# Sin clúster: kubectl de mentira y renders de pod_manifest/pvc_manifest.
set -uo pipefail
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
  *"get pvc"*|*"get pod "*) exit 1;;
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
ORCA_PODS_JIRA_ACCOUNTS="maker:sec-maker:1 cto:sec-cto:0 qa:sec-qa:0"
ORCA_PODS_JIRA_ROLES="devops:maker developer:maker qa:qa cto:cto"
ORCA_PODS_GIT_SECRET="sec-git"
ORCA_PODS_GIT_WRITE_SECRET="sec-gitw"
ORCA_PODS_GIT_WRITE_REPO="org/repo"
E
touch "$T/kubeconfig"
export PATH="$T/bin:$PATH" ORCA_PODS_KUBECONFIG="$T/kubeconfig" ORCA_PODS_ENV="$T/env.sh" FAKE_LOG="$T/log" FAKE_ROOT="$T/repo" ORCA_CLI_COMMAND="$T/bin/orca-ide"

manifest() { ( export ORCA_PODS_JIRA_ROLE="$1"; . "$R/k8s-lib.sh"; exec 1>&3; pod_manifest n1 https://g/r main 6767 ws://x ) 2>&1; }
check "rol devops: monta solo la cuenta maker de su rol" \
  "$(manifest devops | awk '/name: jira-cred/{j=1} j&&/mountPath:/{print $2; exit}')" /home/orca/.company/jira/roles/maker
check "rol devops: Secret de su cuenta" "$(manifest devops | grep -A3 'name: jira-cred$' | grep 'secretName:' | awk '{print $2}')" sec-maker
check "rol devops: 0400, user/api.token/jira_url" \
  "$(manifest devops | awk '/name: jira-cred$/{j=1} j&&/defaultMode:/{m=$2} j&&/path: user/{u=1} j&&/path: api.token/{a=1} j&&/path: jira_url/{r=1} END{print m, u+a+r}')" "0400 3"
check "rol devops: strict para no caer al operador" "$(manifest devops | awk '/name: JIRA_AGENT_IDENTITY/{getline; print $2}')" '"strict"'
check "rol devops: sin env de token" "$(manifest devops | grep -cE 'name: (JIRA_API_TOKEN|JIRA_USER|JIRA_URL)$')" 0
check "volúmenes de token de git con 0400" \
  "$(manifest devops | awk '/name: git-token$/{g=1} g&&/defaultMode:/{m=$2} /name: git-write-token$/{w=1} w&&/defaultMode:/{m2=$2} END{print m, m2}')" "0400 0400"
check "rol qa: su cuenta qa, sin jira_url si el Secret no lo trae" \
  "$(manifest qa | awk '/name: jira-cred$/{j=1} j&&/mountPath:/{m=$2} END{print m, j-0}') $(manifest qa | grep -c 'path: jira_url')" "/home/orca/.company/jira/roles/qa 1 0"
check "rol cto: cuenta sin jira_url" "$(manifest cto | grep -c 'path: jira_url')" 0
check "otra cuenta no aparece en el pod" "$(manifest devops | grep -cE 'sec-cto|sec-qa|roles/(qa|cto)')" 0
check "rol fuera de la matriz: falla cerrado" "$(manifest inventado >/dev/null 2>&1 && echo acepta || echo rechaza)" rechaza
check "sin rol: sin credencial Jira ni strict" "$( ( . "$R/k8s-lib.sh"; exec 1>&3; pod_manifest n1 https://g/r main 6767 ws://x ) 2>/dev/null | grep -cE 'jira-cred|JIRA_AGENT_IDENTITY')" 0
check "PVC anota el rol para resume" "$( ( export ORCA_PODS_JIRA_ROLE=devops; . "$R/k8s-lib.sh"; exec 1>&3; pvc_manifest n1 ) 2>/dev/null | grep -c 'orca-pods/jira-role: "devops"')" 1
check "PVC sin rol: sin anotación" "$( ( . "$R/k8s-lib.sh"; exec 1>&3; pvc_manifest n1 ) 2>/dev/null | grep -c 'orca-pods/jira-role')" 0

# orca-pod.sh abrir: --env JIRA_ROL llega a create y monta la credencial; sin JIRA_ROL, no.
echo '{"repoUrl":"https://g/r.git"}' > "$T/proyecto/scripts/orca-vm/k8s-state.json"
abrir() { : > "$FAKE_LOG"; bash "$R/orca-pod.sh" abrir "$T/proyecto" "$@" >/dev/null 2>"$T/err"; }
abrir --id x --env JIRA_ROL=devops --env COMPANY_AGENT=company-devops
check "abrir con JIRA_ROL: el pod monta la credencial de devops" "$(grep -c 'mountPath: /home/orca/.company/jira/roles/maker' "$FAKE_LOG")" 1
abrir --id y --env COMPANY_AGENT=company-devops
check "abrir sin JIRA_ROL: sin credencial Jira" "$(grep -c 'jira-cred' "$FAKE_LOG")" 0
check "abrir con rol desconocido: falla" "$( : > "$FAKE_LOG"; printf '{"repoUrl":"https://g/r.git"}' > "$T/proyecto/scripts/orca-vm/k8s-state.json"; abrir --id z --env JIRA_ROL=inventado >/dev/null 2>&1 && echo acepta || echo rechaza)" rechaza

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
check "gh sin tokens: falla" "$(env -i PATH="$PATH" "$T/gh/gh" auth status >/dev/null 2>&1 && echo acepta || echo rechaza)" rechaza
check "gh sin lectura, pr checks cae al de escritura" "$(env -i PATH="$PATH" GIT_WRITE_TOKEN_FILE="$T/write" "$T/gh/gh" pr checks 7)" "pr checks escritura"

# Chart: env.sh de values-test lleva la matriz y los ExternalSecrets de Jira; values.yaml vacío no fija nada.
if command -v helm >/dev/null 2>&1; then
  envsh="$(helm template orca-pods-test "$HERE/../chart/orca-pods" -f "$HERE/../chart/orca-pods/values-test.yaml" -s templates/configmaps.yaml 2>/dev/null | awk '/ORCA_PODS_JIRA_(ACCOUNTS|ROLES)=/{print}')"
  check "chart: ORCA_PODS_JIRA_ACCOUNTS con maker" "$(printf '%s\n' "$envsh" | grep -c 'ORCA_PODS_JIRA_ACCOUNTS="[^"]*maker:orca-pods-test-jira-maker:1')" 1
  check "chart: ORCA_PODS_JIRA_ROLES con devops:maker" "$(printf '%s\n' "$envsh" | grep -c 'ORCA_PODS_JIRA_ROLES="[^"]*devops:maker')" 1
  check "chart: los Secrets Jira quedan reservados al pod de rol" \
    "$(helm template orca-pods-test "$HERE/../chart/orca-pods" -f "$HERE/../chart/orca-pods/values-test.yaml" -s templates/configmaps.yaml 2>/dev/null | grep 'ORCA_PODS_RESERVED_SECRETS=' | grep -c 'orca-pods-test-jira-maker')" 1
fi
echo "failures: $bad"
exit $((bad > 0))
