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
A
git -C "$T/origen" add alta.sh
git -C "$T/origen" -c user.name=t -c user.email=t@t commit -q -m c1
c1="$(git -C "$T/origen" rev-parse HEAD)"
git -C "$T/origen" tag v1
git -C "$T/origen" -c user.name=t -c user.email=t@t commit -q --allow-empty -m c2
c2="$(git -C "$T/origen" rev-parse HEAD)"

alta() {
  : > "$T/out"
  HARNESS_TEST_OUT="$T/out" HARNESS_SETUP_REPO="file://$T/origen" HARNESS_SETUP_REF="$1" bash "$SCRIPT" || return 1
  cat "$T/out"
}
check "SHA de commit: checkout de ese commit" "$(alta "$c1")" "$c1 file://$T/origen#$c1"
check "etiqueta: checkout del commit de la etiqueta" "$(alta v1)" "$c1 file://$T/origen#v1"
check "rama main: checkout de la punta" "$(alta main)" "$c2 file://$T/origen#main"
check "ref inexistente: falla" "$(alta no-existe >/dev/null 2>&1 && echo acepta || echo falla)" falla
check "sin HARNESS_SETUP_REPO: no hace nada" \
  "$(env -u HARNESS_SETUP_REPO bash "$SCRIPT" >/dev/null 2>&1; echo $?)" 0
echo "failures: $bad"
exit $((bad > 0))
