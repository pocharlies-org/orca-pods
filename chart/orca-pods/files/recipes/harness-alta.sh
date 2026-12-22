#!/usr/bin/env bash
# Alta del harness (harness.setup): clona su repo en la ref fijada y ejecuta su script, que instala los
# plugins en el ~/.claude del home si faltan y, si ya están, solo los actualiza. Idempotente. Lo llaman
# in-pod-setup.sh (workspaces, en cada arranque) y el init harness-alta del daemon. La credencial de git
# llega por el helper del env del pod (git-credencial.sh).
# INFRA-1868: la ref puede ser rama, etiqueta o SHA de commit; se hace checkout de esa ref exacta
# (git clone --branch no acepta un SHA) y el marketplace se registra en la misma ref, no en la default.
set -euo pipefail
[ -n "${HARNESS_SETUP_REPO:-}" ] || exit 0
export GIT_TERMINAL_PROMPT=0
ref="${HARNESS_SETUP_REF:-main}"
src="$(mktemp -d)"
trap 'rm -rf "$src"' EXIT
git clone --quiet --no-checkout "$HARNESS_SETUP_REPO" "$src"
git -C "$src" checkout -q "$ref"
CLAUDE_CODE_PLUGIN_PREFER_HTTPS=1 CHARLIES_HARNESS_SOURCE="${HARNESS_SETUP_REPO}#${ref}" \
  sh "$src/${HARNESS_SETUP_SCRIPT:-alta.sh}"
