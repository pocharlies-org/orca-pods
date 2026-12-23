#!/usr/bin/env bash
# INFRA-1868: la guarda de Secrets de pod_manifest ata cada proyecto a su repo (gitSecret,
# gitWriteSecret, gitWriteRepo) y a la lista fija de la instancia (litellmSecret, turnoSecret, que
# llega por env.sh -> ORCA_PODS_FIXED_*_SECRETS). Sin clúster: pod_manifest con kubectl de mentira.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
R="$HERE/../chart/orca-pods/files/recipes"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cat > "$T/env.sh" <<'E'
ORCA_PODS_NAMESPACE=ns
ORCA_PODS_WORKSPACE_IMAGE=img
ORCA_PODS_WORKSPACE_SA=ws
ORCA_PODS_RECIPES_CM=rc
ORCA_PODS_MANAGED_SETTINGS_CM=ms
ORCA_PODS_WS_CPU=1
ORCA_PODS_WS_MEMORY=1Gi
ORCA_PODS_WS_MEMORY_LIMIT=2Gi
# Lista fija de la instancia (la misma que k8s-orca-pocharlies, tests/test_render.py).
ORCA_PODS_FIXED_LITELLM_SECRETS="dgx-messages=orca-ws-litellm-messages skirmshop-mails=orca-ws-litellm-soporte-skirmshop"
ORCA_PODS_FIXED_TURNO_SECRETS="skirmshop-mails=orca-atlantic-turno"
ORCA_PODS_FACHADA_URL=http://f:1
ORCA_PODS_REPO_OWNER=pocharlies-org
# Secrets de la instancia (los de env.sh no se comprueban: un proyecto sin Secrets propios los hereda).
ORCA_PODS_GIT_SECRET=orca-atlantic-pods-git
ORCA_PODS_LITELLM_SECRET=orca-atlantic-litellm
E
touch "$T/kubeconfig"
export ORCA_PODS_KUBECONFIG="$T/kubeconfig" ORCA_PODS_ENV="$T/env.sh" ORCA_PODS_STATE_FILE="$T/state.json"
U_ORCA=https://github.com/pocharlies-org/orca-pods.git
U_DGX=https://github.com/pocharlies-org/dgx-messages.git
U_MAILS=https://github.com/pocharlies-org/skirmshop-mails.git
U_OM=https://github.com/calesthio/OpenMontage.git
bad=0
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1: esperaba «$3», salió «$2»"; bad=$((bad+1)); fi; }

# prueba <acepta|rechaza> <estado> [repoUrl] [env.sh]: pod_manifest con ese state file.
prueba() {
  printf '%s' "$2" > "$T/state.json"
  local out rc
  out="$( ( . "$R/k8s-lib.sh"; exec 1>&3; pod_manifest n1 "${3:-$U_ORCA}" main 6767 ws://x ) 2>"$T/err" )" && rc=acepta || rc=rechaza
  printf '%s' "$out" > "$T/out"
  check "$1" "$rc" "$4"
}
manifiesto() { printf '%s' "$1" | grep -c -- "$2"; }
estado_ok() { # repo gitSecret gitWriteSecret gitWriteRepo [extra]
  printf '{"repoUrl":"%s","gitSecret":"%s","gitWriteSecret":"%s","gitWriteRepo":"%s"%s}' "$1" "$2" "$3" "$4" "${5:-}"
}

# Aciertos: cada proyecto de proyectos.json con sus Secrets correctos.
prueba "orca-pods: sus tres Secrets de git" "$(estado_ok "$U_ORCA" orca-ws-git-orca-pods orca-ws-gitw-orca-pods pocharlies-org/orca-pods)" \
  "$U_ORCA" acepta
check "orca-pods: el manifiesto monta los tres de su repo" \
  "$(manifiesto "$(cat "$T/out")" 'secretName: orca-ws-git-orca-pods')$(manifiesto "$(cat "$T/out")" 'secretName: orca-ws-gitw-orca-pods')$(manifiesto "$(cat "$T/out")" 'value: "pocharlies-org/orca-pods"')" 111
check "managed-settings va montado como fichero por subPath y en solo lectura" \
  "$(awk '/mountPath: \/etc\/claude-code\/managed-settings.json$/{f=1} f&&/subPath: managed-settings.json$/{s=1} f&&/readOnly: true$/{r=1; exit} END{print s+r}' "$T/out")" 2
check "managed-settings no monta el directorio /etc/claude-code" \
  "$(awk '/mountPath: \/etc\/claude-code$/{n++} END{print n+0}' "$T/out")" 0
# DGX-2449: el único token del pod es el que lee la tabla de modelos; el automount sigue apagado.
check "la tabla de modelos: token de una hora en solo lectura, sin automount" \
  "$(awk '/mountPath: \/var\/run\/orca-pods\/modelos/{getline; print; exit}' "$T/out" | grep -c 'readOnly: true')$(manifiesto "$(cat "$T/out")" 'serviceAccountToken: {path: token, expirationSeconds: 3600}')$(manifiesto "$(cat "$T/out")" 'automountServiceAccountToken: false')" 111
prueba "dgx-messages: su litellmSecret de la lista fija" \
  "$(estado_ok "$U_DGX" orca-ws-git-dgx-messages orca-ws-gitw-dgx-messages pocharlies-org/dgx-messages ',"litellmSecret":"orca-ws-litellm-messages"')" \
  "$U_DGX" acepta
check "dgx-messages: el manifiesto lleva su litellmSecret" "$(manifiesto "$(cat "$T/out")" 'name: orca-ws-litellm-messages')" 2
prueba "skirmshop-mails: sus litellmSecret y turnoSecret de la lista fija" \
  "$(estado_ok "$U_MAILS" orca-ws-git-skirmshop-mails orca-ws-gitw-skirmshop-mails pocharlies-org/skirmshop-mails ',"litellmSecret":"orca-ws-litellm-soporte-skirmshop","turnoSecret":"orca-atlantic-turno"')" \
  "$U_MAILS" acepta
check "skirmshop-mails: el manifiesto lleva litellm y turno" \
  "$(manifiesto "$(cat "$T/out")" 'name: orca-ws-litellm-soporte-skirmshop')$(manifiesto "$(cat "$T/out")" 'secretName: orca-atlantic-turno')" 21

# Sin Secrets propios: OpenMontage (otra org) y sinRepo siguen abriendo con los de la instancia.
prueba "OpenMontage: sin Secrets propios abre" "{\"repoUrl\":\"$U_OM\",\"repoRef\":\"main\"}" "$U_OM" acepta
check "OpenMontage: hereda los de la instancia" "$(manifiesto "$(cat "$T/out")" 'secretName: orca-atlantic-pods-git')" 1
prueba "sinRepo: abre" '{"sinRepo":true}' "" acepta
prueba "sinRepo con gitSecret: rechazado" '{"sinRepo":true,"gitSecret":"orca-ws-git-x"}' "" rechaza

# Rechazos: cada campo por separado.
prueba "gitSecret de otro repo" \
  "$(estado_ok "$U_ORCA" orca-ws-git-dgx-messages orca-ws-gitw-orca-pods pocharlies-org/orca-pods)" "$U_ORCA" rechaza
check "gitSecret de otro repo: die con el motivo" "$(grep -c 'gitSecret de pocharlies-org/orca-pods no es orca-ws-git-orca-pods' "$T/err")" 1
prueba "gitSecret sin el prefijo orca-ws-git-" \
  "$(estado_ok "$U_ORCA" git-orca-pods orca-ws-gitw-orca-pods pocharlies-org/orca-pods)" "$U_ORCA" rechaza
prueba "gitWriteRepo de otro repo" \
  "$(estado_ok "$U_ORCA" orca-ws-git-orca-pods orca-ws-gitw-dgx-messages pocharlies-org/dgx-messages)" "$U_ORCA" rechaza
check "gitWriteRepo de otro repo: die con el motivo" "$(grep -c 'gitWriteRepo no es el repo de repoUrl' "$T/err")" 1
prueba "gitWriteSecret que no es el de su repo" \
  "$(estado_ok "$U_ORCA" orca-ws-git-orca-pods orca-ws-gitw-dgx-messages pocharlies-org/orca-pods)" "$U_ORCA" rechaza
prueba "gitWriteSecret sin gitWriteRepo (hereda el de la instancia)" \
  "{\"repoUrl\":\"$U_ORCA\",\"gitWriteSecret\":\"orca-ws-gitw-orca-pods\"}" "$U_ORCA" rechaza
prueba "litellmSecret fuera de la lista fija" \
  "$(estado_ok "$U_ORCA" orca-ws-git-orca-pods orca-ws-gitw-orca-pods pocharlies-org/orca-pods ',"litellmSecret":"orca-ws-litellm-messages"')" \
  "$U_ORCA" rechaza
check "litellmSecret fuera de lista: die con el motivo" "$(grep -c 'litellmSecret no permitido para orca-pods' "$T/err")" 1
prueba "litellmSecret de otro proyecto (dgx en skirmshop-mails)" \
  "$(estado_ok "$U_MAILS" orca-ws-git-skirmshop-mails orca-ws-gitw-skirmshop-mails pocharlies-org/skirmshop-mails ',"litellmSecret":"orca-ws-litellm-messages"')" \
  "$U_MAILS" rechaza
prueba "turnoSecret fuera de la lista fija" \
  "$(estado_ok "$U_ORCA" orca-ws-git-orca-pods orca-ws-gitw-orca-pods pocharlies-org/orca-pods ',"turnoSecret":"orca-atlantic-turno"')" \
  "$U_ORCA" rechaza
check "turnoSecret fuera de lista: die con el motivo" "$(grep -c 'turnoSecret no permitido para orca-pods' "$T/err")" 1
prueba "turnoSecret de otro proyecto (mails en dgx-messages)" \
  "$(estado_ok "$U_DGX" orca-ws-git-dgx-messages orca-ws-gitw-dgx-messages pocharlies-org/dgx-messages ',"turnoSecret":"orca-atlantic-turno"')" \
  "$U_DGX" rechaza
prueba "repoUrl sin <owner>/<repo> con gitSecret declarado" \
  '{"gitSecret":"orca-ws-git-x"}' "x" rechaza
prueba "otro servidor (evil.example) con el nombre del repo correcto" \
  '{"repoUrl":"https://evil.example/pocharlies-org/dgx-messages.git","gitSecret":"orca-ws-git-dgx-messages","gitWriteSecret":"orca-ws-gitw-dgx-messages","gitWriteRepo":"pocharlies-org/dgx-messages"}' \
  "https://evil.example/pocharlies-org/dgx-messages.git" rechaza
check "otro servidor: die con el motivo" "$(grep -c 'repoUrl tiene que ser https://github.com' "$T/err")" 1
prueba "otro servidor con su propio dueño/repo (el bypass antiguo)" \
  '{"repoUrl":"https://evil.example/x/dgx-messages.git","gitSecret":"orca-ws-git-dgx-messages","gitWriteRepo":"x/dgx-messages"}' \
  "https://evil.example/x/dgx-messages.git" rechaza
prueba "http://github.com (no https)" \
  '{"repoUrl":"http://github.com/pocharlies-org/dgx-messages.git","gitSecret":"orca-ws-git-dgx-messages"}' \
  "http://github.com/pocharlies-org/dgx-messages.git" rechaza
prueba "otro dueño en github.com" \
  '{"repoUrl":"https://github.com/otra-org/dgx-messages.git","gitSecret":"orca-ws-git-dgx-messages","gitWriteSecret":"orca-ws-gitw-dgx-messages","gitWriteRepo":"otra-org/dgx-messages","litellmSecret":"orca-ws-litellm-messages"}' \
  "https://github.com/otra-org/dgx-messages.git" rechaza
check "otro dueño: die con el motivo" "$(grep -c 'dueño de repoUrl no es el de la instancia' "$T/err")" 1

# gitWriteSecret heredado de la instancia: si el proyecto declara gitSecret, la escritura efectiva de
# env.sh también tiene que ser la de su repo (en producción no hay escritura por defecto).
estado_ok "$U_DGX" orca-ws-git-dgx-messages "" "" >/dev/null
cat > "$T/estado-solo-git.json" <<'J'
{"repoUrl":"https://github.com/pocharlies-org/dgx-messages.git","gitSecret":"orca-ws-git-dgx-messages"}
J
prueba "gitSecret sin gitWriteSecret y sin escritura en la instancia: pasa" "$(cat "$T/estado-solo-git.json")" "$U_DGX" acepta
cp "$T/env.sh" "$T/env-con-write.sh"
cat >> "$T/env-con-write.sh" <<'E'
ORCA_PODS_GIT_WRITE_SECRET=orca-pods-test-git-write
ORCA_PODS_GIT_WRITE_REPO=pocharlies-org/orca-pods
E
printf '%s' "$(cat "$T/estado-solo-git.json")" > "$T/state.json"
( export ORCA_PODS_ENV="$T/env-con-write.sh"; . "$R/k8s-lib.sh"; pod_manifest n1 "$U_DGX" main 6767 ws://x >/dev/null ) 2>"$T/err" \
  && r=acepta || r=rechaza
check "gitSecret sin gitWriteSecret hereda la escritura de otro repo: rechazado" "$r" rechaza
check "escritura heredada de otro repo: die con el motivo" "$(grep -c 'gitWriteRepo no es el repo de repoUrl' "$T/err")" 1
printf '%s' '{"repoUrl":"https://github.com/pocharlies-org/orca-pods.git","gitSecret":"orca-ws-git-orca-pods"}' > "$T/state.json"
( export ORCA_PODS_ENV="$T/env-con-write.sh"; . "$R/k8s-lib.sh"; pod_manifest n1 "$U_ORCA" main 6767 ws://x >/dev/null ) 2>"$T/err" \
  && r=acepta || r=rechaza
check "escritura heredada con repo correcto pero sin el nombre orca-ws-gitw-<repo>: rechazado" "$r" rechaza

# Dueño de la instancia vacío: no se pueden validar Secrets declarados.
cp "$T/env.sh" "$T/env-sin-owner.sh"
sed -i 's/^ORCA_PODS_REPO_OWNER=.*/ORCA_PODS_REPO_OWNER=""/' "$T/env-sin-owner.sh"
printf '%s' "$(estado_ok "$U_ORCA" orca-ws-git-orca-pods orca-ws-gitw-orca-pods pocharlies-org/orca-pods)" > "$T/state.json"
( export ORCA_PODS_ENV="$T/env-sin-owner.sh"; . "$R/k8s-lib.sh"; pod_manifest n1 "$U_ORCA" main 6767 ws://x >/dev/null ) 2>"$T/err" \
  && r=acepta || r=rechaza
check "workspace.repoOwner vacío con Secrets declarados: rechazado" "$r" rechaza

# La lista fija viene de los values de la instancia (env.sh), no está escrita en la receta.
sed '/ORCA_PODS_FIXED_/d' "$T/env.sh" > "$T/env-sin-fijos.sh"
echo 'ORCA_PODS_FIXED_LITELLM_SECRETS=""' >> "$T/env-sin-fijos.sh"
echo 'ORCA_PODS_FIXED_TURNO_SECRETS=""' >> "$T/env-sin-fijos.sh"
estado_ok "$U_DGX" orca-ws-git-dgx-messages orca-ws-gitw-dgx-messages pocharlies-org/dgx-messages ',"litellmSecret":"orca-ws-litellm-messages"' > "$T/state.json"
( export ORCA_PODS_ENV="$T/env-sin-fijos.sh"; . "$R/k8s-lib.sh"; pod_manifest n1 "$U_DGX" main 6767 ws://x >/dev/null ) 2>"$T/err" \
  && r=acepta || r=rechaza
check "sin lista fija en la instancia: dgx-messages la necesita" "$r" rechaza

# La creacion corta antes de crear pod ni PVC: k8s-create.sh no llama a kubectl si la guarda falla.
mkdir -p "$T/proj/scripts/orca-vm" "$T/bin"
cat > "$T/bin/kubectl" <<'K'
#!/bin/sh
echo "kubectl $*" >> "$FAKE_LOG"
K
chmod +x "$T/bin/kubectl"
estado_ok "$U_ORCA" orca-ws-git-dgx-messages orca-ws-gitw-orca-pods pocharlies-org/orca-pods > "$T/proj/scripts/orca-vm/k8s-state.json"
: > "$T/fake.log"
( cd "$T/proj" && PATH="$T/bin:$PATH" FAKE_LOG="$T/fake.log" ORCA_PODS_STATE_FILE=scripts/orca-vm/k8s-state.json ORCA_VM_INSTANCE_ID=infra-1868-mal \
    bash "$R/k8s-create.sh" >/dev/null 2>"$T/err" ) && r=acepta || r=rechaza
check "k8s-create.sh con gitSecret ajeno: rechazado" "$r" rechaza
check "k8s-create.sh con gitSecret ajeno: sin kubectl (ni pod ni PVC ni Service)" "$(wc -l < "$T/fake.log")" 0

echo "failures: $bad"
exit $((bad > 0))
