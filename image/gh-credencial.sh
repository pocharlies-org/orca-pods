#!/usr/bin/env bash
# Envoltorio de gh del pod de workspace (INFRA-1867): la imagen lo instala en /usr/local/bin/gh y deja
# el binario real en gh.real de la misma carpeta. Lee el token del fichero del Secret montado en cada
# uso (nunca en env general del pod, argv, .git/config ni PVC) y se lo pasa solo al proceso hijo de gh.
# Por defecto usa el token de lectura (GIT_TOKEN_FILE: auth status, pr checks, pr view, company-aprobar
# estado); para crear o marcar lista la PR, el de escritura (GIT_WRITE_TOKEN_FILE), que no lee checks.
# INFRA-1916: también el de escritura para poner un status (la firma de company-aprobar) en el repo del
# pod, y solo con la forma exacta `gh api repos/$GIT_WRITE_REPO/statuses/<sha> …`.
set -euo pipefail
real="$(cd "$(dirname "$0")" && pwd)/gh.real"
cmd="" sub="" skip=0
for a in "$@"; do
  if [ "$skip" = 1 ]; then skip=0; continue; fi
  case "$a" in
    -R|--repo|--hostname|-H) skip=1 ;;
    -*) ;;
    *) if [ -z "$cmd" ]; then cmd="$a"; elif [ -z "$sub" ]; then sub="$a"; fi ;;
  esac
done
lectura="${GIT_TOKEN_FILE:-}"
escritura="${GIT_WRITE_TOKEN_FILE:-}"
sha="${2:-}"; sha="${sha##*/}"
if [ "$cmd $sub" = "pr create" ] || [ "$cmd $sub" = "pr ready" ] || {
  [ "${1:-}" = api ] && [ -n "${GIT_WRITE_REPO:-}" ] && [[ "$sha" =~ ^[0-9a-fA-F]{40}$ ]] &&
    [ "${2:-}" = "repos/$GIT_WRITE_REPO/statuses/$sha" ]
}; then
  t="$escritura"
  otro="$lectura"
else
  t="$lectura"
  otro="$escritura"
fi
[ -n "$t" ] && [ -r "$t" ] && [ -s "$t" ] || t="$otro"
[ -n "$t" ] && [ -r "$t" ] && [ -s "$t" ] || { echo "orca-pods: gh sin token (GIT_TOKEN_FILE/GIT_WRITE_TOKEN_FILE)" >&2; exit 1; }
GH_TOKEN="$(cat "$t")" exec "$real" "$@"
