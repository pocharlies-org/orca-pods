#!/usr/bin/env bash
# INFRA-1835: orca-pod.sh y sinRepo sin clúster: kubectl y orca-ide de mentira. `kubectl exec ... python3` corre el
# Python de verdad sobre un repo temporal, para probar lo que escribe en el pod.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
R="$HERE/../chart/orca-pods/files/recipes"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/proyecto/scripts/orca-vm"
git init -q "$T/repo"
cat > "$T/bin/kubectl" <<'K'
#!/bin/sh
echo "kubectl $*" >> "$FAKE_LOG"
case "$*" in
  *"get pvc"*metadata.name*) exit 0;;
  *"-o name --ignore-not-found"*) [ -z "${FAKE_GET_FALLA:-}" ] || exit 1; echo "pod/x";;
  *"esperar-puerta"*) echo "${FAKE_ESPERA:-0}";;
  *"get pvc"*|*"get pod "*) exit 1;;
  *"apply -f -"*) cat >> "$FAKE_LOG";;
  *recipe.json*) printf '{"pairingCode":"orca://pair?code=x","projectRoot":"%s"}' "$FAKE_ROOT";;
  *"sh -c"*) printf '%s' "${FAKE_FALTA:-}";;
  *"python3 -I -"*) [ -z "${FAKE_EXEC_FAIL:-}" ] || exit 1
    while [ "$1" != python3 ]; do shift; done; "$@";;
esac
K
cat > "$T/bin/orca-ide" <<'O'
#!/bin/sh
echo "orca-ide $*" >> "$FAKE_LOG"
case "$1" in
  status) exit 1;;
  repo) [ -z "${FAKE_REPO_FALLA:-}" ] || [ "$(grep -c '^orca-ide repo add' "$FAKE_LOG")" -gt "$FAKE_REPO_FALLA" ] || exit 1;;
esac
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
ORCA_PODS_JIRA_ACCOUNTS="maker:jira-maker:0"
E
touch "$T/kubeconfig"
export PATH="$T/bin:$PATH" ORCA_PODS_KUBECONFIG="$T/kubeconfig" ORCA_PODS_ENV="$T/env.sh" FAKE_LOG="$T/log" FAKE_ROOT="$T/repo" ORCA_CLI_COMMAND="$T/bin/orca-ide"
bad=0
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1: esperaba «$3», salió «$2»"; bad=$((bad+1)); fi; }
estado() { printf '%s' "$1" > "$T/proyecto/scripts/orca-vm/k8s-state.json"; : > "$FAKE_LOG"; }
abrir() { bash "$R/orca-pod.sh" abrir "$T/proyecto" "$@" 2>"$T/err"; }

estado '{"repoUrl":"https://g/r.git"}'
check "abrir: environment y projectRoot" "$(abrir --id SC-1-devops --env JIRA_ROL=devops --env JIRA_CUENTA=maker --env COMPANY_AGENT=company-devops)" \
  "{\"environment\":\"orca-k8s-pod-sc-1-devops\",\"projectRoot\":\"$T/repo\"}"
check "abrir: empareja el environment" "$(grep -c '^orca-ide environment add --name orca-k8s-pod-sc-1-devops ' "$FAKE_LOG")" 1
check "abrir: registra el proyecto en el pod" "$(grep -c "^orca-ide repo add --path $T/repo --environment orca-k8s-pod-sc-1-devops" "$FAKE_LOG")" 1
check "el rol queda como entorno en el pod" "$(jq -r '.env.COMPANY_AGENT + " " + .env.JIRA_ROL + " " + .env.JIRA_CUENTA' "$T/repo/.claude/settings.local.json")" "company-devops devops maker"
check "el settings del rol es 0600" "$(stat -c %a "$T/repo/.claude/settings.local.json")" 600
check "el settings no ensucia el repo del pod" "$(git -C "$T/repo" status --porcelain)" ""
check "sin poder escribir el rol: falla sin salida" "$(FAKE_EXEC_FAIL=1 abrir --env COMPANY_AGENT=company-devops || echo error)" error
rm -f "$T/repo/.claude/settings.local.json"
check "la receta deja el rol sin --env (INFRA-1884)" \
  "$(ORCA_PODS_JIRA_ROLE=devops ORCA_PODS_JIRA_CUENTA=maker ORCA_PODS_STATE_FILE="$T/proyecto/scripts/orca-vm/k8s-state.json" \
     ORCA_RECIPE_ID=k8s-pod ORCA_VM_INSTANCE_ID=SC-1-devops bash "$R/k8s-create.sh" >/dev/null 2>&1; jq -r '.env.COMPANY_AGENT + " " + .env.COMPANY_SESION' "$T/repo/.claude/settings.local.json")" "company-devops 1"
check "falta algo en el pod: la receta falla y lo dice" \
  "$(FAKE_FALTA="gh " ORCA_PODS_JIRA_ROLE=devops ORCA_PODS_JIRA_CUENTA=maker ORCA_PODS_STATE_FILE="$T/proyecto/scripts/orca-vm/k8s-state.json" \
     ORCA_RECIPE_ID=k8s-pod ORCA_VM_INSTANCE_ID=SC-1-devops bash "$R/k8s-create.sh" 2>&1 >/dev/null | grep -o 'falta en el pod: gh')" "falta en el pod: gh"
check "con una espera de PR no se suspende (INFRA-1872)" \
  "$(: > "$FAKE_LOG"; printf '{}' | FAKE_ESPERA=1 ORCA_RECIPE_ID=k8s-pod ORCA_VM_INSTANCE_ID=SC-1-devops bash "$R/k8s-suspend.sh" >/dev/null 2>&1 || echo "error $(grep -c 'delete pod' "$FAKE_LOG")")" "error 0"
check "sin poder mirar el pod no se suspende (INFRA-1872)" \
  "$(: > "$FAKE_LOG"; printf '{}' | FAKE_GET_FALLA=1 ORCA_RECIPE_ID=k8s-pod ORCA_VM_INSTANCE_ID=SC-1-devops bash "$R/k8s-suspend.sh" >/dev/null 2>&1 || echo "error $(grep -c 'delete pod' "$FAKE_LOG")")" "error 0"
check "--env sin CLAVE=VALOR: falla" "$(abrir --env rol || echo error)" error

check "nombre: el de abrir, sin tocar nada" "$(: > "$FAKE_LOG"; bash "$R/orca-pod.sh" nombre SC-1-devops) $(wc -l < "$FAKE_LOG")" "orca-k8s-pod-sc-1-devops 0"

estado '{"repoUrl":"https://g/r.git"}'
check "el pod no contesta a la primera: se reintenta" \
  "$(FAKE_REPO_FALLA=1 ORCA_PODS_REINTENTO=0 abrir | jq -r .projectRoot) $(grep -c '^orca-ide repo add' "$FAKE_LOG")" "$T/repo 2"
check "el pod no contesta nunca: falla" "$(FAKE_REPO_FALLA=99 ORCA_PODS_REINTENTO=0 abrir || echo error)" error

mkdir "$T/chart-bin"; mv "$T/bin/kubectl" "$T/chart-bin/"
check "PATH de una terminal de Orca, sin la carpeta de kubectl: la receta la pone" \
  "$(ORCA_PODS_BIN="$T/chart-bin" abrir | jq -r .projectRoot)" "$T/repo"
mv "$T/chart-bin/kubectl" "$T/bin/"

estado '{}'
check "sin repoUrl ni sinRepo: no crea nada" "$(abrir || echo error) $(grep -c 'kind: Pod$' "$FAKE_LOG")" "error 0"
estado '{"sinRepo":true}'
check "sinRepo: abre" "$(abrir --id k | jq -r .environment)" orca-k8s-pod-k
check "sinRepo: el pod lleva REPO_URL vacío" "$(grep -A1 'name: REPO_URL' "$FAKE_LOG" | tail -1 | tr -d ' ')" 'value:""'

: > "$FAKE_LOG"
check "cerrar un recurso que no es de orca-pod: no" "$(bash "$R/orca-pod.sh" cerrar mi-orca-daemon 2>/dev/null || echo no) $(wc -l < "$FAKE_LOG")" "no 0"
bash "$R/orca-pod.sh" cerrar orca-k8s-pod-k >/dev/null 2>&1
check "cerrar borra pod, pvc y svc" "$(grep -cE 'delete (pod|pvc|svc) orca-k8s-pod-k' "$FAKE_LOG")" 3
check "cerrar quita el environment" "$(grep -c '^orca-ide environment rm --environment orca-k8s-pod-k' "$FAKE_LOG")" 1

[ "$bad" -eq 0 ] || { cat "$T/err"; exit 1; }
