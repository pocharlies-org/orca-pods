#!/usr/bin/env bash
# INFRA-1776 (P1): extensiones del daemon. Con los valores por defecto no aparece ninguna; con ellas, cada
# una llega a su sitio (homePath a ESTADO_HOME y al montaje; claves ssh; extra*; env.sh).
# Sin clúster: solo `helm template`.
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
externalSecrets: [{name: git, storeName: x, data: [{secretKey: k, remoteRef: {key: i, property: p}}]}]
daemon:
  homePath: /home/otro
  pathPrefix: /opt/lanzadores
  sshSecret: {name: claves-ssh}
  envSh: {ORCA_ACTIVADOR_URL: "http://activador:8080"}
  podAnnotations: {ejemplo.com/clave: v1}
  shareProcessNamespace: true
  terminationGracePeriodSeconds: 90
  affinity: {nodeAffinity: {ejemplo: 1}}
  state: {exclude: [logs, /.netrc], databases: [".config/orca/*.db", ".codex/*.sqlite"]}
  extraVolumes: [{name: extra-v, emptyDir: {}}, {name: extra-s, secret: {secretName: git-otro}}]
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
check "por defecto: home en /home/orca (montajes del daemon)" "$(n 'mountPath: "/home/orca"' "$T/def.out")" 4
check "por defecto: sin HOME en orca (el de la imagen)" "$(n 'name: HOME$' "$T/def.out")" 0
check "por defecto: .ssh fuera de la copia" "$(helm template t "$CHART" -f "$T/base.yaml" -s templates/daemon.yaml 2>/dev/null | grep -c 'value: "/logs,/.config/orca/logs,/k8s,/src,/proyectos,/orca/workspaces,/.cache,.ssh"')" 3
check "por defecto: 30 s para terminar" "$(n 'terminationGracePeriodSeconds: 30$' "$T/def.out")" 1
check "bases restauradas solo para su dueño, como las crea Orca" "$(n '^              umask 077$' "$T/def.out")" 1
check "por defecto: sin ssh-claves" "$(n 'name: ssh-claves$' "$T/def.out")" 0
check "por defecto: sin shareProcessNamespace" "$(n 'shareProcessNamespace' "$T/def.out")" 0
# INFRA-1899: la restauración va acotada (memoria en los dos init y paralelismo propio); la subida no cambia.
lim() { awk -v n="$1" '$0 == "        - name: " n {c=1; next} c && /^        - name: / {exit} c && /^              memory: / {print $2; exit}' "$2"; }
check "restaurar: límite de memoria en los dos init" "$(lim estado-restaurar "$T/def.out") $(lim estado-restaurar-db "$T/def.out")" "512Mi 512Mi"
check "restaurar: ESTADO_RESTAURAR_HILOS=1 por defecto, solo en estado-restaurar" \
  "$(grep -A1 'name: ESTADO_RESTAURAR_HILOS$' "$T/def.out" | tail -1 | tr -d ' ') $(n 'name: ESTADO_RESTAURAR_HILOS$' "$T/def.out")" 'value:"1" 1'
r -f "$T/base.yaml" --set daemon.state.restoreThreads=2 --set daemon.state.restoreResources.limits.memory=1Gi -s templates/daemon.yaml > "$T/rest.out"
check "restaurar: concurrencia y memoria configurables" \
  "$(grep -A1 'name: ESTADO_RESTAURAR_HILOS$' "$T/rest.out" | tail -1 | tr -d ' ') $(lim estado-restaurar "$T/rest.out") $(lim estado-restaurar-db "$T/rest.out")" 'value:"2" 1Gi 1Gi'
r -f "$T/base.yaml" --set daemon.state.restoreResources=null -s templates/daemon.yaml > "$T/rest-def.out"
check "restaurar: sin restoreResources en values, sigue el límite de 512Mi" "$(lim estado-restaurar "$T/rest-def.out") $(lim estado-restaurar-db "$T/rest-def.out")" "512Mi 512Mi"

# Con las extensiones.
check "homePath: ESTADO_HOME en los tres contenedores del estado" "$(grep -A1 'name: ESTADO_HOME$' "$T/ext.out" | grep -c 'value: "/home/otro"')" 3
r -f "$T/base.yaml" --set daemon.state.retention=48h -s templates/daemon.yaml > "$T/ret.out"
check "retention: ESTADO_RETENCION en los tres contenedores del estado" "$(grep -A1 'name: ESTADO_RETENCION$' "$T/ret.out" | grep -c 'value: "48h"')" 3
check "homePath: HOME del contenedor orca" "$(awk '/- name: orca$/{o=1} o&&/name: HOME$/{getline; print; exit}' "$T/ext.out" | grep -c '"/home/otro"')" 1
check "homePath: home montado en /home/otro (3 de estado + orca)" "$(n 'mountPath: "/home/otro"' "$T/ext.out")" 4
check "homePath: restauración de bases en el home nuevo" "$(n 'lista=/home/otro/.orca-pods-estado/dbs.txt' "$T/ext.out")" 1
check "por defecto: sin ESTADO_RETENCION (manda estado.py)" "$(n 'name: ESTADO_RETENCION' "$T/def.out")" 0
check "por defecto: Litestream lleva los *.db" "$(grep -A1 'name: ESTADO_BASES$' "$T/def.out" | grep -c 'value: "\*.db"')" 3
check "state.databases y state.exclude" "$(n 'value: "(.config/orca/\*.db,.codex/\*.sqlite|logs,/.netrc)"' "$T/ext.out")" 6
check "terminationGracePeriodSeconds" "$(n 'terminationGracePeriodSeconds: 90$' "$T/ext.out")" 1
check "por defecto: sin affinity" "$(n 'affinity:' "$T/def.out")" 0
check "affinity" "$(n '^      affinity:$|^          ejemplo: 1$' "$T/ext.out")" 2
check "sshSecret: init ssh-claves y su Secret" "$(n 'name: ssh-claves$|secretName: claves-ssh$' "$T/ext.out")" 2
check "sshSecret: ~/.ssh de passwd montado en orca, escribible (known_hosts)" "$(awk '/- name: orca$/{o=1} o&&/name: ssh$/{getline; m=$0; getline; if (m ~ /mountPath: \/home\/orca\/.ssh/ && $0 !~ /readOnly/) print "si"; exit}' "$T/ext.out")" si
check "envSh: línea en env.sh" "$(n 'ORCA_ACTIVADOR_URL="http://activador:8080"' "$T/ext-cm.out")" 1
check "podAnnotations" "$(n 'ejemplo.com/clave: v1' "$T/ext.out")" 1
check "shareProcessNamespace" "$(n 'shareProcessNamespace: true' "$T/ext.out")" 1
check "extraVolumes/extraVolumeMounts" "$(n 'name: extra-v$|mountPath: /extra$' "$T/ext.out")" 3
check "extraInitContainers/extraContainers" "$(n 'name: extra-(init|sidecar)$' "$T/ext.out")" 2
check "por defecto: PATH de siempre" "$(n 'value: /opt/orca-pods/bin:/usr/local/bin:/usr/bin:/bin$' "$T/def.out")" 1
check "pathPrefix delante del PATH" "$(n 'value: /opt/lanzadores:/opt/orca-pods/bin:' "$T/ext.out")" 1
check "env.sh y kubeconfig de la receta, en una carpeta que el kubelet refresca" "$(grep -A1 'mountPath: /opt/orca-pods/conf$' "$T/def.out" | grep -c 'readOnly: true') $(n 'subPath:' "$T/def.out")" "1 0"
check "un cambio de los workspaces no recrea el daemon (INFRA-1874)" "$(r -f "$T/base.yaml" --set workspace.pvcSize=30Gi --set harness.setup.ref=v9.9.9 \
  --set harness.managedSettings.env.X=1 --set-string image.workspace.repository=otra -s templates/daemon.yaml | cmp - "$T/def.out" && echo igual)" igual
check "el daemon no lleva los managed settings de los workspaces" "$(n 'managed-settings|/etc/claude-code' "$T/def.out")" 0
check "kubeconfig con el token de la ServiceAccount" "$(n 'tokenFile: /var/run/secrets/kubernetes.io/serviceaccount/token$' "$T/ext-cm.out")" 1
check "k8s-lib.sh exporta ese kubeconfig" "$(grep -c 'ORCA_PODS_KUBECONFIG="${ORCA_PODS_KUBECONFIG:-/opt/orca-pods/conf/kubeconfig}"' "$(dirname "$CHART")/orca-pods/files/recipes/k8s-lib.sh")" 1
check "Secrets reservados en env.sh: los del daemon, no los que da la instancia" "$(grep -c 'ORCA_PODS_RESERVED_SECRETS="claves-ssh git-otro s3"' "$T/ext-cm.out")" 1
check "por defecto: replicas 1" "$(n '^  replicas: 1$' "$T/def.out")" 1
check "replicas 0: instancia parada" "$(helm template t "$CHART" -f "$T/base.yaml" --set daemon.replicas=0 -s templates/daemon.yaml 2>/dev/null | grep -c '^  replicas: 0$')" 1
helm template t "$CHART" -f "$T/base.yaml" --set daemon.replicas=2 -s templates/daemon.yaml >/dev/null 2>&1; check "replicas 2: rechazado" "$?" 1
helm lint "$CHART" -f "$T/base.yaml" -f "$T/ext.yaml" >/dev/null 2>&1; check "helm lint con las extensiones" "$?" 0

# INFRA-2028: sin servidor Orca. El contenedor principal es un sshd; por defecto nada de esto aparece.
check "por defecto: orca serve, sin sshd" "$(n '^            - serve$' "$T/def.out") $(n 'sshd' "$T/def.out")" "1 0"
r -f "$T/base.yaml" --set daemon.port=2222 --set daemon.sshd.hostKeySecret=clave --set 'daemon.sshd.authorizedKeys[0]=ssh-ed25519 AAAA uno' \
  -s templates/daemon.yaml > "$T/sshd.out"
check "sshd: arranque.py y sin orca serve" "$(n 'args: \[python3, -I, /opt/orca-pods/sshd/arranque.py, "2222"\]$' "$T/sshd.out") $(n 'orca-ide' "$T/sshd.out")" "1 0"
check "sshd: puerto, sondas y Service por el puerto ssh" "$(n 'name: ssh$|port: ssh$|targetPort: ssh$' "$T/sshd.out") $(n '\bws\b' "$T/sshd.out")" "5 0"
check "sshd: clave de host del Secret, solo lectura" "$(n 'secretName: clave$' "$T/sshd.out")" 1
check "sshd: claves autorizadas" "$(n '^    ssh-ed25519 AAAA uno$' "$T/sshd.out")" 1
helm template t "$CHART" -f "$T/base.yaml" --set daemon.sshd.hostKeySecret=clave -s templates/daemon.yaml >/dev/null 2>&1
check "sshd sin claves autorizadas: rechazado" "$?" 1

# INFRA-1869: credencial de Hindsight para los pods de workspace (por defecto, sin ConfigMap de CA; con
# values, la CA en su ConfigMap y Secret/ConfigMap en env.sh; el Secret lo da la instancia, no se reserva).
r -f "$T/base.yaml" -s templates/configmaps.yaml > "$T/def-cm.out"
cat > "$T/hind.yaml" <<'V'
hindsight:
  secretName: hs-secret
  caBundle: |
    -----BEGIN CERTIFICATE-----
    prueba
    -----END CERTIFICATE-----
externalSecrets:
  - name: hs-secret
    storeName: x
    data: [{secretKey: k, remoteRef: {key: i, property: p}}]
V
r -f "$T/base.yaml" -f "$T/hind.yaml" -s templates/configmaps.yaml > "$T/hind-cm.out"
check "Hindsight: por defecto, sin ConfigMap de CA" "$(n 'name: t-hindsight-ca$|hindsight-ca-bundle.pem:' "$T/def-cm.out")" 0
check "Hindsight: CA en su ConfigMap" "$(n 'name: t-hindsight-ca$|hindsight-ca-bundle.pem:' "$T/hind-cm.out")" 2
check "Hindsight: env.sh con el Secret y el ConfigMap de la CA" "$(n 'ORCA_PODS_HINDSIGHT_SECRET="hs-secret"|ORCA_PODS_HINDSIGHT_CA_CM=t-hindsight-ca' "$T/hind-cm.out")" 2
check "Hindsight: el Secret que da la instancia no se reserva" "$(grep -c 'ORCA_PODS_RESERVED_SECRETS="s3"' "$T/hind-cm.out")" 1
check "Hindsight: la credencial no va en el chart" "$(grep -ci 'HINDSIGHT_TOKEN=[A-Za-z0-9]\|hindsight_hooks_env:' "$T/hind-cm.out")" 0
check "panel: env.sh con su URL y el fichero del token (INFRA-1873)" \
  "$(r -f "$T/base.yaml" --set panel.url=http://p:1 --set panel.tokenFile=/t -s templates/configmaps.yaml | grep -cE 'ORCA_PODS_PANEL_(URL="http://p:1"|TOKEN_FILE="/t")')" 2

# INFRA-1886: otro daemon, en otro namespace, abre workspaces aquí con la misma receta.
r -n suyo -f "$T/base.yaml" > "$T/solo.out"
r -n suyo -f "$T/base.yaml" --set recipeClient.namespace=otro --set recipeClient.serviceAccount=su-daemon > "$T/cliente.out"
docs() { python3 -I - "$1" "$2" <<'P'
import sys
# Los documentos de un ConfigMap de la receta en un render, sin la línea del namespace.
for d in open(sys.argv[1]).read().split("\n---\n"):
    if "kind: ConfigMap" in d and f"\n  name: {sys.argv[2]}\n" in d:
        print("|".join(l for l in d.splitlines() if not l.startswith(("# Source", "  namespace:"))).strip("|"))
P
}
check "recipeClient: solo añade la receta en su namespace y su cuenta" \
  "$(diff "$T/solo.out" "$T/cliente.out" | grep -c '^<') $(n '^  namespace: otro$' "$T/cliente.out")" "0 2"
for cm in t-recipes t-env; do
  check "recipeClient: $cm, la misma copia en los dos namespaces" "$(docs "$T/cliente.out" "$cm" | sort | uniq -c | awk '{print $1}')" 2
done
check "recipeClient: los pods, en el namespace del release" "$(n '^    ORCA_PODS_NAMESPACE=suyo$' "$T/cliente.out")" 2
check "recipeClient: su ServiceAccount, con su namespace, en el RoleBinding de la receta" \
  "$(awk '/^  name: t-workspace-creator$/{r=1} r&&/^subjects:/{s=1} s&&/^---/{exit} s' "$T/cliente.out" | grep -A1 'name: su-daemon$' | tail -1 | tr -d ' ')" namespace:otro
rechaza() { helm template t "$CHART" -n suyo -f "$T/base.yaml" "$@" >/dev/null 2>&1 && echo acepta || echo rechaza; }
check "recipeClient sin serviceAccount: rechazado" "$(rechaza --set recipeClient.namespace=otro)" rechaza
check "recipeClient sin namespace: rechazado" "$(rechaza --set recipeClient.serviceAccount=x)" rechaza
check "recipeClient en el namespace del release: rechazado" "$(rechaza --set recipeClient.namespace=suyo --set recipeClient.serviceAccount=x)" rechaza

# INFRA-1894: la lista de Secrets que lee la policy de admisión sale de los values de la receta.
cat > "$T/adm.yaml" <<'V'
git: {secretName: git, write: {secretName: git-w}}
litellm: {secretName: llm}
hindsight: {secretName: hind}
agentgateway: {enabled: false, secretName: agw}
externalSecrets: [{name: clave-app, storeName: x, data: [{secretKey: k, remoteRef: {key: i, property: p}}]}]
jira: {accounts: {qa: {secretName: j-qa}, maker: {secretName: j-maker, jiraUrl: true}}}
workspace: {repoOwner: org, fixedSecrets: {r1: {litellmSecret: llm-1}, r2: {litellmSecret: llm-2, turnoSecret: tur-2}}}
V
datos() { helm template t "$CHART" -f "$T/base.yaml" "$@" -s templates/admission.yaml 2>/dev/null | sed -nE "s/^  $k: \"?([^\"]*)\"?\$/\1/p"; }
k=workspace-secrets; check "admisión: los Secrets de la instancia, sin el proxy apagado ni los de externalSecrets" "$(datos -f "$T/adm.yaml")" "git git-w llm hind s3"
k=jira-secrets; check "admisión: cada cuenta de Jira con su Secret" "$(datos -f "$T/adm.yaml")" "maker=j-maker qa=j-qa"
k=project-secrets; check "admisión: los fijos de cada repo" "$(datos -f "$T/adm.yaml")" "r1=llm-1 r2=llm-2 r2=tur-2"
k=aux-secrets; check "admisión: los pods de copia solo llevan el de S3" "$(datos -f "$T/adm.yaml")" "s3"
k=aux-secrets; check "admisión: sin copia en S3, ninguno" "$(datos --set daemon.state.mode=pvc)" ""
for k in git-secret-prefix git-write-secret-prefix; do
  check "admisión: $k es el que exige la receta" "$(grep -cF "= \"$(datos)\${nombre}\"" "$CHART/files/recipes/k8s-lib.sh")" 1
done

# INFRA-1923: la copia de respaldo del home de otro daemon. Apagada no pinta nada; encendida, lista cerrada, sus
# exclusiones, prefijo `<el del daemon>-respaldo` y el home en solo lectura salvo las carpetas de las bases.
cat > "$T/resp.yaml" <<'V'
daemon:
  state: {exclude: [/k8s, /.netrc], s3: {prefix: prod}}
respaldo:
  enabled: true
  namespace: viejo
  claim: home-viejo
  only: [orca, "k8s/*/.git"]
  include: [/k8s]
  exclude: ["*.token"]
  writable: [.codex]
  s3Cidrs: [203.0.113.7/32]
V
helm template t "$CHART" -f "$T/base.yaml" -s templates/respaldo.yaml >/dev/null 2>&1
check "respaldo: apagado no pinta nada" "$?" 1
r -f "$T/base.yaml" -f "$T/resp.yaml" -s templates/respaldo.yaml > "$T/resp.out"
r -f "$T/base.yaml" -f "$T/resp.yaml" -s templates/configmaps.yaml > "$T/resp-cm.out"
env_de() { sed -nE "s/.*name: $1, value: \"(.*)\"\}$/\1/p" "$T/resp.out"; grep -A1 -E "name: $1\$" "$T/resp.out" | sed -nE 's/^ *value: "?([^"]*)"?$/\1/p'; }
check "respaldo: prefijo propio" "$(env_de ESTADO_PREFIJO)" "prod-respaldo"
check "respaldo: exclusiones del daemon menos las incluidas, más las suyas" "$(env_de ESTADO_EXCLUIR)" "/.netrc,*.token"
check "respaldo: lista cerrada" "$(env_de ESTADO_SOLO)" "orca,k8s/*/.git"
check "respaldo: la misma lista para exportar" "$(sed -nE 's/^  solo: "(.*)"$/\1/p' "$T/resp-cm.out")" "orca,k8s/*/.git"
check "respaldo: el home en solo lectura" "$(n 'mountPath: "/home/orca", readOnly: true' "$T/resp.out")" 1
check "respaldo: escribe en las bases y el índice" "$(n 'mountPath: "/home/orca/(\.codex|\.orca-pods-estado)", subPath' "$T/resp.out")" 2
check "respaldo: solo sale a DNS y al S3" "$(n 'ipBlock' "$T/resp.out")-$(n 'ipBlock: \{cidr: "203.0.113.7/32"\}' "$T/resp.out")" "1-1"
check "respaldo: en su namespace" "$(n '^  namespace: viejo$' "$T/resp.out")" 3
check "respaldo: congelado, ninguna fusión reinicia la copia" "$(n '^  paused: true$' "$T/resp.out")" 1
check "respaldo: sin restore no hay CronJob" "$(n '^kind: CronJob$' "$T/resp.out")" 0
r -f "$T/base.yaml" -f "$T/resp.yaml" --set respaldo.deltasBytes=40000000000 --set respaldo.restore.size=9Gi \
  --set respaldo.restore.storageClass=local-path --set respaldo.restore.ttlSeconds=60 --set respaldo.restore.mark=hola \
  -s templates/respaldo.yaml > "$T/rest.out"
check "respaldo: restauración suspendida y con volumen que se va con el pod" "$(n 'suspend: true|ephemeral:|storage: "9Gi"' "$T/rest.out")" 3
check "respaldo: el umbral de deltas" "$(n 'name: ESTADO_DELTAS_BYTES, value: "40000000000"' "$T/rest.out")" 2
helm template t "$CHART" -f "$T/base.yaml" -f "$T/resp.yaml" --set respaldo.restore.size=9Gi \
  --set respaldo.restore.storageClass=local-path -s templates/respaldo.yaml >/dev/null 2>&1
check "respaldo: una restauración sin caducidad no se pinta" "$?" 1
python3 - "$T/rest.out" > "$T/cron.out" <<'P'
import sys, yaml
cron = next(d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d["kind"] == "CronJob")
pod = cron["spec"]["jobTemplate"]["spec"]["template"]["spec"]
pasos = pod["initContainers"] + pod["containers"]
print(" ".join(p["name"] for p in pasos))
print(" ".join(sorted({e["name"] for e in pasos[-1]["env"]})))
print(sum("LITESTREAM_SECRET_ACCESS_KEY" in [e["name"] for e in p["env"]] for p in pasos))
P
check "respaldo: restaura en tres pasos, y el que comprueba sin la credencial del S3" "$(tr '\n' '|' < "$T/cron.out")" "ficheros bases comprobar|ESTADO_HOME MARCA|2|"
check "respaldo: sin photo no hay foto" "$(n 'name: VIVA' "$T/rest.out")" 0
r -f "$T/base.yaml" -f "$T/resp.yaml" --set "respaldo.photo.schedule=0 3 * * *" --set respaldo.photo.size=9Gi \
  --set respaldo.photo.walMaxBytes=2000000000 -s templates/respaldo.yaml > "$T/foto.out"
python3 - "$T/foto.out" > "$T/foto-cron.out" <<'P'
import sys, yaml
cron = next(d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d["kind"] == "CronJob")
pod = cron["spec"]["jobTemplate"]["spec"]["template"]["spec"]
pasos = pod["initContainers"] + pod["containers"]
print(cron["spec"]["schedule"], " ".join(p["name"] for p in pasos))
print(" ".join(sorted({e["name"] for e in pasos[-1]["env"]})))
print(sum("LITESTREAM_SECRET_ACCESS_KEY" in [e["name"] for e in p["env"]] for p in pasos))
P
check "respaldo: la foto se sube, se baja y se comprueba sin la credencial" "$(tr '\n' '|' < "$T/foto-cron.out")" "0 3 * * * foto bajar comprobar|ESTADO_HOME VIVA|2|"
check "respaldo: la foto, solo sale a DNS y al S3" "$(n 'values: \[respaldo, respaldo-restaurar, respaldo-foto\]' "$T/foto.out")" 1
# INFRA-2124: con clase, la copia y los temporales de la foto salen del disco del nodo.
r -f "$T/base.yaml" -f "$T/resp.yaml" --set "respaldo.photo.schedule=0 3 * * *" --set respaldo.photo.size=9Gi \
  --set respaldo.photo.storageClass=lejos -s templates/respaldo.yaml > "$T/foto-pvc.out"
check "respaldo: la foto con clase va en volúmenes efímeros y sin emptyDir de copia ni tmp" \
  "$(n 'name: VIVA' "$T/foto.out") $(n 'storageClassName: lejos' "$T/foto-pvc.out") $(n 'fsGroup: 1000' "$T/foto-pvc.out") $(n 'fsGroup: 1000' "$T/foto.out")" "1 2 1 0"
check "respaldo: las réplicas en db por defecto" "$(n 'name: ESTADO_REPLICAS, value: "db"' "$T/resp.out")" 1
r -f "$T/base.yaml" -f "$T/resp.yaml" --set respaldo.replicas=db2 --set respaldo.litestreamImage=otra:1 \
  --set respaldo.restore.size=9Gi --set respaldo.restore.storageClass=local-path --set respaldo.restore.ttlSeconds=60 \
  -s templates/respaldo.yaml > "$T/db2.out"
check "respaldo: imagen propia de Litestream en la copia y en la restauración" "$(n 'image: "otra:1"' "$T/db2.out")" 2
check "respaldo: la restauración lee de la carpeta configurada" "$(n 'ESTADO_PREFIJO\}/\$\{carpeta\}/' "$T/db2.out")$(n 'carpetas="\$c \$carpetas"' "$T/db2.out")" 11
r -f "$T/base.yaml" -f "$T/resp.yaml" --set "respaldo.photo.schedule=30 */6 * * *" --set respaldo.photo.size=9Gi \
  --set respaldo.photo.walMaxBytes=2000000000 --set respaldo.photo.keep=9 --set respaldo.replicaCheck.size=9Gi \
  -s templates/respaldo.yaml > "$T/rep.out"
cat > "$T/rep.py" <<'P'
import sys, yaml
def docs(f): return [d for d in yaml.safe_load_all(open(f)) if d]
sin, con = docs(sys.argv[1]), docs(sys.argv[2])
dep = lambda l: next(d for d in l if d["kind"] == "Deployment")
crons = {d["metadata"]["name"].rsplit("-", 1)[1]: d["spec"]["jobTemplate"]["spec"]["template"]["spec"] for d in con if d["kind"] == "CronJob"}
pasos = crons["replica"]["initContainers"] + crons["replica"]["containers"]
print(dep(sin) == dep(con))
print(" ".join(p["name"] for p in pasos), "LITESTREAM_SECRET_ACCESS_KEY" in [e["name"] for e in pasos[-1]["env"]])
print("FOTOS_GUARDAR = 9" in crons["foto"]["initContainers"][0]["command"][-1])
P
check "respaldo: la foto y el ensayo de la réplica no cambian el Deployment, y comprobar va sin la credencial" \
  "$(python3 "$T/rep.py" "$T/resp.out" "$T/rep.out" | tr '\n' '|')" "True|lista bases comprobar False|True|"
r -f "$T/base.yaml" -f "$T/resp.yaml" --set respaldo.replicaCheck.size=9Gi --set 'respaldo.replicaCheck.only={a/b.db}' \
  --set respaldo.replicaCheck.timestamp=2026-01-01T00:00:00Z \
  --set respaldo.intermediateTest.size=9Gi --set respaldo.intermediateTest.db=a/b.db --set respaldo.intermediateTest.image=py:1 \
  --set respaldo.intermediateTest.tools.url=https://e/z.zip --set respaldo.intermediateTest.tools.sha3=abc \
  --set 'respaldo.intermediateTest.toolCidrs={198.51.100.9/32}' --set 'respaldo.intermediateTest.intervals={60,300}' \
  --set respaldo.intermediateTest.seconds=900 -s templates/respaldo.yaml > "$T/int.out"
cat > "$T/int.py" <<'P'
import sys, yaml
def docs(f): return [d for d in yaml.safe_load_all(open(f)) if d]
sin, con = docs(sys.argv[1]), docs(sys.argv[2])
dep = lambda l: next(d for d in l if d["kind"] == "Deployment")
pod = {d["metadata"]["name"].rsplit("-", 1)[1]: d["spec"]["jobTemplate"]["spec"]["template"]["spec"] for d in con if d["kind"] == "CronJob"}
i = pod["intermedia"]
pasos = i["initContainers"] + i["containers"]
con_clave = [p["name"] for p in pasos if "LITESTREAM_SECRET_ACCESS_KEY" in [e["name"] for e in p.get("env", [])]]
print(dep(sin) == dep(con), [n for n, p in pod.items() if any(e["name"] == "DETALLE" for c in p["containers"] for e in c.get("env", []))])
print(" ".join(p["name"] for p in pasos), con_clave, any("persistentVolumeClaim" in v for v in i["volumes"]))
print("'a/b.db'" in pod["replica"]["initContainers"][0]["command"][-1], "-timestamp \"2026-01-01T00:00:00Z\"" in pod["replica"]["initContainers"][1]["args"][0])
P
check "respaldo: la copia intermedia no monta el home, solo la restauración lleva la credencial y el Deployment no cambia" \
  "$(python3 "$T/int.py" "$T/resp.out" "$T/int.out" | tr '\n' '|')" "True ['replica']|base herramientas medir ['base'] False|True True|"
r -f "$T/base.yaml" -f "$T/resp.yaml" -s templates/daemon.yaml > "$T/con.out"
check "respaldo: el daemon no lleva la lista cerrada" "$(n ESTADO_SOLO "$T/con.out")" 0

# INFRA-1915: disco fijo y prioridad del daemon.
check "por defecto: home en emptyDir, sin PVC ni prioridad" \
  "$(grep -A1 '^        - name: home$' "$T/def.out" | grep -c 'emptyDir:') $(n '^kind: PersistentVolumeClaim$|priorityClassName' "$T/def.out")" "1 0"
r -f "$T/base.yaml" --set daemon.state.homeClaim=disco-x --set daemon.state.homeStorageClass=local-path-retain \
  --set daemon.priorityClassName=company-runtime -s templates/daemon.yaml > "$T/disco.out"
cat > "$T/disco.py" <<'P'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
pvc = [d for d in docs if d["kind"] == "PersistentVolumeClaim"]
sts = next(d for d in docs if d["kind"] == "StatefulSet")["spec"]
pod = sts["template"]["spec"]
m, a, s = pvc[0]["metadata"], pvc[0]["metadata"]["annotations"], pvc[0]["spec"]
print(len(pvc), m["name"], s["accessModes"], s["storageClassName"], s["resources"]["requests"]["storage"])
print(a["helm.sh/resource-policy"], a["argocd.argoproj.io/sync-options"])
print(next(v for v in pod["volumes"] if v["name"] == "home"), "volumeClaimTemplates" in sts, pod["priorityClassName"])
P
check "homeClaim: un PVC retenido, montado como home, y la prioridad" "$(python3 "$T/disco.py" "$T/disco.out" | tr '\n' '|')" \
  "1 disco-x ['ReadWriteOnce'] local-path-retain 20Gi|keep Prune=false,Delete=false|{'name': 'home', 'persistentVolumeClaim': {'claimName': 'disco-x'}} False company-runtime|"
helm template t "$CHART" -f "$T/base.yaml" --set daemon.state.homeClaim=disco-x -s templates/daemon.yaml >/dev/null 2>&1
check "homeClaim sin clase: rechazado" "$?" 1

r -f "$T/base.yaml" --set daemon.updateStrategy.type=OnDelete -s templates/daemon.yaml > "$T/od.out"
check "updateStrategy: ausente por defecto, OnDelete si se pide" "$(grep -c 'updateStrategy:' "$T/def.out") $(grep -A1 '^  updateStrategy:$' "$T/od.out" | tail -1 | tr -d ' ')" "0 type:OnDelete"

r -f "$T/base.yaml" --set daemon.statefulSetAnnotations.clave=v1 -s templates/daemon.yaml > "$T/an.out"
check "statefulSetAnnotations: en el StatefulSet, no en el pod" "$(grep -c 'clave: v1' "$T/an.out") $(grep -A2 '^kind: StatefulSet$' "$T/an.out" | grep -c '^metadata:') $(grep -B1 '^    clave: v1$' "$T/an.out" | head -1)" "1 1   annotations:"

# INFRA-2377: un daemon que no abre pods queda sin el Role de la receta.
rb() { r -f "$T/base.yaml" "$@" -s templates/rbac.yaml | grep -cE '^kind: Role(Binding)?$'; }
check "workspaceRbac: Role y RoleBinding por defecto, ninguno si se apaga" \
  "$(rb) $(helm template t "$CHART" -f "$T/base.yaml" --set daemon.workspaceRbac=false | grep -c '^  name: t-workspace-creator$')" "2 0"
check "recipeClient sin workspaceRbac: rechazado" \
  "$(rechaza --set daemon.workspaceRbac=false --set recipeClient.namespace=otro --set recipeClient.serviceAccount=x)" rechaza

echo "failures: $bad"
exit $((bad > 0))
