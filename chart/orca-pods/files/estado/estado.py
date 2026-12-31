"""Estado del daemon en S3 (INFRA-1774, INFRA-1776): el home vive en disco local del nodo y se copia a S3.

Litestream replica las bases SQLite de ESTADO_BASES. Este script lleva el resto del home en partes tar.gz
inmutables, `<prefijo>/objetos/<generación>/<parte>`:

  - la base: una foto del home entero, en partes que se suben y se bajan en paralelo;
  - los deltas, en orden: lo que ha cambiado desde el anterior (ficheros enteros, el trozo nuevo de los que solo
    crecen y la lista de borrados).

`<prefijo>/manifiesto.json` dice qué partes forman la copia y se escribe el último: lo que no está en él no
cuenta. Cuando los deltas pesan demasiado, un proceso aparte hace otra base sin parar los deltas.

  restaurar  initContainer: abre base y deltas en el home. Sin manifiesto lee el tar único del formato anterior
             (`ficheros.tar.gz`) y, con S3 vacío, copia la semilla (ESTADO_SEMILLA). Deja en ESTADO_LISTA_DB las
             bases que restaura después Litestream. En modo workspace escribe al final la marca
             `.orca-pods-estado/restaurado` dentro del volumen y, si ya está, no restaura: así una restauración
             cortada se repite entera y un home ya bueno no se pisa con una copia vieja de S3. `vigilar` y `subir`
             en modo workspace sin la marca salen con error y no tocan S3. La marca no va en la copia (PROPIO se
             excluye). En el daemon, un disco cuyo índice ya tiene escritor no se restaura si el manifiesto es suyo (o no
             hay manifiesto); si es de otro, o S3 no contesta, sale con error (INFRA-1915: disco fijo que se quedó atrás).
  vigilar    sidecar: sube un delta con lo que inotify ve cambiar (sin reloj: espera eventos) y al recibir SIGTERM;
             una subida fallida se reintenta. Lanza Litestream y lo relanza cuando cambian las bases.
  subir      copia de un home parado (un workspace que se suspende, INFRA-1794; el traslado de un home): una base
             con todo, SQLite incluidas, y suelta el lease. En un workspace con índice (INFRA-1903) sube solo lo que
             `vigilar` no llegó a subir y comprueba la copia. Su volumen se borra solo si sale.
  extraer    como `restaurar` sobre un disco vacío, pero sin reclamar la copia: ensayo con el vigilante vivo.
  foto       INFRA-1923: copia coherente de cada base de la copia (API de backup de SQLite), comprimida y por trozos,
             en `<prefijo>/foto/<sello>/`; su manifiesto, el último. No toca el lease ni el resto de la copia.
  bajar-foto la última foto entera, en el home (vacío).
  reclamar   antes de descartar un volumen (INFRA-1903): sale con error si la copia de S3 no está entera y, si lo está, la
             firma: el vigilante de ese volumen, si sigue vivo, ya no puede publicar que se está borrando.
  borrar     destroy de un workspace (INFRA-1794): con su lease, borra su copia.

En modo workspace (INFRA-1903) no hay Litestream: cada SQLite va en las partes como una foto coherente (API de backup de
SQLite), sin sus -wal, -shm y -journal.

Un solo escritor: el fence real es el lease `<prefijo>/ficheros.lock` (If-None-Match / If-Match; el `lock.json`
de `litestream replicate` 0.5.14 no lo toma este script) y el manifiesto, que se escribe con If-Match y lleva el
nombre de su escritor. El dueño del lease y del manifiesto es el único dueño de Litestream: `vigilar` toma el
lease y comprueba que el manifiesto es suyo antes de arrancar Litestream (si el lease es de otro espera a que
caduque o lo suelte), lo renueva y comprueba el manifiesto mientras Litestream vive, y si el lease falla o el
manifiesto ya es de otro termina `Replica` e `Intermedia` y sale con error. `restaurar` firma el manifiesto antes
de leerlo: un vigilante anterior que siga vivo ya no puede publicar y sale con error.
Una copia mayor que ESTADO_MAX_BYTES no se publica y el vigilante sale con error.
Con ESTADO_SOLO (INFRA-1923) la copia es una lista cerrada de rutas del home.

Biblioteca estándar, curl (firma SigV4 de curl; la credencial va por stdin, nunca en argv) y, para la copia intermedia,
sqlite3_rsync y node.
"""

import concurrent.futures
import contextlib
import ctypes
import datetime
import errno
import fnmatch
import gzip
import hashlib
import html
import io
import json
import multiprocessing
import os
import re
import select
import shutil
import signal
import socket
import sqlite3
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.parse

HOME = os.environ.get("ESTADO_HOME", "/home/orca")
PROPIO = ".orca-pods-estado"  # carpeta de este script en el home; nunca va en la copia
LISTA_DB = os.environ.get("ESTADO_LISTA_DB", os.path.join(HOME, PROPIO, "dbs.txt"))
SEMILLA = os.environ.get("ESTADO_SEMILLA", "")
WORKSPACE = os.environ.get("ESTADO_MODO_WORKSPACE") == "1"

ESPERA_RAFAGA = 2.0  # segundos sin eventos antes de subir: agrupa una ráfaga de escrituras
ESPERA_MAXIMA = 10.0  # con cambios seguidos, sube igual pasado este tiempo (si no, nunca subiría)
PARTE_BYTES = 256 * 2 ** 20  # datos por parte, sin comprimir; un fichero mayor va en varias
PARTE_FICHEROS = 20000
RUTAS_POR_DELTA = 200000  # las demás, en el siguiente: acota la memoria
DELTAS_MINIMO = 2 ** 30  # otra base cuando los deltas pasan de esto y de un cuarto de la base…
# …o de estos bytes, si son más que ese cuarto y caben bajo el techo (la copia de respaldo, INFRA-1923).
DELTAS_BYTES = int(os.environ.get("ESTADO_DELTAS_BYTES") or 0)
DELTAS_NUMERO = 10000  # …o son tantos que alargan la restauración
ESPERA_BASE = 600.0  # segundos hasta volver a intentar una base que ha fallado
# INFRA-1923: una base cambiada este rato después de lo último que Litestream subió de ella está parada. Se mira en S3
# como mucho cada tanto, al publicar ficheros: las métricas de Litestream no cuentan lo que no llega a subir.
BASE_PARADA = 300.0
# INFRA-1871: procesos y techo de velocidad de la copia. El chart los baja en los pods de workspace y sus
# pods de copia (discos HDD compartidos); el daemon usa los de siempre.
HILOS = int(os.environ.get("ESTADO_HILOS") or min(8, os.cpu_count() or 1))
LIMITE = os.environ.get("ESTADO_LIMITE", "")  # --limit-rate de curl (p. ej. 20M); vacío = sin techo
# INFRA-1899: la restauración tiene su propio paralelismo, aparte del de la subida (HILOS), para que un home
# grande no llene el disco del nodo de páginas sucias. No pasa de HILOS y nunca es menos de 1.
HILOS_RESTAURAR = max(1, min(HILOS, int(os.environ.get("ESTADO_RESTAURAR_HILOS") or HILOS)))
# INFRA-1899: solo los ficheros grandes hacen fdatasync al restaurarse; los pequeños quedan al límite de memoria
# del init y a un único syncfs al final. Las tandas de deltas se acotan por bytes comprimidos, no por número.
FDATASYNC_MIN = 4 * 2 ** 20
DELTAS_TANDA_BYTES = 32 * 2 ** 20
DELTAS_TANDA_MAX = 1000
LITESTREAM = os.environ.get("ESTADO_LITESTREAM", "")  # binario; vacío = este proceso no lo lleva (los tests)
RETENCION = os.environ.get("ESTADO_RETENCION") or "336h"  # historial de cada base en S3
# Carpeta de las réplicas bajo el prefijo. Otra que `db` empieza una historia nueva (INFRA-1923): con ella, el estado
# local de Litestream va aparte, para no continuar el de la anterior.
REPLICAS = os.environ.get("ESTADO_REPLICAS") or "db"
# INFRA-1923: al arrancar, Litestream copia la base entera con el candado de escritura tomado (23-12: un minuto de Orca
# bloqueado con 5,9 GB). Con RSYNC (sqlite3_rsync 3.53 o posterior), las bases que pasan de UMBRAL_COPIA no se abren nunca
# con él: cada una se copia a COPIAS en su propio ciclo y Litestream replica la copia, en otra carpeta. La pausa de cada
# base es FACTOR_COPIA veces lo que tardó su última pasada, entre PAUSA_MIN y PAUSA_MAX: las de 100 MB van casi al día y la
# de varios GB no está leyendo el disco sin parar.
RSYNC = os.environ.get("ESTADO_RSYNC") or shutil.which("sqlite3_rsync") or ""
UMBRAL_COPIA = int(os.environ.get("ESTADO_UMBRAL_COPIA") or 0)  # 0 = sin copia intermedia
FACTOR_COPIA = float(os.environ.get("ESTADO_FACTOR_COPIA") or 7)
PAUSA_MIN = float(os.environ.get("ESTADO_PAUSA_MIN") or 10)
PAUSA_MAX = float(os.environ.get("ESTADO_PAUSA_MAX") or 300)
COPIAS = PROPIO + "/copias"
# sqlite3_rsync deja la copia igual que la viva: si Litestream no ha abierto nunca la viva, sin sus tablas. Van en la copia.
TABLAS_LITESTREAM = ("CREATE TABLE IF NOT EXISTS _litestream_seq (id INTEGER PRIMARY KEY, seq INTEGER)",
                     "CREATE TABLE IF NOT EXISTS _litestream_lock (id INTEGER)")
MAX_BYTES = int(os.environ.get("ESTADO_MAX_BYTES") or 0)  # techo de la copia; 0 = sin techo (solo tests)
PUT_TIMEOUT = int(os.environ.get("ESTADO_PUT_TIMEOUT") or 0)  # segundos de un PUT; 0 = sin límite
LEASE_TTL = 30  # segundos, el TTL por defecto del lease de Litestream
LEASE_PETICION = 5  # segundos como mucho por petición al lease: una renovación (2) cabe en TTL/3
ESCRITOR = "{}-{}".format(socket.gethostname(), os.urandom(4).hex())  # dueño del lease y del manifiesto


def aviso(texto):
    print("estado: " + texto, file=sys.stderr, flush=True)


def patrones(lista):
    """Función ruta relativa → bool. Un patrón con `/` es una ruta desde el home; sin ella, el nombre de un
    fichero o directorio en cualquier sitio. En los dos, `*` también cruza `/`."""
    exactos, globs = {False: set(), True: set()}, {False: [], True: []}
    for p in filter(None, map(str.strip, lista)):
        ruta = "/" in p
        p = p.strip("/")
        if re.search(r"[*?[]", p):
            globs[ruta].append(fnmatch.translate(p))
        else:
            exactos[ruta].add(p)
    globs = {k: re.compile("|".join(v) or "(?!)") for k, v in globs.items()}

    def casa(rel):
        nombre = rel.rpartition("/")[2]
        return (rel in exactos[True] or nombre in exactos[False]
                or bool(globs[True].match(rel) or globs[False].match(nombre)))
    return casa


SUFIJOS_DB = ("", "-wal", "-shm", "-journal")


def base_de(rel):
    """La base SQLite a la que pertenece un fichero -wal, -shm o -journal; los demás, ellos mismos."""
    return re.sub(r"-(wal|shm|journal)$", "", rel)


EXCLUIR_BASE = ["*.sock", "lost+found", PROPIO]
if not WORKSPACE:
    # Lo que escriben los procesos vivos del daemon. Los demás `*.lock` son de los repos (yarn.lock, bun.lock…).
    EXCLUIR_BASE += ["*.tmp", "*-litestream", ".config/orca/*.lock", ".config/orca/*.pid"]
else:
    # De un git en marcha: restaurado, un lock sin dueño deja el repo bloqueado, y un pack a medias se subiría entero en
    # cada ráfaga de un clone.
    EXCLUIR_BASE += ["*/.git/*.lock", "*/.git/objects/*tmp*"]
_excluido = patrones(EXCLUIR_BASE + os.environ.get("ESTADO_EXCLUIR", "").split(","))
es_db = patrones(os.environ.get("ESTADO_BASES", "").split(","))
# INFRA-1923: lista cerrada. Con ella solo va lo que cuelga de estas rutas desde el home; lo que aparezca fuera después
# de arrancar tampoco entra. Cada tramo admite comodines, que aquí no cruzan `/`. Vacía = todo lo no excluido.
SOLO = [p.strip().strip("/").split("/") for p in os.environ.get("ESTADO_SOLO", "").split(",") if p.strip()]


def en_lista(rel, es_dir):
    """Dentro de una ruta de SOLO o, si es una carpeta, camino de una."""
    partes = rel.split("/")
    return not SOLO or any((es_dir or len(partes) >= len(p)) and all(map(fnmatch.fnmatchcase, partes, p))
                           for p in SOLO)
# Lo que solo se escribe por el final: del que ya está en S3 se sube solo el trozo nuevo.
solo_crece = patrones([".claude/projects/*.jsonl", ".codex/sessions/*.jsonl", "*.log"])


def excluido(rel):
    """No va en la copia. Una SQLite excluida se lleva sus -wal, -shm y -journal: tienen sus datos."""
    return _excluido(rel) or _excluido(base_de(rel))


def firma(st):
    """Lo que distingue dos versiones de una entrada; de un directorio solo cuentan que exista y sus permisos."""
    if stat.S_ISDIR(st.st_mode):
        return "d{:o}".format(st.st_mode)
    return "{}:{}:{}:{:o}".format(st.st_ino, st.st_size, st.st_mtime_ns, st.st_mode)


def listar(d):
    """{nombre: DirEntry} de un directorio del home, sin lo excluido; vacío si ya no está, None si es ilegible."""
    try:
        with os.scandir(os.path.join(HOME, d)) as entradas:
            return {e.name: e for e in entradas if not excluido(os.path.join(d, e.name))
                    and en_lista(os.path.join(d, e.name), e.is_dir(follow_symlinks=False))}
    except (FileNotFoundError, NotADirectoryError):
        return {}
    except PermissionError as e:
        aviso("directorio ilegible, no se copia: {}".format(e))
        return None


def abrir_fichero(rel):
    """Un fichero del home, para leerlo, sin seguir enlaces en ningún tramo de la ruta: quien escribe en el home puede
    cambiar una carpeta por un enlace a /proc/self entre que se planifica y se lee, y la copia se llevaría la credencial
    de S3 de este proceso."""
    *carpetas, nombre = rel.split("/")
    d = os.open(HOME, os.O_PATH | os.O_DIRECTORY)
    try:
        for carpeta in carpetas:
            siguiente = os.open(carpeta, os.O_PATH | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=d)
            os.close(d)
            d = siguiente
        return open(nombre, "rb", opener=lambda n, _: os.open(
            n, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=d))
    finally:
        os.close(d)


def es_sqlite(rel):
    try:
        with abrir_fichero(rel) as f:
            return f.read(16) == b"SQLite format 3\0"
    except OSError:
        return False


def con_foto(rel):
    """En un workspace, una SQLite: sube como foto coherente y no como un fichero más, que podría ir a medias."""
    return WORKSPACE and es_sqlite(rel)


def auxiliar(rel):
    """El -wal, -shm o -journal de una SQLite que va como foto: lo que tenga ya va en ella."""
    return base_de(rel) != rel and con_foto(base_de(rel))


FIRMA_FOTO = "sqlite:"


def firma_foto(rel, st):
    """La de una SQLite: también cambia con lo que haya en su -wal."""
    try:
        wal = os.lstat(os.path.join(HOME, rel + "-wal"))
    except OSError:
        wal = None
    return FIRMA_FOTO + firma(st) + ("+" + firma(wal) if wal and wal.st_size else "")


def foto_sqlite(rel, estricta=False):
    """Fichero temporal con una copia coherente de una SQLite, aunque otro proceso la esté escribiendo. La que SQLite no
    puede leer va tal cual; con `estricta`, es un error."""
    foto, conexiones = tempfile.NamedTemporaryFile(), []

    def ocupada(estado, *_):
        if estado in (sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED):  # sin esto, backup() reintenta para siempre
            raise sqlite3.OperationalError("database is locked")

    try:
        uri = "file:{}?mode=rw".format(urllib.parse.quote(os.fsencode(os.path.join(HOME, rel))))
        conexiones.append(sqlite3.connect(uri, uri=True))
        conexiones.append(sqlite3.connect(foto.name))
        conexiones[1].execute("PRAGMA synchronous=OFF")
        conexiones[0].backup(conexiones[1], progress=ocupada)
    except sqlite3.Error as e:
        if estricta:
            foto.close()
            raise
        aviso("SQLite que no se puede leer, va tal cual: {!r}: {}".format(rel, e))
        foto.close()
        foto = abrir_fichero(rel)
    finally:
        for con in conexiones:
            con.close()
    return foto


def admitida(rel):
    """Ni la ruta ni ninguna de las carpetas en que está son de las excluidas."""
    partes = rel.split("/")
    return en_lista(rel, False) and not any(excluido("/".join(partes[:i])) for i in range(1, len(partes) + 1))


def replicada(rel):
    """Lo lleva Litestream: una base SQLite de ESTADO_BASES o uno de sus ficheros auxiliares."""
    return es_db(base_de(rel)) and es_sqlite(base_de(rel))


def recorrer():
    """(ruta, stat) de todo lo del home que va en la copia."""
    pila = [""]
    while pila:
        d = pila.pop()
        for nombre, e in (listar(d) or {}).items():
            rel = os.path.join(d, nombre)
            try:
                st = e.stat(follow_symlinks=False)
            except FileNotFoundError:
                continue  # borrado entre medias
            if stat.S_ISDIR(st.st_mode):
                pila.append(rel)
            if not replicada(rel) and not auxiliar(rel):
                yield rel, st


# --- índice ---------------------------------------------------------------------------------------

class Indice:
    """Qué hay en S3 de cada ruta: su firma y, si solo crece, la huella de su cola. Vive junto al home. Se escribe
    después de publicar: tras un corte puede ir por detrás de S3 (se vuelve a subir algo), nunca por delante."""

    def __init__(self, nuevo=False):
        os.makedirs(os.path.join(HOME, PROPIO), exist_ok=True)
        ruta = os.path.join(HOME, PROPIO, "indice.db")
        if nuevo:
            for sufijo in ("", "-wal", "-shm"):
                quitar(ruta + sufijo)
        self.con = sqlite3.connect(ruta)
        self.con.executescript(
            "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;"
            "CREATE TABLE IF NOT EXISTS meta (clave TEXT PRIMARY KEY, valor TEXT);"
            "CREATE TABLE IF NOT EXISTS rutas (dir BLOB, nombre BLOB, firma TEXT, cola TEXT,"
            " PRIMARY KEY (dir, nombre)) WITHOUT ROWID")

    def meta(self, clave):
        fila = self.con.execute("SELECT valor FROM meta WHERE clave = ?", (clave,)).fetchone()
        return fila and fila[0]

    def poner_meta(self, **valores):
        with self.con:
            self.con.executemany("REPLACE INTO meta VALUES (?, ?)", valores.items())

    def hijos(self, d):
        """{nombre: firma} de lo que hay en S3 de un directorio."""
        return {os.fsdecode(n): f for n, f in self.con.execute(
            "SELECT nombre, firma FROM rutas WHERE dir = ?", (os.fsencode(d),))}

    def fila(self, rel):
        d, _, nombre = os.fsencode(rel).rpartition(b"/")
        return self.con.execute("SELECT firma, cola FROM rutas WHERE dir = ? AND nombre = ?",
                                (d, nombre)).fetchone() or (None, None)

    def subarbol(self, rel):
        d = os.fsencode(rel)
        return [os.fsdecode(b"/".join(f)) for f in self.con.execute(
            "SELECT dir, nombre FROM rutas WHERE dir = ? OR (dir > ? AND dir < ?)", (d, d + b"/", d + b"0"))]

    def guardar(self, filas, borradas=()):
        with self.con:
            self.con.executemany("DELETE FROM rutas WHERE dir = ? AND nombre = ?",
                                 (os.fsencode(r).rpartition(b"/")[::2] for r in borradas))
            self.con.executemany("REPLACE INTO rutas VALUES (?, ?, ?, ?)",
                                 (os.fsencode(r).rpartition(b"/")[::2] + (f, c) for r, f, c in filas))


# --- partes (tar.gz) ------------------------------------------------------------------------------

BORRADOS = PROPIO + "/borrados.json"  # primera entrada de una parte: rutas que ya no existen
COLA = 4096  # bytes finales que identifican por dónde sigue un fichero que crece


def huella(datos):
    return hashlib.sha256(datos).hexdigest()


def leer_cola(f, hasta):
    """Los últimos COLA bytes de los `hasta` primeros."""
    desde = max(0, hasta - COLA)
    f.seek(desde)
    return f.read(hasta - desde)


def huella_de(rel, hasta):
    """La huella de la cola de los `hasta` primeros bytes de un fichero; None si no se puede leer."""
    try:
        with abrir_fichero(rel) as f:
            return huella(leer_cola(f, hasta))
    except OSError:
        return None


class Lector:
    """Lectura que no se queda corta: si el fichero encoge a media copia rellena con ceros, para no romper el tar (ese
    cambio lo ve inotify y el fichero va entero en el delta siguiente). Recuerda los últimos bytes leídos."""

    def __init__(self, f, cola):
        self.f, self.cola = f, cola

    def read(self, n):
        datos = self.f.read(n).ljust(n, b"\0")
        self.cola = (self.cola + datos[-COLA:])[-COLA:]
        return datos


def trozos(rel, st, desde=0, cola=None):
    """Registros (ruta, firma, desde, hasta, total, cola) de una entrada: uno, o varios si el fichero no cabe en una
    parte. Con `cola`, huella de lo que ya hay en S3 hasta `desde`, solo van los bytes nuevos."""
    if not (stat.S_ISREG(st.st_mode) or stat.S_ISDIR(st.st_mode) or stat.S_ISLNK(st.st_mode)):
        return  # sockets, fifos
    total = st.st_size if stat.S_ISREG(st.st_mode) else 0
    if con_foto(rel):
        yield rel, firma_foto(rel, st), 0, total, total, None
        return
    while True:
        hasta = min(total, desde + PARTE_BYTES)
        yield rel, firma(st), desde, hasta, total, cola
        desde, cola = hasta, None
        if desde == total:
            return


def lotes(registros):
    """Reparte los registros en partes de hasta PARTE_BYTES y PARTE_FICHEROS."""
    lote, tam = [], 0
    for r in registros:
        largo = r[3] - r[2]
        if lote and (tam + largo > PARTE_BYTES or len(lote) >= PARTE_FICHEROS):
            yield lote
            lote, tam = [], 0
        lote.append(r)
        tam += largo
    if lote:
        yield lote


def empaquetar(destino, lote, borrados=()):
    """Escribe una parte y devuelve las filas del índice de lo que lleva. La firma es la de cuando se planificó: si el
    fichero cambia después, no coincide y vuelve a subir."""
    filas = []
    with tarfile.open(destino, "w:gz", compresslevel=1, copybufsize=2 ** 20) as tar:
        if borrados:
            datos = json.dumps(borrados).encode()
            info = tarfile.TarInfo(BORRADOS)
            info.size = len(datos)
            tar.addfile(info, io.BytesIO(datos))
        for rel, firma_, desde, hasta, total, cola in lote:
            ruta, info, nueva = os.path.join(HOME, rel), tarfile.TarInfo(rel), None
            try:
                st = os.lstat(ruta)
                info.mode, info.mtime = stat.S_IMODE(st.st_mode), int(st.st_mtime)
                if stat.S_ISLNK(st.st_mode):
                    info.type, info.linkname = tarfile.SYMTYPE, os.readlink(ruta)
                    tar.addfile(info)
                elif stat.S_ISDIR(st.st_mode):
                    info.type = tarfile.DIRTYPE
                    tar.addfile(info)
                elif firma_.startswith(FIRMA_FOTO):
                    with foto_sqlite(rel) as f:
                        info.size = os.fstat(f.fileno()).st_size
                        tar.addfile(info, Lector(f, b""))
                else:
                    with abrir_fichero(rel) as f:
                        lector = Lector(f, leer_cola(f, desde))
                        if cola and huella(lector.cola) != cola:
                            continue  # reescrito después de planificarlo: el delta siguiente lo lleva entero
                        info.size = hasta - desde
                        if info.size != total:
                            info.pax_headers = {"ORCA.desde": str(desde), "ORCA.total": str(total)}
                            if cola:
                                info.pax_headers["ORCA.cola"] = cola
                        f.seek(desde)
                        tar.addfile(info, lector)
                        if solo_crece(rel):
                            nueva = huella(lector.cola)
            except io.UnsupportedOperation:
                continue  # cambiado por una tubería entre medias
            except OSError as e:
                if e.errno in (errno.EACCES, errno.EPERM):
                    aviso("ilegible, no se copia: {}".format(e))
                elif e.errno not in (errno.ENOENT, errno.ENOTDIR, errno.EISDIR, errno.EINVAL, errno.ELOOP):
                    raise
                continue  # borrado o cambiado por otra cosa entre medias: inotify lo ve
            filas.append((rel, firma_, nueva))
    return filas


def quitar(ruta):
    try:
        if stat.S_ISDIR(os.lstat(ruta).st_mode):
            shutil.rmtree(ruta)
        else:
            os.unlink(ruta)
    except FileNotFoundError:
        pass


def _dentro(ruta):
    base = os.path.realpath(HOME)
    return os.path.commonpath([base, os.path.realpath(ruta)]) == base


class Abridor:
    """Aplica partes sobre el home. Lo que baja de S3 no es de fiar: cada carpeta por la que se escribe es un directorio
    de verdad (si hay otra cosa, se sustituye), así que nada sale del home a través de un enlace. Los enlaces que
    apuntan fuera y lo excluido se ignoran."""

    def __init__(self, aplazar_enlaces=False):
        # Las partes de una base se abren en paralelo: sus enlaces se crean al final, cuando ya no se escribe nada.
        self.aplazar, self.enlaces = aplazar_enlaces, []
        self.modos = {}  # permisos que no dejan escribir (directorios, ficheros en trozos): se ponen al final
        self.carpetas = {}  # ruta → se puede escribir dentro
        self.rotos = set()  # ficheros con un trozo que no encaja y sin una copia entera posterior

    def carpeta(self, rel):
        if rel not in self.carpetas:
            self.carpetas[rel] = rel == "" or (self.admite(rel) and self.crear_carpeta(os.path.join(HOME, rel)))
        return self.carpetas[rel]

    def admite(self, rel):
        """Ruta relativa sin `..`, no excluida, y su carpeta tampoco. Deja hecha su carpeta."""
        if os.path.isabs(rel) or os.path.normpath(rel) != rel or rel.split("/")[0] in ("..", ".") or excluido(rel):
            aviso("entrada ignorada (excluida o fuera del home): " + repr(rel))
            return False
        return self.carpeta(os.path.dirname(rel))

    def borrar(self, rel):
        carpeta = os.path.join(os.path.realpath(HOME), os.path.dirname(rel)).rstrip("/")
        if os.path.isabs(rel) or os.path.basename(rel) in ("", ".", "..") or os.path.realpath(carpeta) != carpeta:
            return  # ya no está, o se llegaría a través de un enlace
        quitar(os.path.join(carpeta, os.path.basename(rel)))
        self.olvidar(rel)

    def crear_carpeta(self, ruta):
        try:
            os.mkdir(ruta)
        except FileExistsError:
            modo = os.lstat(ruta).st_mode
            if not stat.S_ISDIR(modo):
                quitar(ruta)
                os.mkdir(ruta)
            elif modo & 0o700 != 0o700:
                os.chmod(ruta, modo | 0o700)  # de una restauración que se cortó
        return True

    def olvidar(self, rel):
        """`rel` deja de ser (o puede dejar de ser) una carpeta ya comprobada."""
        if self.carpetas.pop(rel, False):
            self.carpetas.clear()

    def modo(self, rel, modo, minimo):
        self.modos.pop(rel, None)
        if modo & minimo != minimo:
            self.modos[rel] = modo
        return modo | minimo

    def abrir(self, origen):
        with tarfile.open(origen, "r:gz") as tar:
            for m in tar:
                if m.name == BORRADOS:
                    for rel in json.loads(tar.extractfile(m).read()):
                        self.borrar(rel)
                elif m.name == PROPIO + "/dbs.txt":  # solo en el formato anterior
                    guardar_lista(tar.extractfile(m).read().decode().split("\n"))
                elif m.isdir():
                    if self.carpeta(m.name):
                        os.chmod(os.path.join(HOME, m.name), self.modo(m.name, m.mode, 0o700))
                elif not (m.isreg() or m.issym()):
                    aviso("entrada ignorada (tipo no admitido): " + repr(m.name))
                elif self.admite(m.name):
                    if m.isreg():
                        self.fichero(tar, m)
                    elif self.aplazar:
                        self.enlaces.append((m.name, m.linkname))
                    else:
                        self.enlace(m.name, m.linkname)

    def fichero(self, tar, m):
        ruta, trozo = os.path.join(HOME, m.name), m.pax_headers
        desde, total = int(trozo.get("ORCA.desde", 0)), int(trozo.get("ORCA.total", m.size))
        en_trozos = "ORCA.total" in trozo
        previo = os.lstat(ruta).st_mode if os.path.lexists(ruta) else None
        if en_trozos and previo is not None and stat.S_ISREG(previo):
            os.chmod(ruta, previo | 0o600)
        elif previo is not None:
            quitar(ruta)
            self.olvidar(m.name)
        with open(os.open(ruta, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600), "r+b") as f:
            if not en_trozos:
                self.rotos.discard(m.name)
            elif "ORCA.cola" in trozo and huella(leer_cola(f, desde)) != trozo["ORCA.cola"]:
                self.rotos.add(m.name)
            f.seek(desde)
            shutil.copyfileobj(tar.extractfile(m), f, 2 ** 20)
            f.truncate(total)
            # Los demás trozos se escriben después o a la vez: hasta el final no se queda sin permiso de escritura.
            os.fchmod(f.fileno(), self.modo(m.name, m.mode, 0o600 if en_trozos else 0))
            # INFRA-1899: los ficheros grandes salen a disco (cada trozo) antes de cerrarse; los pequeños no hacen
            # fdatasync por fichero: sus páginas sucias las acota el límite de memoria del init y el syncfs final.
            if total >= FDATASYNC_MIN:
                f.flush()
                os.fdatasync(f.fileno())
        os.utime(ruta, (m.mtime, m.mtime))

    def enlace(self, rel, destino):
        ruta = os.path.join(HOME, rel)
        if not _dentro(os.path.join(os.path.dirname(ruta), destino)):
            return aviso("entrada ignorada (enlace que sale del home): {!r} -> {!r}".format(rel, destino))
        quitar(ruta)
        self.olvidar(rel)
        os.symlink(destino, ruta)

    def poner_enlaces(self, enlaces):
        for rel, destino in enlaces:
            if self.admite(rel):
                self.enlace(rel, destino)

    def terminar(self):
        for rel, modo in self.modos.items():
            ruta = os.path.join(HOME, rel)
            if os.path.lexists(ruta) and not os.path.islink(ruta):
                os.chmod(ruta, modo)
        for rel in sorted(self.rotos):
            aviso("ERROR: {!r} restaurado con un trozo que no encaja: revisar ese fichero".format(rel))


def grande(rel):
    """Va por la copia intermedia: pasa del umbral."""
    try:
        return bool(RSYNC and UMBRAL_COPIA) and os.path.getsize(os.path.join(HOME, rel)) > UMBRAL_COPIA
    except OSError:
        return False


def bases_paradas(dbs, copias=None):
    """Las de `dbs` con escrituras más de BASE_PARADA segundos posteriores a su última subida a S3; a las de `copias`
    ({base: su carpeta de réplica}) se les suma la pausa más larga entre pasadas."""
    copias = copias or {}
    donde = {"{}/{}/".format(copias.get(d, REPLICAS), d): d for d in dbs}
    subidas = {}
    for carpeta in sorted({copias.get(d, REPLICAS) for d in dbs}):
        for nombre, (_, fecha) in listar_objetos(carpeta + "/").items():
            d = next((d for prefijo, d in donde.items() if nombre.startswith(prefijo)), None)
            cuando = datetime.datetime.fromisoformat(fecha.replace("Z", "+00:00")).timestamp()
            subidas[d] = max(subidas.get(d, 0), cuando)
    paradas = []
    for d in dbs:
        # Solo el -wal: ahí van las escrituras. El fichero de la base cambia también con un checkpoint o al arrancar
        # Litestream, sin nada nuevo que subir, y esa base se quedaba dada por parada (INFRA-1923).
        try:
            cambio = os.stat(os.path.join(HOME, d + "-wal")).st_mtime
        except OSError:
            continue
        if cambio - subidas.get(d, 0) > BASE_PARADA + (PAUSA_MAX if d in copias else 0):
            paradas.append(d)
    return paradas


def guardar_lista(dbs, copias=None):
    """dbs.txt para el initContainer de Litestream, y copias.txt (carpeta, tabulador, base) con las que se restauran de la
    carpeta de su copia. La lista viene de S3: solo rutas relativas que queden dentro del home (veredicto de security)."""
    def vale(d):
        return d and not os.path.isabs(d) and not set("\t\n") & set(d) and admitida(d) and _dentro(os.path.join(HOME, d))

    os.makedirs(os.path.dirname(LISTA_DB), exist_ok=True)
    with open(LISTA_DB, "w") as f:
        f.writelines(d + "\n" for d in dbs if vale(d))
    with open(os.path.join(os.path.dirname(LISTA_DB), "copias.txt"), "w") as f:
        f.writelines("{}\t{}\n".format(carpeta, d) for d, carpeta in (copias or {}).items()
                     if vale(d) and re.fullmatch(r"[A-Za-z0-9._-]+", carpeta))


# --- S3 con curl ----------------------------------------------------------------------------------

MANIFIESTO, LEASE, ANTERIOR = "manifiesto.json", "ficheros.lock", "ficheros.tar.gz"


def _bucket():
    return "https://{}/{}".format(os.environ["ESTADO_ENDPOINT"], os.environ["ESTADO_BUCKET"])


def _url(nombre):
    return "{}/{}/{}".format(_bucket(), os.environ["ESTADO_PREFIJO"], urllib.parse.quote(nombre))


def _curl(args, renovar=None):
    """curl con la credencial por stdin. Con `renovar`, la llama cada LEASE_TTL/3 mientras curl
    corre; si lanza, corta curl y relanza."""
    region = os.environ["ESTADO_REGION"]
    cred = 'user = "{}:{}"\n'.format(os.environ["LITESTREAM_ACCESS_KEY_ID"],
                                     os.environ["LITESTREAM_SECRET_ACCESS_KEY"])
    # El curl 7.88 de la imagen no añade x-amz-content-sha256 y OVH responde 400 sin él (medido 14-12).
    cmd = ["curl", "-sS", "--retry", "3", "--connect-timeout", "10", "--aws-sigv4", "aws:amz:{}:s3".format(region),
           "-H", "x-amz-content-sha256: UNSIGNED-PAYLOAD", "-K", "-"]
    proc = subprocess.Popen(cmd + args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE)
    entrada = cred.encode()
    try:
        while True:
            try:
                out, err = proc.communicate(entrada, timeout=None if renovar is None else LEASE_TTL / 3)
                return subprocess.CompletedProcess(cmd, proc.returncode, out, err)
            except subprocess.TimeoutExpired:
                entrada = None  # ya enviada
                renovar()
    except BaseException:  # renovación fallida: el PUT no sigue sin lease
        proc.kill()
        proc.communicate()
        raise


def _pedir(url, args=()):
    """(código HTTP, ETag, cuerpo) de una petición corta."""
    # Sin `-H "Expect:"`: el curl 7.88 de la imagen firma esa cabecera vacía y OVH responde 403
    # SignatureDoesNotMatch (medido 15-12, INFRA-1794): el lease nunca se tomaba y la copia no subía.
    r = _curl(["-i", "--retry", "0"] + list(args) + [url])
    if r.returncode != 0:
        raise RuntimeError("S3: " + r.stderr.decode(errors="replace").strip())
    codigo, resto = 100, r.stdout
    while codigo < 200:  # un «100 Continue» va delante de la respuesta
        cabeceras, _, resto = resto.partition(b"\r\n\r\n")
        lineas = cabeceras.decode(errors="replace").split("\r\n")
        codigo = int(lineas[0].split()[1])
    etag = next((l.split(":", 1)[1].strip() for l in lineas[1:] if l.lower().startswith("etag:")), None)
    return codigo, etag, resto


def _condicion(etag):
    return ["-H", "If-Match: " + etag if etag else "If-None-Match: *"]


class EscritorPerdido(RuntimeError):
    """Otro escritor tiene el lease o la copia: este vigilante ya no es el dueño (no se reintenta)."""


_renovado = float("-inf")  # instante de la última renovación del lease


def tomar_lease(ttl=None):
    """Toma o renueva el lease de la copia para `ttl` segundos (LEASE_TTL; 0 lo suelta). EscritorPerdido si
    otro escritor lo tiene vigente o lo cambia entre la lectura y la escritura; RuntimeError si S3 falla."""
    global _renovado
    ttl, instante = LEASE_TTL if ttl is None else ttl, time.monotonic()
    limite = ["--max-time", str(LEASE_PETICION)]
    codigo, etag, cuerpo = _pedir(_url(LEASE), limite)
    if codigo == 200:
        try:
            actual = json.loads(cuerpo)
        except ValueError:
            actual = {}  # ilegible = caducado: se pisa con If-Match
        if actual.get("escritor") != ESCRITOR and actual.get("caduca", 0) > time.time():
            if ttl == 0:
                return  # ya no es nuestro: soltarlo no se lo quita a quien lo tiene
            e = EscritorPerdido("lease de la copia en manos de {} (caduca en {:.0f} s): no subo".format(
                actual.get("escritor"), actual["caduca"] - time.time()))
            e.caduca = actual["caduca"]
            raise e
    elif codigo != 404:
        raise RuntimeError("lease de la copia: lectura con HTTP {}".format(codigo))
    nuevo = json.dumps({"escritor": ESCRITOR, "caduca": time.time() + ttl})
    codigo, _, _ = _pedir(_url(LEASE), limite + ["-X", "PUT", "-H", "Content-Type: application/json",
                                                 "--data-binary", nuevo] + _condicion(codigo == 200 and etag))
    if codigo in (409, 412):
        raise EscritorPerdido("lease de la copia: otro escritor lo tomó a la vez (HTTP {}): no subo".format(codigo))
    if codigo != 200:
        raise RuntimeError("lease de la copia: escritura con HTTP {}".format(codigo))
    _renovado = instante


def mantener_lease():
    """Renueva el lease si le toca: para los bucles que esperan una subida larga."""
    if time.monotonic() - _renovado >= LEASE_TTL / 3:
        tomar_lease()


def revisar_fence():
    """EscritorPerdido si el manifiesto de S3 ya no es de ESCRITOR; RuntimeError si S3 no contesta."""
    m, _ = leer_manifiesto()
    if m and m["escritor"] != ESCRITOR:
        raise EscritorPerdido("la copia de S3 ya es de otro escritor ({}): este home deja de subir".format(m["escritor"]))


def tomar_fence(fin):
    """Toma el lease de la copia y comprueba que el manifiesto es de ESCRITOR. Si el lease es de otro escritor
    espera a que caduque (TTL) o lo suelte; False si llega el SIGTERM mientras espera, error si la copia es de otro."""
    while True:
        try:
            m, _ = leer_manifiesto()
            if m and m["escritor"] != ESCRITOR:
                sys.exit("estado: la copia de S3 es de otro escritor ({}): este home no sube".format(m["escritor"]))
            tomar_lease()
            m, _ = leer_manifiesto()
            if m and m["escritor"] != ESCRITOR:
                sys.exit("estado: la copia de S3 es de otro escritor ({}): este home no sube".format(m["escritor"]))
            return True
        except EscritorPerdido as e:
            try:
                m, _ = leer_manifiesto()
            except RuntimeError:
                m = None
            if m and m["escritor"] != ESCRITOR:
                sys.exit("estado: la copia de S3 es de otro escritor ({}): este home no sube".format(m["escritor"]))
            aviso("{}; espero a que caduque o lo suelte".format(e))
            espera = max(0.0, min(getattr(e, "caduca", 0.0) - time.time(), 1.0)) or 0.5
            if select.select([fin], [], [], espera)[0]:
                return False
        except RuntimeError as e:  # S3 caído: se reintenta
            aviso(str(e))
            if select.select([fin], [], [], ESPERA_RAFAGA)[0]:
                return False


def soltar_lease():
    """Suelta el lease si es nuestro: el pod siguiente sube sin esperar al TTL."""
    try:
        tomar_lease(0)
    except RuntimeError as e:
        aviso(str(e))


def subir(fichero, objeto, renovar=None):
    """PUT acotado por PUT_TIMEOUT. Con `renovar` (lease), un solo intento: el reintento es el del bucle de vigilar."""
    args = ["-f"] + (["--retry", "0"] if renovar else ["--retry-all-errors"])
    if PUT_TIMEOUT:
        args += ["--max-time", str(PUT_TIMEOUT)]
    if LIMITE:
        args += ["--limit-rate", LIMITE]
    r = _curl(args + ["-T", fichero, _url(objeto)], renovar)
    if r.returncode != 0:
        raise RuntimeError("subida a S3 falló: " + r.stderr.decode(errors="replace").strip())


def bajar(objeto, destino):
    """True si el objeto está en S3; False si no existe (404). Otro error = excepción."""
    args = ["--retry-all-errors", "--speed-limit", "1", "--speed-time", "60", "-o", destino,
            "-w", "%{http_code}"]
    if LIMITE:
        args += ["--limit-rate", LIMITE]
    r = _curl(args + [_url(objeto)])
    codigo = r.stdout.decode().strip()
    if r.returncode == 0 and codigo in ("200", "404"):
        return codigo == "200"
    raise RuntimeError("lectura de {} en S3 falló (HTTP {}): {}".format(
        objeto, codigo, r.stderr.decode(errors="replace").strip()))


def leer_manifiesto():
    """(manifiesto, ETag); (None, None) si no hay copia en este formato."""
    codigo, etag, cuerpo = _pedir(_url(MANIFIESTO), ["--max-time", "60"])
    if codigo == 404:
        return None, None
    if codigo != 200:
        raise RuntimeError("lectura del manifiesto con HTTP {}".format(codigo))
    m = json.loads(cuerpo)
    if m["version"] != 1:
        sys.exit("estado: manifiesto de una versión que no conozco: {}".format(m["version"]))
    if m.get("copias"):
        # La carpeta acaba en rutas del disco y en un shell: solo las que este código estrena (dictamen de security).
        m["copias"] = {d: c for d, c in m["copias"].items() if re.fullmatch("[A-Za-z0-9]+-copia-[0-9a-f]{8}", c)}
    return m, etag


def escribir_manifiesto(m, etag):
    """Escribe el manifiesto si sigue siendo el de `etag` (None: si no hay ninguno). Devuelve su ETag; None si no."""
    with tempfile.NamedTemporaryFile("w") as f:
        json.dump(m, f, separators=(",", ":"))
        f.flush()
        codigo, nuevo, _ = _pedir(_url(MANIFIESTO), ["--max-time", "60", "-T", f.name] + _condicion(etag))
    if codigo in (409, 412):
        return None
    if codigo != 200:
        raise RuntimeError("escritura del manifiesto con HTTP {}".format(codigo))
    return nuevo


def listar_objetos(bajo=""):
    """{nombre relativo al prefijo: (bytes, fecha)} de los objetos de S3 que empiezan por `bajo`."""
    raiz, objetos, testigo = os.environ["ESTADO_PREFIJO"] + "/", {}, ""
    while True:
        # Parámetros en orden alfabético: el curl 7.88 de la imagen no los ordena al firmar.
        codigo, _, xml = _pedir("{}?{}list-type=2&prefix={}".format(
            _bucket(), testigo, urllib.parse.quote(raiz + bajo, safe="")), ["--max-time", "60"])
        if codigo != 200:
            raise RuntimeError("listado de S3 con HTTP {}".format(codigo))
        for objeto in re.findall("<Contents>(.*?)</Contents>", xml.decode(), re.S):
            nombre, tam, fecha = (re.search("<{0}>(.*?)</{0}>".format(campo), objeto).group(1)
                                  for campo in ("Key", "Size", "LastModified"))
            objetos[html.unescape(nombre)[len(raiz):]] = int(tam), fecha
        siguiente = re.search("<NextContinuationToken>(.*?)</NextContinuationToken>", xml.decode())
        if not siguiente:
            return objetos
        testigo = "continuation-token={}&".format(urllib.parse.quote(siguiente.group(1), safe=""))


def borrar_objetos(nombres):
    for i in range(0, len(nombres), 500):
        r = _curl(["-f", "-Z", "--parallel-max", "16", "-X", "DELETE"] + [_url(n) for n in nombres[i:i + 500]])
        if r.returncode != 0:
            raise RuntimeError("borrado en S3 falló: " + r.stderr.decode(errors="replace").strip())


# --- base y publicación ---------------------------------------------------------------------------

def comprobar_techo(ocupa):
    if MAX_BYTES and ocupa > MAX_BYTES:
        sys.exit("estado: la copia ocuparía {} bytes, más que el techo ESTADO_MAX_BYTES={}: no se publica".format(
            ocupa, MAX_BYTES))


def ocupan(partes):
    return sum(tam for _, tam in partes)


def subir_parte(objeto, lote):
    """Una parte de la base, en un proceso del pool: [objeto, bytes]."""
    with tempfile.TemporaryDirectory() as tmp:
        tar = os.path.join(tmp, "p.tar.gz")
        empaquetar(tar, lote)
        tam = os.path.getsize(tar)
        subir(tar, objeto)
    return [objeto, tam]


def hacer_base(mientras=lambda: None):
    """Sube una foto del home entero, por partes y en paralelo, y devuelve [[objeto, bytes], …]. Llama a `mientras` a
    menudo durante la espera."""
    gen, partes, en_curso, enviadas = os.urandom(4).hex(), [], [], 0
    planes = lotes(r for rel, st in recorrer() for r in trozos(rel, st))
    with concurrent.futures.ProcessPoolExecutor(HILOS, multiprocessing.get_context("fork")) as pool:
        while True:
            mientras()
            lote = next(planes, None) if len(en_curso) < 2 * HILOS else None
            if lote:
                en_curso.append(pool.submit(subir_parte, "objetos/{}/b{:05d}.tar.gz".format(gen, enviadas), lote))
                enviadas += 1
                continue
            if not en_curso:
                return partes
            try:
                partes.append(en_curso[0].result(LEASE_TTL / 3))
            except concurrent.futures.TimeoutError:
                continue
            en_curso.pop(0)
            comprobar_techo(ocupan(partes))


def generacion(objeto):
    return objeto.split("/")[1]


def limpiar(vigentes):
    """Borra de S3 las generaciones que no están en `vigentes`: ningún manifiesto las nombra ya."""
    borrar_objetos([n for n in listar_objetos("objetos/") if generacion(n) not in vigentes])


# --- órdenes de una vez ---------------------------------------------------------------------------

def _abrir_parte(objeto):
    """Baja y abre una parte de la base, en un proceso del pool: (enlaces, modos) para el final."""
    abridor = Abridor(aplazar_enlaces=True)
    with tempfile.TemporaryDirectory() as tmp:
        _bajar_y_abrir(abridor, objeto, tmp)
    return abridor.enlaces, abridor.modos


def _bajar_y_abrir(abridor, objeto, tmp):
    tar = os.path.join(tmp, "p.tar.gz")
    if not bajar(objeto, tar):
        raise RuntimeError("falta en S3 una parte del manifiesto: " + objeto)
    abridor.abrir(tar)


def syncfs(ruta):
    """Vuelca a disco el sistema de ficheros de `ruta` (INFRA-1899): una sola barrera al final de la restauración,
    antes de que el llamador escriba la marca de restaurado o el índice."""
    libc = ctypes.CDLL("libc.so.6", use_errno=True)
    libc.syncfs.argtypes = [ctypes.c_int]
    libc.syncfs.restype = ctypes.c_int
    fd = os.open(ruta, os.O_RDONLY | os.O_DIRECTORY)
    try:
        if libc.syncfs(fd) != 0:
            e = ctypes.get_errno()
            raise OSError(e, os.strerror(e))
    finally:
        os.close(fd)


def tandas_deltas(deltas):
    """Tandas de deltas consecutivos que caben en DELTAS_TANDA_BYTES comprimidos y DELTAS_TANDA_MAX objetos; siempre
    al menos uno (un delta mayor que el tope va solo). Conserva el orden."""
    tanda, bytes_ = [], 0
    for objeto, tam in deltas:
        if tanda and (bytes_ + tam > DELTAS_TANDA_BYTES or len(tanda) >= DELTAS_TANDA_MAX):
            yield tanda
            tanda, bytes_ = [], 0
        tanda.append((objeto, tam))
        bytes_ += tam
    if tanda:
        yield tanda


def abrir_copia(m):
    """Base (partes en paralelo) y deltas (en orden) sobre el home."""
    abridor, enlaces, repetir = Abridor(), [], []
    with concurrent.futures.ProcessPoolExecutor(HILOS_RESTAURAR, multiprocessing.get_context("fork")) as pool:
        for (objeto, _), futuro in [(p, pool.submit(_abrir_parte, p[0])) for p in m["base"]]:
            try:
                nuevos, modos = futuro.result()
            except (OSError, RuntimeError) as e:  # se repite sola al final: sin otra a la vez no hay choque de rutas
                aviso("repito {}: {}".format(objeto, e))
                repetir.append(objeto)
                continue
            enlaces += nuevos
            abridor.modos.update(modos)
    with tempfile.TemporaryDirectory() as tmp:
        for objeto in repetir:
            _bajar_y_abrir(abridor, objeto, tmp)
        abridor.poner_enlaces(enlaces)
        with concurrent.futures.ThreadPoolExecutor(max(8, 4 * HILOS_RESTAURAR)) as pool:
            for tanda in tandas_deltas(m["deltas"]):  # se bajan en paralelo, se aplican en orden
                bajadas = [(os.path.join(tmp, str(n)), objeto) for n, (objeto, _) in enumerate(tanda)]
                for (tar, objeto), hay in zip(bajadas, pool.map(lambda t: bajar(t[1], t[0]), bajadas)):
                    if not hay:
                        raise RuntimeError("falta en S3 una parte del manifiesto: " + objeto)
                    abridor.abrir(tar)
                    os.unlink(tar)
    abridor.terminar()
    syncfs(HOME)


def reclamar():
    """Firma la copia como nuestra y la devuelve: al vigilante anterior, si sigue vivo, le falla el If-Match."""
    while True:
        m, etag = leer_manifiesto()
        if m is None or escribir_manifiesto(dict(m, escritor=ESCRITOR), etag):
            return m


MARCA_RESTAURADO = PROPIO + "/restaurado"
# INFRA-1903: hasta qué segundo vale decir que la copia está al día. Lo lee el readinessProbe de `copiar`, y así consta en
# la API, que sobrevive al nodo. Un cambio que lleva más de RETRASO_MAXIMO sin subir la deja atrasada, aunque este
# proceso esté parado en una subida.
AL_DIA = PROPIO + "/al-dia-hasta"
RETRASO_MAXIMO = 40
# INFRA-1923: copia de respaldo del home de un daemon ajeno. También dice hasta cuándo está al día, y solo sube a un
# prefijo `*-respaldo`: su credencial escribe también en el de producción.
RESPALDO = os.environ.get("ESTADO_RESPALDO") == "1"
CON_AL_DIA = WORKSPACE or RESPALDO


def marcado():
    """El volumen local ya tiene su home restaurado (o arrancado en limpio) hasta el final."""
    return os.path.isfile(os.path.join(HOME, MARCA_RESTAURADO))


def marcar_restaurado():
    """Lo último de `restaurar` en modo workspace, dentro del volumen y fuera de la copia (PROPIO se excluye)."""
    ruta = os.path.join(HOME, MARCA_RESTAURADO)
    os.makedirs(os.path.dirname(ruta), exist_ok=True)
    with open(ruta + ".tmp", "w") as f:
        f.write("restaurado\n")
        f.flush()
        os.fsync(f.fileno())
    os.replace(ruta + ".tmp", ruta)


def restaurar():
    if WORKSPACE and marcado():
        return print("estado: el home ya tiene su marca de restaurado: no restauro", flush=True)
    dueno = None if WORKSPACE else Indice().meta("escritor")
    if dueno:
        # INFRA-1915: con disco fijo, el disco puede haberse quedado atrás (se volvió de la reserva). Manda el escritor
        # del manifiesto; sin manifiesto es la única copia, y sin respuesta de S3 no se sabe: falla y se reintenta.
        m = leer_manifiesto()[0]
        if m and m["escritor"] != dueno:
            sys.exit("estado: disco viejo: la copia de S3 es de otro escritor ({}) y no del de este disco ({}): "
                     "arranca con un volumen nuevo".format(m["escritor"], dueno))
        return print("estado: este disco ya tiene su home (más nuevo que S3): no restauro", flush=True)
    guardar_lista([])
    m = reclamar()
    if m:
        abrir_copia(m)
        guardar_lista(m["dbs"], m.get("copias"))
        # El índice, de lo que ha quedado en disco, que con una copia vacía no viene de ella. El dueño va el último: sin
        # él, la restauración se repite.
        indice = Indice(nuevo=True)
        indice.guardar((rel, firma_foto(rel, st) if con_foto(rel) else firma(st),
                        huella_de(rel, st.st_size) if solo_crece(rel) else None)
                       for rel, st in (recorrer() if m["base"] else ()))
        indice.poner_meta(escritor=ESCRITOR)
        if WORKSPACE:
            marcar_restaurado()
        return print("estado: home restaurado desde S3 ({} partes, {} deltas, {} bytes)".format(
            len(m["base"]), len(m["deltas"]), ocupan(m["base"] + m["deltas"])), flush=True)
    with tempfile.TemporaryDirectory() as tmp:
        tar = os.path.join(tmp, "f.tar.gz")
        if bajar(ANTERIOR, tar):
            abridor = Abridor()
            abridor.abrir(tar)
            abridor.terminar()
            print("estado: home restaurado desde el tar del formato anterior", flush=True)
        elif SEMILLA and os.path.isdir(SEMILLA) and os.listdir(SEMILLA):
            # Primera vez: el home del modo PVC pasa entero (bases incluidas; el PVC ya no lo usa nadie).
            for n in os.listdir(SEMILLA):
                if n == "lost+found":
                    continue
                o, d = os.path.join(SEMILLA, n), os.path.join(HOME, n)
                if os.path.isdir(o) and not os.path.islink(o):
                    shutil.copytree(o, d, symlinks=True, dirs_exist_ok=True,
                                    ignore=shutil.ignore_patterns("*.sock", "*.pid", "*.lock", "*.db-shm"))
                else:
                    shutil.copy2(o, d, follow_symlinks=False)
            print("estado: S3 vacío, home sembrado desde " + SEMILLA, flush=True)
        else:
            print("estado: S3 vacío y sin semilla: arranque en limpio", flush=True)
    if WORKSPACE:
        # La copia nace vacía y con dueño: si este nodo se cae y la sesión se abre en otro, este ya no puede publicar.
        if not escribir_manifiesto({"version": 1, "escritor": ESCRITOR, "base": [], "deltas": [], "dbs": []}, None):
            raise RuntimeError("otro escritor ha publicado su copia a la vez: repito la restauración")
        Indice(nuevo=True).poner_meta(escritor=ESCRITOR)
        marcar_restaurado()


def extraer():
    """INFRA-1923: abre la copia en el home sin reclamarla: ensayar la restauración no puede dejar fuera al vigilante que la
    está escribiendo (`restaurar` la firma como suya). Deja la lista de bases para Litestream."""
    m = leer_manifiesto()[0]
    if not m:
        sys.exit("estado: no hay copia en S3 ({})".format(os.environ["ESTADO_PREFIJO"]))
    guardar_lista([])
    abrir_copia(m)
    guardar_lista(m["dbs"], m.get("copias"))
    print("estado: copia extraída ({} partes, {} deltas, {} bytes)".format(
        len(m["base"]), len(m["deltas"]), ocupan(m["base"] + m["deltas"])), flush=True)


def subir_una_vez():
    if WORKSPACE and not marcado():
        sys.exit("estado: el home no terminó de restaurarse: no lo subo")
    if WORKSPACE and Indice().meta("escritor"):
        copia = abrir_copia_propia()
        poner_al_dia(copia)
        tomar_lease(0)
        return comprobar()
    tomar_lease()
    etag = leer_manifiesto()[1]
    base = hacer_base(mientras=mantener_lease)
    tomar_lease()
    m = {"version": 1, "escritor": ESCRITOR, "base": base, "deltas": [], "dbs": []}
    if not escribir_manifiesto(m, etag):
        raise RuntimeError("otro escritor ha publicado su copia a la vez: la mía no se publica")
    print("estado: home subido a S3 ({} partes, {} bytes)".format(len(base), ocupan(base)), flush=True)
    limpiar({generacion(objeto) for objeto, _ in base})
    tomar_lease(0)


def comprobar():
    """(manifiesto, etag) de la copia. Sale con error si no hay o le falta alguna parte: con ella se decide descartar un
    volumen."""
    (m, etag), hay = leer_manifiesto(), listar_objetos()
    partes = m["base"] + m["deltas"] if m else []
    if not partes:
        sys.exit("estado: no hay copia en S3 ({})".format(os.environ["ESTADO_PREFIJO"]))
    faltan = [objeto for objeto, tam in partes if hay.get(objeto, (None,))[0] != tam]
    if faltan:
        sys.exit("estado: la copia de S3 no está entera: faltan {} de {} partes ({}…)".format(
            len(faltan), len(partes), faltan[0]))
    print("estado: copia de S3 entera: {} partes, {} bytes, última subida {}".format(
        len(partes), ocupan(partes), hay[MANIFIESTO][1]), flush=True)
    return m, etag


def reclamar_entera():
    """Firma la copia que ha comprobado y ninguna otra: si alguien publica entre medias, comprueba la nueva."""
    while True:
        m, etag = comprobar()
        if escribir_manifiesto(dict(m, escritor=ESCRITOR), etag):
            return


def borrar():
    """Destroy de un workspace (Dani 15-12): borra todo lo que hay bajo el prefijo. Toma antes el lease: con otro
    escritor vivo no borra; el de un vigilante que murió sin soltarlo caduca en LEASE_TTL."""
    try:
        tomar_lease()
    except RuntimeError as e:
        aviso("{}; lo intento otra vez en {} s".format(e, LEASE_TTL))
        time.sleep(LEASE_TTL)
        tomar_lease()
    borrar_objetos([n for n in listar_objetos() if n != LEASE])
    borrar_objetos([LEASE])
    print("estado: copia de S3 borrada ({})".format(os.environ["ESTADO_PREFIJO"]), flush=True)


# --- foto de las bases ----------------------------------------------------------------------------

FOTOS = "foto/"
FOTOS_GUARDAR = 3  # fotos enteras que quedan en S3
FOTO_WAL_MAX = int(os.environ.get("ESTADO_FOTO_WAL_MAX") or 0)  # tope del -wal mientras dura una foto; 0 = sin tope


@contextlib.contextmanager
def vigilar_wal(rel):
    """La foto se lee en un solo paso y, mientras, el -wal de esa base no se puede reiniciar: si pasa de FOTO_WAL_MAX se
    corta el proceso, que suelta la lectura."""
    fin, wal = threading.Event(), os.path.join(HOME, rel + "-wal")

    def mirar():
        while not fin.wait(1):
            try:
                tam = os.stat(wal).st_size
            except OSError:
                continue
            if tam > FOTO_WAL_MAX:
                aviso("ERROR: el -wal de {!r} pasa de {} bytes: corto la foto".format(rel, FOTO_WAL_MAX))
                os._exit(3)

    hilo = threading.Thread(target=mirar, daemon=True)
    if FOTO_WAL_MAX:
        hilo.start()
    try:
        yield
    finally:
        fin.set()


def subir_trozos(fichero, objeto):
    """(sha256, [[objeto, bytes], …]) de `fichero`, subido comprimido en trozos de PARTE_BYTES."""
    resumen, partes = hashlib.sha256(), []
    with open(fichero, "rb") as f:
        while True:
            datos = f.read(PARTE_BYTES)
            if not datos:
                return resumen.hexdigest(), partes
            resumen.update(datos)
            with tempfile.NamedTemporaryFile() as trozo:
                trozo.write(gzip.compress(datos, 1))
                trozo.flush()
                nombre = "{}.{:05d}.gz".format(objeto, len(partes))
                subir(trozo.name, nombre)
                partes.append([nombre, os.path.getsize(trozo.name)])


def fotos_enteras(objetos):
    """Los sellos con manifiesto, del más viejo al más nuevo."""
    return sorted(n.split("/")[1] for n in objetos if n.count("/") == 2 and n.endswith("/manifiesto.json"))


def foto():
    """Sube una foto de cada base de la copia. Las que no salen se dicen y la orden acaba en error."""
    if not os.environ["ESTADO_PREFIJO"].endswith("-respaldo"):
        sys.exit("estado: la foto solo sube a un prefijo *-respaldo")
    if not os.path.isfile(os.path.join(HOME, PROPIO, "indice.db")):
        sys.exit("estado: este home no es el de la copia (no tiene su índice): sin foto")
    m = leer_manifiesto()[0]
    if not m or not m["dbs"]:
        sys.exit("estado: la copia no nombra ninguna base ({})".format(os.environ["ESTADO_PREFIJO"]))
    sello, empezo = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()), time.monotonic()
    bases, fallos = [], []
    for rel in m["dbs"]:
        ruta = os.path.join(HOME, rel)
        if os.path.isabs(rel) or not (admitida(rel) and _dentro(ruta)):  # la lista viene de S3
            aviso("base fuera de la lista, no va: {!r}".format(rel))
            continue
        if not os.path.isfile(ruta):
            print("estado: {!r} ya no está: sin foto".format(rel), flush=True)
            continue
        hora = time.time()
        try:
            with vigilar_wal(rel), foto_sqlite(rel, estricta=True) as f:
                tam = os.path.getsize(f.name)
                sha256, partes = subir_trozos(f.name, "{}{}/{}".format(FOTOS, sello, rel))
        except (sqlite3.Error, RuntimeError) as e:
            aviso("ERROR: sin foto de {!r}: {}".format(rel, e))
            fallos.append(rel)
            continue
        bases.append({"ruta": rel, "hora": hora, "bytes": tam, "sha256": sha256, "partes": partes})
        print("estado: foto de {!r}: {} bytes, {} en S3, {:.0f} s".format(
            rel, tam, ocupan(partes), time.time() - hora), flush=True)
    if not bases:  # una foto vacía desplazaría a las buenas
        sys.exit("estado: ninguna base que fotografiar")
    with tempfile.NamedTemporaryFile("w") as f:
        json.dump({"version": 1, "bases": bases, "fallos": fallos}, f)
        f.flush()
        subir(f.name, "{}{}/manifiesto.json".format(FOTOS, sello))
    print("estado: foto {}: {} bases, {} bytes, {} en S3, {:.0f} s".format(
        sello, len(bases), sum(b["bytes"] for b in bases), sum(ocupan(b["partes"]) for b in bases),
        time.monotonic() - empezo), flush=True)
    if fallos:  # una foto a medias no desplaza a las anteriores
        sys.exit("estado: sin foto de {} bases".format(len(fallos)))
    objetos = listar_objetos(FOTOS)
    enteras = fotos_enteras(objetos)[-FOTOS_GUARDAR:]
    primera = enteras[0] if len(enteras) == FOTOS_GUARDAR else ""
    borrar_objetos([n for n in objetos if n.split("/")[1] < primera])


def bajar_foto():
    """La última foto sin fallos, en el home; deja la lista de bases como `extraer`."""
    for sello in reversed(fotos_enteras(listar_objetos(FOTOS))):
        with tempfile.TemporaryDirectory() as tmp:
            trozo = os.path.join(tmp, "m")
            bajar("{}{}/manifiesto.json".format(FOTOS, sello), trozo)
            with open(trozo) as f:
                m = json.load(f)
            if m["fallos"]:
                continue
            for b in m["bases"]:
                destino, resumen = os.path.join(HOME, b["ruta"]), hashlib.sha256()
                if os.path.isabs(b["ruta"]) or not (admitida(b["ruta"]) and _dentro(destino)):
                    sys.exit("estado: la foto nombra una ruta fuera de la lista: {!r}".format(b["ruta"]))
                os.makedirs(os.path.dirname(destino), exist_ok=True)
                for sufijo in SUFIJOS_DB[1:]:
                    quitar(destino + sufijo)
                with open(destino, "wb") as salida:
                    for objeto, _ in b["partes"]:
                        if not bajar(objeto, trozo):
                            sys.exit("estado: a la foto le falta {}".format(objeto))
                        with open(trozo, "rb") as comprimido:
                            datos = gzip.decompress(comprimido.read())
                        resumen.update(datos)
                        salida.write(datos)
                if resumen.hexdigest() != b["sha256"]:
                    sys.exit("estado: {!r} no llega como se subió".format(b["ruta"]))
                print("estado: {!r} bajada, foto de {}".format(
                    b["ruta"], time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(b["hora"]))), flush=True)
            guardar_lista([b["ruta"] for b in m["bases"]])
            return print("estado: foto {} bajada ({} bases)".format(sello, len(m["bases"])), flush=True)
    sys.exit("estado: no hay ninguna foto entera")


# --- vigilar --------------------------------------------------------------------------------------

IN_MODIFY, IN_ATTRIB, IN_MOVED_FROM, IN_MOVED_TO = 0x2, 0x4, 0x40, 0x80
IN_CREATE, IN_DELETE, IN_Q_OVERFLOW, IN_IGNORED = 0x100, 0x200, 0x4000, 0x8000
IN_ONLYDIR, IN_DONT_FOLLOW, IN_ISDIR = 0x1000000, 0x2000000, 0x40000000
MASCARA = (IN_MODIFY | IN_ATTRIB | IN_MOVED_FROM | IN_MOVED_TO | IN_CREATE | IN_DELETE
           | IN_ONLYDIR | IN_DONT_FOLLOW)
EVENTO = struct.Struct("iIII")


class Cambios:
    """Rutas que difieren de lo que hay en S3, según inotify y el índice. Los directorios se revisan poco a poco, sin
    dejar de leer eventos: revisar el home entero lleva más de lo que aguanta la cola de inotify."""

    def __init__(self, indice):
        self.libc = ctypes.CDLL("libc.so.6", use_errno=True)
        self.fd = self.libc.inotify_init1(os.O_CLOEXEC)
        if self.fd < 0:
            raise OSError(ctypes.get_errno(), "inotify_init1")
        self.indice = indice
        self.dirs = {}  # watch → ruta
        self.por_revisar = [""]
        self.rutas, self.dbs = set(), set()

    def anotar(self, rel):
        base = base_de(rel)
        if replicada(base):
            self.dbs.add(base)
            return
        self.rutas.add(base if auxiliar(rel) else rel)
        if base in self.dbs:  # la base ya no está
            self.dbs.remove(base)
            self.rutas.add(base)

    def revisar(self, segundos=0.1):
        limite = time.monotonic() + segundos
        while self.por_revisar and time.monotonic() < limite:
            self.revisar_directorio(self.por_revisar.pop())

    def revisar_directorio(self, d):
        # El watch va antes de listar: lo que cambie entre medias da un evento.
        wd = self.libc.inotify_add_watch(self.fd, os.fsencode(os.path.join(HOME, d)), MASCARA)
        if wd >= 0:
            self.dirs[wd] = d
        elif ctypes.get_errno() not in (errno.ENOENT, errno.ENOTDIR, errno.EACCES):
            # ENOSPC: fs.inotify.max_user_watches, compartido por todo lo que corre con este uid en el nodo.
            raise OSError(ctypes.get_errno(), "inotify_add_watch (con {} puestos)".format(len(self.dirs)), d)
        entradas, en_s3 = listar(d), self.indice.hijos(d)
        if entradas is None:
            return  # sin poder leerlo no se sabe qué falta: lo que hay en S3 se queda
        for nombre, e in entradas.items():
            rel = os.path.join(d, nombre)
            try:
                st = e.stat(follow_symlinks=False)
            except FileNotFoundError:
                continue
            if stat.S_ISDIR(st.st_mode):
                self.por_revisar.append(rel)
            subida = en_s3.pop(nombre, None)
            if subida != (firma_foto(rel, st) if (subida or "").startswith(FIRMA_FOTO) else firma(st)):
                self.anotar(rel)
        self.rutas.update(os.path.join(d, n) for n in en_s3)  # lo que S3 tiene y aquí ya no está

    def leer(self):
        """Vacía la cola de eventos."""
        while select.select([self.fd], [], [], 0)[0]:
            datos, i = os.read(self.fd, 65536), 0
            while i < len(datos):
                wd, mascara, _, largo = EVENTO.unpack_from(datos, i)
                nombre = os.fsdecode(datos[i + EVENTO.size:i + EVENTO.size + largo].rstrip(b"\0"))
                i += EVENTO.size + largo
                self.evento(wd, mascara, nombre)

    def evento(self, wd, mascara, nombre):
        if mascara & IN_Q_OVERFLOW:
            aviso("la cola de inotify se ha desbordado: reviso el home entero")
            self.por_revisar = [""]
        elif mascara & IN_IGNORED:
            self.dirs.pop(wd, None)
        elif nombre and wd in self.dirs:
            rel = os.path.join(self.dirs[wd], nombre)
            if not excluido(rel) and en_lista(rel, mascara & IN_ISDIR):
                self.anotar(rel)
                if mascara & IN_ISDIR and mascara & (IN_CREATE | IN_MOVED_TO):
                    self.por_revisar.append(rel)


class Hijo:
    """Una función en otro proceso, para no parar el bucle. Uno de `fds` se puede leer cuando acaba, bien o mal."""

    def __init__(self, funcion, *args):
        self.tubo, suyo = multiprocessing.Pipe(duplex=False)
        self.proc = multiprocessing.get_context("fork").Process(target=self._correr, args=(suyo, funcion, args))
        self.proc.start()
        self.fds = [os.pidfd_open(self.proc.pid), self.tubo.fileno()]
        suyo.close()

    @staticmethod
    def _correr(suyo, funcion, args):
        os.setsid()  # `acabar` se lleva también a los suyos
        signal.signal(signal.SIGTERM, signal.SIG_DFL)
        os.nice(10)
        suyo.send((funcion(*args),))

    def acabar(self):
        """(valor,), o None si ha fallado (el motivo está en stderr) o aún no había terminado."""
        resultado = None
        if self.tubo.poll():
            try:
                resultado = self.tubo.recv()
            except EOFError:
                pass
        for matar in (lambda: os.killpg(self.proc.pid, signal.SIGKILL), self.proc.kill):
            try:
                matar()
            except ProcessLookupError:
                pass
        self.proc.join()
        os.close(self.fds[0])
        return resultado


class Copia:
    """La copia en S3 de este home: el manifiesto publicado y lo que falta por subir."""

    def __init__(self, indice, manifiesto, etag):
        self.estrenadas = {}  # carpeta de las que han entrado en la copia intermedia en este proceso
        self.indice, self.m, self.etag = indice, manifiesto, etag
        self.cambios = Cambios(indice)
        self.cambios.dbs.update(d for d in (manifiesto or {}).get("dbs", ()) if admitida(d) and replicada(d))
        self.gen, self.numero = os.urandom(4).hex(), 0
        self.hijo = None  # la base nueva o la limpieza que sigue a su publicación: nunca las dos a la vez
        self.corte = None  # con una base nueva en marcha, cuántos deltas del manifiesto sustituye
        self.base = None  # la base nueva, subida y sin publicar
        self.sin_base_hasta = 0.0
        self.avisadas = set()
        self.desde = 1.0  # segundo del cambio más viejo que puede faltar en S3; 0, ninguno. Al empezar no se sabe
        self.hasta = None  # lo último escrito en AL_DIA
        self.paradas, self.miradas = [], time.monotonic()  # bases que Litestream no está subiendo

    def constar(self):
        """Pone AL_DIA según lo que falte por subir."""
        if not CON_AL_DIA:
            return
        if self.cambios.por_revisar or self.pendiente():
            self.desde = self.desde or time.time()
        else:
            self.desde = 0
        # En el respaldo la fecha caduca también sin nada pendiente: un proceso colgado deja de renovarla (INFRA-1923).
        desde = self.desde or (time.time() if RESPALDO else 0)
        hasta = int(desde) + RETRASO_MAXIMO if desde else 2 ** 40
        if self.paradas:
            hasta = 0
        if hasta != self.hasta:
            ruta = os.path.join(HOME, AL_DIA)
            with open(ruta + ".tmp", "w") as f:
                f.write("{}\n".format(hasta))
            os.replace(ruta + ".tmp", ruta)
            self.hasta = hasta

    def publicado(self, inicio):
        """Lo que falte tras una publicación que empezó en `inicio` cambió después: sus eventos esperaban en la cola."""
        if not self.cambios.rutas and not self.cambios.por_revisar:
            self.cambios.leer()
            self.desde = inicio
        self.constar()

    def mirar_bases(self):
        """Tras publicar: comprueba, cada BASE_PARADA como mucho, que Litestream sigue subiendo."""
        if not RESPALDO or time.monotonic() - self.miradas < BASE_PARADA:
            return
        self.miradas = time.monotonic()
        self.paradas = bases_paradas(self.m["dbs"], self.m.get("copias"))
        if self.paradas:
            aviso("bases que Litestream no está subiendo: {}".format(", ".join(map(repr, self.paradas))))
        self.constar()

    def copias(self):
        """{base: carpeta de su réplica} de las que van por la copia intermedia: las que ya iban y las que hoy pasan del
        umbral. No vuelven atrás. La que entra estrena carpeta: así nunca se restaura la copia de una vez anterior."""
        if not (RSYNC and LITESTREAM and UMBRAL_COPIA):
            return {}
        antes = (self.m or {}).get("copias") or {}
        return {d: antes.get(d) or self.estrenadas.setdefault(d, "{}-copia-{}".format(REPLICAS, os.urandom(4).hex()))
                for d in sorted(self.cambios.dbs) if d in antes or d in self.estrenadas or grande(d)}

    def pendiente(self):
        """Hay algo que publicar. La primera copia espera a tener el home entero."""
        if not self.m and self.cambios.por_revisar:
            return False
        return bool(self.cambios.rutas or self.base or not self.m or sorted(self.cambios.dbs) != self.m["dbs"]
                    or self.copias() != (self.m.get("copias") or {}))

    def planificar(self, rutas):
        """(registros que subir, rutas borradas, filas que sobran en el índice)."""
        registros, borrados, sobran = [], [], []
        for rel in rutas:
            try:
                st = os.lstat(os.path.join(HOME, rel))
            except (FileNotFoundError, NotADirectoryError):
                st = None
            except PermissionError as e:
                aviso("ilegible, no se copia: {}".format(e))
                continue
            if st and (replicada(rel) or auxiliar(rel)):
                continue  # se anotó antes de tener cabecera de SQLite
            en_s3, cola = self.indice.fila(rel)
            es_base = es_db(rel) or (en_s3 or "").startswith(FIRMA_FOTO)
            debajo = [] if st and stat.S_ISDIR(st.st_mode) else self.indice.subarbol(rel)
            # Con una base en marcha se anota todo lo que falta: la base puede haberlo visto antes de que se borrara.
            if debajo or (st is None and (en_s3 or self.corte is not None or es_base)):
                borrados += [rel + s for s in SUFIJOS_DB] if es_base else [rel]
                sobran += [rel] + debajo
            foto = st is not None and con_foto(rel)
            if st is None or (firma_foto(rel, st) if foto else firma(st)) == en_s3:
                continue
            if foto:  # un -wal que subió antes no puede quedar junto a la foto: SQLite lo aplicaría encima
                borrados += [rel + s for s in SUFIJOS_DB[1:]]
                sobran += [rel + s for s in SUFIJOS_DB[1:] if self.indice.fila(rel + s)[0]]
            desde = 0
            if cola and stat.S_ISREG(st.st_mode):
                inodo, tam = map(int, en_s3.split(":")[:2])
                # Solo si cabe en una parte: si no encaja se queda fuera entero, nunca un trozo sin el anterior.
                if inodo == st.st_ino and tam < st.st_size <= tam + PARTE_BYTES and huella_de(rel, tam) == cola:
                    desde = tam
            if rel.endswith("-wal") and rel not in self.avisadas:
                self.avisadas.add(rel)
                aviso("SQLite en uso fuera de ESTADO_BASES, su copia puede quedar a medias: " + repr(base_de(rel)))
            registros += trozos(rel, st, desde, cola if desde else None)
        return registros, borrados, sobran

    def publicar(self):
        """Sube lo pendiente como un delta y publica el manifiesto. RuntimeError: se reintenta sin perder nada."""
        for rel in list(self.cambios.dbs):  # las que se han ido con su carpeta no dan evento
            self.cambios.anotar(rel)
        rutas = sorted(self.cambios.rutas)[:RUTAS_POR_DELTA]  # una carpeta va antes que lo que cuelga de ella
        registros, borrados, sobran = self.planificar(rutas)
        m = self.m or {"version": 1, "base": [], "deltas": []}
        base, deltas = (self.base, m["deltas"][self.corte:]) if self.base else (m["base"], m["deltas"])
        dbs, nuevas, filas = sorted(self.cambios.dbs), [], []
        if not base:
            borrados = []  # la primera copia no tiene nada debajo
        copias = self.copias()
        if registros or borrados or self.base or not self.m or dbs != m["dbs"] or copias != (m.get("copias") or {}):
            revisar_fence()
            tomar_lease()
            with tempfile.TemporaryDirectory() as tmp:
                tar = os.path.join(tmp, "p.tar.gz")
                for lote in lotes(registros) if registros else [[]] if borrados else []:
                    filas += empaquetar(tar, lote, borrados)
                    borrados = []
                    self.numero += 1
                    nuevas.append(["objetos/{}/d{:06d}.tar.gz".format(self.gen, self.numero), os.path.getsize(tar)])
                    comprobar_techo(ocupan(base + deltas + nuevas))
                    mantener_lease()
                    subir(tar, nuevas[-1][0], renovar=tomar_lease)
            mantener_lease()
            if WORKSPACE and not marcado():
                sys.exit("estado: el volumen se está borrando (ya no tiene su marca): no lo publico")
            self.escribir(dict(version=1, escritor=ESCRITOR, dbs=dbs, copias=copias, base=base or nuevas,
                               deltas=deltas + nuevas if base else []))
            if self.base:
                self.base = self.corte = None
                self.hijo = Hijo(limpiar, {generacion(o) for o, _ in base} | {self.gen})
            print("estado: subidas {} rutas y {} borradas en {} bytes".format(len(filas), len(sobran), ocupan(nuevas)),
                  flush=True)
            self.indice.guardar(filas, sobran)
        self.cambios.rutas.difference_update(rutas)

    def escribir(self, m):
        comprobar_techo(ocupan(m["base"] + m["deltas"]))
        while True:
            etag = escribir_manifiesto(m, self.etag)
            if etag:
                self.m, self.etag = m, etag
                return
            # O una escritura nuestra que sí llegó aunque su respuesta se perdiera, o la copia ya es de otro.
            actual, self.etag = leer_manifiesto()
            if not actual or actual["escritor"] != ESCRITOR:
                raise EscritorPerdido("la copia de S3 ya es de otro escritor: este home deja de subir")

    def renovar_base(self):
        """Empieza otra base si los deltas ya pesan demasiado."""
        base, deltas = ocupan(self.m["base"]), ocupan(self.m["deltas"])
        tope = max(base // 4, DELTAS_BYTES)
        if MAX_BYTES:
            tope = min(tope, (MAX_BYTES - base) // 2)  # que quepan los deltas de mientras se hace
        if (self.hijo or self.base or time.monotonic() < self.sin_base_hasta
                or (deltas <= max(DELTAS_MINIMO, tope) and len(self.m["deltas"]) <= DELTAS_NUMERO)):
            return
        print("estado: hago otra base ({} deltas, {} bytes)".format(len(self.m["deltas"]), deltas), flush=True)
        # Desde aquí los deltas van a otra generación: los de antes se borran con la base que sustituye esta.
        self.gen, self.corte = os.urandom(4).hex(), len(self.m["deltas"])
        self.hijo = Hijo(hacer_base)

    def recoger(self):
        """El hijo ha acabado."""
        resultado, self.hijo = self.hijo.acabar(), None
        if self.corte is None:
            if not resultado:
                aviso("la limpieza de partes viejas ha fallado: las borra la siguiente")
        elif resultado:
            self.base = resultado[0]
            self.cambios.leer()  # lo borrado mientras se hacía se apunta antes de publicarla
        else:
            aviso("la base nueva ha fallado: sigo con la anterior")
            self.corte, self.sin_base_hasta = None, time.monotonic() + ESPERA_BASE


def lanzar_litestream(nombre, bases):
    """Un `litestream replicate` de [(ruta en el disco, «carpeta/base» bajo el prefijo, meta-path o None)]."""
    comun = {"type": "s3", "bucket": os.environ["ESTADO_BUCKET"], "endpoint": os.environ["ESTADO_ENDPOINT"],
             "region": os.environ["ESTADO_REGION"]}
    # Retención explícita: por defecto Litestream 0.5 guarda 24 h de historial y aquí está la única copia.
    config = {"snapshot": {"interval": "24h", "retention": RETENCION}, "dbs": []}
    for ruta, destino, meta in bases:
        base = {"path": ruta, "replica": dict(comun, path="{}/{}".format(os.environ["ESTADO_PREFIJO"], destino))}
        if meta:
            base["meta-path"] = meta
        config["dbs"].append(base)
    if RESPALDO:  # a nivel info escribe una línea por base y segundo
        config["logging"] = {"level": "warn"}
    fichero = os.path.join(HOME, PROPIO, nombre)
    with open(fichero, "w") as f:
        json.dump(config, f)  # JSON es YAML
    proc = subprocess.Popen([LITESTREAM, "replicate", "-config", fichero, "-no-expand-env"])
    return proc, os.pidfd_open(proc.pid)  # legible cuando el hijo muere: sin sondeo


def acabar_litestream(proc, pidfd):
    """Tras el SIGTERM Litestream sincroniza lo pendiente antes de salir."""
    if proc:
        try:
            proc.wait(timeout=20)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        os.close(pidfd)


class Replica:
    """Litestream como hijo, con las bases una a una: su vigilancia de directorio (0.5.14) no da de alta bases nuevas
    dentro del pod (medido 15-12) y no sabe excluir rutas. Se relanza cuando cambia el conjunto."""

    def __init__(self):
        self.proc = self.pidfd = None
        self.dbs = []
        self.intermedia = Intermedia()

    def poner(self, dbs, copias=None):
        copias = copias or {}
        vivas = [d for d in dbs if d not in copias]
        if LITESTREAM and vivas != self.dbs:
            print("estado: Litestream con {} bases (antes {})".format(len(vivas), len(self.dbs)), flush=True)
            self.parar_vivas()
            self.dbs = vivas
            self.arrancar()
        if LITESTREAM:
            self.intermedia.poner(copias)

    def arrancar(self):
        # Se vuelve a pesar aquí: ni al relanzarlo se abre una viva que haya pasado del umbral desde que se clasificó.
        vivas = [d for d in self.dbs if not grande(d)]
        if not vivas:
            return
        bases = [(os.path.join(HOME, d), REPLICAS + "/" + d,
                  os.path.join(HOME, PROPIO, REPLICAS, d + "-litestream") if REPLICAS != "db" else None) for d in vivas]
        self.proc, self.pidfd = lanzar_litestream("litestream.yml", bases)

    def fds(self):
        return ([self.pidfd] if self.proc else []) + self.intermedia.fds()

    def replicando(self):
        """Hay Litestream (o bases que lo piden): mientras tanto se sostiene el lease y se mira el manifiesto."""
        return bool(self.proc or self.dbs or self.intermedia.proc or self.intermedia.carpetas)

    def atender(self, listo):
        if self.proc and self.pidfd in listo:
            self.revivir()
        self.intermedia.atender(listo)

    def revivir(self):
        aviso("Litestream salió con código {}: lo relanzo".format(self.proc.wait()))
        time.sleep(1)  # que uno que muere al arrancar no gire en vacío
        self.esperar_vivas()
        self.arrancar()

    def parar_vivas(self):
        if self.proc:
            self.proc.terminate()
        self.esperar_vivas()

    def esperar_vivas(self):
        acabar_litestream(self.proc, self.pidfd)
        self.proc = self.pidfd = None

    def terminar(self):
        """SIGTERM a los hijos, sin esperarlos: a la vez que el último delta."""
        if self.proc:
            self.proc.terminate()
        self.intermedia.terminar()

    def esperar(self):
        self.esperar_vivas()
        self.intermedia.esperar()


class Intermedia:
    """Las bases grandes: sqlite3_rsync de cada viva a su copia, cada una en su ciclo, y un Litestream aparte sobre las
    copias. Va en el select() del vigilante, sin hilos (la base de ficheros hace fork)."""

    def __init__(self):
        self.carpetas = {}  # base -> carpeta de su réplica
        self.proximas = {}  # base -> cuándo toca la pasada siguiente
        self.pasadas = {}  # base -> (sqlite3_rsync en marcha, su pidfd, su salida, cuándo empezó)
        self.hechas, self.replicadas = set(), []
        self.proc = self.pidfd = None

    def destino(self, rel):
        """La copia local va con su carpeta: otra carpeta es otra copia y otro estado de Litestream."""
        return os.path.join(HOME, COPIAS, self.carpetas[rel], rel)

    def poner(self, carpetas):
        if carpetas == self.carpetas:
            return
        print("estado: copia intermedia de {} bases".format(len(carpetas)), flush=True)
        for rel in list(self.pasadas):
            if carpetas.get(rel) != self.carpetas[rel]:
                self.cortar(rel)
        self.parar_replica()
        self.hechas = {d for d in self.hechas if carpetas.get(d) == self.carpetas[d]}
        self.proximas = {d: self.proximas.get(d, 0.0) if carpetas[d] == self.carpetas.get(d) else 0.0 for d in carpetas}
        self.carpetas = dict(carpetas)
        raiz = os.path.join(HOME, COPIAS)
        for vieja in set(os.listdir(raiz) if os.path.isdir(raiz) else ()) - set(carpetas.values()):
            shutil.rmtree(os.path.join(raiz, vieja), ignore_errors=True)
        self.replicar()
        self.avanzar()

    def fds(self):
        return [p[1] for p in self.pasadas.values()] + ([self.pidfd] if self.proc else [])

    def espera(self):
        """Segundos hasta la pasada siguiente; None si todas las bases están en marcha o no hay ninguna."""
        quietas = [t for d, t in self.proximas.items() if d not in self.pasadas]
        return max(0.0, min(quietas) - time.monotonic()) if quietas else None

    def atender(self, listo):
        if self.proc and self.pidfd in listo:
            aviso("Litestream de las copias salió con código {}: lo relanzo".format(self.proc.wait()))
            time.sleep(1)
            self.parar_replica()
            self.replicar()
        for rel in [d for d, p in self.pasadas.items() if p[1] in listo]:
            self.recoger(rel)
        self.avanzar()

    def avanzar(self):
        ahora = time.monotonic()
        for rel, cuando in self.proximas.items():
            if rel in self.pasadas or ahora < cuando:
                continue
            destino = self.destino(rel)
            os.makedirs(os.path.dirname(destino), exist_ok=True)
            salida = tempfile.TemporaryFile()
            try:
                proc = subprocess.Popen([RSYNC, os.path.join(HOME, rel), destino], stdout=salida, stderr=salida)
            except OSError as e:
                aviso("no puedo lanzar {}: {}".format(RSYNC, e))
                salida.close()
                self.proximas[rel] = ahora + PAUSA_MAX
                continue
            self.pasadas[rel] = (proc, os.pidfd_open(proc.pid), salida, ahora)

    def recoger(self, rel):
        proc, pidfd, salida, empezo = self.pasadas.pop(rel)
        codigo = proc.wait()
        os.close(pidfd)
        salida.seek(0)
        texto = salida.read()[-300:].decode("utf-8", "replace").strip()
        salida.close()
        ahora = time.monotonic()
        # La pausa cuenta desde que acaba la pasada.
        self.proximas[rel] = ahora + min(PAUSA_MAX, max(PAUSA_MIN, FACTOR_COPIA * (ahora - empezo)))
        if codigo == 0 and self.preparar(self.destino(rel)):
            self.hechas.add(rel)
            self.replicar()
        else:
            aviso("la copia de {!r} ha fallado ({}): {}".format(rel, codigo, texto))

    def cortar(self, rel):
        """A medias no rompe la copia: sqlite3_rsync escribe en una transacción."""
        proc, pidfd, salida, _ = self.pasadas.pop(rel)
        proc.kill()
        proc.wait()
        os.close(pidfd)
        salida.close()

    def preparar(self, copia):
        try:
            con = sqlite3.connect(copia, timeout=30)
            try:
                for sentencia in TABLAS_LITESTREAM:
                    con.execute(sentencia)
                con.commit()
            finally:
                con.close()
            return True
        except sqlite3.Error:  # el SQLite del python de la imagen no abre los esquemas de Orca: con node
            codigo = "const d=new (require('node:sqlite').DatabaseSync)(process.argv[1],{timeout:30000});" + \
                "".join("d.exec('{}');".format(t) for t in TABLAS_LITESTREAM)
            return subprocess.call(["node", "-e", codigo, copia]) == 0

    def replicar(self):
        """El Litestream de las copias, con las que ya tienen una pasada entera."""
        listas = sorted(d for d in self.proximas if d in self.hechas)
        if listas == self.replicadas and self.proc:
            return
        self.parar_replica()
        self.replicadas = listas
        if listas:
            self.proc, self.pidfd = lanzar_litestream(
                "litestream-copias.yml", [(self.destino(d), self.carpetas[d] + "/" + d, None) for d in listas])

    def parar_replica(self):
        if self.proc:
            self.proc.terminate()
        acabar_litestream(self.proc, self.pidfd)
        self.proc = self.pidfd = None
        self.replicadas = []

    def terminar(self):
        for rel in list(self.pasadas):
            self.cortar(rel)
        self.proximas, self.carpetas = {}, {}
        if self.proc:
            self.proc.terminate()

    def esperar(self):
        acabar_litestream(self.proc, self.pidfd)
        self.proc = self.pidfd = None


def abrir_copia_propia(fin=None):
    """La copia de este home. Sale con error si la de S3 es de otro escritor. Con S3 caído espera hasta que `fin` se
    pueda leer; sin `fin`, falla."""
    global ESCRITOR
    if WORKSPACE and not marcado():
        sys.exit("estado: el home no terminó de restaurarse: no lo subo")
    indice = Indice()
    if WORKSPACE and not indice.meta("escritor"):
        sys.exit("estado: este home es de una versión anterior, sin índice: suspende la sesión y reanúdala")
    ESCRITOR = indice.meta("escritor") or ESCRITOR  # el mismo dueño aunque se reinicie el contenedor
    while True:
        try:
            m, etag = leer_manifiesto()
            break
        except RuntimeError as e:  # S3 caído: Orca sigue; lo que cambie entretanto lo dirá el índice
            if fin is None:
                raise
            aviso(str(e))
            if select.select([fin], [], [], ESPERA_RAFAGA)[0]:
                sys.exit("estado: parada sin haber llegado a S3")
    if m and m["escritor"] != ESCRITOR:
        sys.exit("estado: la copia de S3 es de otro escritor ({}): este home no sube".format(m["escritor"]))
    if not m:
        indice.con.close()
        indice = Indice(nuevo=True)  # en S3 no hay nada: lo que diga un índice anterior ya no vale
    indice.poner_meta(escritor=ESCRITOR)
    return Copia(indice, m, etag)


def vigilar():
    if RESPALDO and not os.environ["ESTADO_PREFIJO"].endswith("-respaldo"):
        sys.exit("estado: una copia de respaldo solo sube a un prefijo *-respaldo")
    if LITESTREAM and UMBRAL_COPIA and not RSYNC:  # nunca en silencio: abriría las bases grandes en directo
        sys.exit("estado: daemon.state.intermediate.thresholdBytes es {} y esta imagen no trae sqlite3_rsync: no "
                 "arranco".format(UMBRAL_COPIA))
    # La señal es un descriptor más del select(): una subida en marcha acaba, y nada queda a medias.
    fin = os.eventfd(0)
    signal.signal(signal.SIGTERM, lambda *_: os.eventfd_write(fin, 1))
    quitar(os.path.join(HOME, AL_DIA))  # la de antes de reiniciarse no vale
    copia, replica = abrir_copia_propia(fin), Replica()
    try:
        if LITESTREAM and not UMBRAL_COPIA and (copia.m or {}).get("copias"):
            sys.exit("estado: el manifiesto lleva bases en copia intermedia y daemon.state.intermediate.thresholdBytes "
                     "es 0: no arranco (se abrirían en directo)")
        if not tomar_fence(fin):  # el dueño del lease y del manifiesto es el único dueño de Litestream
            return
        try:
            replica.poner(sorted(copia.cambios.dbs), copia.copias())
            atender(fin, copia, replica)
            replica.terminar()  # a la vez que el último delta: el grace es uno para los dos
            try:
                despedir(copia)
            except EscritorPerdido as e:
                replica.esperar()
                soltar_lease()
                sys.exit("estado: " + str(e))
            replica.esperar()
            soltar_lease()
        except BaseException:
            replica.terminar()
            replica.esperar()
            raise
    finally:
        if copia.hijo:
            copia.hijo.acabar()


def atender(fin, copia, replica):
    """Sube lo que cambia hasta que llega el SIGTERM. Si pierde el lease o el manifiesto, para sus hijos y sale."""
    cambios, pendiente = copia.cambios, None  # pendiente: instante del primer cambio aún sin subir
    proximo = time.monotonic() + LEASE_TTL / 3  # próxima comprobación del fence mientras Litestream vive
    while True:
        espera = 0 if cambios.por_revisar else None
        if espera is None and pendiente is not None:
            espera = max(0.0, min(ESPERA_RAFAGA, pendiente + ESPERA_MAXIMA - time.monotonic()))
        if espera is None and RESPALDO:
            espera = RETRASO_MAXIMO / 4  # despierta para renovar AL_DIA
        hijo = copia.hijo.fds if copia.hijo else []
        pasada = replica.intermedia.espera()
        if pasada is not None:
            espera = pasada if espera is None else min(espera, pasada)
        if replica.replicando():
            resta = max(0.0, proximo - time.monotonic())
            espera = resta if espera is None else min(espera, resta)
        fds = [fin, cambios.fd] + hijo + replica.fds()
        listo, _, _ = select.select(fds, [], [], espera)
        if fin in listo:
            return
        try:
            if replica.replicando() and time.monotonic() >= proximo:
                try:
                    mantener_lease()  # el lease que ata el Litestream hijo se renueva mientras vive
                    revisar_fence()
                except EscritorPerdido:
                    raise
                except RuntimeError as e:  # S3 caído: se reintenta en la comprobación siguiente
                    aviso(str(e))
                proximo = time.monotonic() + LEASE_TTL / 3
            replica.atender(listo)
            if set(hijo) & set(listo):
                copia.recoger()
            if cambios.fd in listo:
                cambios.leer()
            calma = not listo and not cambios.por_revisar
            cambios.revisar()
            grandes = copia.copias()
            if grandes != replica.intermedia.carpetas:  # sin esperar a publicar: la que crece se suelta ya
                replica.poner(sorted(cambios.dbs), grandes)
            copia.constar()
            if pendiente is None and copia.pendiente():
                pendiente = time.monotonic()
            elif pendiente is not None and (calma or time.monotonic() - pendiente >= ESPERA_MAXIMA):
                pendiente, inicio = None, time.time()
                try:
                    copia.publicar()
                    copia.publicado(inicio)
                    copia.renovar_base()
                    copia.mirar_bases()
                    replica.poner(copia.m["dbs"], copia.m.get("copias"))
                    if copia.pendiente():  # sus eventos ya se han leído: nada más va a despertar al select
                        pendiente = time.monotonic()
                except EscritorPerdido:
                    raise
                except RuntimeError as e:  # S3 caído: reintenta tras ESPERA_RAFAGA
                    aviso(str(e))
                    pendiente = time.monotonic()
        except EscritorPerdido as e:  # ya no somos el dueño: el fence incluye los Litestream hijos
            aviso(str(e))
            replica.terminar()
            replica.esperar()
            soltar_lease()
            sys.exit("estado: " + str(e))


def poner_al_dia(copia):
    """Sube todo lo que quede por subir de un home que ya nadie escribe."""
    while copia.cambios.por_revisar or copia.pendiente():
        copia.cambios.leer()
        copia.cambios.revisar(ESPERA_MAXIMA)
        if copia.pendiente():
            copia.publicar()
            copia.cambios.leer()


def despedir(copia):
    """Lo que quede por subir. Insiste hasta conseguirlo o hasta que el kubelet corte al acabar el grace."""
    while True:
        try:
            copia.cambios.leer()
            copia.constar()
            return poner_al_dia(copia)
        except EscritorPerdido:
            raise
        except RuntimeError as e:
            aviso(str(e))
            time.sleep(1)


if __name__ == "__main__":
    {"restaurar": restaurar, "vigilar": vigilar, "subir": subir_una_vez, "reclamar": reclamar_entera,
     "borrar": borrar, "extraer": extraer, "foto": foto, "bajar-foto": bajar_foto}[sys.argv[1]]()
