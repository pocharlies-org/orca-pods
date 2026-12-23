#!/usr/bin/env bash
# Un workspace en su pod por orden, sin la interfaz de Orca (INFRA-1835): la receta del proyecto más el alta
# del environment en el daemon. Se llama por su ruta (la carpeta de recetas no está en el PATH).
#   orca-pod.sh abrir <carpeta-proyecto> [--id ID] [--env CLAVE=VALOR]...
#       stdout: {"environment": "<pod>", "projectRoot": "<ruta en el pod>"}. El mismo ID reutiliza el pod.
#       --env va a .claude/settings.local.json del projectRoot; si no se puede escribir, sale con error.
#   orca-pod.sh nombre <ID>      el environment que daría `abrir` con ese ID, sin tocar nada
#   orca-pod.sh cerrar <environment>
set -euo pipefail
R="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=k8s-lib.sh
. "$R/k8s-lib.sh"
ORCA="${ORCA_CLI_COMMAND:-orca-ide}"

case "${1:-}" in
  abrir)
    dir="${2:?abrir <carpeta-proyecto>}"
    shift 2
    id="" envs=() jira_rol="" jira_cuenta=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --id) id="${2:?--id ID}" ;;
        --env)
          [[ "${2:-}" =~ ^[A-Z_][A-Z0-9_]*= ]] || die "--env CLAVE=VALOR: ${2:-}"
          envs+=("$2")
          # INFRA-1867: el rol y su cuenta Jira (JIRA_CUENTA, la resuelve abrir-sesion con
          # registro_roles.cuentas()) deciden la única credencial Jira del pod.
          if [[ "$2" == JIRA_ROL=* ]]; then jira_rol="${2#JIRA_ROL=}"; fi
          if [[ "$2" == JIRA_CUENTA=* ]]; then jira_cuenta="${2#JIRA_CUENTA=}"; fi
          ;;
        *) die "opción desconocida: $1" ;;
      esac
      shift 2
    done
    cd "$dir"
    [ -f "$STATE_FILE" ] || die "$dir no declara la receta: falta $STATE_FILE"
    [ -n "$id" ] || id="$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
    if [ -z "$jira_rol" ] && [ -n "$jira_cuenta" ]; then
      die "JIRA_CUENTA=$jira_cuenta sin JIRA_ROL: la cuenta Jira va con su rol al abrir el pod"
    fi
    if [ -n "$jira_rol" ] && [ -z "$jira_cuenta" ]; then
      die "el rol $jira_rol llega sin JIRA_CUENTA: abre con el abrir-sesion actualizado de charlies-harness (pasa la cuenta de registro_roles) o cierra el pod con orca-pod.sh cerrar y vuelve a abrirlo"
    fi
    json="$(ORCA_RECIPE_ID=k8s-pod ORCA_VM_INSTANCE_ID="$id" ORCA_PODS_JIRA_ROLE="$jira_rol" ORCA_PODS_JIRA_CUENTA="$jira_cuenta" bash "$R/k8s-create.sh")"
    pod="$(printf '%s' "$json" | jq -er .userData.resourceId)"
    root="$(printf '%s' "$json" | jq -er .projectRoot)"
    # Un environment que ya responde se conserva (puede tener workers); si no, se vuelve a emparejar.
    if ! "$ORCA" status --environment "$pod" --json 2>/dev/null | jq -e '.ok and .result.runtime.reachable' >/dev/null 2>&1; then
      "$ORCA" environment rm --environment "$pod" >/dev/null 2>&1 || true
      "$ORCA" environment add --name "$pod" --pairing-code "$(printf '%s' "$json" | jq -er .pairingCode)" >/dev/null
    fi
    # `serve --project-root` no registra el proyecto: sin esto el selector path:<root> no resuelve.
    # La primera conexión a un pod recién creado puede no contestar (medido en orca-pods-test): se reintenta el fallo.
    # INFRA-1913: las esperas crecen desde 1 s y suman los mismos 25 s en los mismos 6 intentos.
    esperas=(1 2 4 8 10)
    intento=0
    until "$ORCA" repo add --path "$root" --environment "$pod" >/dev/null; do
      [ "$intento" -lt ${#esperas[@]} ] || die "el pod $pod no registra $root"
      sleep "${ORCA_PODS_REINTENTO:-${esperas[$intento]}}"
      intento=$((intento + 1))
    done
    if [ ${#envs[@]} -gt 0 ]; then
      env_json="$(jq -cn '[$ARGS.positional[] | capture("^(?<key>[^=]+)=(?<value>.*)$")] | from_entries' --args "${envs[@]}")"
      kubectl -n "$NS" exec -i "$pod" -c orca -- python3 -I - "$root" "$env_json" <<'PY'
import json, os, subprocess, sys, tempfile
root, env = sys.argv[1], json.loads(sys.argv[2])
rel = ".claude/settings.local.json"
git = lambda *a: subprocess.run(["git", "-C", root, *a], capture_output=True, text=True)
if git("ls-files", "--error-unmatch", "--", rel).returncode == 0:
    sys.exit(f"el repo versiona {rel}: no se pisa")
path = os.path.join(root, rel)
if os.path.islink(os.path.dirname(path)) or os.path.islink(path):
    sys.exit(f"{rel} es un enlace: no se escribe")
os.makedirs(os.path.dirname(path), exist_ok=True)
data = json.load(open(path)) if os.path.exists(path) else {}
data.setdefault("env", {}).update(env)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path))   # 0600, y no sigue un enlace puesto de antemano
with os.fdopen(fd, "w") as out:
    json.dump(data, out, indent=2)
os.replace(tmp, path)
exclude = os.path.join(root, git("rev-parse", "--git-path", "info/exclude").stdout.strip())
os.makedirs(os.path.dirname(exclude), exist_ok=True)
with open(exclude, "a+") as out:
    out.seek(0)
    if rel not in out.read().splitlines():
        out.write(f"\n{rel}\n")
PY
    fi
    jq -cn --arg pod "$pod" --arg root "$root" '{environment: $pod, projectRoot: $root}' >&3
    ;;
  nombre)
    ORCA_RECIPE_ID=k8s-pod ORCA_VM_INSTANCE_ID="${2:?nombre <ID>}" instance_name >&3
    ;;
  cerrar)
    pod="${2:?cerrar <environment>}"
    # Solo los pods que abre este script: `cerrar` nunca toca el daemon ni otro recurso del namespace.
    [[ "$pod" =~ ^orca-k8s-pod-[a-z0-9-]+$ ]] || die "no es un pod de orca-pod.sh: $pod"
    jq -cn --arg pod "$pod" '{recipeResult: {userData: {resourceId: $pod}}}' | bash "$R/k8s-destroy.sh"
    if "$ORCA" environment show --environment "$pod" >/dev/null 2>&1; then
      "$ORCA" environment rm --environment "$pod" >/dev/null
    fi
    ;;
  *) die "uso: orca-pod.sh abrir <carpeta-proyecto> [--id ID] [--env CLAVE=VALOR]... | nombre <ID> | cerrar <environment>" ;;
esac
