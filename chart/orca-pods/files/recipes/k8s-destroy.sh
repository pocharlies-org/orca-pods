#!/usr/bin/env bash
# Receta de entorno de Orca (destroy): borra el pod, su PVC, su Service y su copia en S3. Sin huérfanos.
# El payload puede no traer recipeResult (create fallido): se busca el recurso por el id de instancia.
set -euo pipefail
# shellcheck source=k8s-lib.sh
. "$(dirname "$0")/k8s-lib.sh"

payload="$(cat)"
name="$(printf '%s' "$payload" | jq -r '.recipeResult?.userData?.resourceId // empty' 2>/dev/null || true)"
if [ -z "$name" ]; then
  [ -n "${ORCA_VM_INSTANCE_ID:-}" ] || die "sin resourceId en el payload y sin ORCA_VM_INSTANCE_ID"
  name="$(instance_name)"
fi
echo "destroy: pod, pvc y svc de $name en $NS" >&2
kubectl -n "$NS" delete pod "$name" --ignore-not-found
kubectl -n "$NS" delete pvc "$name" --ignore-not-found --wait=false
borrar_copia "$name"
# INFRA-1867: el Service (que guarda rol/cuenta) se borra lo último, para no perder la pareja a medias.
kubectl -n "$NS" delete svc "$name" --ignore-not-found
