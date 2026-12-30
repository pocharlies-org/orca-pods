#!/usr/bin/env bash
# INFRA-1868: harness-alta.sh hace checkout de la ref exacta (SHA de commit o etiqueta, no solo rama)
# y registra el marketplace en esa misma ref. Sin red: un repo git local y un alta.sh de mentira.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../chart/orca-pods/files/recipes/harness-alta.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
bad=0
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1: esperaba «$3», salió «$2»"; bad=$((bad+1)); fi; }

git init -q -b main "$T/origen"
cat > "$T/origen/alta.sh" <<'A'
#!/bin/sh
printf '%s %s\n' "$(git -C "$(dirname "$0")" rev-parse HEAD)" "${CHARLIES_HARNESS_SOURCE:-}" > "$HARNESS_TEST_OUT"
git -C "$(dirname "$0")" rev-parse --is-shallow-repository > "$HARNESS_TEST_OUT.shallow"
A
git -C "$T/origen" add alta.sh
git -C "$T/origen" -c user.name=t -c user.email=t@t commit -q -m c1
c1="$(git -C "$T/origen" rev-parse HEAD)"
git -C "$T/origen" tag v1
git -C "$T/origen" -c user.name=t -c user.email=t@t commit -q --allow-empty -m c2
c2="$(git -C "$T/origen" rev-parse HEAD)"

alta() {
  : > "$T/out"
  HARNESS_TEST_OUT="$T/out" HARNESS_MANAGED_SETTINGS="$T/no-settings.json" \
    HARNESS_SETUP_REPO="file://$T/origen" HARNESS_SETUP_REF="$1" bash "$SCRIPT" || return 1
  cat "$T/out"
}
check "SHA de commit: checkout de ese commit" "$(alta "$c1")" "$c1 file://$T/origen#$c1"
check "etiqueta: checkout del commit de la etiqueta" "$(alta v1)" "$c1 file://$T/origen#v1"
check "rama main: checkout de la punta" "$(alta main)" "$c2 file://$T/origen#main"
check "ref inexistente: falla" "$(alta no-existe >/dev/null 2>&1 && echo acepta || echo falla)" falla
# URL de github: el marketplace recibe la forma corta owner/repo#ref que casa con managed-settings.
git -C "$T/origen" config uploadpack.allowReachableSHA1InWant true
: > "$T/out"
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$T/origen.insteadOf" \
  GIT_CONFIG_VALUE_0="https://github.com/pocharlies-org/charlies-harness.git" \
  HARNESS_TEST_OUT="$T/out" HARNESS_MANAGED_SETTINGS="$T/no-settings.json" \
  HARNESS_SETUP_REPO="https://github.com/pocharlies-org/charlies-harness.git" \
  HARNESS_SETUP_REF="$c1" bash "$SCRIPT" || true
src="$(cat "$T/out" | cut -d' ' -f2-)"
check "URL github: fuente corta owner/repo#ref" "$(cat "$T/out")" "$c1 pocharlies-org/charlies-harness#$c1"
check "fetch superficial: el clon es shallow" "$(cat "$T/out.shallow")" true
# La fuente que recibe alta.sh coincide con repo y ref del managed-settings renderizado de values-test.
ms_cm="$(helm template orca-pods-test "$HERE/../chart/orca-pods" -f "$HERE/../chart/orca-pods/values-test.yaml" -s templates/configmaps.yaml)"
ms="$(printf '%s' "$ms_cm" | python3 -c 'import json,sys; d=sys.stdin.read(); l=next(x for x in d.splitlines() if x.startswith("  managed-settings.json:")); m=json.loads(json.loads(l.split(":",1)[1].strip())); s=m["extraKnownMarketplaces"]["charlies-harness"]["source"]; print(s["repo"]+"#"+s["ref"])')"
mkdir -p "$T/bin"
cat > "$T/bin/git" <<EOF
#!/bin/sh
if [ "\$1" = -C ] && [ "\$3" = fetch ]; then exec "$(command -v git)" "\$1" "\$2" fetch -q --depth 1 origin "$c1"; fi
exec "$(command -v git)" "\$@"
EOF
chmod +x "$T/bin/git"
: > "$T/out"
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$T/origen.insteadOf" \
  GIT_CONFIG_VALUE_0="https://github.com/pocharlies-org/charlies-harness.git" \
  PATH="$T/bin:$PATH" HARNESS_TEST_OUT="$T/out" HARNESS_MANAGED_SETTINGS="$T/no-settings.json" \
  HARNESS_SETUP_REPO="https://github.com/pocharlies-org/charlies-harness.git" \
  HARNESS_SETUP_REF="${ms#*#}" bash "$SCRIPT" || true
check "fuente github = repo#ref del managed-settings" "$(cat "$T/out")" "$c1 $ms"
check "sin HARNESS_SETUP_REPO: no hace nada" \
  "$(env -u HARNESS_SETUP_REPO bash "$SCRIPT" >/dev/null 2>&1; echo $?)" 0
# INFRA-1883: si managed-settings declara el marketplace de este repo con ref, esa es la ref del
# alta (checkout y marketplace), aunque HARNESS_SETUP_REF traiga la vieja.
cat > "$T/managed-settings.json" <<EOF
{"extraKnownMarketplaces":{"charlies-harness":{"source":{"source":"github","repo":"pocharlies-org/charlies-harness","ref":"$c2"},"autoUpdate":false}}}
EOF
: > "$T/out"
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$T/origen.insteadOf" \
  GIT_CONFIG_VALUE_0="https://github.com/pocharlies-org/charlies-harness.git" \
  HARNESS_TEST_OUT="$T/out" HARNESS_MANAGED_SETTINGS="$T/managed-settings.json" \
  HARNESS_SETUP_REPO="https://github.com/pocharlies-org/charlies-harness.git" \
  HARNESS_SETUP_REF="$c1" bash "$SCRIPT" || true
check "managed-settings con ref nueva manda sobre la variable vieja" "$(cat "$T/out")" \
  "$c2 pocharlies-org/charlies-harness#$c2"
# Sin el fichero de managed-settings: HARNESS_SETUP_REF como hasta ahora.
: > "$T/out"
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$T/origen.insteadOf" \
  GIT_CONFIG_VALUE_0="https://github.com/pocharlies-org/charlies-harness.git" \
  HARNESS_TEST_OUT="$T/out" HARNESS_MANAGED_SETTINGS="$T/no-existe.json" \
  HARNESS_SETUP_REPO="https://github.com/pocharlies-org/charlies-harness.git" \
  HARNESS_SETUP_REF="$c1" bash "$SCRIPT" || true
check "sin managed-settings: usa HARNESS_SETUP_REF" "$(cat "$T/out")" \
  "$c1 pocharlies-org/charlies-harness#$c1"
# El fichero existe y no es JSON válido: falla con un mensaje claro.
printf '{roto' > "$T/managed-settings-roto.json"
roto="$(HARNESS_MANAGED_SETTINGS="$T/managed-settings-roto.json" \
  HARNESS_SETUP_REPO="https://github.com/pocharlies-org/charlies-harness.git" \
  HARNESS_SETUP_REF="$c1" bash "$SCRIPT" 2>&1)"; rc=$?
check "managed-settings no es JSON válido: falla" "$rc" 1
check "managed-settings no es JSON válido: mensaje claro" "$(printf '%s' "$roto" | grep -c 'JSON válido')" 1
# INFRA-1913: in-pod-setup.sh hace el alta a la vez que el repo, y Orca solo arranca cuando el alta ha salido bien.
git -C "$T/origen" checkout -q -b lenta
printf '#!/bin/sh\nsleep 1\n: > "$HOME/alta-hecha"\n' > "$T/origen/alta.sh"
git -C "$T/origen" -c user.name=t -c user.email=t@t commit -q -am lenta
mkdir -p "$T/pod-bin"
printf '#!/bin/sh\n[ -e "$HOME/alta-hecha" ] && echo despues > "$HOME/serve" || echo antes > "$HOME/serve"\nexit 1\n' > "$T/pod-bin/orca-ide"
chmod +x "$T/pod-bin/orca-ide"
pod() { # <casa> <ref>: in-pod-setup.sh hasta `orca-ide serve`, que aquí siempre falla
  mkdir -p "$T/$1"
  env -u ORCA_PODS_PANEL_URL HOME="$T/$1" PATH="$T/pod-bin:$PATH" REPO_URL="" REPO_REF=main ORCA_PODS_PORT=1 PAIRING_ADDRESS=x \
    HARNESS_MANAGED_SETTINGS="$T/no-settings.json" HARNESS_SETUP_REPO="file://$T/origen" HARNESS_SETUP_REF="$2" \
    bash "$(dirname "$SCRIPT")/in-pod-setup.sh" >/dev/null 2>&1 && echo sale-bien || echo falla
}
check "alta lenta: Orca espera a que termine" "$(pod bien lenta) $(cat "$T/bien/serve")" "falla despues"
check "alta que falla: el pod no arranca Orca" "$(pod mal no-existe) $([ -e "$T/mal/serve" ] && echo arranca || echo no-arranca)" "falla no-arranca"
# INFRA-1884: con rol, Orca solo arranca si el registro del harness instalado da esa cuenta a ese rol.
rol() { # <casa> <rol> <cuenta> <registro roto: 0|1> [bin del clon]
  local clon="$T/$1/clon" bin="$T/$1/clon/${5:-bin}"
  mkdir -p "$bin" "$T/$1/.claude/plugins"
  printf '{"charlies-harness":{"installLocation":"%s"}}' "$clon" >"$T/$1/.claude/plugins/known_marketplaces.json"
  if [ "$4" = 0 ]; then
    printf 'def cuentas():\n    return {"devops": "maker"}\n' >"$bin/registro_roles.py"
  else
    printf 'raise RuntimeError("roto")\n' >"$bin/registro_roles.py"
  fi
  env -u ORCA_PODS_PANEL_URL HOME="$T/$1" PATH="$T/pod-bin:$PATH" REPO_URL="" REPO_REF=main ORCA_PODS_PORT=1 PAIRING_ADDRESS=x \
    HARNESS_SETUP_REPO= ORCA_PODS_ROL="$2" ORCA_PODS_CUENTA="$3" bash "$(dirname "$SCRIPT")/in-pod-setup.sh" >/dev/null 2>"$T/$1/err"
  printf '%s %s' "$([ -e "$T/$1/serve" ] && echo arranca || echo no-arranca)" "$(sed -n 's/^cuenta Jira: //p' "$T/$1/err")"
}
check "rol con su cuenta: arranca" "$(rol propia devops maker 0)" "arranca "
check "ref anterior a SC-9052, con los programas en el plugin: arranca" "$(rol vieja devops maker 0 plugin/bin)" "arranca "
check "rol con la cuenta de otro: no arranca" "$(rol ajena devops qa 0)" "no-arranca el rol devops usa la cuenta maker, no qa"
check "rol que el registro no conoce: no arranca" "$(rol raro inventado maker 0)" "no-arranca el registro de roles del harness no conoce el rol inventado"
check "registro ilegible: no arranca" "$(rol roto devops maker 1)" "no-arranca no se pudo leer el registro de roles del harness para el rol devops"
echo "failures: $bad"
exit $((bad > 0))
