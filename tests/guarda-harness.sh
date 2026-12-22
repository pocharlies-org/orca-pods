#!/usr/bin/env bash
# INFRA-1868: la guarda del harness queda fijada por despliegue en los values de la instancia: ref
# inmutable (SHA de commit o etiqueta, no main), marketplace atado a la misma ref y autoUpdate sin
# true; la lista fija de Secrets por repo llega renderizada a env.sh. Sin clúster: solo helm.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CHART="$HERE/../chart/orca-pods"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
helm lint "$CHART" -f "$CHART/values-test.yaml" >/dev/null 2>"$T/err" || { cat "$T/err"; exit 1; }
helm template orca-pods-test "$CHART" -f "$CHART/values-test.yaml" -s templates/configmaps.yaml > "$T/cm.yaml" 2>"$T/err" \
  || { cat "$T/err"; exit 1; }
python3 - "$T/cm.yaml" <<'PY' || exit 1
import json, re, sys
doc = open(sys.argv[1]).read()
ms_line = next(l for l in doc.splitlines() if l.startswith("  managed-settings.json:"))
ms = json.loads(json.loads(ms_line.split(":", 1)[1].strip()))
env = next(l for l in doc.splitlines() if l.startswith("    ORCA_PODS_HARNESS_SETUP_REF="))
ref = env.split("=", 1)[1].strip().strip('"')
assert re.fullmatch(r"[0-9a-f]{40}", ref), f"HARNESS_SETUP_REF no es un SHA inmutable: {ref!r}"
mp = ms["extraKnownMarketplaces"]["charlies-harness"]
assert mp["source"].get("ref") == ref, f"el marketplace no está atado a la ref del alta: {mp}"
assert mp.get("autoUpdate") is not True, f"autoUpdate sigue activo: {mp}"
assert 'ORCA_PODS_FIXED_LITELLM_SECRETS="dgx-messages=orca-ws-litellm-messages skirmshop-mails=orca-ws-litellm-soporte-skirmshop"' in doc
assert 'ORCA_PODS_FIXED_TURNO_SECRETS="skirmshop-mails=orca-atlantic-turno"' in doc
assert 'ORCA_PODS_REPO_OWNER="pocharlies-org"' in doc
assert 'ORCA_PODS_HARNESS_SETUP_REF="' + ref + '"' in doc
print("PASS  values-test: harness fijado (ref, marketplace, autoUpdate) y lista fija en env.sh")
PY
echo "failures: 0"
