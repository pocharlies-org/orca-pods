#!/usr/bin/env bash
# Receta de entorno de Orca (suspend): borra el pod y deja el PVC y el Service (el estado es el PVC; el
# de un Mac se copia a S3 y se borra).
# Lee el payload de ciclo de vida de Orca por stdin.
set -euo pipefail
# shellcheck source=k8s-lib.sh
. "$(dirname "$0")/k8s-lib.sh"

payload="$(cat)"
name="$(printf '%s' "$payload" | jq -r '.recipeResult?.userData?.resourceId // empty' 2>/dev/null || true)"
[ -n "$name" ] || name="$(instance_name)"
echo "suspend: pod $name en $NS" >&2
kubectl -n "$NS" delete pod "$name" --ignore-not-found --wait=true
# INFRA-1794: un workspace de Mac se copia a S3 y libera el disco del Mac (opción 2 de Dani).
copiar_y_liberar "$name"
