#!/usr/bin/env bash
# Receta de entorno de Orca (suspend): borra el pod y deja el Service. El PVC de clúster se queda; el local se
# copia a S3 y se borra, salvo que Orca lo duerma por inactividad (`idle`) en un nodo que no es un Mac.
# Lee el payload de ciclo de vida de Orca por stdin.
set -euo pipefail
# shellcheck source=k8s-lib.sh
. "$(dirname "$0")/k8s-lib.sh"

payload="$(cat)"
name="$(printf '%s' "$payload" | jq -r '.recipeResult?.userData?.resourceId // empty' 2>/dev/null || true)"
[ -n "$name" ] || name="$(instance_name)"
dormido="$(printf '%s' "$payload" | jq -r '.idle // false' 2>/dev/null || echo false)"
# INFRA-1872: la espera de una PR abierta (esperar-puerta --demonio) no la ve Orca, y si el pod se va nadie despierta
# al ticket. Sin poder comprobarlo tampoco se suspende; un pod que ya no existe no tiene nada que esperar.
pod="$(kubectl -n "$NS" get pod "$name" -o name --ignore-not-found)" \
  || die "no se pudo comprobar si $name existe: no se suspende"
if [ -n "$pod" ]; then
  espera="$(kubectl -n "$NS" exec "$name" -c orca -- sh -c 'for f in /proc/[0-9]*/cmdline; do tr "\0" " " <"$f" 2>/dev/null; echo; done | grep -c "[e]sperar-puerta.*--demonio" || true')" \
    || die "no se pudo comprobar si $name espera una PR: no se suspende"
  [ "$espera" = 0 ] || die "$name tiene una espera de PR en marcha (esperar-puerta): no se suspende"
fi

# INFRA-1884: si falla con el pod ya borrado, Orca tiene que saberlo para darlo por dormido (lo reconoce por el texto).
trap '[ $? = 0 ] || { p="$(kubectl -n "$NS" get pod "$name" -o name --ignore-not-found)" && [ -z "$p" ] && echo "suspend: el pod $name ya no está y su copia quedó pendiente" >&2; }' EXIT

echo "suspend: pod $name en $NS" >&2
kubectl -n "$NS" delete pod "$name" --ignore-not-found --wait=true
# INFRA-1794, INFRA-1903: el de un nodo local ya está en S3 salvo lo último, si el sidecar no llegó a subirlo: se sube
# esa diferencia, se comprueba la copia y se libera el disco.
copiar_y_liberar "$name" "$dormido"
