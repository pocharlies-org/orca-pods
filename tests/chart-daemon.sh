#!/usr/bin/env bash
# INFRA-1776 (P1): extensiones del daemon. Con los valores por defecto no aparece ninguna; con ellas, cada
# una llega a su sitio (homePath a ESTADO_HOME, al montaje y al dir de Litestream; claves ssh; alta del
# harness; extra*; env.sh). Sin clúster: solo `helm template`.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CHART="$HERE/../chart/orca-pods"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
bad=0
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1: esperaba «$3», salió «$2»"; bad=$((bad+1)); fi; }

cat > "$T/base.yaml" <<'V'
image:
  daemon: {repository: "registry.example.com/orca@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}
  workspace: {repository: "registry.example.com/orca-workspace@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}
  litestream: {repository: "registry.example.com/litestream@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"}
  kubectl: {downloadUrl: "https://dl.k8s.io/release/v1.35.0/bin/linux/amd64/kubectl"}
daemon:
  state:
    mode: s3
    s3: {secretName: s3, bucket: b, endpoint: s3.example.com, region: r, maxBytes: 1000, putTimeout: 60}
harness:
  setup: {repoUrl: "https://example.com/harness.git"}
V
cat > "$T/ext.yaml" <<'V'
git: {secretName: git}
daemon:
  homePath: /home/otro
  sshSecret: {name: claves-ssh}
  harnessSetup: true
  envSh: {ORCA_ACTIVADOR_URL: "http://activador:8080"}
  podAnnotations: {ejemplo.com/clave: v1}
  shareProcessNamespace: true
  extraVolumes: [{name: extra-v, emptyDir: {}}]
  extraVolumeMounts: [{name: extra-v, mountPath: /extra}]
  extraInitContainers: [{name: extra-init, image: busybox}]
  extraContainers: [{name: extra-sidecar, image: busybox}]
V
# El pod del daemon (daemon.yaml) aparte: los ConfigMaps de la receta citan /home/orca en sus scripts.
r() { helm template t "$CHART" "$@" > "$T/r.out" 2>"$T/err" || { cat "$T/err"; exit 1; }; cat "$T/r.out"; }
r -f "$T/base.yaml" -s templates/daemon.yaml > "$T/def.out"
r -f "$T/base.yaml" -f "$T/ext.yaml" -s templates/daemon.yaml > "$T/ext.out"
r -f "$T/base.yaml" -f "$T/ext.yaml" -s templates/configmaps.yaml > "$T/ext-cm.out"
n() { grep -cE "$1" "$2"; }

# Por defecto: nada nuevo.
check "por defecto: sin ESTADO_HOME (manda el home de la imagen)" "$(n 'name: ESTADO_HOME' "$T/def.out")" 0
check "por defecto: home en /home/orca (montajes del daemon)" "$(n 'mountPath: /home/orca$|mountPath: /home/orca}' "$T/def.out")" 4
check "por defecto: sin ssh-claves ni harness-alta" "$(n 'name: (ssh-claves|harness-alta)$' "$T/def.out")" 0
check "por defecto: sin shareProcessNamespace" "$(n 'shareProcessNamespace' "$T/def.out")" 0

# Con las extensiones.
check "homePath: ESTADO_HOME en los tres contenedores del estado" "$(n 'value: "/home/otro"' "$T/ext.out")" 4
check "homePath: home montado en /home/otro (3 de estado + orca + alta)" "$(n 'mountPath: /home/otro$|mountPath: /home/otro}' "$T/ext.out")" 5
check "homePath: dir de Litestream" "$(n '^ +- dir: /home/otro$' "$T/ext-cm.out")" 1
check "homePath: restauración de bases en el home nuevo" "$(n '/home/otro/.orca-pods-estado/dbs.txt' "$T/ext.out")" 1
check "sshSecret: init ssh-claves y su Secret" "$(n 'name: ssh-claves$|secretName: claves-ssh$' "$T/ext.out")" 2
check "sshSecret: ~/.ssh de passwd montado en solo lectura en orca" "$(awk '/- name: orca$/{o=1} o&&/name: ssh$/{getline; if ($0 ~ /mountPath: \/home\/orca\/.ssh/) print "si"; exit}' "$T/ext.out")" si
check "harnessSetup: init harness-alta con el repo del harness" "$(n 'name: harness-alta$|https://example.com/harness.git' "$T/ext.out")" 2
check "harnessSetup: token de git montado en el alta" "$(n 'secretName: git$' "$T/ext.out")" 1
check "envSh: línea en env.sh" "$(n 'ORCA_ACTIVADOR_URL="http://activador:8080"' "$T/ext-cm.out")" 1
check "podAnnotations" "$(n 'ejemplo.com/clave: v1' "$T/ext.out")" 1
check "shareProcessNamespace" "$(n 'shareProcessNamespace: true' "$T/ext.out")" 1
check "extraVolumes/extraVolumeMounts" "$(n 'name: extra-v$|mountPath: /extra$' "$T/ext.out")" 3
check "extraInitContainers/extraContainers" "$(n 'name: extra-(init|sidecar)$' "$T/ext.out")" 2
helm lint "$CHART" -f "$T/base.yaml" -f "$T/ext.yaml" >/dev/null 2>&1; check "helm lint con las extensiones" "$?" 0

echo "failures: $bad"
exit $((bad > 0))
