# orca-pods

Orca en Kubernetes por pods, instalable y portable (nace en INFRA-1748). Tres partes:

1. **Daemon** — el servidor Orca y los chats de las mesas en un StatefulSet de una réplica. Su
   estado (`~/.config/orca`, los homes de los bots y sus `~/.claude`) va solo, en un PVC replicado o (modo `s3`) en disco local con copia continua a S3.
   Ni repos ni worktrees.
2. **Workspaces** — la receta de entorno por workspace de Orca (`environmentRecipes`) crea **un pod
   por workspace**: cada uno con su propio PVC (clon, worktree y `~/.claude`) que `destroy` borra.
   Los scripts de la receta viajan con el chart y se montan en el daemon.
3. **Harness** — la imagen lleva Claude Code limpio y el CLI de Orca, **sin harness**. Un
   `managed-settings.json` (ConfigMap) registra el marketplace del harness
   (`extraKnownMarketplaces`) y activa el plugin (`enabledPlugins`); Claude Code lo instala al
   arrancar la sesión. El plugin es otro repo (p. ej. Charlies harness). En producción el
   marketplace y `harness.setup.ref` van atados a la misma ref inmutable (commit o etiqueta) y
   `autoUpdate` no está activo (INFRA-1868): la guarda solo cambia con un despliegue.

Nada del clúster queda fijo en las plantillas: clase de almacenamiento, nodeSelector, imágenes,
marketplace, URL de LiteLLM y nombres de secretos entran por values. La CI lo comprueba.

## Instalar

```bash
helm install orca ./chart/orca-pods -n orca --create-namespace -f mis-values.yaml
```

Values mínimos (todo lo demás tiene default razonable): `image.daemon.repository`,
`image.workspace.repository`, `image.kubectl.downloadUrl`, y —si se usan— `litellm.*`,
`agentgateway.*`, `harness.managedSettings` y `externalSecrets`. `chart/orca-pods/values-test.yaml`
es un ejemplo completo (la instancia de prueba de esta casa).

Los pods de workspace los crea Orca, no Helm: añade a tu proyecto una receta como
`examples/piloto/orca.yaml` (los scripts viven en el daemon en `/opt/orca-pods/recipes/`) y deja
`scripts/orca-vm/k8s-state.json` con `repoUrl` y `repoRef`.

Sin la interfaz de Orca (INFRA-1835), desde el daemon:

```bash
/opt/orca-pods/recipes/orca-pod.sh abrir <carpeta-proyecto> [--id ID] [--env CLAVE=VALOR]
# {"environment":"orca-k8s-pod-…","projectRoot":"/home/orca/repo"}
orca-ide orchestration worker-start --on <environment> --worktree path:<projectRoot> --agent claude --spec-file -
/opt/orca-pods/recipes/orca-pod.sh cerrar <environment>
```

`--env` deja las variables en `.claude/settings.local.json` del pod. Un proyecto que no es un repo (una carpeta de
clones) declara `{"sinRepo": true}` en vez de `repoUrl`: el pod arranca con un repo vacío y la sesión clona lo que
necesite. El botón «nuevo chat» de la app no pasa por aquí: sigue abriendo en el daemon.

Para lanzar el workspace en un MacBook del clúster (INFRA-1794), el proyecto añade `"nodeSite": "<nodo Mac>"`
a ese state file: elegir ese proyecto al crear el workspace es elegir el Mac. Hace falta `macs.configNamespace`
en values, `daemon.state.mode: s3` y que el panel tenga ese Mac encendido y con hueco (`desired.orca_macs`).
El volumen es local de ese Mac mientras corre y su copia a S3 es continua (INFRA-1903,
`<prefijo>/workspaces/<nombre>`); al suspenderlo se sube lo que falte y se libera el disco del Mac, y al
reanudarlo se restaura donde caiga: quitar o cambiar `nodeSite` antes de reanudar lo lleva al clúster o a otro Mac. `destroy` borra también la copia (pod `<nombre>-borrar`, `estado.py borrar`): si quedara, un workspace nuevo con el mismo id la restauraría.
La restauración desde S3 (la del daemon y la de un workspace al reanudar) va acotada (INFRA-1899): `ESTADO_RESTAURAR_HILOS` (1 por defecto) separa su paralelismo del de la subida, los deltas se bajan en tandas por bytes comprimidos (32 MiB, en orden), solo los ficheros de 4 MiB o más hacen `fdatasync` por trozo y al final se hace un `syncfs`; los init que restauran llevan un límite de memoria de 512 Mi (`daemon.state.restoreResources`/`daemon.state.restoreThreads` en el chart).

Lo mismo vale para un **nodo local que no es Mac** (INFRA-1871): `workspace.localNodes` declara cada nodo
con su clase local (`storageClass: local-path`) y, si tiene, su taint (`taint: role=edge:NoSchedule`,
opcional y sin default: sin él no se escribe toleración); un proyecto lo
elige con `"nodeSite": "<nodo>"` en su state file o con `workspace.nodeSelector` fijando
`kubernetes.io/hostname` a ese nodo. El PVC es local-path (reclaim Delete); si la copia falla no se borra y el error
dice que el volumen se queda en el nodo. La restauración deja una marca dentro del volumen (fuera de la copia): si
falta, se repite, y `suspend` no sube un home a medias. Un `nodeSite` que no es local ni Mac usa la clase replicada
del chart, sin copia a S3.

La copia es continua (INFRA-1903): el sidecar `copiar` sube cada cambio a los pocos segundos. Si se pierde el nodo o su
disco, se pierde lo escrito desde la última copia que consta como hecha: unos segundos con S3 bien, y todo lo que lleve
sin subir si S3 está caído. Suspender sube solo lo que falte.

Reanudar una sesión cuyo nodo no responde la abre en otro de `workspace.localNodes`, y para eso borra su volumen. Solo lo
hace si consta que la copia está al día (como mucho faltan los últimos 60 s antes de que el nodo dejara de contestar) y
está entera. Si iba atrasada, si se suspendió sin acabar de copiarse o si no se puede saber, falla, no borra nada y hay que
esperar al nodo. Si ese nodo no va a volver, borra a mano el pod y el PVC de la sesión y reanúdala: se abre desde la última
copia y lo que faltara se pierde. Pon al menos dos nodos en la lista. Lo de `workspace.s3Exclude` (`node_modules`, cachés) no se copia: tras reanudar
desde S3 hay que reinstalarlo. `workspace.s3Resources` son los recursos del sidecar. Con S3 caído la sesión sigue, el
sidecar reintenta (`kubectl logs <pod> -c copiar`) y el pod sale sin Ready hasta que la copia vuelve a estar al día.

`workspace.maxPodsPerNode` limita los pods de workspace vivos por nodo antes de crear nada (el error
dice cuántos hay y qué hacer); `workspace.priorityClassName` y `workspace.resources.limits.cpu` salen de
values. La reserva de memoria por pod es 1Gi. La copia a S3 de los workspaces y de sus pods de copia
(`estado.py`) usa `workspace.s3Threads` procesos (1 por defecto) y un techo de velocidad de curl
`workspace.s3RateLimit` (20 MB/s por defecto, `curl --limit-rate`) para no saturar discos
HDD compartidos; el daemon no los usa.

## Sin servidor Orca: sesiones por SSH (`daemon.sshd`, INFRA-2028)

Con `daemon.sshd.hostKeySecret`, el contenedor principal del daemon no corre `orca serve`: es un sshd sin root en
`daemon.port`, solo con las claves públicas de `daemon.sshd.authorizedKeys`. Un Orca de fuera entra por SSH e instala
allí su propio servidor en el home. `files/sshd/arranque.py` da a cada sesión el entorno del contenedor (PATH, LiteLLM,
`extraEnv`), también a las shells de login. El Secret lleva `ssh_host_ed25519_key`, la misma en cualquier nodo. La imagen
es `image-sesiones/Dockerfile` (`build-sesiones.yml`). Al arrancar borra `~/.orca/orcad.lock`: es de un servidor que murió
con el contenedor anterior y, con él, Orca no arranca otro hasta que se reinicia el nodo. Disco, copia a S3 y sidecars son los del daemon.

## Imágenes

- **Daemon**: la imagen del servidor Orca que mantengas (en esta casa, la que construye
  `k8s-orca-pocharlies`), fijada por digest en values.
- **Workspace**: `image/Dockerfile` de este repo — FROM la del daemon + Claude Code con versión
  fijada y autoactualización apagada (la del plugin sigue activa). La construye `.github/workflows/build.yml`.

## Credenciales

Ninguna credencial en imágenes, chart, scripts ni commits. Los pods consumen Secrets por nombre
(`litellm.secretName`, `agentgateway.secretName`), y estos se gestionan fuera del chart — el chart
puede renderizar los `ExternalSecret` y generadores que le pase values (`externalSecrets`,
`secretGenerators`). El token de git es el Secret `git.secretName`, montado como volumen en cada pod
de workspace (un token que se renueva vale sin reiniciar), nunca en el state file. `git.write`
(`secretName`, `secretKey`, `repo`) añade un token con escritura solo para el repo del workspace.

Por proyecto: el state file de la receta puede traer `gitSecret`, `gitWriteSecret`, `gitWriteRepo`,
`litellmSecret` y `turnoSecret` (token de `/orca/turno` de la fachada, con `turno.fachadaUrl`), que mandan
sobre los de la instancia. La receta comprueba antes de crear el pod ni el PVC que, si el proyecto declara Secrets, su
`repoUrl` es `https://github.com/<workspace.repoOwner>/<repo>`, que `gitSecret` es
`orca-ws-git-<repo>`, que la escritura (`gitWriteSecret`/`gitWriteRepo`, declarada o heredada) es
del mismo repo y que `litellmSecret`/`turnoSecret`, si se piden, están en la lista fija por repo de
la instancia (`workspace.fixedSecrets` en values); si no cuadra, sale con error. El credential
helper solo contesta a `https://github.com`. Un proyecto sin Secrets propios (p. ej. OpenMontage o
`sinRepo`) sigue abriendo con los de la instancia. Las claves ssh del daemon llegan con
`daemon.sshSecret` (copiadas con 0600 a su `~/.ssh`, fuera del estado).

Por rol (INFRA-1867): `jira.accounts` (cuenta Jira → Secret con `username`/`api_token` y opcional `jira_url`) da
al pod abierto con `orca-pod.sh abrir --env JIRA_ROL=<rol> --env JIRA_CUENTA=<cuenta>` solo la credencial Jira
de su cuenta, montada 0400 y en modo estricto (más las de `jira.extraAccounts.<cuenta>`, p. ej. `maker: [qa,
architect]`, para que la sesión del maker entregue esos dictámenes); la cuenta la resuelve el lanzador (`abrir-sesion` de
charlies-harness) con `registro_roles.cuentas()` y la pasa en `JIRA_CUENTA`; sin rol no recibe ninguna. El rol y
la cuenta quedan fijados en las anotaciones del Service, del PVC y del pod al crear: abrir con otro rol (o sin
ninguno) falla diciendo cómo cerrarlo, y `resume` toma la pareja del Service sin mirar el env (que sobrevive al
suspender en local-path; si falta o no lleva anotaciones, falla sin crear nada). `gh` dentro del pod es un envoltorio
que lee el token de lectura o de escritura del proyecto en cada uso (`gh pr create --draft` y
`gh pr ready`, `pr edit`, `pr comment`, `workflow run` y `run rerun` con el de escritura (y `gh pr merge` solo en el pod del chat de una persona), igual que `gh api repos/<repo del pod>/statuses/<sha>`, la firma de
`company-aprobar`, que necesita `statuses: write` en ese token; `gh pr checks` y `company-aprobar estado` con el de
lectura).

## Panel de sesiones

Con `panel.url` y `panel.tokenFile`, cada pod de workspace sirve al panel de la casa las sesiones de Claude que viven en
su disco: descarga el exportador del propio panel (`<url>/exportador.py`) y lo deja en el puerto `exportador` (19915),
que es por el que el panel descubre el pod. El token es propio de cada pod (HMAC-SHA256 del compartido con su nombre) y
no sale del daemon, como el compartido: el pod solo lleva su SHA-256. Si el panel no contesta, la sesión arranca igual.
Sin `panel.url` no se expone nada.

## Prueba en esta casa

Application `orca-pods-test` (repo `k8s-gitops-pocharlies`, tronco `deploy/prod`) instala el chart
en el namespace `orca-pods-test` con `values-test.yaml` como segunda instancia. `orca-atlantic` y
`paseo-home` no se tocan.

### Del modo pvc al modo s3

`daemon.state.mode: s3` quita los `volumeClaimTemplates` del StatefulSet, un campo que Kubernetes no
deja editar: ArgoCD no puede aplicarlo sobre el StatefulSet existente. El paso, una vez:

1. Fusionar la PR con `mode: s3` y `seedClaim` = el PVC del modo pvc (`home-<release>-daemon-0`).
2. `kubectl -n <ns> delete statefulset <release>-daemon --cascade=orphan` (el pod sigue vivo) y
   sincronizar: el StatefulSet nuevo adopta el pod y lo sustituye por uno en modo s3, que se siembra
   del PVC porque S3 está vacío.
3. Comprobado el estado en S3, otra PR quita `seedClaim` (el PVC queda Retain como vuelta atrás).

Vuelta atrás: `mode: pvc` y el mismo paso 2; el PVC viejo no se ha tocado (la semilla es de solo
lectura).

### Lo que el modo s3 necesita fuera del chart

- **Techo de la copia** (`daemon.state.s3.maxBytes`, en bytes) y **tiempo de un PUT**
  (`daemon.state.s3.putTimeout`, en segundos): obligatorios con `mode: s3`, sin valor por defecto en
  el chart (ni «sin techo» ni una cifra que bloquee la copia de un home real). El techo cuenta la suma
  comprimida de las partes: si lo pasa, la copia no se publica y el vigilante sale con error (el pod no
  queda listo). La cifra de producción del techo es la que fije Dani (criterio A11 de INFRA-1774); las de la
  instancia de prueba (30 GiB y 300 s en `values-test.yaml`) son holgadas.
- **Las bases SQLite vivas** (`daemon.state.databases`): las que Orca y los agentes escriben con el daemon en
  marcha. Una que falte en la lista se copia como un fichero cualquiera y puede quedar a medias; el log de
  `estado-vigilar` avisa («SQLite en uso fuera de ESTADO_BASES»).
- **Credenciales fuera de la copia** (`daemon.state.exclude`): las que el home tenga en ficheros se listan por
  su ruta (`/.netrc`, `.config/gh`). Una carpeta excluida no se recorre, y de una SQLite excluida tampoco se
  copian sus `-wal`, `-shm` y `-journal`.
- **Watches de inotify**: uno por carpeta del home. `fs.inotify.max_user_watches` del nodo es por usuario (el
  1000) y lo comparten todos sus pods; si se agota, `estado-vigilar` sale con error.
- **Un prefijo por daemon** (`daemon.state.s3.prefix`, por defecto el nombre del release). Un segundo daemon con el
  mismo prefijo restaura el home del primero y le quita la copia: el vigilante del primero sale con error.
- **Versionado de objeto en el bucket** (lo activa quien administra el bucket, no el chart):
  versionado activado y una regla de ciclo de vida que conserve unos días las versiones no corrientes de
  `<prefijo>/`. Es lo único que recupera una copia anterior (la versión vieja de `manifiesto.json` y las
  partes que nombra) tras una mala; las bases ya guardan 14 días por Litestream.
- **Mover el daemon de nodo** (sin `homeClaim`; con él, ver «Disco fijo»): el camino soportado es el desalojo normal (SIGTERM → última subida →
  pod nuevo). Un `delete pod --force` con el nodo vivo deja dos vigilantes: el pod nuevo firma la copia al
  restaurar, el viejo sale con error en su siguiente subida y el nuevo sube cuando caduca su lease (30 s).
- **Volver a una versión del chart con el tar único** (`ficheros.tar.gz`): no lee el formato de ahora.

### Disco fijo (`daemon.state.homeClaim`)

| Value | Qué es |
|---|---|
| `daemon.state.homeClaim` | Nombre del PVC del home. Vacío (por defecto) = `emptyDir`. |
| `daemon.state.homeStorageClass` | Su StorageClass, obligatoria con `homeClaim`: una local que retenga. |
| `daemon.priorityClassName` | PriorityClass del pod del daemon; vacío = ninguna. |

El chart crea el PVC (RWO, pide `localSize`) y ni Helm ni ArgoCD lo borran. El pod queda atado al nodo del
volumen: fíjalo con `daemon.affinity` obligatoria, para que el primer arranque no lo cree en otro. Un reinicio
arranca con su disco sin restaurar. Cada arranque lee el manifiesto: con S3 caído no arranca.

- **Entrar en la reserva** (lo decide una persona): `homeClaim: ""` y la afinidad del nodo de reserva; restaura
  de S3 como sin disco fijo. Solo si el nodo del disco no contesta, además `delete pod --force --grace-period=0`.
- **Volver**: siempre un nombre nuevo en `homeClaim` (volumen vacío, restaura de S3). Con el volumen anterior el init sale
  con error «disco viejo»; ese volumen se queda hasta que alguien lo borre.
- `estado.py restaurar`, `subir` y `reclamar` contra el prefijo del daemon, desde otro sitio, firman el
  manifiesto: el siguiente arranque ve el disco como viejo.

### Llevar un home existente a S3

`estado.py subir` hace una copia entera de un home **parado**, con sus SQLite dentro, en el prefijo que diga
`ESTADO_PREFIJO`; el daemon que arranque con ese prefijo la restaura. Se ejecuta en un Job con el volumen en
solo lectura y el entorno de `estado-vigilar`, menos `ESTADO_BASES`. Repetirla sustituye la copia; `estado.py
borrar` vacía el prefijo (también las réplicas de Litestream).

Véase `ARCHITECTURE.md`.
