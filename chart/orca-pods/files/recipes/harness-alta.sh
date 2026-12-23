#!/usr/bin/env bash
# Alta del harness (harness.setup): clona su repo en la ref fijada y ejecuta su script, que instala los
# plugins en el ~/.claude del home si faltan y, si ya están, solo los actualiza. Idempotente. Lo llama
# in-pod-setup.sh en cada arranque del pod de workspace. La credencial de git llega por el helper del env
# del pod (git-credencial.sh).
# INFRA-1868: la ref puede ser rama, etiqueta o SHA de commit; se hace checkout de esa ref exacta
# (git clone --branch no acepta un SHA) y el marketplace se registra en la misma ref, no en la default.
# INFRA-1883: una sola fuente para la ref. Si el managed-settings.json montado (de solo lectura, lo
# fija GitOps) declara en extraKnownMarketplaces un origen github con el mismo repo que
# HARNESS_SETUP_REPO y una ref, esa manda sobre HARNESS_SETUP_REF (que es una variable fija del pod).
# Si no lo declara o el fichero no existe, se usa HARNESS_SETUP_REF como antes. La ruta solo la
# cambian los tests con HARNESS_MANAGED_SETTINGS.
set -euo pipefail
[ -n "${HARNESS_SETUP_REPO:-}" ] || exit 0
export GIT_TERMINAL_PROMPT=0
ref="${HARNESS_SETUP_REF:-main}"
managed_settings="${HARNESS_MANAGED_SETTINGS:-/etc/claude-code/managed-settings.json}"
if [ -e "$managed_settings" ]; then
  if ! jq -e 'type == "object"' "$managed_settings" >/dev/null 2>&1; then
    echo "harness-alta: $managed_settings existe y no es JSON válido" >&2
    exit 1
  fi
  # Mismo repo que HARNESS_SETUP_REPO, en la forma owner/repo que usa extraKnownMarketplaces.
  case "$HARNESS_SETUP_REPO" in
    https://github.com/*/*)
      repo="${HARNESS_SETUP_REPO#https://github.com/}"
      repo="${repo%.git}"; repo="${repo%/}" ;;
    *://*|/*) repo="" ;;
    */*) repo="${HARNESS_SETUP_REPO%.git}"; repo="${repo%/}" ;;
    *) repo="" ;;
  esac
  if [ -n "$repo" ]; then
    refs="$(jq -r --arg repo "$repo" '
      (.extraKnownMarketplaces? // {})
      | if type == "object" then . else {} end
      | to_entries[]
      | .value | select(type == "object")
      | .source | select(type == "object")
      | select(.source == "github" and .repo == $repo)
      | .ref | select(type == "string" and length > 0)
    ' "$managed_settings")"
    if [ -n "$refs" ]; then
      [ "$(printf '%s\n' "$refs" | sort -u | wc -l | tr -d ' ')" = "1" ] \
        || { echo "harness-alta: $managed_settings declara varias refs para $repo" >&2; exit 1; }
      ref="$refs"
    fi
  fi
fi
src="$(mktemp -d)"
trap 'rm -rf "$src"' EXIT
git init -q "$src"
git -C "$src" remote add origin "$HARNESS_SETUP_REPO"
git -C "$src" fetch -q --depth 1 origin "$ref"
git -C "$src" checkout -q FETCH_HEAD
# managed-settings declara el marketplace con origen github {repo, ref}; claude plugin marketplace add
# solo lo casa con la forma corta owner/repo#ref (una URL se toma como otro origen y la rechaza).
case "$HARNESS_SETUP_REPO" in
  https://github.com/*/*)
    source="${HARNESS_SETUP_REPO#https://github.com/}"
    source="${source%.git}#${ref}" ;;
  *) source="${HARNESS_SETUP_REPO}#${ref}" ;;
esac
CLAUDE_CODE_PLUGIN_PREFER_HTTPS=1 CHARLIES_HARNESS_SOURCE="$source" \
  sh "$src/${HARNESS_SETUP_SCRIPT:-alta.sh}"
