# ARCHITECTURE.md — orca-pods

Chart de Helm (única carga desplegable del repo) que ejecuta Orca en Kubernetes separado en tres
partes: daemon con su estado en un PVC replicado o en disco local copiado a S3, un pod por workspace vía receta de entorno de
Orca, y el harness como plugin que Claude Code instala desde su marketplace (managed settings).
Portable: todo lo del clúster entra por values; las plantillas no fijan nada propio de esta casa
(lo guarda la CI). Nace en INFRA-1748 (decisión de Dani, 12-12: «daemon, harness y repos separados;
un pod por workspace»).

## Componentes

- `chart/orca-pods/` — el chart. Plantillas: StatefulSet + Service del daemon, SA/Role/RoleBinding y,
  con `workspace.localNodes`, ClusterRole/ClusterRoleBinding de solo `get` sobre esos nodos (el Role de
  la receta, en el namespace; con `macs.configNamespace`, además un Role de solo `get` sobre un ConfigMap
  del panel), ConfigMaps (scripts de la receta, `env.sh`
  con lo del clúster, `managed-settings.json`, proxy de AgentGateway) y ExternalSecrets por values.
  Un cambio de ConfigMap no recrea el daemon (INFRA-1874): `env.sh` y los scripts se montan como carpetas,
  que el kubelet refresca, y valen para el siguiente pod de workspace. `estado.py` entra con el siguiente
  arranque del daemon y el proxy con el siguiente pod de workspace. `managed-settings.json` solo va en los workspaces: con él, las mesas del
  daemon se quedarían en la ref fija del harness. En los workspaces se monta como fichero por
  `subPath` (solo lectura): un cambio del ConfigMap no cambia el contenedor que ya vive; entra al
  arrancar otro (reinicio del contenedor o del pod).
  Con `recipeClient` (INFRA-1886) otro daemon de Orca, de otro namespace, abre aquí sus workspaces: la plantilla
  `orca-pods.receta` pinta también en su namespace los ConfigMaps de los scripts y de `env.sh`, iguales a los del release, y
  su ServiceAccount entra en el RoleBinding y el ClusterRoleBinding de la receta. Los pods, los PVC y los Secrets siguen solo en el namespace del
  release. En esta casa es el `orca-atlantic` de hoy (ns `paseo`) hasta que lo sustituya el daemon del chart.
  Con `daemon.sshd.hostKeySecret` (INFRA-2028) ese pod no corre Orca: su contenedor es un sshd sin root
  (`files/sshd/arranque.py`, imagen `image-sesiones/`) y un Orca de fuera entra por SSH (README, «Sin servidor Orca»).
- `chart/orca-pods/files/recipes/` — los scripts de la receta (contrato de Orca: `create`,
  `suspend`, `resume`, `destroy` + `in-pod-setup.sh` + `k8s-lib.sh`). stdout reservado al JSON de
  la receta. Sin valores de clúster: leen `env.sh` (ConfigMap del chart) y el state file del proyecto.
  Con rol, `create` deja el pod listo antes de devolver (INFRA-1884): las variables del rol en
  `.claude/settings.local.json`, la credencial Jira de su cuenta, `gh` y `git`; si falta algo, falla y dice qué.
  `orca-pod.sh` (INFRA-1835) es la entrada por orden, sin la interfaz de Orca (que solo ofrece recetas a
  proyectos locales del escritorio): `abrir` = `create` + `environment add` + `repo add` en el pod (+ `--env` al
  `settings.local.json` del pod) y `cerrar` = `destroy` + `environment rm`. Lo llama `abrir-sesion` (Charlies
  harness) desde el daemon. Con `sinRepo` en el state file el pod arranca con un repo vacío.
- `chart/orca-pods/files/agentgateway-auth-proxy.js` — copia vendida del proxy de AgentGateway
  (patrón de la casa: cada consumidor guarda la suya; origen
  `k8s-agentgateway-pocharlies@20734a4647052ed5413be2a7d88286ae39d30270, clients/agentgateway-auth-proxy.js`).
- `chart/orca-pods/files/estado/estado.py` — modo `daemon.state.mode=s3` (INFRA-1774, INFRA-1776): el home del
  daemon vive en un `emptyDir` del nodo y se copia a S3, sin volumen atado a un nodo: sin `daemon.state.homeClaim` el
  pod arranca en cualquiera.
  - **Disco fijo opcional** (`daemon.state.homeClaim`, INFRA-1915): el home vive en un PVC local retenido y el pod queda
    atado a su nodo (segunda excepción a «nunca clase local»). `restaurar` confía en el disco si el escritor de su índice
    es el del manifiesto (o no hay manifiesto) y falla si es otro, o si S3 no contesta. S3 sigue siendo la reserva: se
    entra quitando `homeClaim` y cambiando la afinidad.
  - **Quién copia qué.** Litestream (binario de la imagen oficial, por digest) replica las SQLite de
    `daemon.state.databases` en `<prefijo>/db/` (las que pasan de `daemon.state.intermediate.thresholdBytes`, si es mayor que 0 y con
    `sqlite3_rsync`, desde una copia local y en `<prefijo>/db-copia-<aleatorio>/`, carpeta nueva cada vez que una
    base entra en esa copia y apuntada en `copias` del manifiesto); corre como hijo de `estado.py vigilar` (sidecar
    nativo, imagen del daemon, stdlib + curl con SigV4 y, para esa copia, `sqlite3_rsync` y `node`), que le da la lista
    base a base y lo relanza cuando cambia. `estado.py` lleva el resto del home. Lo de `daemon.state.exclude` no va por
    ninguno de los dos.
  - **Formato.** Partes `tar.gz` inmutables en `<prefijo>/objetos/<generación>/` y un `<prefijo>/manifiesto.json`
    que dice cuáles forman la copia y se escribe el último: una base (el home entero, en partes de hasta 256 MiB sin
    comprimir) y los deltas en orden. Un delta lleva los ficheros cambiados enteros, solo el trozo nuevo de los que
    solo crecen (transcripts de Claude y Codex, `*.log`) y la lista de lo borrado. Que uno de estos solo ha crecido se
    mira en los últimos 4 KiB de lo ya copiado: reescribirlo más arriba y añadirle algo antes de la misma subida deja
    en S3 lo viejo de arriba.
  - **Cuándo sube.** Tras cada ráfaga de cambios que ve inotify (sin reloj; como mucho cada 10 s si no paran) y al
    SIGTERM. Una subida fallida se reintenta cada 2 s hasta que sale (reintento de un fallo, no sondeo). Un índice
    SQLite junto al home (`.orca-pods-estado/indice.db`) recuerda qué hay en S3: si el sidecar se reinicia o la cola
    de inotify se desborda, se compara con él y sube solo la diferencia.
  - **Base nueva.** Cuando los deltas pasan de 1 GiB y de un cuarto de la base, o son 10 000, otro proceso hace una
    base nueva sin parar los deltas; al publicarla se borran las partes que ya no nombra el manifiesto.
  - **Restaurar.** Dos initContainers: primero la base (partes en paralelo) y los deltas en orden (o, con S3 vacío, la
    semilla `seedClaim`), luego Litestream cada base SQLite. Un prefijo con el formato anterior (un solo
    `ficheros.tar.gz`) se restaura igual y pasa al nuevo con la primera copia. Lo que baja de S3 no es de fiar: no se
    escribe a través de enlaces, y se ignoran las rutas y enlaces que salen del home y lo excluido.
    La restauración va acotada (INFRA-1899): `ESTADO_RESTAURAR_HILOS` fija su propio paralelismo
    (`HILOS_RESTAURAR`, nunca más de `HILOS`): procesos base, hilos de descarga de deltas
    `max(8, 4 * HILOS_RESTAURAR)` y tandas de deltas consecutivos agrupadas por bytes comprimidos
    (`DELTAS_TANDA_BYTES` = 32 MiB, como mucho 1.000 objetos y al menos uno, en orden), sin tocar el de la subida;
    `Abridor.fichero` hace `flush` y `fdatasync` solo en ficheros de 4 MiB o más (`FDATASYNC_MIN`, también en cada
    trozo), y los pequeños quedan al límite de memoria del init, con un único `syncfs` de `HOME` al final de
    `abrir_copia` antes de devolver (para que la marca de restaurado o el índice no se escriban antes que los datos);
    los init `estado-restaurar` y `estado-restaurar-db` llevan `daemon.state.restoreResources` (límite de 512 Mi
    por defecto) y `ESTADO_RESTAURAR_HILOS` (`daemon.state.restoreThreads`, 1 por defecto). La receta pasa los
    mismos límites (`ESTADO_RESTAURAR_HILOS=1` y 512 Mi) al init `restaurar` de un workspace.
  - **Un solo escritor.** En el caso normal lo garantiza el StatefulSet de una réplica (el pod nuevo no se crea hasta
    que el viejo termina). Para el `--force` sobre un nodo vivo: un lease por clave, el `lock.json` de Litestream
    (0.5.14, TTL 30 s, `If-None-Match: *` para tomarlo, `If-Match` para renovarlo) para cada base y el mismo mecanismo
    en `<prefijo>/ficheros.lock` para lo demás: `estado.py` no sube sin él, lo renueva cada 10 s mientras dura un PUT,
    lo deja caducar si está ocioso y lo suelta tras la subida del SIGTERM. Además el manifiesto lleva el nombre de su
    escritor y se cambia con `If-Match`: el pod nuevo lo firma antes de restaurar, y al viejo le falla la escritura
    siguiente y sale con error. El prefijo (por defecto el nombre del release) es único por daemon.
  - **Techo.** `daemon.state.s3.maxBytes` (obligatorio en modo s3, sin default) es el de la suma de las partes: una
    copia mayor no se publica y el vigilante sale con error.
  - **Retención.** Litestream guarda un snapshot diario y 14 días de historial; `estado.py`, solo la copia actual,
    salvo que el bucket tenga versionado (README).
  - Los repos y worktrees nunca viven bajo el home del daemon: `/k8s`, `/src`, `/proyectos`, `/orca/workspaces` y `/.cache`
    van en `daemon.state.exclude` (la copia entra en los puntos de montaje, montarlos no basta).
  - Ventana de pérdida: lo que Litestream y `estado.py` no hayan subido cuando el nodo muere de golpe (medida en
    INFRA-1774).
  - **Modo workspace** (`ESTADO_MODO_WORKSPACE=1`; INFRA-1794, INFRA-1903): la copia de una sesión con volumen local, en
    `<prefijo>/workspaces/<nombre>`, con el mismo formato, escritor, índice y lease. Cambia esto:
    - Sin Litestream. Cada SQLite va en las partes como una foto coherente (API de backup de SQLite) y la copia borra sus
      `-wal`, `-shm` y `-journal`, aunque Orca la esté escribiendo.
    - `restaurar` deja la marca `.orca-pods-estado/restaurado` lo último. Con ella no restaura; sin ella `vigilar` y `subir`
      salen con error: un home a medias nunca pisa la copia buena.
    - `subir` compara el volumen con el índice, sube la diferencia y comprueba la copia: que cada parte del manifiesto está
      en S3 con su tamaño. `reclamar` la comprueba igual, sale con error si no está entera y, si lo está, firma esa
      misma (`If-Match` con su etag): si otro publica entre medias, comprueba la nueva.
    - `vigilar` escribe en `.orca-pods-estado/al-dia-hasta` hasta cuándo vale decir que la copia está al día: 40 s desde el
      cambio más viejo sin subir, o siempre si no falta nada. El fichero no existe hasta acabar la primera pasada. Lo lee el
      `readinessProbe` de `copiar` cada 20 s, y así consta en la API, que sobrevive al nodo.
    - `vigilar` no publica si la marca ya no está: el volumen se está borrando.
    - No van `workspace.s3Exclude` (lo que se regenera solo) ni los `*.lock` y temporales de `.git`.
    - Los ficheros se abren sin seguir enlaces en ningún tramo de la ruta: la sesión escribe en el mismo volumen y podría
      cambiar una carpeta por un enlace a `/proc/self` para que el sidecar copiara su propia credencial.
    - Ventana de pérdida: lo escrito desde la última copia que consta como hecha. Con S3 bien son unos 10 s más lo que tarde
      la subida (20 MB/s). Como mucho, un volumen se descarta con 60 s sin copiar (los 40 s de margen más los 20 del probe),
      contados hasta que el nodo deja de contestar. Lo que una sesión aislada escriba después sin llegar a S3 no lo puede
      saber nadie, y también se pierde. Si el nodo muere a mitad de un commit, la copia puede tener la rama sin su último objeto.
- Extensiones del pod del daemon (INFRA-1776), todas apagadas por defecto: `daemon.homePath` (el home
  dentro del pod; llega al montaje y a `ESTADO_HOME`: migrar un home existente sin reescribir rutas
  absolutas); `daemon.sshSecret` (init
  `ssh-claves`: copia las claves de un Secret con 0600 a un `emptyDir` en el `~/.ssh` del home de
  passwd, fuera del estado; un volumen de Secret las deja 0440 y ssh las rechaza);
  `daemon.envSh` (líneas extra de `env.sh` para los hooks que
  corren en el daemon); `daemon.replicas` (0 = instancia declarada y parada, p. ej. hasta subir su
  estado a S3 en un corte; más de 1 falla al renderizar: el estado SQLite es de un solo proceso);
  `daemon.pathPrefix` (rutas delante del PATH del contenedor orca: los lanzadores de las mesas);
  `daemon.podAnnotations`, `shareProcessNamespace`, `terminationGracePeriodSeconds`, `extraVolumes`,
  `extraVolumeMounts`, `extraInitContainers`, `extraContainers`. En la receta, el state file de un
  proyecto puede traer `gitSecret`, `gitWriteSecret`, `gitWriteRepo`, `litellmSecret` y `turnoSecret`: mandan sobre
  los de la instancia (`proyecto()` en `k8s-lib.sh`), para dar a cada proyecto solo sus credenciales.
  La guarda de `pod_manifest` (`guarda_secrets_proyecto`, INFRA-1868) deriva del repo del proyecto y
  rechaza antes de crear pod ni PVC: si el proyecto declara algún Secret, `repoUrl` debe ser
  `https://github.com/<workspace.repoOwner>/<repo>`, `gitSecret` ser `orca-ws-git-<repo>`, la
  escritura efectiva (`gitWriteSecret`/`gitWriteRepo`, declarada o heredada de `env.sh`) ser
  `orca-ws-gitw-<repo>` y el mismo repo que `repoUrl`, y `litellmSecret`/`turnoSecret` uno de la
  lista fija por repo de la instancia (`workspace.fixedSecrets` -> `ORCA_PODS_FIXED_*_SECRETS`, la
  misma que fija k8s-orca-pocharlies); un proyecto sin Secrets propios (sinRepo, OpenMontage) hereda
  los de la instancia y pasa. El credential helper (`git-credencial.sh`) solo contesta a
  `https://github.com`: otro servidor u otro esquema no recibe token. La receta usa siempre la ServiceAccount del
  daemon (`/opt/orca-pods/conf/kubeconfig`, del ConfigMap env), aunque el home traiga otro `~/.kube/config`.
  Un proyecto no puede pedir los Secrets del daemon: el chart escribe en `env.sh`
  `ORCA_PODS_RESERVED_SECRETS` (los de `daemon.extraVolumes`, `sshSecret`, el del estado y los de
  `externalSecrets`, menos los que la instancia ya da a todo workspace) y `pod_manifest` los rechaza.
  Esos mismos values salen también en el ConfigMap `<release>-admission` (INFRA-1894): los nombres de Secret que puede
  llevar cada pod de workspace. Lo lee la policy de admisión del clúster (k8s-infra-pocharlies,
  `platform/kyverno/orca-pods-admission.yaml`), que deniega si falta; las dos ServiceAccounts del daemon no pueden escribirlo.
- `respaldo` (`templates/respaldo.yaml`, INFRA-1923): copia a S3 del home de otro daemon. Su CronJob `-foto`
  escribe en dos volúmenes: `tmp` (la foto de cada base, una a una, se borra al subirla) y `copia` (todas las bases,
  bajadas para comprobarlas). Sin `respaldo.photo.storageClass` son emptyDir en el disco del nodo, que el kubelet vacía
  al terminar el pod, también si falla; con ella, volúmenes efímeros de esa clase (`reclaimPolicy: Delete`), fuera del nodo, que se borran con el
  pod: se guarda el último de cada resultado y ninguno pasa de 24 h (INFRA-2124).
- `image/Dockerfile` — imagen de workspace: FROM la imagen del daemon (ARG por digest) + Claude Code
  con versión fijada (ARG), `DISABLE_AUTOUPDATER=1` y `FORCE_AUTOUPDATE_PLUGINS=1`. Sin harness.
- `examples/piloto/orca.yaml` — receta de ejemplo para un proyecto (los scripts se referencian por
  la ruta del ConfigMap montado en el daemon).

## Cómo fluye un workspace

1. Orca (daemon) ejecuta `k8s-create.sh` desde el proyecto: crea PVC + Service + Pod (manifiestos
   generados desde `env.sh`/state file) con `kubectl` (descargado por un initContainer en un
   emptyDir; la SA del daemon con su Role del namespace).
2. Dentro del pod, `in-pod-setup.sh`, a la vez (INFRA-1913; `orca serve` espera a los dos y no arranca si el alta
   falla), clona el repo (token de git por un credential helper que lee
   el Secret `git.secretName` montado como volumen en cada uso; nunca en el state file ni en el PVC), ejecuta el alta del harness
   (`harness.setup`: instala el plugin en el `~/.claude` del PVC si falta, si no solo lo actualiza;
   corre en create y en resume; la ref sale de una sola fuente: si el `managed-settings.json`
   montado en `/etc/claude-code/managed-settings.json` (solo lectura, de GitOps, como fichero con
   `subPath: managed-settings.json` para que no cambie mientras vive el contenedor) declara en `extraKnownMarketplaces`
   un origen github con el mismo repo que `harness.setup.repoUrl` y una `ref`, manda esa; si no,
   `harness.setup.ref` (`HARNESS_SETUP_REF`); `harness-alta.sh` trae solo esa ref
   (`fetch --depth 1`), hace checkout
   de ella y registra el marketplace en la misma ref como `owner/repo#ref`, la forma que casa con
   `extraKnownMarketplaces`, fijada en producción junto a `autoUpdate` apagado, INFRA-1868; un
   `managed-settings.json` que existe y no es JSON válido hace fallar el alta, INFRA-1883)
   y arranca `orca-ide serve --recipe-json`; el JSON queda en `~/.orca/recipe.json`. Con `panel.url`
   deja además en marcha el exportador de sesiones del panel (`<url>/exportador.py`, puerto `exportador`,
   INFRA-1873; el pod solo lleva el SHA-256 de su token de panel, `panel_pod_vars`, INFRA-1909): el panel
   observa los pods del namespace y lee de ahí las sesiones, que viven en el PVC del workspace. Con
   `activador.url` el pod lleva `ACTIVADOR_URL`
   (INFRA-1870): el harness avisa ahí del fin de turno y espera por él la puerta de sus PR; el pod no tiene
   credencial del bus de eventos.
3. El script lo lee por `kubectl exec`, añade `userData` (`resourceId`, `namespace`, `pvcName`) y lo
   devuelve a Orca. El emparejamiento va por el Service interno del pod
   (`ws://<pod>.<ns>.svc.cluster.local:<puerto>`).
4. Con volumen local (Mac o nodo de `workspace.localNodes`), el pod lleva detrás de `restaurar` el sidecar nativo `copiar`
   (`estado.py vigilar`, INFRA-1903): sube cada cambio mientras la sesión trabaja y, al parar Orca, lo último (el pod tiene
   120 s para acabar). `copiar` está Ready solo con la copia al día, así que el pod pierde el Ready cuando
   va atrasada o el sidecar falla. La sesión no lo nota: el Service sirve igual (`publishNotReadyAddresses`), `create`
   reutiliza el pod y `wait_ready` espera solo a los contenedores de la sesión.
5. `suspend` borra el pod y deja el Service. El PVC de clúster es el estado y se queda. El de un nodo local se sube a S3
   (lo que falte) y se comprueba la copia: si Orca lo duerme por inactividad y el nodo no es un Mac, el PVC se queda,
   marcado `orca-pods/copia-al-dia` en él, y despierta sin restaurar; si no, se borra. `resume` recrea el pod (un nodo
   local sin PVC, sobre uno nuevo restaurado de S3), quita la marca y re-emite el JSON; `destroy` borra pod, PVC, Service
   y la copia en S3. Un pod que sigue en marcha (un `suspend` que falló antes de borrarlo) se reutiliza, nunca se
   recrea; uno que falló después de borrarlo lo dice por stderr y Orca lo da por dormido. Un repo que ya está en el volumen sigue en su rama y con sus cambios: al arrancar solo se hace
   `fetch`. Al restaurar, un enlace que apunta fuera del home (los de un venv lo son) se vuelve a crear en un workspace,
   cuando ya no se escribe nada a través de él; en el daemon se ignora.
   - Cuándo duerme: `workspace.sleepAfterSeconds` (0 = nunca), que el daemon lee en caliente de `env.sh`.
   - Un `create` marca su Service `orca-pods/creando` hasta terminar; si el daemon retoma uno que cortó su reinicio y
     vuelve a fallar, retira solo lo marcado como suyo. La marca `orca-pods/persona` del Service recuerda que el pod
     nació del chat de una persona.
   - Tamaño: `resources.requests` y `resources.limits` (`cpu`, `memory`) del `k8s-state.json` del proyecto, sobre los
     de `workspace.resources`, con `workspace.maxResources` como máximo de la instalación.
6. Si el nodo del volumen no está Ready, `resume` y `create` solo descartan ese volumen si consta que la copia está al día:
   el pod de la sesión sigue en la API, en ese nodo, con `copiar` Ready. Si iba atrasada, si ya no hay pod (un `suspend` que
   no acabó de copiar o que murió a medias) o si no se puede leer, fallan sin tocar el pod, el PVC ni la copia: hay que
   esperar al nodo. Si consta, comprueban y firman la copia (pod `<nombre>-reclamar`, sin volumen: el sidecar viejo, si
   vuelve, ya no puede publicar), borran el PVC y el pod viejos y abren la sesión en otro nodo de `workspace.localNodes` que
   esté Ready. Sin una copia entera, o sin otro nodo, fallan sin crear ni borrar nada. Un PVC ya marcado para borrar no se
   vuelve a juzgar: no tiene vuelta atrás; `resume` sin PVC también exige la copia. La sesión se queda donde esté su volumen
   aunque el nodo de siempre vuelva. Leer el nodo es el único permiso de clúster de la receta: un ClusterRole de solo
   `get` sobre los nodos de `workspace.localNodes`.

## Dependencias

- **Hacia fuera**: una imagen del servidor Orca (en esta casa, la de `k8s-orca-pocharlies`, por
  digest en values); un registro de imágenes (Harbor, la CI); una StorageClass de volúmenes
  REPLICADOS (nunca local: ataría los pods al nodo y rompería la reanudación en otro nodo), salvo el disco
  fijo opcional del daemon (`daemon.state.homeClaim`, clase local que retenga, y la PriorityClass de
  `daemon.priorityClassName`, que ya tiene que existir) y una
  excepción declarada: los nodos locales que no son Mac (`workspace.localNodes`, INFRA-1871: p. ej.
  un nodo con disco local, con o sin taint; `taint` es opcional y sin él no se tolera nada) y los MacBook
  (`nodeSite` de INFRA-1794, nodos k3s con taint `dedicated=mac`). Un proyecto elige el nodo con `nodeSite` en su state file o con
  `workspace.nodeSelector` fijando `kubernetes.io/hostname`; si es local, el volumen es de su clase
  local (`local-path`, reclaim Delete) y la receta tolera su taint si lo declara (sin taint, ninguna
  toleración, tampoco en el pod de copia). Al suspenderlo, un pod de una vez
  (`<nombre>-subir`, en el nodo del volumen: en un nodo local tolera su taint si lo declara —sin
  taint, ninguna toleración— y nunca la toleración ni la label de Mac; en un Mac, `dedicated=mac` y la
  label `orca-pods/mac-workspace=true`) sube a S3 lo que
  el sidecar no llegó a subir con `estado.py subir` (mismo bucket y credencial que el estado del daemon,
  `<prefijo>/workspaces/<nombre>`) y el PVC se borra solo
  si la subida sale; si falla, no se borra (con `local-path` borrarlo destruiría los datos), el error
  dice que la copia no salió y que el volumen se queda en el nodo, y `resume` solo vale en ese nodo mientras responda. Al
  reanudarlo, el pod lleva un initContainer `estado.py restaurar` y el workspace vuelve donde caiga
  (ese nodo u otro); la marca `.orca-pods-estado/restaurado` dentro del volumen (fuera de la copia)
  decide si restaura: una restauración cortada se repite entera y un home ya bueno no se pisa con una
  copia vieja. `subir` en modo workspace sin la marca sale con error y no toca S3 (el PVC se queda y
  `resume` repite la restauración). El initContainer va siempre que el volumen sea local y haya S3; en
  el clúster (Longhorn) no. `destroy` borra la copia con otro pod de una vez (`<nombre>-borrar`,
  `estado.py borrar`, sin volumen y sin toleración ni label de Mac). Un workspace del clúster no se
  lleva a un nodo local. Un `nodeSite` que no está en `workspace.localNodes` ni en el panel de Macs es
  un nodo del clúster declarado: clase replicada y sin copia a S3. Requiere
  `daemon.state.mode=s3` para los nodos locales. En un Mac la receta solo lo crea si
  `desired.orca_macs[<nodo>]` del ConfigMap del panel (`macs.configNamespace`/`macs.configMap`, leído
  con un Role de solo `get` sobre ese ConfigMap) está encendido y con menos workspaces vivos que su
  tope, y le pone la label `orca-pods/mac-workspace=true` que exige la ClusterPolicy
  `mac-dedicated-only` de k8s-infra. El tope de pods por nodo (`workspace.maxPodsPerNode`, sin panel
  de Macs) se comprueba antes de crear nada en el nodo destino (`nodeSite` o hostname del
  nodeSelector): al alcanzarlo falla con cuántos hay y qué hacer, sin dejar pod Pending ni PVC.
  `wait_ready` espera `PodScheduled` 60 s (`ORCA_PODS_SCHEDULED_TIMEOUT`; si vence, borra el pod y, en una apertura sin Service ni PVC previos, también estos),
  y en volumen local `Initialized` hasta 3600 s y después 300 s a los contenedores de la sesión;
  `correr_estado` espera la copia hasta 3600 s. Los pods de workspace llevan la reserva de memoria de 1Gi,
  `priorityClassName` y `limits.cpu` de los values; la copia a S3 (`ws_s3_env`: `restaurar`, `copiar` y los pods de una vez) lleva
  `ESTADO_HILOS` (`workspace.s3Threads`, 1 por defecto) y `ESTADO_LIMITE` (`workspace.s3RateLimit`,
  20M por defecto, `curl --limit-rate`), que el daemon no usa. (`workspace.priorityClassName`, `workspace.resources.limits.cpu`, vacíos = no se ponen);
  LiteLLM o cualquier puerta compatible con Anthropic (`litellm.baseUrl`); AgentGateway + Keycloak
  opcionales (`agentgateway.*`); un panel de sesiones opcional (`panel.*`; en esta casa, `claude-rc-status` de
  `x86-host-runtime-pocharlies`); ExternalSecrets con un store (opcional, por values).
- **Hacia dentro**: la Application `orca-pods-test` de `k8s-gitops-pocharlies` (tronco
  `deploy/prod`) instala la instancia de prueba en el namespace `orca-pods-test` con
  `chart/orca-pods/values-test.yaml`, y `orca-atlantic-pods` la de producción en `orca` con los values de
  `k8s-orca-pocharlies`. Los proyectos que declaren la receta (piloto en `examples/`).
- **No es**: un operador/controlador propio (la receta es la extensión oficial de Orca), ni una
  copia de la fachada ni de los contratos de orca-atlantic, ni el harness (otro repo: Charlies harness).

## Secretos

Ninguna credencial en imágenes, chart, scripts ni commits (C6). Los pods leen Secrets por nombre
desde values (`litellm.secretName`, `agentgateway.secretName`), referenciados con `optional: true`
para que un secreto pendiente no impida arrancar. Los `ExternalSecret` los renderiza el chart desde
`values.externalSecrets` (store por nombre, `deletionPolicy: Retain`; `refreshInterval` para los
que deben renovarse) y los generadores desde `values.secretGenerators`. La ServiceAccount de los
workspaces no monta su token (`automountServiceAccountToken: false`), salvo uno proyectado de una hora en
`/var/run/orca-pods/modelos`, en solo lectura: el plugin harness lee con él el modelo de cada subagente, en el
ConfigMap `control-nexus/model-routing`. Su permiso es solo ese `get` y vive en dgx-infra
(`k8s/control-nexus/dashboard-model-routing-rbac.yaml`, DGX-2449). Los pods de copia no lo llevan. El token de git
(`git.secretName`) se monta como volumen en cada pod de workspace, no como env: en la casa es un
token de instalación de GitHub App (`GithubAccessToken`, 1 h, renovado cada 30 min) acotado a los
repos y a `contents: read` (más `pull_requests`, `checks`, `statuses` y `actions: read` para la puerta con `gh`),
y el kubelet actualiza el fichero sin reiniciar el pod. `git.write`
añade un segundo token, con escritura y para un único repo (el del workspace), montado aparte. Con
`credential.useHttpPath` el helper usa ese token solo para `git.write.repo` y el de lectura para el
resto (`tests/git-credential-helper.sh`). `values.jira` da la credencial Jira por rol (INFRA-1867): el
pod abierto con `--env JIRA_ROL=<rol> --env JIRA_CUENTA=<cuenta>` monta solo el Secret de su cuenta
(`accounts`; el mapa rol→cuenta lo resuelve `abrir-sesion` con `registro_roles.cuentas()`, sin tabla
duplicada en values) en `~/.company/jira/roles/<cuenta>` con 0400 y `JIRA_AGENT_IDENTITY=strict`; sin rol
nada. Con rol, `in-pod-setup.sh` no arranca Orca si la cuenta no es la que `registro_roles.cuentas()` del harness
instalado en el pod da a ese rol, o si el registro no se puede leer (INFRA-1884). La excepción es `jira.extraAccounts` (INFRA-1916): el pod de una cuenta monta además las de su lista, cada
una en su volumen y solo en el contenedor de la sesión. En la casa, `maker: [qa, architect]`, para que su sesión
lance a qa y architect y cada uno suba su dictamen con su cuenta; la admisión del clúster no admite otra. El maker
puede, saltándose la guarda, leer esos tokens (riesgo aceptado por security: son solo de Jira). Las anotaciones `orca-pods/jira-role` y `orca-pods/jira-cuenta` del Service (siempre, vacías si no
hay rol), del PVC y del pod fijan la pareja al crear: reutilizar un pod, PVC o Service con otro rol (o sin
rol) falla; el Service es lo único que sobrevive al suspender un workspace local-path, así que
`k8s-resume.sh` toma de él la pareja y falla si falta o no lleva las anotaciones, y `k8s-destroy.sh` borra el
Service el último. `gh` es un envoltorio en la imagen (`image/gh-credencial.sh`, el real queda en `gh.real`): lee
`GIT_TOKEN_FILE` o `GIT_WRITE_TOKEN_FILE` en cada uso y se lo pasa solo al proceso hijo (`pr create`,
`pr ready`, `pr edit`, `pr comment`, `workflow run` y `run rerun` con el de escritura, `pr merge` solo en el pod
del chat de una persona, y también `gh api repos/<git.write.repo>/statuses/<sha>`, con esa forma exacta:
es la firma de security, que pide `statuses: write` en el token de escritura; la puerta y todo lo demás, con el de
lectura).

La credencial de S3 vale para todo el bucket (el estado del daemon y las copias de todas las sesiones): la tienen `restaurar`,
`copiar` y los pods de una vez, nunca el contenedor de la sesión, que no comparte procesos con ellos ni ve
`.orca-pods-estado` (la tapa el ConfigMap `estado`, en solo lectura: la política de admisión del clúster no admite `emptyDir`). Un proyecto no puede pedir ese Secret (`ORCA_PODS_RESERVED_SECRETS`).

## CI y tests

- `.github/workflows/ci.yml` (runner de GitHub `ubuntu-latest`; INFRA-2380, repo público): `helm lint` + `helm template` con values mínimos
  sin cadenas de esta casa; template con `values-test.yaml`; guardia C1 (grep de cadenas de la casa
  sobre plantillas y `values.yaml`); `bash -n` de los scripts de la receta; `tests/test_estado.py`
  (contra un S3 falso: el home vuelve igual, solo sube lo que cambia, dos vigilantes, S3 caído, techo, base nueva,
  copia hostil, bases SQLite, workspaces y que las rutas de repos del exclude no entran en la copia).
  `tests/chart-daemon.sh`: las extensiones del daemon (por defecto ninguna aparece; con ellas, cada
  una llega a su sitio) y `helm lint` con todas. `tests/recipe-mac.sh` cubre además los Secrets por
  proyecto de la receta y `tests/recipe-panel.sh`, el exportador de sesiones con un panel de mentira.
  `tests/pod-credenciales.sh` cubre la credencial Jira por rol y el envoltorio de gh. `tests/recipe-copia.sh`, el sidecar de
  copia, reanudar sin el volumen o con su nodo caído y que la rama de una sesión no se mueve.
  `tests/recipe-cabida.sh` cubre la cabida (INFRA-1871): 1Gi, prioridad y límite de CPU de los
  values, nodo local no Mac con copia a S3, fallo de la copia sin borrar el PVC, `nodeSite` de
  clúster (Longhorn) y tope por nodo antes de crear.
- De `ci.yml`: En el tronco no se cancela la ejecución en marcha; queda como mucho una pendiente, que la fusión siguiente sustituye (sale `cancelled`). La tanda de un fallo es `git log <sha del push anterior cuya ejecución de ese workflow acabó en success o failure>..<sha que falla>` (INFRA-2082).
- `.github/workflows/build.yml`: imagen de workspace al registro (buildkitd del clúster, patrón de
  la casa) + tag `keep-<digest12>`. El pin del digest en `values-test.yaml` es por PR, no automático.
- `.github/workflows/pr-review.yml`: juez de la casa (advisory).
- `.github/workflows/build-sesiones.yml`: imagen del pod de sesiones sin servidor Orca.
- Repo público (INFRA-2380): las imágenes (`build.yml`, `build-sesiones.yml`) y `pr-review.yml` siguen en
  ARC; `build-sesiones.yml` y `pr-review.yml` no se ejecutan en PRs de fork (`if` en el job) y la
  aprobación de forks es para todo contribuyente externo: una PR de fork no corre en ARC ni recibe secretos.
- Prueba de verdad (criterios C2–C5 del ticket): la instancia `orca-pods-test` en el clúster, medida
  en el ticket.

## Despliegue

GitOps: la Application de ArgoCD apunta a `chart/orca-pods` con `valueFiles: [values-test.yaml]`;
`automated {selfHeal, prune: false}`, `CreateNamespace=true`, `ServerSideApply=true`. Fusionar la PR
sincroniza. La imagen del daemon se fija por digest en values (subirla = PR a este repo).
