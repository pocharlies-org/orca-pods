"""Estado del daemon en S3 (INFRA-1774): el home vive en disco local del nodo y se copia a S3.

Las bases SQLite las replica Litestream, que corre como hijo de `vigilar`. Este script lleva el resto
del home (claves, JSON de Orca, perfiles) como un solo tar en `<prefijo>/ficheros.tar.gz`:

  restaurar  initContainer: baja el tar y lo abre en el home; si S3 aún no tiene nada y hay
             semilla (el PVC del modo anterior montado en ESTADO_SEMILLA), copia la semilla.
             Deja en ESTADO_LISTA_DB las bases que el initContainer de Litestream restaura.
  vigilar    sidecar: sube el tar al arrancar, cada vez que inotify ve un cambio en el home
             (sin reloj: espera eventos) y al recibir SIGTERM; una subida fallida se reintenta.
             Lanza Litestream y lo relanza cuando cambia el conjunto de bases; al SIGTERM lo para
             antes (su última sincronización).

Un solo escritor del tar: cada subida renueva antes el lease `<prefijo>/ficheros.lock` con
escrituras condicionales (If-None-Match / If-Match), el mismo mecanismo que el `lock.json` de
Litestream para las bases. Sin lease no hay PUT, y mientras dura el PUT (hasta ESTADO_PUT_TIMEOUT)
se renueva cada LEASE_TTL/3; si una renovación falla, el PUT se corta antes de que el lease caduque.
Un tar mayor que ESTADO_MAX_BYTES no se sube: el vigilante sale con error. Las dos cifras vienen de
los values del chart (obligatorias en modo s3).

  subir      INFRA-1794, copia de un workspace de Mac al suspenderlo (ESTADO_MODO_WORKSPACE=1): con el
             pod del workspace ya parado, sube el home entero una vez (bases SQLite y `*.lock` de los
             repos incluidos, solo fuera sockets) y suelta el lease. El volumen se borra solo si sale.
  borrar     INFRA-1794, destroy de un workspace: con su lease, borra su copia (tar y lease).
Solo biblioteca estándar y curl (firma SigV4 de curl; la credencial va por stdin, nunca en argv).
"""

import ctypes
import fnmatch
import io
import json
import os
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tarfile
import tempfile
import time

HOME = os.environ.get("ESTADO_HOME", "/home/orca")
LISTA_DB = os.environ.get("ESTADO_LISTA_DB", os.path.join(HOME, ".orca-pods-estado", "dbs.txt"))
SEMILLA = os.environ.get("ESTADO_SEMILLA", "")
# Patrones fnmatch sobre el NOMBRE (no la ruta): lo que no va en el tar.
EXCLUIR_BASE = ["*.db", "*.db-wal", "*.db-shm", "*.db-journal", "*-litestream", "*.sock",
                "*.pid", "*.lock", "*.tmp", "lost+found", ".orca-pods-estado"]
if os.environ.get("ESTADO_MODO_WORKSPACE") == "1":
    # Workspace parado: sus bases están cerradas y van en el tar; `*.lock` y `*.tmp` son de los repos
    # (yarn.lock, Cargo.lock…), no de este proceso.
    EXCLUIR_BASE = ["*.sock", "lost+found", ".orca-pods-estado"]
EXCLUIR = EXCLUIR_BASE + [p for p in os.environ.get("ESTADO_EXCLUIR", "").split(",") if p]
ESPERA_RAFAGA = 2.0  # segundos sin eventos antes de subir: agrupa una ráfaga de escrituras
ESPERA_MAXIMA = 10.0  # con cambios seguidos, sube igual pasado este tiempo (si no, nunca subiría)
# Binario y config de Litestream; vacío = este proceso no lo lleva (los tests).
LITESTREAM = os.environ.get("ESTADO_LITESTREAM", "")
LITESTREAM_CONFIG = os.environ.get("ESTADO_LITESTREAM_CONFIG", "")
MAX_BYTES = int(os.environ.get("ESTADO_MAX_BYTES") or 0)  # techo del tar; 0 = sin techo (solo tests)
PUT_TIMEOUT = int(os.environ.get("ESTADO_PUT_TIMEOUT") or 0)  # segundos de un PUT del tar; 0 = sin límite
LEASE_TTL = 30  # segundos, el TTL por defecto del lease de Litestream
LEASE_PETICION = 5  # segundos como mucho por petición al lease: una renovación (2) cabe en TTL/3
ESCRITOR = "{}-{}".format(socket.gethostname(), os.urandom(4).hex())  # dueño del lease


def excluido(nombre):
    return any(fnmatch.fnmatch(nombre, p) for p in EXCLUIR)


def es_db(nombre):
    return fnmatch.fnmatch(nombre, "*.db")


def recorrer(home):
    """(ficheros a empaquetar, bases SQLite), ambos con ruta relativa al home."""
    ficheros, dbs = [], []
    for raiz, dirs, nombres in os.walk(home):
        dirs[:] = [d for d in dirs if not excluido(d)]
        for n in nombres:
            rel = os.path.relpath(os.path.join(raiz, n), home)
            if es_db(n):
                dbs.append(rel)
            if excluido(n):
                continue
            ruta = os.path.join(raiz, n)
            if os.path.islink(ruta) or os.path.isfile(ruta):  # fuera sockets y fifos
                ficheros.append(rel)
        for d in dirs:
            if os.path.islink(os.path.join(raiz, d)):
                ficheros.append(os.path.relpath(os.path.join(raiz, d), home))
    return sorted(ficheros), sorted(dbs)


def empaquetar(home, destino):
    """Escribe el tar.gz del home (con dbs.txt dentro) y devuelve la lista de bases."""
    ficheros, dbs = recorrer(home)
    with tarfile.open(destino, "w:gz") as tar:
        for rel in ficheros:
            try:
                tar.add(os.path.join(home, rel), arcname=rel, recursive=False)
            except FileNotFoundError:
                pass  # borrado entre el recorrido y el tar: lo recoge la próxima subida
        datos = ("\n".join(dbs) + "\n").encode()
        info = tarfile.TarInfo(".orca-pods-estado/dbs.txt")
        info.size = len(datos)
        tar.addfile(info, io.BytesIO(datos))
    return dbs


def _dentro(home, ruta):
    base = os.path.realpath(home)
    return os.path.commonpath([base, os.path.realpath(ruta)]) == base


def abrir(origen, home):
    # El Python 3.11.2 de la imagen no trae filter="data": se valida a mano que nada salga del home.
    with tarfile.open(origen, "r:gz") as tar:
        miembros = []
        for m in tar.getmembers():
            destino = os.path.join(home, m.name)
            fuera = os.path.isabs(m.name) or not _dentro(home, destino) or (
                m.issym() and not _dentro(home, os.path.join(os.path.dirname(destino), m.linkname)))
            if fuera or m.islnk() or not (m.isfile() or m.isdir() or m.issym()):
                print("estado: entrada del tar ignorada (sale del home o tipo no admitido): " + m.name,
                      file=sys.stderr, flush=True)
                continue
            miembros.append(m)
        tar.extractall(home, members=miembros)


# --- S3 con curl --------------------------------------------------------------------------------

def _url(nombre="ficheros.tar.gz"):
    return "https://{}/{}/{}/{}".format(
        os.environ["ESTADO_ENDPOINT"], os.environ["ESTADO_BUCKET"], os.environ["ESTADO_PREFIJO"], nombre)


def _curl(args, renovar=None):
    """curl con la credencial por stdin. Con `renovar`, la llama cada LEASE_TTL/3 mientras curl
    corre; si lanza, corta curl y relanza."""
    region = os.environ["ESTADO_REGION"]
    cred = 'user = "{}:{}"\n'.format(os.environ["LITESTREAM_ACCESS_KEY_ID"],
                                     os.environ["LITESTREAM_SECRET_ACCESS_KEY"])
    # El curl 7.88 de la imagen no añade x-amz-content-sha256 y OVH responde 400 sin él (medido 14-12).
    cmd = ["curl", "-sS", "--retry", "3", "--aws-sigv4", "aws:amz:{}:s3".format(region),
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
    except BaseException:  # renovación fallida o SIGTERM: el PUT no sigue sin lease
        proc.kill()
        proc.communicate()
        raise


def _lease(args):
    """(código HTTP, ETag, cuerpo) de una petición sobre ficheros.lock."""
    # Sin `-H "Expect:"`: el curl 7.88 de la imagen firma esa cabecera vacía y OVH responde 403
    # SignatureDoesNotMatch (medido 15-12, INFRA-1794): el lease nunca se tomaba y el tar no subía.
    r = _curl(["-i", "--retry", "0", "--max-time", str(LEASE_PETICION)] + args
              + [_url("ficheros.lock")])
    if r.returncode != 0:
        raise RuntimeError("lease del tar: " + r.stderr.decode(errors="replace").strip())
    cabeceras, _, cuerpo = r.stdout.partition(b"\r\n\r\n")
    lineas = cabeceras.decode(errors="replace").split("\r\n")
    etag = next((l.split(":", 1)[1].strip() for l in lineas[1:] if l.lower().startswith("etag:")), None)
    return int(lineas[0].split()[1]), etag, cuerpo


def tomar_lease(ttl=None):
    """Toma o renueva el lease del tar para `ttl` segundos (LEASE_TTL; 0 lo suelta). RuntimeError si
    otro escritor lo tiene vigente o lo cambia entre la lectura y la escritura."""
    ttl = LEASE_TTL if ttl is None else ttl
    codigo, etag, cuerpo = _lease([])
    if codigo == 404:
        condicion = "If-None-Match: *"
    elif codigo == 200:
        try:
            actual = json.loads(cuerpo)
        except ValueError:
            actual = {}  # ilegible = caducado: se pisa con If-Match
        if actual.get("escritor") != ESCRITOR and actual.get("caduca", 0) > time.time():
            raise RuntimeError("lease del tar en manos de {} (caduca en {:.0f} s): no subo".format(
                actual.get("escritor"), actual["caduca"] - time.time()))
        condicion = "If-Match: " + str(etag)
    else:
        raise RuntimeError("lease del tar: lectura con HTTP {}".format(codigo))
    nuevo = json.dumps({"escritor": ESCRITOR, "caduca": time.time() + ttl})
    codigo, _, _ = _lease(["-X", "PUT", "-H", condicion, "-H", "Content-Type: application/json",
                           "--data-binary", nuevo])
    if codigo in (409, 412):
        raise RuntimeError("lease del tar: otro escritor lo tomó a la vez (HTTP {}): no subo".format(codigo))
    if codigo != 200:
        raise RuntimeError("lease del tar: escritura con HTTP {}".format(codigo))


def subir(fichero):
    # Un solo intento (el reintento es el del bucle de vigilar, con lease renovado), acotado por
    # PUT_TIMEOUT y con el lease renovado mientras dura.
    limite = ["--max-time", str(PUT_TIMEOUT)] if PUT_TIMEOUT else []
    r = _curl(["-f", "--retry", "0"] + limite + ["-T", fichero, _url()], renovar=tomar_lease)
    if r.returncode != 0:
        raise RuntimeError("subida a S3 falló: " + r.stderr.decode(errors="replace").strip())


def bajar(destino):
    """True si había tar en S3; False si no existe (404). Otro error = excepción."""
    r = _curl(["-o", destino, "-w", "%{http_code}", _url()])
    codigo = r.stdout.decode().strip()
    if codigo == "200":
        return True
    if codigo == "404":
        return False
    raise RuntimeError("lectura de S3 falló (HTTP {}): {}".format(
        codigo, r.stderr.decode(errors="replace").strip()))


# --- órdenes -------------------------------------------------------------------------------------

def restaurar():
    os.makedirs(os.path.dirname(LISTA_DB), exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        tar = os.path.join(tmp, "f.tar.gz")
        if bajar(tar):
            abrir(tar, HOME)
            print("estado: ficheros restaurados desde S3", flush=True)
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
    # Lista para el initContainer de Litestream: las bases que el tar conoce y que no están ya aquí.
    dbs = []
    if os.path.exists(LISTA_DB):
        with open(LISTA_DB) as f:
            dbs = [l.strip() for l in f if l.strip()]
    # dbs.txt viene de S3: solo rutas relativas que queden dentro del home (veredicto de security).
    dbs = [d for d in dbs if not os.path.isabs(d) and _dentro(HOME, os.path.join(HOME, d))]
    with open(LISTA_DB, "w") as f:
        f.write("\n".join(d for d in dbs if not os.path.exists(os.path.join(HOME, d))) + "\n")


def subir_ahora():
    with tempfile.TemporaryDirectory() as tmp:
        tar = os.path.join(tmp, "f.tar.gz")
        dbs = empaquetar(HOME, tar)
        tamano = os.path.getsize(tar)
        if MAX_BYTES and tamano > MAX_BYTES:
            sys.exit("estado: el tar del home ocupa {} bytes, más que el techo ESTADO_MAX_BYTES={}: "
                     "no se sube".format(tamano, MAX_BYTES))
        tomar_lease()
        subir(tar)
    print("estado: home subido a S3 ({} bytes; {} bases {})".format(
        tamano, len(dbs), "dentro del tar" if "*.db" not in EXCLUIR_BASE else "bajo Litestream"),
          flush=True)
    return set(dbs)


def subir_una_vez():
    subir_ahora()
    tomar_lease(0)


def borrar():
    """Destroy de un workspace (Dani 15-12): borra su copia (tar y lease). Toma antes el lease: con otro
    escritor vivo no borra."""
    tomar_lease()
    for nombre in ("ficheros.tar.gz", "ficheros.lock"):
        r = _curl(["-f", "-X", "DELETE", _url(nombre)])
        if r.returncode != 0:
            raise RuntimeError("borrado de {} en S3 falló: {}".format(
                nombre, r.stderr.decode(errors="replace").strip()))
    print("estado: copia de S3 borrada ({})".format(os.environ["ESTADO_PREFIJO"]), flush=True)


IN_ATTRIB, IN_CLOSE_WRITE = 0x4, 0x8
IN_MOVED_FROM, IN_MOVED_TO, IN_CREATE, IN_DELETE = 0x40, 0x80, 0x100, 0x200
IN_Q_OVERFLOW, IN_ISDIR = 0x4000, 0x40000000
MASCARA = IN_ATTRIB | IN_CLOSE_WRITE | IN_MOVED_FROM | IN_MOVED_TO | IN_CREATE | IN_DELETE
EVENTO = struct.Struct("iIII")


class Inotify:
    def __init__(self):
        self.libc = ctypes.CDLL("libc.so.6", use_errno=True)
        self.fd = self.libc.inotify_init1(os.O_CLOEXEC)
        if self.fd < 0:
            raise OSError(ctypes.get_errno(), "inotify_init1")
        self.dirs = {}

    def vigilar_arbol(self, raiz):
        for d, subdirs, _ in os.walk(raiz):
            subdirs[:] = [s for s in subdirs if not excluido(s)]
            wd = self.libc.inotify_add_watch(self.fd, d.encode(), MASCARA)
            if wd >= 0:
                self.dirs[wd] = d

    def eventos(self):
        """Lee lo que haya y dice si algo cuenta como cambio del estado de ficheros."""
        datos, cambio, i = os.read(self.fd, 65536), False, 0
        while i < len(datos):
            wd, mask, _, largo = EVENTO.unpack_from(datos, i)
            nombre = datos[i + EVENTO.size:i + EVENTO.size + largo].rstrip(b"\0").decode(errors="replace")
            i += EVENTO.size + largo
            if mask & IN_Q_OVERFLOW:
                cambio = True
                continue
            if mask & IN_ISDIR and mask & (IN_CREATE | IN_MOVED_TO) and not excluido(nombre):
                self.vigilar_arbol(os.path.join(self.dirs.get(wd, HOME), nombre))
            if not nombre:
                continue
            # Una base nueva o borrada cambia dbs.txt; sus escrituras no (eso es de Litestream).
            if es_db(nombre) and mask & (IN_CREATE | IN_MOVED_TO | IN_DELETE | IN_MOVED_FROM):
                cambio = True
            elif not excluido(nombre):
                cambio = True
        return cambio


class Replica:
    """Litestream como hijo. Su vigilancia de directorio (0.5.14) no da de alta bases nuevas dentro
    del pod (recorre / con rutas relativas: «can't make home/orca/... relative to /home/orca»,
    medido 15-12), así que corre sin `watch` y se relanza cuando cambia el conjunto de bases."""

    def __init__(self):
        self.proc, self.pidfd = None, None

    def arrancar(self):
        self.proc = subprocess.Popen([LITESTREAM, "replicate", "-config", LITESTREAM_CONFIG])
        self.pidfd = os.pidfd_open(self.proc.pid)  # legible cuando el hijo muere: sin sondeo

    def parar(self):
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()  # SIGTERM: Litestream sincroniza lo pendiente antes de salir
            try:
                self.proc.wait(timeout=20)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
        if self.pidfd is not None:
            os.close(self.pidfd)
            self.pidfd = None

    def relanzar(self, motivo):
        print("estado: relanzo Litestream ({})".format(motivo), flush=True)
        self.parar()
        self.arrancar()


class Parar(Exception):
    pass


def _parar(*_):
    # Lanzar, no marcar: con PEP 475 el select() bloqueado se reintentaría tras la señal y nunca vería
    # la marca; la excepción sí lo despierta.
    raise Parar()


def vigilar():
    signal.signal(signal.SIGTERM, _parar)
    ino = Inotify()
    ino.vigilar_arbol(HOME)
    replica = Replica() if LITESTREAM else None
    try:
        dbs = set(recorrer(HOME)[1])
        if replica:
            replica.arrancar()
        pendiente = time.monotonic() - ESPERA_MAXIMA  # instante del primer cambio aún sin subir; ya: el arranque
        while True:
            espera = None
            if pendiente is not None:
                espera = max(0.0, min(ESPERA_RAFAGA, pendiente + ESPERA_MAXIMA - time.monotonic()))
            fds = [ino.fd] + ([replica.pidfd] if replica else [])
            listo, _, _ = select.select(fds, [], [], espera)
            if replica and replica.pidfd in listo:
                time.sleep(1)  # que un Litestream que muere al arrancar no gire en vacío
                replica.relanzar("salió con código {}".format(replica.proc.wait()))
                continue
            if listo and ino.eventos() and pendiente is None:
                pendiente = time.monotonic()
            if pendiente is not None and (not listo or time.monotonic() - pendiente >= ESPERA_MAXIMA):
                pendiente = None
                try:
                    nuevas = subir_ahora()
                except RuntimeError as e:  # S3 caído o lease ajeno: reintenta tras ESPERA_RAFAGA
                    print("estado: " + str(e), file=sys.stderr, flush=True)
                    pendiente = time.monotonic()
                    continue
                if replica and nuevas != dbs:
                    replica.relanzar("bases: {} → {}".format(len(dbs), len(nuevas)))
                dbs = nuevas
    except Parar:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        if replica:
            replica.parar()
        subir_ahora()
        try:
            tomar_lease(0)  # soltarlo: el pod siguiente sube sin esperar al TTL
        except RuntimeError as e:
            print("estado: " + str(e), file=sys.stderr, flush=True)


if __name__ == "__main__":
    {"restaurar": restaurar, "vigilar": vigilar, "subir": subir_una_vez, "borrar": borrar}[sys.argv[1]]()
