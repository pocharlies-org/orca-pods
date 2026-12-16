#!/usr/bin/env bash
# Alta del harness (harness.setup): clona su repo y ejecuta su script, que instala los plugins en el
# ~/.claude del home si faltan y, si ya están, solo los actualiza. Idempotente. Lo llaman in-pod-setup.sh
# (workspaces, en cada arranque) y el init harness-alta del daemon. La credencial de git llega por el
# helper del env del pod (git-credencial.sh).
set -euo pipefail
[ -n "${HARNESS_SETUP_REPO:-}" ] || exit 0
export GIT_TERMINAL_PROMPT=0
src="$(mktemp -d)"
trap 'rm -rf "$src"' EXIT
git clone --quiet --depth 1 --branch "${HARNESS_SETUP_REF:-main}" "$HARNESS_SETUP_REPO" "$src"
CLAUDE_CODE_PLUGIN_PREFER_HTTPS=1 sh "$src/${HARNESS_SETUP_SCRIPT:-alta.sh}"
