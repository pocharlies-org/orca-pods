"""estado.py contra un S3 falso (http, ETag, escrituras condicionales, listado por páginas): la copia de un home vuelve
igual, solo sube lo que cambia, y ni un segundo escritor, ni un S3 caído, ni una copia hostil la estropean."""
import atexit
import hashlib
import html
import importlib.util
import io
import json
import multiprocessing.util  # antes que nuestros atexit: el suyo espera a los hijos y tiene que ir después
import os
import re
import shutil
import socket
import sqlite3
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

RAIZ = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "chart", "orca-pods")
TMP = tempfile.mkdtemp()
atexit.register(lambda: tirar(TMP))
os.environ.update(ESTADO_BUCKET="b", ESTADO_REGION="r", ESTADO_ENDPOINT="no-se-usa", LITESTREAM_ACCESS_KEY_ID="x",
                  LITESTREAM_SECRET_ACCESS_KEY="y")


def cargar(**entorno):
    """Un estado.py con su propia configuración, que lee del entorno al importarse."""
    os.environ.update(entorno)
    spec = importlib.util.spec_from_file_location("estado_{}".format(len(sys.modules)),
                                                  os.path.join(RAIZ, "files", "estado", "estado.py"))
    m = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = m  # los procesos del pool reciben sus funciones por nombre
    spec.loader.exec_module(m)
    for k in entorno:
        del os.environ[k]
    m._bucket = lambda: "http://{}/b".format(open(ENDPOINT).read())
    m.ESPERA_RAFAGA, m.ESPERA_MAXIMA = 0.3, 1.5
    return m


# --- S3 falso -------------------------------------------------------------------------------------

objetos, puts, cerrojo = {}, [], threading.Lock()
retraso = {}  # trozo de ruta → segundos que tarda su PUT
averia = set()  # trozos de ruta cuyo PUT da 500


class S3Falso(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def _responder(self, codigo, cuerpo=b"", etag=None):
        self.send_response(codigo)
        if etag:
            self.send_header("ETag", etag)
        self.send_header("Content-Length", str(len(cuerpo)))
        self.end_headers()
        self.wfile.write(cuerpo)

    def do_GET(self):
        ruta, _, consulta = self.path.partition("?")
        if consulta:
            return self._listar(ruta, dict(urllib.parse.parse_qsl(consulta)))
        with cerrojo:
            obj = objetos.get(ruta)
        self._responder(200, *obj) if obj else self._responder(404)

    def _listar(self, bucket, q):
        with cerrojo:
            claves = sorted(urllib.parse.unquote(k[len(bucket) + 1:]) for k in objetos)
        claves = [html.escape(k) for k in claves if k.startswith(q["prefix"])]
        desde = int(q.get("continuation-token", 0))
        with cerrojo:
            pagina = "".join("<Contents><Key>{}</Key><LastModified>2026-12-22T20:00:00.000Z</LastModified><Size>{}</Size>"
                             "</Contents>".format(k, len(objetos["{}/{}".format(bucket, urllib.parse.quote(
                                 html.unescape(k)))][0])) for k in claves[desde:desde + 3])
        if desde + 3 < len(claves):
            pagina += "<NextContinuationToken>{}</NextContinuationToken>".format(desde + 3)
        self._responder(200, "<ListBucketResult>{}</ListBucketResult>".format(pagina).encode())

    def do_PUT(self):
        cuerpo = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        time.sleep(next((s for r, s in list(retraso.items()) if r in self.path), 0))
        if any(r in self.path for r in averia):
            return self._responder(500)
        with cerrojo:
            actual = objetos.get(self.path)
            if self.headers.get("If-None-Match") == "*" and actual:
                return self._responder(412)
            if self.headers.get("If-Match") is not None and (not actual or actual[1] != self.headers["If-Match"]):
                return self._responder(412)
            etag = '"{}"'.format(hashlib.md5(cuerpo).hexdigest())
            objetos[self.path] = (cuerpo, etag)
            puts.append((self.path, len(cuerpo)))
        self._responder(200, etag=etag)

    def do_DELETE(self):
        with cerrojo:
            objetos.pop(self.path, None)
        self._responder(204)


servidor = ThreadingHTTPServer(("127.0.0.1", 0), S3Falso)
servidor.daemon_threads = True
threading.Thread(target=servidor.serve_forever, daemon=True).start()
BIEN, MAL = "127.0.0.1:{}".format(servidor.server_address[1]), "127.0.0.1:1"  # en el 1 no escucha nadie
ENDPOINT = os.path.join(TMP, "endpoint")  # se relee en cada petición: se cambia en caliente, también en los hijos


def endpoint(e):
    with open(ENDPOINT, "w") as f:
        f.write(e)


# --- ayudas ---------------------------------------------------------------------------------------

def escribir(home, rel, datos, modo="wb"):
    ruta = os.path.join(home, rel)
    os.makedirs(os.path.dirname(ruta), exist_ok=True)
    with open(ruta, modo) as f:
        f.write(datos)


def arbol(home):
    """{ruta: (tipo, permisos, contenido)} del home, sin la carpeta del propio script."""
    r = {}
    for d, dirs, nombres in os.walk(home):
        if ".orca-pods-estado" in dirs:
            dirs.remove(".orca-pods-estado")
        for n in dirs + nombres:
            ruta = os.path.join(d, n)
            st, rel = os.lstat(ruta), os.path.relpath(ruta, home)
            if stat.S_ISLNK(st.st_mode):
                r[rel] = ("enlace", os.readlink(ruta))
            elif stat.S_ISDIR(st.st_mode):
                r[rel] = ("carpeta", oct(st.st_mode & 0o777))
            elif stat.S_ISREG(st.st_mode):
                r[rel] = ("fichero", oct(st.st_mode & 0o777), int(st.st_mtime), open(ruta, "rb").read())
    return r


def igual(home, copia, menos=()):
    """`copia` tiene lo mismo que `home`, salvo las rutas de `menos`."""
    esperado = {k: v for k, v in arbol(home).items() if not any(k == m or k.startswith(m + "/") for m in menos)}
    tiene = arbol(copia)
    distintas = [k for k in sorted(set(esperado) | set(tiene)) if esperado.get(k) != tiene.get(k)]
    assert not distintas, distintas[:10]


def tirar(home):
    """Borra un home aunque tenga carpetas sin permiso de escritura."""
    for d, _, _ in os.walk(home):
        os.chmod(d, 0o700)
    shutil.rmtree(home)


def leer(prefijo, nombre="manifiesto.json"):
    with cerrojo:
        obj = objetos.get("/b/{}/{}".format(prefijo, nombre))
    return json.loads(obj[0]) if obj else None


def rutas(prefijo):
    """Rutas de todas las partes del manifiesto (y `-ruta` de cada borrado)."""
    r, m = [], leer(prefijo) or {"base": [], "deltas": []}
    for objeto, tam in m["base"] + m["deltas"]:
        with cerrojo:
            datos = objetos["/b/{}/{}".format(prefijo, objeto)][0]
        assert len(datos) == tam, objeto
        with tarfile.open(fileobj=io.BytesIO(datos)) as t:
            for e in t:
                if e.name.endswith("/borrados.json"):
                    r += ["-" + b for b in json.loads(t.extractfile(e).read())]
                else:
                    r.append(e.name)
    return r


def subido(prefijo, desde=0):
    """Bytes de partes subidos al prefijo a partir del PUT número `desde`."""
    return sum(n for ruta, n in puts[desde:] if ruta.startswith("/b/{}/objetos/".format(prefijo)))


def esperar(cond, que, segundos=15):
    fin = time.monotonic() + segundos
    while not cond():
        assert time.monotonic() < fin, "no ha pasado: " + que
        time.sleep(0.05)


def casa(m, nombre, prefijo):
    m.HOME = os.path.join(TMP, nombre)
    m.LISTA_DB = os.path.join(m.HOME, ".orca-pods-estado", "dbs.txt")
    os.makedirs(m.HOME, exist_ok=True)
    os.environ["ESTADO_PREFIJO"] = prefijo
    return m.HOME


procesos = []


def lanzar(m, funcion="vigilar"):
    """Una orden en otro proceso, con la configuración que tenga `m` ahora y un escritor nuevo, como un pod."""
    m.ESCRITOR = "pod-{}".format(len(procesos))
    p = multiprocessing.get_context("fork").Process(target=getattr(m, funcion))
    p.start()
    procesos.append(p)
    return p


def parar(p, codigo=0):
    p.terminate()
    p.join(30)
    assert p.exitcode == codigo, p.exitcode


@atexit.register
def _matar_todo():
    for p in procesos:
        if p.is_alive():
            p.kill()


def restaurado(m, nombre, prefijo):
    """Home nuevo con la copia de `prefijo`, sin quitársela a quien la esté escribiendo."""
    home = casa(m, nombre, prefijo)
    m.abrir_copia(leer(prefijo))
    return home


# --- pruebas --------------------------------------------------------------------------------------

def prueba_ida_y_vuelta():
    """`subir` y `restaurar`: el home vuelve igual, con lo que el tar único perdía, y lo excluido no sale."""
    m = cargar(ESTADO_EXCLUIR="logs,k8s,.cache,/.ssh,.config/gh,.claude/.credentials.json*,/Mac/*/clave.env")
    m.PARTE_BYTES = 64 * 1024
    home = casa(m, "ida", "ida")
    dentro = {
        ".config/orca/orca-data.json": b"{}", "vacio": b"", "repo/yarn.lock": b"lock", "repo/x.pid": b"1",
        "grande.bin": os.urandom(300 * 1024), "exacto.bin": os.urandom(64 * 1024),
        "salto\nde linea": b"x", "tilde ñ ": b"x", os.fsdecode(b"no-utf8-\xff"): b"x",
        "a/b/c/d/e/f/" + "largo" * 40: b"x", ".config/orca/frio.db": b"SQLite format 3\0frio",
        ".config/orca/frio.db-wal": b"wal", "otro/.config/gh/hosts.yml": b"no es la de la raiz",
        "solo-lectura/f": b"x",
    }
    fuera = [".config/orca/orcad.lock", ".config/orca/daemon/orcad.pid", "a/x.json.63.1.tmp", "lost+found/basura",
             "logs/x", "proy/k8s/repo/.git/HEAD", ".cache/x", ".ssh/id", ".config/gh/hosts.yml",
             ".claude/.credentials.json", ".claude/.credentials.json.bak", "Mac/uno/clave.env",
             ".config/orca/.x.db-litestream/y"]
    for rel, datos in dentro.items():
        escribir(home, rel, datos)
    for rel in fuera:
        escribir(home, rel, b"SECRETO")
    os.link(os.path.join(home, "grande.bin"), os.path.join(home, "a/enlace-duro.bin"))
    os.symlink("repo", os.path.join(home, "enlace-a-carpeta"))
    os.symlink(os.path.join(home, "vacio"), os.path.join(home, "enlace-absoluto"))
    os.symlink("no-existe", os.path.join(home, "enlace-roto"))
    os.makedirs(os.path.join(home, "carpeta-vacia/otra"))
    os.chmod(os.path.join(home, "vacio"), 0o600)
    os.chmod(os.path.join(home, "grande.bin"), 0o400)
    s = socket.socket(socket.AF_UNIX)
    s.bind(os.path.join(home, "d.sock"))
    os.chmod(os.path.join(home, "solo-lectura"), 0o500)

    m.subir_una_vez()
    assert leer("ida", "ficheros.lock")["caduca"] <= time.time(), "subir no soltó el lease"
    en_s3 = rutas("ida")
    assert set(dentro) <= set(en_s3), set(dentro) - set(en_s3)
    assert en_s3.count("grande.bin") == 5, "un fichero mayor que una parte va en trozos"
    assert not set(fuera) & set(en_s3), set(fuera) & set(en_s3)
    assert not any(b"SECRETO" in o[0] for k, o in objetos.items() if k.startswith("/b/ida/")), "secreto en claro"

    copia = restaurado(m, "vuelta", "ida")
    # El enlace absoluto apunta al home de origen: en el de verdad la ruta es la misma y se conserva.
    igual(home, copia, menos=["logs", "proy/k8s", ".cache", ".ssh", ".config/gh", "lost+found", "enlace-absoluto",
                              ".config/orca/.x.db-litestream"] + fuera)
    assert os.path.exists(os.path.join(copia, "proy"))
    # Volver a subir sustituye la copia entera y borra de S3 las partes viejas.
    casa(m, "ida", "ida")
    os.unlink(os.path.join(home, "exacto.bin"))
    m.subir_una_vez()
    assert "exacto.bin" not in rutas("ida")
    vigentes = {"/b/ida/" + o for o, _ in leer("ida")["base"]}
    assert {k for k in objetos if k.startswith("/b/ida/objetos/")} == vigentes, "quedan partes viejas"
    os.chmod(os.path.join(home, "solo-lectura"), 0o700)


def prueba_incremental():
    """El vigilante sube solo lo que cambia y la copia sigue al home en cada clase de cambio."""
    m = cargar()
    home = casa(m, "inc", "inc")
    transcript = ".claude/projects/p/s.jsonl"
    escribir(home, transcript, os.urandom(400 * 1024))
    escribir(home, "peso.bin", os.urandom(400 * 1024))
    for rel in ("a/uno", "a/dos", "b/sub/tres", "cambia/f", "muere"):
        escribir(home, rel, rel.encode())
    os.symlink("a", os.path.join(home, "era-enlace"))
    p = lanzar(m)
    esperar(lambda: leer("inc"), "primera copia")
    n = [0]

    def tras(que, tope=4096):
        """Espera a que la copia tenga lo mismo que el home y mira cuánto ha costado."""
        antes = len(puts)

        def al_dia():
            try:
                igual(home, restaurado(m, "inc-{}".format(n[0]), "inc"))
                return True
            except AssertionError:
                return False
            finally:
                n[0] += 1
                tirar(m.HOME)
        esperar(al_dia, que)
        assert subido("inc", antes) <= tope, "{}: {} bytes".format(que, subido("inc", antes))

    tras("la primera copia", 2 ** 20)
    escribir(home, "a/uno", b"otro")
    tras("un fichero cambiado")
    for i in range(3):
        escribir(home, transcript, b"linea nueva %d\n" % i, "ab")
        tras("un transcript que crece")
    escribir(home, transcript, os.urandom(500 * 1024))
    tras("un transcript reescrito", 600 * 1024)
    escribir(home, transcript, b"y sigue\n", "ab")
    tras("un transcript que vuelve a crecer")
    os.unlink(os.path.join(home, "muere"))
    tras("un fichero borrado")
    os.rename(os.path.join(home, "b"), os.path.join(home, "c"))
    tras("una carpeta renombrada")
    escribir(home, "c/sub/cuatro", b"4")
    tras("un cambio en la carpeta renombrada")
    shutil.rmtree(os.path.join(home, "cambia"))
    os.symlink("a", os.path.join(home, "cambia"))
    tras("una carpeta que pasa a enlace")
    os.unlink(os.path.join(home, "era-enlace"))
    escribir(home, "era-enlace/f", b"f")
    tras("un enlace que pasa a carpeta")
    os.chmod(os.path.join(home, "a"), 0o500)
    os.chmod(os.path.join(home, "peso.bin"), 0o755)
    tras("permisos", 600 * 1024)
    os.chmod(os.path.join(home, "a"), 0o700)
    os.makedirs(os.path.join(home, "n1/n2/n3"))
    escribir(home, "n1/n2/n3/f", b"f")
    tras("carpetas nuevas")
    escribir(home, "n1/n2/n3/x.tmp", b"no sube")
    os.replace(os.path.join(home, "n1/n2/n3/x.tmp"), os.path.join(home, "n1/n2/n3/f"))
    tras("un reemplazo atómico")

    # SIGTERM sin esperar a la ráfaga: el delta pendiente sale y el lease se suelta.
    escribir(home, "ultimo", b"antes de morir")
    parar(p)
    igual(home, restaurado(m, "inc-fin", "inc"))
    assert leer("inc", "ficheros.lock")["caduca"] <= time.time(), "no soltó el lease"
    assert not [r for r in rutas("inc") if r.endswith(".tmp")]

    # El mismo home, con el vigilante muerto de golpe: al volver sube solo lo que cambió entretanto.
    casa(m, "inc", "inc")
    p = lanzar(m)
    time.sleep(1)
    p.kill()
    p.join()
    escribir(home, "a/dos", b"con el vigilante caido")
    os.unlink(os.path.join(home, "ultimo"))
    antes = len(puts)
    p = lanzar(m)
    esperar(lambda: "-ultimo" in rutas("inc"), "lo cambiado con el vigilante caído")
    assert subido("inc", antes) < 4096, subido("inc", antes)
    parar(p)
    igual(home, restaurado(m, "inc-fin2", "inc"))


def prueba_dos_escritores():
    """A6: con el lease de otro no se sube nada; y un home restaurado deja sin copia al vigilante que siga vivo."""
    m = cargar()
    m.LEASE_TTL = 4
    casa(m, "doble-a", "doble")
    escribir(m.HOME, "a1", b"x")
    retraso["/doble/objetos/"] = 2.5  # la primera copia de A dura lo bastante para que B lo intente
    a = lanzar(m)
    esperar(lambda: leer("doble", "ficheros.lock"), "A toma el lease")
    escribir(casa(m, "doble-b", "doble"), "b1", b"x")
    b = lanzar(m)
    esperar(lambda: leer("doble"), "primera copia")
    del retraso["/doble/objetos/"]
    b.join(20)
    assert b.exitcode == 1, "B sigue vivo frente a una copia que no es suya: {}".format(b.exitcode)
    assert set(rutas("doble")) == {"a1"}, rutas("doble")

    # Pod nuevo con el viejo vivo (nodo que no responde, borrado forzado): restaura y firma la copia.
    casa(m, "doble-c", "doble")
    c = lanzar(m, "restaurar")
    c.join(20)
    assert c.exitcode == 0 and os.path.exists(os.path.join(m.HOME, "a1"))
    firmada = leer("doble")
    escribir(os.path.join(TMP, "doble-a"), "a2", b"tarde")
    a.join(20)
    assert a.exitcode == 1, "el vigilante viejo sigue subiendo: {}".format(a.exitcode)
    assert leer("doble") == firmada, "el vigilante viejo ha pisado la copia"
    escribir(m.HOME, "c1", b"x")
    d = lanzar(m)
    esperar(lambda: "c1" in rutas("doble"), "el nuevo sube")
    parar(d)
    # Si el kubelet repite el initContainer en el mismo pod, el home (más nuevo que S3) no se toca.
    escribir(m.HOME, "a1", b"mas nuevo")
    m.restaurar()
    assert open(os.path.join(m.HOME, "a1"), "rb").read() == b"mas nuevo"


def prueba_disco_conservado():
    """INFRA-1884: un disco conservado despierta sin restaurar y solo sube si la copia sigue siendo suya."""
    m = cargar(ESTADO_MODO_WORKSPACE="1")
    prefijo = "pods/workspaces/conservado"
    casa(m, "conservado-a", prefijo)
    m.ESCRITOR = "pod-dormido"
    m.restaurar()
    escribir(m.HOME, "repo/a", b"x")
    m.subir_una_vez()
    # Despierta con el mismo disco: no restaura y sigue subiendo como el dueño que era.
    m.ESCRITOR = "pod-despertado"
    m.restaurar()
    escribir(m.HOME, "repo/b", b"y")
    m.subir_una_vez()
    assert set(rutas(prefijo)) >= {"repo/a", "repo/b"}, rutas(prefijo)
    # Otro disco restauró la copia y la firmó (el nodo de este no respondía): el conservado ya no publica.
    casa(m, "conservado-b", prefijo)
    m.ESCRITOR = "pod-nuevo"
    m.restaurar()
    firmada = leer(prefijo)
    casa(m, "conservado-a", prefijo)
    m.ESCRITOR = "pod-otra-vez"
    m.restaurar()
    escribir(m.HOME, "repo/c", b"tarde")
    try:
        m.subir_una_vez()
        raise AssertionError("un disco conservado pisó la copia de otro escritor")
    except SystemExit as e:
        assert "es de otro escritor" in str(e), e
    assert leer(prefijo) == firmada


def disco_fijo(prefijo, copias=None):
    """INFRA-1915: un disco que ya restauró `prefijo`, con un cambio suyo posterior. Devuelve el módulo y el home."""
    m = cargar()
    escribir(casa(m, prefijo + "-origen", prefijo), "f", b"de S3")
    m.subir_una_vez()
    if copias:  # INFRA-1923: la copia intermedia de las bases grandes, en el manifiesto
        objetos["/b/{}/manifiesto.json".format(prefijo)] = (
            json.dumps(dict(leer(prefijo), copias=copias)).encode(), '"con-copias"')
    home = casa(m, prefijo + "-disco", prefijo)
    m.restaurar()
    escribir(home, "f", b"del disco")
    return m, home


def foto_disco(home):
    """Todos los ficheros del disco, índice incluido, byte a byte (salvo la memoria compartida de SQLite, que no es dato)."""
    return {os.path.join(d, n): open(os.path.join(d, n), "rb").read()
            for d, _, nombres in os.walk(home) for n in nombres if not n.endswith("-shm")}


CON_Y_SIN_COPIAS = (("", None), ("-copias", {"x.db": "db-copia-0123abcd"}))


def prueba_disco_nuevo():
    """Fila 1: sin `escritor` en el índice, restaura y firma."""
    for sufijo, copias in CON_Y_SIN_COPIAS:
        m, home = disco_fijo("disco-nuevo" + sufijo, copias)
        assert leer("disco-nuevo" + sufijo)["escritor"] == m.Indice().meta("escritor") == m.ESCRITOR
        tirar(home)
        m.restaurar()  # ya sin casa(): mismo prefijo, disco vacío
        assert open(os.path.join(home, "f"), "rb").read() == b"de S3"


def prueba_disco_mismo_escritor():
    """Fila 2: el manifiesto es de este disco: no restaura."""
    for sufijo, copias in CON_Y_SIN_COPIAS:
        m, home = disco_fijo("disco-mismo" + sufijo, copias)
        firmado = leer("disco-mismo" + sufijo)
        m.ESCRITOR = "pod-reiniciado"
        m.restaurar()
        assert open(os.path.join(home, "f"), "rb").read() == b"del disco"
        assert leer("disco-mismo" + sufijo) == firmado


def prueba_disco_viejo():
    """Fila 3: el manifiesto es de otro escritor: error sin tocar ni S3 ni el disco."""
    for sufijo, copias in CON_Y_SIN_COPIAS:
        prefijo = "disco-viejo" + sufijo
        m, home = disco_fijo(prefijo, copias)
        ruta = "/b/{}/manifiesto.json".format(prefijo)
        objetos[ruta] = (json.dumps(dict(leer(prefijo), escritor="pod-de-la-reserva")).encode(), '"reserva"')
        antes, disco = objetos[ruta], foto_disco(home)
        try:
            m.restaurar()
        except SystemExit as e:
            assert "disco viejo" in str(e) and "pod-de-la-reserva" in str(e), e
        else:
            raise AssertionError("ha arrancado sobre un disco viejo")
        assert objetos[ruta] == antes and foto_disco(home) == disco


def prueba_disco_sin_manifiesto():
    """Fila 4: no hay manifiesto: el disco es la única copia."""
    m, home = disco_fijo("disco-unico")
    del objetos["/b/disco-unico/manifiesto.json"]
    m.restaurar()
    assert open(os.path.join(home, "f"), "rb").read() == b"del disco" and leer("disco-unico") is None


def prueba_disco_s3_caido():
    """Fila 5: S3 no contesta: error, para que el kubelet reintente."""
    m, home = disco_fijo("disco-caido")
    disco = foto_disco(home)
    endpoint(MAL)
    try:
        m.restaurar()
    except RuntimeError:
        pass
    else:
        raise AssertionError("ha arrancado sin saber de quién es la copia")
    finally:
        endpoint(BIEN)
    assert foto_disco(home) == disco


def prueba_lease_ajeno():
    """A6: no se pisa un lease vigente de otro, ni uno que aparece o cambia entre la lectura y la escritura."""
    m = cargar()
    casa(m, "ajeno", "ajeno")
    suyo = objetos["/b/ajeno/ficheros.lock"] = (
        json.dumps({"escritor": "otro", "caduca": time.time() + 60}).encode(), '"suyo"')
    pedir = m._pedir
    for lectura in (None, (404, None, b""), (200, '"anterior"', b"{}")):
        m._pedir = lambda url, args=(): lectura if lectura and "PUT" not in args else pedir(url, args)
        try:
            m.tomar_lease()
        except RuntimeError:
            assert objetos["/b/ajeno/ficheros.lock"] == suyo
        else:
            raise AssertionError("ha pisado el lease de otro: {}".format(lectura))


def prueba_lease_sin_respuesta():
    """INFRA-1884: una respuesta perdida tras escribir no tumba el `subir` de una vez; con el lease de otro no se reintenta."""
    m = cargar()
    casa(m, "perdida", "perdida")
    m.LEASE_INTENTOS, m.LEASE_ESPERA = 3, 0
    pedir, vistos = m._pedir, []

    def pierde(url, args=()):
        respuesta = pedir(url, args)
        vistos.append("PUT" if "PUT" in args else "GET")
        if vistos == ["GET", "PUT"]:
            raise m.SinRespuesta("S3: respuesta perdida")
        return respuesta

    m._pedir = pierde
    m.tomar_lease()
    assert vistos == ["GET", "PUT", "GET", "PUT"]
    assert json.loads(objetos["/b/perdida/ficheros.lock"][0])["escritor"] == m.ESCRITOR
    objetos["/b/perdida/ficheros.lock"] = (json.dumps({"escritor": "otro", "caduca": time.time() + 60}).encode(), '"suyo"')
    vistos.clear()
    try:
        m.tomar_lease()
    except RuntimeError:
        assert vistos == ["GET"]
    else:
        raise AssertionError("ha pisado el lease de otro")


def prueba_lease_sin_soltar():
    """INFRA-1884: con la copia ya subida, no poder soltar el lease no tumba el `subir`."""
    m = cargar()
    casa(m, "sinsoltar", "sinsoltar")
    tomar = m.tomar_lease

    def sin_soltar(ttl=None):
        if ttl == 0:
            raise m.SinRespuesta("S3: sin respuesta al soltar")
        return tomar(ttl)

    m.tomar_lease = sin_soltar
    m.subir_una_vez()
    assert leer("sinsoltar")["base"] is not None, "no publicó la copia"


def prueba_anexado():
    """Lo que se añade a un fichero que solo crece va si lo anterior no ha cambiado, y se avisa si no encaja al volver."""
    m = cargar()
    m.PARTE_BYTES = 1024
    home, tar = casa(m, "anexo", "anexo"), os.path.join(TMP, "anexo.tar.gz")
    escribir(home, "a.log", b"uno\n")
    copia = m.Copia(m.Indice(nuevo=True), None, None)

    def plan():
        """Los trozos (desde, hasta) que tocan ahora, y el plan."""
        registros = copia.planificar(["a.log"])[0]
        return [r[2:4] for r in registros], registros

    trozos, registros = plan()
    assert trozos == [(0, 4)]
    copia.indice.guardar(m.empaquetar(tar, registros))
    escribir(home, "a.log", b"dos\n", "ab")
    trozos, registros = plan()
    assert trozos == [(4, 8)], "solo lo nuevo"
    assert m.empaquetar(tar, registros)
    # En otro home, con otra cosa delante, ese trozo no encaja.
    casa(m, "anexo-copia", "anexo")
    escribir(m.HOME, "a.log", b"UNO\n")
    abridor = m.Abridor()
    abridor.abrir(tar)
    assert abridor.rotos == {"a.log"}
    casa(m, "anexo", "anexo")
    escribir(home, "a.log", b"UNO\ndos\n", "r+b")  # reescrito después de planificar
    assert not m.empaquetar(tar, registros) and not tarfile.open(tar).getnames()
    escribir(home, "a.log", b"uno\n" + b"x" * 1025)
    assert plan()[0] == [(0, 1024), (1024, 1029)], "lo nuevo no cabe en una parte: el fichero entero"


def prueba_s3_caido():
    """A8: lo que no se pudo subir sale cuando S3 vuelve, sin otro evento."""
    m = cargar()
    casa(m, "caido", "caido")
    escribir(m.HOME, "uno", b"1")
    endpoint(MAL)
    p = lanzar(m)
    time.sleep(1)
    assert p.is_alive(), "sin S3 al arrancar, el vigilante debe esperar"
    endpoint(BIEN)
    esperar(lambda: leer("caido"), "la primera copia al volver S3")
    for corta in (lambda: endpoint(MAL), lambda: averia.add("/caido/objetos/"), lambda: averia.add("/manifiesto.json")):
        corta()
        escribir(m.HOME, "dos", os.urandom(10))
        time.sleep(1.5)
        antes = arbol(m.HOME)
        endpoint(BIEN)
        averia.clear()
        esperar(lambda: arbol(restaurado(m, "caido-copia", "caido")) == antes, "el reintento")
        casa(m, "caido", "caido")

    # Muerto con los datos en S3 y el manifiesto sin publicar: el índice no los da por copiados.
    averia.add("/manifiesto.json")
    antes = len(puts)
    escribir(m.HOME, "tres", b"3")
    esperar(lambda: subido("caido", antes), "el delta sin su manifiesto")
    time.sleep(0.5)
    p.kill()
    p.join()
    averia.clear()
    p = lanzar(m)
    esperar(lambda: "tres" in rutas("caido"), "lo que quedó sin publicar")
    parar(p)


def prueba_lease_en_subida_larga():
    """A6: el lease se renueva mientras dura un PUT más largo que su TTL."""
    m = cargar()
    m.LEASE_TTL = 3
    casa(m, "largo", "largo")
    escribir(m.HOME, "f", b"x")
    retraso["/largo/objetos/"] = 6
    p = lanzar(m)
    esperar(lambda: leer("largo", "ficheros.lock"), "toma el lease")
    while not leer("largo"):
        assert leer("largo", "ficheros.lock")["caduca"] > time.time(), "el lease caducó durante el PUT"
        time.sleep(0.2)
    del retraso["/largo/objetos/"]
    parar(p)


def prueba_techo():
    """A11: por encima del techo no se sube nada y el vigilante sale con error."""
    m = cargar(ESTADO_MAX_BYTES="8192")
    casa(m, "techo", "techo")
    escribir(m.HOME, "f", b"x")
    p = lanzar(m)
    esperar(lambda: leer("techo"), "la primera copia")
    antes = {k: v for k, v in objetos.items() if k.startswith("/b/techo/") and "lock" not in k}
    escribir(m.HOME, "grande.bin", os.urandom(64 * 1024))
    p.join(20)
    assert p.exitcode == 1, "el vigilante no reventó al pasar el techo: {}".format(p.exitcode)
    assert {k: v for k, v in objetos.items() if k.startswith("/b/techo/") and "lock" not in k} == antes
    try:
        m.subir_una_vez()
        raise AssertionError("`subir` publicó por encima del techo")
    except SystemExit as e:
        assert "techo" in str(e)
    assert leer("techo") == json.loads(antes["/b/techo/manifiesto.json"][0])


def prueba_base_nueva():
    """Cuando los deltas pesan, otra base los sustituye sin parar los deltas, y se borran las partes viejas."""
    m = cargar()
    m.DELTAS_NUMERO, m.ESPERA_BASE, m.PARTE_BYTES = 3, 0.5, 32 * 1024
    home = casa(m, "base", "base")
    escribir(home, "fijo.bin", os.urandom(200 * 1024))
    escribir(home, ".claude/projects/p/s.jsonl", b"0\n")
    escribir(home, "se-va/f", b"x")
    p = lanzar(m)
    esperar(lambda: leer("base"), "la primera copia")
    primera = leer("base")["base"]
    averia.add("/b00001.tar.gz")  # la primera base nueva falla: se sigue con la anterior y se repite
    retraso["/b00002.tar.gz"] = 2  # y mientras se hace la segunda siguen llegando cambios
    i = 0
    while leer("base")["base"] == primera:
        i += 1
        if len({k.split("/")[4] for k in list(objetos) if "/b/base/" in k and "/b00000" in k}) == 2:
            averia.clear()
        escribir(home, ".claude/projects/p/s.jsonl", b"%d\n" % i, "ab")
        escribir(home, "efimero-%d" % i, b"x")
        if i > 1:
            os.unlink(os.path.join(home, "efimero-%d" % (i - 1)))
        if i == 12:
            shutil.rmtree(os.path.join(home, "se-va"))
        time.sleep(0.4)
        assert i < 100, "no hubo base nueva"
    retraso.clear()
    escribir(home, "despues", b"x")
    # La última base que haya empezado también tiene que haber limpiado lo suyo.
    esperar(lambda: "despues" in rutas("base") and
            {k for k in objetos if k.startswith("/b/base/objetos/")} ==
            {"/b/base/" + o for o, _ in leer("base")["base"] + leer("base")["deltas"]}, "partes viejas borradas")
    parar(p)
    igual(home, restaurado(m, "base-copia", "base"))




def prueba_copia_hostil():
    """Nada de lo que diga S3 escribe ni borra fuera del home, ni mete lo excluido."""
    m = cargar(ESTADO_EXCLUIR="/.ssh")
    ajeno = os.path.join(TMP, "ajeno")
    escribir(ajeno, "f", b"intacto")
    escribir(TMP, "vecino.txt", b"intacto")
    casa(m, "hostil", "hostil")

    def parte(*entradas):
        b = io.BytesIO()
        with tarfile.open(fileobj=b, mode="w:gz") as t:
            for nombre, tipo, dato in entradas:
                info = tarfile.TarInfo(nombre)
                info.type, info.mode = tipo, 0o700
                if tipo == tarfile.REGTYPE:
                    info.size = len(dato)
                    t.addfile(info, io.BytesIO(dato))
                else:
                    info.linkname = dato
                    t.addfile(info)
        return b.getvalue()

    F, D, S, H = tarfile.REGTYPE, tarfile.DIRTYPE, tarfile.SYMTYPE, tarfile.LNKTYPE
    borrados = json.dumps(["../vecino.txt", TMP + "/vecino.txt", "salida/f", "a/../../vecino.txt", "..", ".", ""]).encode()
    base = parte(("../vecino.txt", F, b"X"), (TMP + "/vecino.txt", F, b"X"), ("a/../../vecino.txt", F, b"X"),
                 ("salida", S, ajeno), ("salida/f", F, b"X"), ("arriba", S, ".."), ("duro", H, "bien"),
                 ("tubo", tarfile.FIFOTYPE, ""), (".ssh/id", F, b"X"), ("bien", F, b"bien"), ("dir", S, "carpeta"),
                 ("carpeta", D, ""))
    delta = parte((".orca-pods-estado/borrados.json", F, borrados), ("dir/f", F, b"a traves del enlace"),
                  (".orca-pods-estado/indice.db", F, b"X"))
    for n, datos in (("b", base), ("d", delta)):
        objetos["/b/hostil/objetos/g/" + n] = (datos, '"x"')
    for m.WORKSPACE in (True, False):
        objetos["/b/hostil/manifiesto.json"] = (json.dumps({
            "version": 1, "escritor": "otro", "base": [["objetos/g/b", 1]], "deltas": [["objetos/g/d", 1]],
            "dbs": ["bien.db", "../fuera.db", "/etc/fuera.db", "salto\nfuera.db", ".ssh/x.db", ""]}).encode(), '"y"')
        m.restaurar()
        tiene = arbol(m.HOME)
        # `salida` y `dir` eran enlaces: escribir bajo ellos los convierte en carpetas de verdad.
        assert set(tiene) == {"bien", "carpeta", "dir", "dir/f", "salida"} | ({"arriba"} if m.WORKSPACE else set()), sorted(tiene)
        assert open(m.LISTA_DB).read() == "bien.db\n", open(m.LISTA_DB).read()
        assert open(os.path.join(ajeno, "f"), "rb").read() == b"intacto"
        assert open(os.path.join(TMP, "vecino.txt"), "rb").read() == b"intacto"
        shutil.rmtree(m.HOME)


def prueba_formato_anterior():
    """Un prefijo con el tar único se restaura, y la primera copia pasa al formato nuevo sin borrarlo."""
    m = cargar()
    home = casa(m, "viejo", "viejo")
    b = io.BytesIO()
    with tarfile.open(fileobj=b, mode="w:gz") as t:
        for nombre, dato in ((".config/orca/k.json", b"k"), (".orca-pods-estado/dbs.txt", b".config/orca/o.db\n../x.db\n")):
            info = tarfile.TarInfo(nombre)
            info.size = len(dato)
            t.addfile(info, io.BytesIO(dato))
    objetos["/b/viejo/ficheros.tar.gz"] = (b.getvalue(), '"x"')
    m.restaurar()
    assert open(os.path.join(home, ".config/orca/k.json")).read() == "k"
    assert open(m.LISTA_DB).read() == ".config/orca/o.db\n"
    p = lanzar(m)
    esperar(lambda: leer("viejo"), "la copia en el formato nuevo")
    parar(p)
    igual(home, restaurado(m, "viejo-copia", "viejo"))
    assert "/b/viejo/ficheros.tar.gz" in objetos


def prueba_bases():
    """Las SQLite de ESTADO_BASES van por Litestream, no en las partes; las excluidas, por ninguno de los dos."""
    falso = os.path.join(TMP, "litestream")
    escribir(TMP, "litestream", b"#!/bin/sh\ncp \"$3\" \"$REGISTRO.nuevo\" && mv \"$REGISTRO.nuevo\" \"$REGISTRO\"\n"
             b"trap 'echo fin >> \"$REGISTRO.fin\"; exit 0' TERM\nwhile kill -0 $PPID; do sleep 0.1; done\n")
    os.chmod(falso, 0o755)
    registro = os.environ["REGISTRO"] = os.path.join(TMP, "litestream.json")
    m = cargar(ESTADO_BASES=".config/orca/*.db,.config/orca/*.sqlite", ESTADO_LITESTREAM=falso,
               ESTADO_EXCLUIR=".config/orca/daemon/secreta.db,privado")
    home = casa(m, "bases", "bases")

    def base(rel):
        os.makedirs(os.path.dirname(os.path.join(home, rel)), exist_ok=True)
        con = sqlite3.connect(os.path.join(home, rel))
        con.executescript("PRAGMA journal_mode=WAL; CREATE TABLE t (x); INSERT INTO t VALUES (1)")
        return con

    def replicadas():
        if os.path.exists(registro):
            return sorted(d["replica"]["path"] for d in json.load(open(registro))["dbs"])

    abiertas = {rel: base(rel) for rel in (".config/orca/uno.db", ".config/orca/perfil/dos.sqlite", "docs/prueba.db",
                                           ".config/orca/daemon/secreta.db", ".config/orca/privado/tres.db")}
    escribir(home, ".config/orca/no-es.db", b"no es SQLite")
    p = lanzar(m)
    esperar(lambda: replicadas() == ["bases/db/.config/orca/perfil/dos.sqlite", "bases/db/.config/orca/uno.db"],
            "Litestream con las dos bases")
    assert leer("bases")["dbs"] == [".config/orca/perfil/dos.sqlite", ".config/orca/uno.db"]
    en_s3 = [r for r in rutas("bases") if ".db" in r or ".sqlite" in r]
    assert en_s3 == [".config/orca/no-es.db", "docs/prueba.db", "docs/prueba.db-shm", "docs/prueba.db-wal"], en_s3

    escribir(home, ".config/orca/nueva.db", b"")  # SQLite crea el fichero vacío y escribe la cabecera después
    time.sleep(0.1)
    abiertas["nueva"] = base(".config/orca/nueva.db")
    esperar(lambda: "bases/db/.config/orca/nueva.db" in replicadas(), "la base nueva")
    esperar(lambda: ".config/orca/nueva.db" in leer("bases")["dbs"], "la base nueva en el manifiesto")
    assert not [r for r in rutas("bases") if "nueva.db" in r], "una base a medias en las partes"
    antes = len(puts)
    abiertas["nueva"].execute("INSERT INTO t VALUES (2)")
    abiertas["nueva"].commit()
    time.sleep(1.5)
    assert len(puts) == antes, "escribir en una base replicada no es cosa de las partes: {}".format(puts[antes:])
    abiertas.pop("nueva").close()
    shutil.rmtree(os.path.join(home, ".config/orca/perfil"))
    os.unlink(os.path.join(home, ".config/orca/nueva.db"))
    esperar(lambda: leer("bases")["dbs"] == [".config/orca/uno.db"], "las bases borradas")
    esperar(lambda: replicadas() == ["bases/db/.config/orca/uno.db"], "Litestream sin las borradas")
    vivos = open(registro + ".fin").read().count("fin")
    parar(p)
    assert open(registro + ".fin").read().count("fin") == vivos + 1, "Litestream no recibió el SIGTERM"

    # Un home parado se copia con sus bases dentro (traslado, workspace). El vigilante las pasa a Litestream y la copia
    # en frío se queda de reserva hasta la base siguiente.
    w = cargar(ESTADO_MODO_WORKSPACE="1", ESTADO_EXCLUIR=".config/orca/daemon/secreta.db,privado")
    casa(w, "bases", "bases-traslado")
    w.marcar_restaurado()
    w.subir_una_vez()
    assert ".config/orca/uno.db" in rutas("bases-traslado")
    assert not [r for r in rutas("bases-traslado") if "secreta" in r or "privado" in r]
    home2 = casa(m, "bases2", "bases-traslado")
    m.restaurar()
    con = sqlite3.connect(os.path.join(home2, ".config/orca/uno.db"))
    assert con.execute("SELECT x FROM t").fetchall() == [(1,)]
    p = lanzar(m)
    esperar(lambda: leer("bases-traslado")["dbs"] == [".config/orca/uno.db"], "las bases del traslado")
    assert not [r for r in rutas("bases-traslado") if r.startswith("-")], "la copia en frío es la reserva"
    parar(p)


def prueba_workspace():
    """INFRA-1794: copia de un workspace de Mac al suspenderlo, su vuelta en otro nodo y su borrado."""
    m = cargar(ESTADO_MODO_WORKSPACE="1")
    m.LEASE_TTL = 1
    prefijo = "pods/workspaces/orca-ws-mac"
    home = casa(m, "ws", prefijo)
    m.restaurar()  # el initContainer de una sesión nueva
    for rel in ("repo/yarn.lock", "repo/.git/HEAD", ".orca/orca.db", ".orca/orca.db-wal", "tmp/x.tmp"):
        escribir(home, rel, b"x")
    antes = arbol(home)
    os.chmod(home, 0o500)  # `subir` solo escribe en su carpeta
    m.subir_una_vez()
    os.chmod(home, 0o700)
    assert arbol(home) == antes and os.path.isfile(os.path.join(home, ".orca-pods-estado", "restaurado"))
    casa(m, "ws-reanudado", prefijo)
    m.restaurar()
    igual(home, m.HOME)
    assert open(m.LISTA_DB).read() == "", "las bases ya vienen en la copia: nada para Litestream"

    escribir(TMP, "vecino", b"")
    objetos["/b/pods/workspaces/orca-ws-mac-2/manifiesto.json"] = (b"{}", '"x"')  # otro que empieza igual
    objetos["/b/{}/ficheros.lock".format(prefijo)] = (
        json.dumps({"escritor": "otro", "caduca": time.time() + 60}).encode(), '"x"')
    try:
        m.borrar()
        raise AssertionError("borró con el lease de otro")
    except RuntimeError:
        assert leer(prefijo)
    objetos["/b/{}/ficheros.lock".format(prefijo)] = (b"{}", '"x"')
    for nombre in ("ficheros.tar.gz", "db/con%20espacio%20%26.db/0001"):
        objetos["/b/{}/{}".format(prefijo, nombre)] = (b"", '"x"')
    m.borrar()
    assert not [k for k in objetos if k.startswith("/b/{}/".format(prefijo))], objetos.keys()
    assert "/b/pods/workspaces/orca-ws-mac-2/manifiesto.json" in objetos


def sqlite(home, rel):
    """Una SQLite en modo WAL, con un escritor que la deja abierta."""
    os.makedirs(os.path.dirname(os.path.join(home, rel)), exist_ok=True)
    con = sqlite3.connect(os.path.join(home, rel))
    con.executescript("PRAGMA journal_mode=WAL; CREATE TABLE t (x); INSERT INTO t VALUES (1)")
    return con


def filas(home, rel):
    con = sqlite3.connect(os.path.join(home, rel))
    try:
        assert con.execute("PRAGMA integrity_check").fetchone() == ("ok",)
        return [x for x, in con.execute("SELECT x FROM t ORDER BY x")]
    finally:
        con.close()


def prueba_workspace_continuo():
    """INFRA-1903: una sesión en marcha se copia sola; perder su nodo no pierde ni el repo ni la conversación."""
    m = cargar(ESTADO_MODO_WORKSPACE="1", ESTADO_EXCLUIR="node_modules,/.npm")
    m.LEASE_TTL = 4  # el lease del nodo muerto caduca solo
    prefijo, chat = "pods/workspaces/continuo", ".claude/projects/p/s.jsonl"
    home = casa(m, "continuo", prefijo)
    p = lanzar(m)
    p.join(10)
    assert p.exitcode == 1 and not leer(prefijo), "un home sin la marca de restaurado no se copia"
    m.restaurar()
    p = lanzar(m)
    escribir(home, "repo/sin-commit.txt", b"trabajo")
    escribir(home, chat, b"uno\n")
    for rel in ("repo/node_modules/a/i.js", ".npm/x", "repo/.git/index.lock", "repo/.git/objects/pack/tmp_pack_1"):
        escribir(home, rel, b"x")
    escribir(home, "repo/yarn.lock", b"lock")
    db = sqlite(home, ".config/orca/uno.db")
    esperar(lambda: {"repo/sin-commit.txt", chat, "repo/yarn.lock", ".config/orca/uno.db"} <= set(rutas(prefijo)),
            "la sesión en S3 sin suspenderla")
    antes = len(rutas(prefijo))
    escribir(home, chat, b"dos\n", "ab")
    db.execute("INSERT INTO t VALUES (2)")
    db.commit()  # solo cambia el -wal
    esperar(lambda: {chat, ".config/orca/uno.db"} <= set(rutas(prefijo)[antes:]), "lo nuevo de la conversación")
    time.sleep(1)
    quieto = len(puts)
    time.sleep(1.5)
    assert len(puts) == quieto, "hacer la foto de una SQLite no es un cambio: {}".format(puts[quieto:])
    assert not [r for r in rutas(prefijo) if "node_modules" in r or ".npm" in r or ".git/" in r and "." in r[-6:]
                or not r.startswith("-") and r.endswith(("-wal", "-shm", "_1"))], rutas(prefijo)

    # El nodo muere: sin SIGTERM, sin suspender y sin su volumen.
    p.kill()
    p.join()
    m.comprobar()
    otro = casa(m, "continuo-otro-nodo", prefijo)
    m.ESCRITOR = "pod-otro-nodo"
    m.restaurar()
    assert filas(otro, ".config/orca/uno.db") == [1, 2]
    assert open(os.path.join(otro, chat), "rb").read() == b"uno\ndos\n"
    assert open(os.path.join(otro, "repo/sin-commit.txt"), "rb").read() == b"trabajo"
    assert not os.path.exists(os.path.join(otro, "repo/node_modules"))
    # El nodo viejo vuelve con su sesión: su copia ya no es suya.
    firmada = leer(prefijo)
    casa(m, "continuo", prefijo)
    escribir(home, "repo/tarde.txt", b"x")
    p = lanzar(m)
    p.join(20)
    assert p.exitcode == 1 and leer(prefijo) == firmada, "el vigilante viejo ha pisado la copia"

    # La sesión sigue en el otro nodo. Al suspender, `subir` lleva solo lo que el sidecar no llegó a subir.
    casa(m, "continuo-otro-nodo", prefijo)
    p = lanzar(m)
    escribir(otro, "repo/grande.bin", os.urandom(200 * 1024))
    esperar(lambda: "repo/grande.bin" in rutas(prefijo), "la sesión reanudada en S3")
    p.kill()
    p.join()
    escribir(otro, "repo/ultimo.txt", b"ultimo")
    endpoint(MAL)
    try:
        m.subir_una_vez()
        raise AssertionError("`subir` sale bien con S3 caído: se borraría el volumen")
    except RuntimeError:
        pass
    finally:
        endpoint(BIEN)
    antes = len(puts)
    m.subir_una_vez()
    assert "repo/ultimo.txt" in rutas(prefijo) and subido(prefijo, antes) < 20 * 1024, puts[antes:]
    assert leer(prefijo, "ficheros.lock")["caduca"] <= time.time(), "subir no soltó el lease"
    antes = len(puts)
    m.subir_una_vez()
    assert not subido(prefijo, antes), "nada nuevo: no sube nada"
    db.close()

    # Borrar el volumen con el sidecar aún vivo no es un cambio de la sesión: la copia se queda como estaba.
    p = lanzar(m)
    time.sleep(1)
    buena = leer(prefijo)
    tirar(otro)
    p.join(20)
    assert p.exitcode == 1 and leer(prefijo) == buena, "ha publicado un volumen que se estaba borrando"
    # `reclamar` la firma: ningún vigilante anterior puede volver a publicar en ella.
    m.ESCRITOR = "pod-reclamar"
    m.reclamar_entera()
    assert dict(buena, escritor="pod-reclamar") == leer(prefijo)


def prueba_comprobar():
    """INFRA-1903: sin una copia entera no se descarta un volumen."""
    m = cargar(ESTADO_MODO_WORKSPACE="1")

    def falla(texto):
        try:
            m.comprobar()
        except SystemExit as e:
            assert texto in str(e), e
        else:
            raise AssertionError("da por buena una copia que no vale")

    home = casa(m, "comprobar", "comprobar")
    falla("no hay copia")
    m.restaurar()
    falla("no hay copia")  # recién abierta: el manifiesto está vacío
    for i in range(5):
        escribir(home, "f", str(i).encode() * 100)
        m.subir_una_vez()
    ruta = "/b/comprobar/" + leer("comprobar")["deltas"][2][0]
    entera = objetos[ruta]
    objetos[ruta] = (entera[0][:-1], entera[1])
    falla("faltan 1 de 5 partes")
    del objetos[ruta]
    falla("faltan 1 de 5 partes")
    objetos[ruta] = entera
    m.comprobar()


def prueba_reclamar_lo_comprobado():
    """INFRA-1903: se firma la copia que se ha comprobado, no una publicada después."""
    m = cargar(ESTADO_MODO_WORKSPACE="1")
    home = casa(m, "reclamo", "reclamo")
    m.restaurar()
    escribir(home, "a", b"x")
    m.subir_una_vez()
    buena, real = leer("reclamo"), m.listar_objetos
    rota = dict(buena, escritor="otro", deltas=[["objetos/falta/d000001.tar.gz", 5]])

    def publica_despues(*a):
        m.listar_objetos = real
        hay = real(*a)
        objetos["/b/reclamo/manifiesto.json"] = (json.dumps(rota).encode(), '"otra"')
        return hay

    m.ESCRITOR, m.listar_objetos = "pod-reclamar", publica_despues
    try:
        m.reclamar_entera()
        raise AssertionError("ha dado por buena una copia que no comprobó")
    except SystemExit as e:
        assert "no está entera" in str(e), e
    assert leer("reclamo") == rota, "ha firmado una copia que no comprobó"


def prueba_al_dia():
    """INFRA-1903: `copiar` dice que la copia está al día solo si nada lleva más de RETRASO_MAXIMO sin subir."""
    m = cargar(ESTADO_MODO_WORKSPACE="1")
    m.RETRASO_MAXIMO = 2
    home = casa(m, "aldia", "aldia")
    m.restaurar()

    def al_dia():
        try:
            return int(open(os.path.join(home, m.AL_DIA)).read()) > time.time()
        except (FileNotFoundError, ValueError):
            return False

    p = lanzar(m)
    esperar(al_dia, "al día tras la primera pasada")
    escribir(home, "a", b"1")
    esperar(lambda: "a" in rutas("aldia"), "a en S3")
    time.sleep(3)
    assert al_dia(), "sin nada pendiente sigue al día"

    # S3 caído con la sesión en marcha.
    endpoint(MAL)
    escribir(home, "b", b"1")
    esperar(lambda: not al_dia(), "atrasada con S3 caído")
    # Un reinicio del copiador no la da por buena.
    p.kill()
    p.join()
    open(os.path.join(home, m.AL_DIA), "w").write("{}\n".format(2 ** 40))
    p = lanzar(m)
    esperar(lambda: not al_dia(), "la de antes de reiniciarse ya no vale")
    time.sleep(2)
    assert not al_dia()
    endpoint(BIEN)
    esperar(lambda: "b" in rutas("aldia") and al_dia(), "al día al volver S3")

    # Una subida larga: el proceso no atiende y aun así consta el retraso, también el de lo que cambia entretanto.
    retraso["/b/aldia/objetos/"] = 4
    try:
        escribir(home, "c", b"1")
        esperar(lambda: not al_dia(), "atrasada durante una subida larga")
        assert "c" not in rutas("aldia")
        escribir(home, "d", b"1")
        esperar(lambda: "c" in rutas("aldia"), "c en S3")
        time.sleep(0.5)
        assert "d" not in rutas("aldia") and not al_dia(), "d lleva esperando desde antes de publicarse c"
    finally:
        retraso.clear()
    esperar(lambda: "d" in rutas("aldia") and al_dia(), "al día otra vez")
    p.terminate()
    p.join(20)


def prueba_lista_cerrada():
    """INFRA-1923: con ESTADO_SOLO solo va la lista, también lo que aparece en marcha, y una copia de respaldo dice hasta
    cuándo está al día y solo sube a un prefijo *-respaldo."""
    falso = os.path.join(TMP, "litestream-lista")
    escribir(TMP, "litestream-lista", b"#!/bin/sh\ncp \"$3\" \"$REGISTRO\"\nwhile test -d /proc/$PPID; do sleep 0.1; done\n")
    os.chmod(falso, 0o755)
    registro = os.environ["REGISTRO"] = os.path.join(TMP, "lista.json")
    m = cargar(ESTADO_SOLO=".bashrc,orca,k8s/*/.git,k8s/*/.claude/worktrees", ESTADO_BASES="*.db", ESTADO_RESPALDO="1",
               ESTADO_LITESTREAM=falso, ESTADO_RETENCION="48h")
    home = casa(m, "lista", "lista-respaldo")

    def base(rel):
        os.makedirs(os.path.dirname(os.path.join(home, rel)), exist_ok=True)
        con = sqlite3.connect(os.path.join(home, rel))
        con.executescript("PRAGMA journal_mode=WAL; CREATE TABLE t (x)")
        return con

    dentro = [".bashrc", "orca/workspaces/r/t/codigo.py", "k8s/repo/.git/HEAD"]
    fuera = ["suelto.txt", "otra/cosa", "k8s/suelto.json", "k8s/repo/README.md", "k8s/repo/.claude/settings.local.json"]
    for rel in dentro + fuera:
        escribir(home, rel, b"1")
    bases = [base("orca/dentro.db"), base("otra/fuera.db")]
    p = lanzar(m)
    al_dia = os.path.join(home, m.AL_DIA)
    esperar(lambda: leer("lista-respaldo") and leer("lista-respaldo")["dbs"] == ["orca/dentro.db"], "la primera copia")
    esperar(lambda: os.path.isfile(al_dia) and int(open(al_dia).read()) > time.time(), "al día")
    despues = ["nueva-en-la-raiz/a", "k8s/nuevo/README.md", "k8s/suelto2"]
    for rel in despues + ["k8s/nuevo/.git/config", "orca/nuevo"]:
        escribir(home, rel, b"2")
    bases.append(base("nueva-en-la-raiz/b.db"))
    esperar(lambda: {"orca/nuevo", "k8s/nuevo/.git/config"} <= set(rutas("lista-respaldo")), "lo nuevo de la lista")
    time.sleep(2)
    subidas = set(rutas("lista-respaldo"))
    assert set(dentro) <= subidas and not subidas & set(fuera + despues), sorted(subidas)
    assert not [r for r in subidas if "fuera.db" in r or "nueva-en-la-raiz" in r], sorted(subidas)
    config = json.load(open(registro))
    assert [d["replica"]["path"] for d in config["dbs"]] == ["lista-respaldo/db/orca/dentro.db"]
    assert config["snapshot"]["retention"] == "48h"
    assert leer("lista-respaldo")["dbs"] == ["orca/dentro.db"]
    parar(p)

    # Ensayar la restauración no le quita la copia a quien la escribe.
    p = lanzar(m)
    escribir(home, "orca/otro", b"3")
    esperar(lambda: "orca/otro" in rutas("lista-respaldo"), "sigue subiendo")
    otra = casa(m, "lista-extraida", "lista-respaldo")
    m.extraer()
    assert open(os.path.join(otra, "orca/otro"), "rb").read() == b"3"
    assert open(m.LISTA_DB).read().split() == ["orca/dentro.db"]
    casa(m, "lista", "lista-respaldo")
    escribir(home, "orca/despues", b"4")
    esperar(lambda: "orca/despues" in rutas("lista-respaldo"), "sube tras extraer")
    parar(p)

    casa(m, "lista", "lista")  # el prefijo de producción: se niega sin escribir nada
    antes = len(puts)
    p = lanzar(m)
    p.join(30)
    assert p.exitcode == 1 and len(puts) == antes


def prueba_bases_paradas():
    """INFRA-1923: una base que cambia y Litestream no sube deja la copia de respaldo sin estar al día."""
    falso = os.path.join(TMP, "litestream-mudo")
    escribir(TMP, "litestream-mudo", b"#!/bin/sh\nwhile test -d /proc/$PPID; do sleep 0.1; done\n")
    os.chmod(falso, 0o755)
    m = cargar(ESTADO_BASES="*.db", ESTADO_RESPALDO="1", ESTADO_LITESTREAM=falso)
    m.BASE_PARADA = 1.0
    home = casa(m, "parada", "parada-respaldo")
    con = sqlite3.connect(os.path.join(home, "a.db"))
    con.executescript("PRAGMA journal_mode=WAL; CREATE TABLE t (x)")
    # El S3 falso fecha todos sus objetos el 22-12-2026; la base se escribe ahora, mucho antes o después que eso.
    objetos["/b/parada-respaldo/db/a.db/0000/1.ltx"] = (b"x", '"1"')
    subida = 1797969600  # 2026-12-22T20:00:00Z
    for sufijo in ("", "-wal"):
        os.utime(os.path.join(home, "a.db" + sufijo), (subida, subida))
    assert m.bases_paradas(["a.db"]) == []
    os.utime(os.path.join(home, "a.db"), (subida + 60, subida + 60))
    assert m.bases_paradas(["a.db"]) == []  # un checkpoint o el arranque de Litestream, sin escrituras nuevas
    os.utime(os.path.join(home, "a.db-wal"), (subida + 60, subida + 60))
    assert m.bases_paradas(["a.db"]) == ["a.db"]
    al_dia = os.path.join(home, m.AL_DIA)
    p = lanzar(m)
    esperar(lambda: os.path.isfile(al_dia), "la primera copia")
    time.sleep(1.2)
    escribir(home, "f", b"1")
    esperar(lambda: open(al_dia).read() == "0\n", "no al día con la base parada")
    parar(p)


def prueba_foto():
    """INFRA-1923: la foto de las bases se baja igual que se escribió, aunque se escriban mientras; quedan las tres
    últimas; y una base que no se puede leer no sale como buena."""
    m = cargar(ESTADO_BASES="*.db", ESTADO_RESPALDO="1")
    m.PARTE_BYTES = 4096  # varios trozos por base
    home = casa(m, "foto", "foto-respaldo")
    escribir(home, m.PROPIO + "/indice.db", b"")
    con = sqlite3.connect(os.path.join(home, "a.db"))
    con.executescript("PRAGMA journal_mode=WAL; CREATE TABLE t (x)")
    con.executemany("INSERT INTO t VALUES (?)", [(os.urandom(500),) for _ in range(100)])
    con.commit()
    filas = con.execute("SELECT x FROM t ORDER BY rowid").fetchall()
    manifiesto = {"version": 1, "escritor": "o", "base": [], "deltas": [], "dbs": ["a.db", "../fuera.db", "ida.db"]}
    assert m.escribir_manifiesto(manifiesto, None)
    original = time.strftime
    for n in range(4):
        m.time.strftime = lambda formato, t=None, n=n: "2026122{}T000000Z".format(n)
        m.foto()
    time.strftime = original
    assert m.fotos_enteras(m.listar_objetos(m.FOTOS)) == ["20261221T000000Z", "20261222T000000Z", "20261223T000000Z"]
    assert not m.listar_objetos("foto/20261220T000000Z/")
    assert len([n for n in m.listar_objetos("foto/20261223T000000Z/") if n.endswith(".gz")]) > 3
    con.execute("INSERT INTO t VALUES (x'00')")
    con.commit()
    otra = casa(m, "foto-bajada", "foto-respaldo")
    m.bajar_foto()
    copia = sqlite3.connect(os.path.join(otra, "a.db"))
    assert copia.execute("PRAGMA integrity_check").fetchall() == [("ok",)]
    assert copia.execute("SELECT x FROM t ORDER BY rowid").fetchall() == filas
    assert open(m.LISTA_DB).read().split() == ["a.db"]
    casa(m, "foto", "foto-respaldo")
    escribir(home, "rota.db", b"SQLite format 3\x00" + b"no" * 600)
    assert m.escribir_manifiesto(dict(manifiesto, dbs=["rota.db", "a.db"]), m.leer_manifiesto()[1])
    try:
        m.foto()
        raise AssertionError("una base ilegible no puede dar una foto buena")
    except SystemExit as e:
        assert "1 bases" in str(e)
    otra = casa(m, "foto-otra", "foto-respaldo")
    escribir(otra, "a.db-wal", b"resto")
    try:
        m.foto()  # un home sin índice (disco repuesto) no fotografía
        raise AssertionError("un home que no es el de la copia no puede dar una foto")
    except SystemExit as e:
        assert "índice" in str(e)
    m.bajar_foto()  # salta la de los fallos
    casa(m, "foto", "foto")  # el prefijo de producción: se niega sin escribir nada
    antes = len(puts)
    try:
        m.foto()
        raise AssertionError("fuera de *-respaldo no hay foto")
    except SystemExit as e:
        assert "respaldo" in str(e) and len(puts) == antes
    casa(m, "foto-otra", "foto-respaldo")
    assert not os.path.exists(os.path.join(otra, "a.db-wal"))
    assert open(m.LISTA_DB).read().split() == ["a.db"]


def prueba_replicas_nuevas():
    """INFRA-1923: con otra carpeta de réplicas, ni el destino ni el estado local de Litestream son los de antes."""
    falso = os.path.join(TMP, "litestream-db2")
    escribir(TMP, "litestream-db2", b"#!/bin/sh\ncp \"$3\" \"$REGISTRO\"\nwhile test -d /proc/$PPID; do sleep 0.1; done\n")
    os.chmod(falso, 0o755)
    registro = os.environ["REGISTRO"] = os.path.join(TMP, "db2.json")
    m = cargar(ESTADO_BASES="*.db", ESTADO_RESPALDO="1", ESTADO_LITESTREAM=falso, ESTADO_REPLICAS="db2")
    home = casa(m, "replicas", "replicas-respaldo")
    sqlite3.connect(os.path.join(home, "a.db")).executescript("PRAGMA journal_mode=WAL; CREATE TABLE t (x)")
    p = lanzar(m)
    esperar(lambda: os.path.isfile(registro), "Litestream arrancado")
    base = json.load(open(registro))["dbs"][0]
    assert base["replica"]["path"] == "replicas-respaldo/db2/a.db"
    assert base["meta-path"] == os.path.join(home, m.PROPIO, "db2", "a.db-litestream")
    parar(p)


def prueba_copia_intermedia():
    """INFRA-1923: una base que pasa del umbral nunca la abre Litestream sobre la viva, ni al arrancar ni al crecer ni al
    cambiar el conjunto; va por sqlite3_rsync a una copia que se replica en otra carpeta."""
    escribir(TMP, "litestream-int", b"#!/bin/sh\ncase \"$3\" in *copias*) f=$REGISTRO.copias;; *) f=$REGISTRO;; esac\n"
             b"cat \"$3\" >> \"$f\"; echo >> \"$f\"\nwhile test -d /proc/$PPID; do sleep 0.1; done\n")
    escribir(TMP, "rsync-int", b"#!/usr/bin/env python3\nimport sqlite3, sys\n"
             b"a, b = sqlite3.connect(sys.argv[1]), sqlite3.connect(sys.argv[2])\na.backup(b)\n")
    for n in ("litestream-int", "rsync-int"):
        os.chmod(os.path.join(TMP, n), 0o755)
    registro = os.environ["REGISTRO"] = os.path.join(TMP, "int.json")
    m = cargar(ESTADO_BASES="*.db", ESTADO_RESPALDO="1", ESTADO_LITESTREAM=os.path.join(TMP, "litestream-int"),
               ESTADO_RSYNC=os.path.join(TMP, "rsync-int"), ESTADO_UMBRAL_COPIA="100000", ESTADO_PAUSA_MIN="1", ESTADO_PAUSA_MAX="2")
    home = casa(m, "intermedia", "intermedia-respaldo")

    def base(rel, filas):
        con = sqlite3.connect(os.path.join(home, rel))
        con.executescript("PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS t (x)")
        con.executemany("INSERT INTO t VALUES (?)", [(os.urandom(1000),) for _ in range(filas)])
        con.commit()
        con.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        return con

    def abiertas(fichero):
        """Todas las rutas que ha recibido ese Litestream, en cualquiera de sus arranques."""
        if not os.path.exists(fichero):
            return []
        return [(d["path"], d["replica"]["path"]) for l in open(fichero).read().splitlines() if l for d in json.loads(l)["dbs"]]

    vivas = lambda: {os.path.relpath(p, home) for p, _ in abiertas(registro)}
    copias = lambda: {re.sub(r"-copia-[0-9a-f]{8}/", "-copia/", r) for _, r in abiertas(registro + ".copias")}
    en_manifiesto = lambda: sorted((leer("intermedia-respaldo") or {}).get("copias") or {})
    grande, chica = base("grande.db", 500), base("chica.db", 1)
    p = lanzar(m)
    esperar(lambda: "intermedia-respaldo/db-copia/grande.db" in copias(), "la copia de la grande, replicada")
    assert vivas() == {"chica.db"}, vivas()
    esperar(lambda: en_manifiesto() == ["grande.db"], "la copia en el manifiesto")
    carpeta = leer("intermedia-respaldo")["copias"]["grande.db"]
    copia = os.path.join(home, m.COPIAS, carpeta, "grande.db")
    con = sqlite3.connect(copia)
    assert con.execute("SELECT count(*) FROM t").fetchone() == (500,)
    assert con.execute("SELECT count(*) FROM sqlite_master WHERE name LIKE '_litestream%'").fetchone() == (2,)
    con.close()
    assert not sqlite3.connect(os.path.join(home, "grande.db")).execute(
        "SELECT count(*) FROM sqlite_master WHERE name LIKE '_litestream%'").fetchone()[0], "tablas en la viva"
    grande.execute("INSERT INTO t VALUES (1)")
    grande.commit()
    esperar(lambda: sqlite3.connect(copia).execute("SELECT count(*) FROM t").fetchone() == (501,), "la pasada siguiente")
    # Cambia el conjunto: la nueva chica se abre en directo y la grande sigue sin abrirse.
    base("otra.db", 1)
    esperar(lambda: "otra.db" in vivas(), "la base nueva")
    assert "grande.db" not in vivas()
    # La chica crece y pasa a la copia; aunque encoja después, no vuelve.
    chica.executemany("INSERT INTO t VALUES (?)", [(os.urandom(1000),) for _ in range(500)])
    chica.commit()
    chica.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    esperar(lambda: "intermedia-respaldo/db-copia/chica.db" in copias(), "la que ha crecido, por la copia")
    esperar(lambda: en_manifiesto() == ["chica.db", "grande.db"], "en el manifiesto")
    antes = len(abiertas(registro))
    base("tercera.db", 1)
    esperar(lambda: "tercera.db" in vivas(), "otra base nueva")
    assert "chica.db" not in {os.path.relpath(p, home) for p, _ in abiertas(registro)[antes:]}
    parar(p)
    # Al rearrancar, desde el primer lanzamiento sin las grandes.
    os.unlink(registro)
    chica.execute("DELETE FROM t")
    chica.commit()
    chica.execute("VACUUM")
    chica.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    p = lanzar(m)
    esperar(lambda: abiertas(registro), "Litestream tras rearrancar")
    time.sleep(1)
    assert not {"grande.db", "chica.db"} & vivas(), vivas()
    assert leer("intermedia-respaldo")["copias"]["grande.db"] == carpeta, "cambia de carpeta al rearrancar"
    parar(p)
    # Con copias en el manifiesto no arranca ni sin el binario ni con el umbral a 0: nada las abre en directo.
    comun = dict(ESTADO_BASES="*.db", ESTADO_RESPALDO="1", ESTADO_LITESTREAM=os.path.join(TMP, "litestream-int"))
    lanzados = len(abiertas(registro))
    for falta in ({"ESTADO_UMBRAL_COPIA": "100000"}, {"ESTADO_RSYNC": os.path.join(TMP, "rsync-int")}):
        sin = cargar(**comun, **falta)
        casa(sin, "intermedia", "intermedia-respaldo")
        p = lanzar(sin)
        p.join(60)
        assert p.exitcode == 1, (falta, p.exitcode)
        assert len(abiertas(registro)) == lanzados and en_manifiesto() == ["chica.db", "grande.db"], falta
    # Si el manifiesto pierde `copias` (lo escribió un estado.py anterior), carpeta nueva: la vieja no se restaura.
    with cerrojo:
        cuerpo, etag = objetos["/b/intermedia-respaldo/manifiesto.json"]
        objetos["/b/intermedia-respaldo/manifiesto.json"] = (
            json.dumps({k: v for k, v in json.loads(cuerpo).items() if k != "copias"}).encode(), etag)
    m = cargar(**comun, ESTADO_RSYNC=os.path.join(TMP, "rsync-int"), ESTADO_UMBRAL_COPIA="100000", ESTADO_PAUSA_MIN="1",
               ESTADO_PAUSA_MAX="2")
    casa(m, "intermedia", "intermedia-respaldo")
    p = lanzar(m)
    esperar(lambda: en_manifiesto() == ["grande.db"], "otra vez por la copia")
    assert leer("intermedia-respaldo")["copias"]["grande.db"] != carpeta, "reutiliza la carpeta vieja"
    esperar(lambda: not os.path.exists(os.path.join(home, m.COPIAS, carpeta)), "la copia local vieja, borrada")
    parar(p)
    # La pausa de cada base sale de lo que tardó su pasada, entre el mínimo y el máximo.
    m.PAUSA_MIN, m.PAUSA_MAX, m.FACTOR_COPIA = 10, 300, 7
    for duro, pausa in ((1, 10), (20, 140), (45, 300)):
        ci = m.Intermedia()
        ci.preparar = ci.replicar = lambda *_: False
        proc = subprocess.Popen(["true"])
        ci.carpetas["x.db"] = "db-copia-1a"
        ci.pasadas["x.db"] = (proc, os.pidfd_open(proc.pid), tempfile.TemporaryFile(), time.monotonic() - duro)
        ci.recoger("x.db")
        assert abs(ci.proximas["x.db"] - time.monotonic() - pausa) < 1, (duro, ci.proximas)
    m.guardar_lista(["grande.db", "otra.db"], {"grande.db": "db-copia-1a", "../fuera.db": "db-copia-1a", "otra.db": "../x/y"})
    assert open(os.path.join(os.path.dirname(m.LISTA_DB), "copias.txt")).read() == "db-copia-1a\tgrande.db\n"
    malas = {"a.db": "../..", "b.db": "/tmp/x", "c.db": "..", "d.db": "db2-copia-0123abcd"}
    objetos["/b/intermedia-respaldo/manifiesto.json"] = (json.dumps({"version": 1, "copias": malas}).encode(), '"z"')
    assert m.leer_manifiesto()[0]["copias"] == {"d.db": "db2-copia-0123abcd"}


def prueba_latido_respaldo():
    """INFRA-1923: la fecha de «al día» del respaldo caduca aunque no haya nada pendiente y el proceso la renueva."""
    m = cargar(ESTADO_RESPALDO="1")
    m.RETRASO_MAXIMO = 4
    home = casa(m, "latido", "latido-respaldo")
    al_dia = os.path.join(home, m.AL_DIA)
    p = lanzar(m)
    esperar(lambda: os.path.isfile(al_dia) and time.time() < int(open(al_dia).read()) < time.time() + 10,
            "la primera copia")
    primera = int(open(al_dia).read())
    esperar(lambda: primera + 2 < int(open(al_dia).read()) < time.time() + 10, "el latido")
    parar(p)


def prueba_tope_de_deltas():
    """INFRA-1923: ESTADO_DELTAS_BYTES atrasa la base nueva, y la mitad de lo que queda hasta el techo sigue mandando."""
    casos = (({}, 100, 26, True), ({}, 100, 25, False), ({"ESTADO_DELTAS_BYTES": "40"}, 100, 40, False),
             ({"ESTADO_DELTAS_BYTES": "40"}, 100, 41, True), ({"ESTADO_DELTAS_BYTES": "40", "ESTADO_MAX_BYTES": "160"}, 100, 31, True),
             ({"ESTADO_DELTAS_BYTES": "40", "ESTADO_MAX_BYTES": "160"}, 100, 30, False))
    for env, base, deltas, otra in casos:
        m = cargar(**env)
        m.DELTAS_MINIMO, hechas = 1, []
        m.Hijo = lambda funcion: hechas.append(funcion) or True
        copia = m.Copia.__new__(m.Copia)
        copia.m = {"base": [["b", base]], "deltas": [["d", deltas]]}
        copia.hijo = copia.base = None
        copia.sin_base_hasta = 0.0
        copia.renovar_base()
        assert bool(hechas) == otra, (env, deltas)


def prueba_enlace_hostil():
    """INFRA-1903: la sesión cambia una carpeta por un enlace entre el plan y la lectura: lo de fuera no se copia."""
    m = cargar(ESTADO_MODO_WORKSPACE="1")
    home, tar = casa(m, "hostil", "hostil"), os.path.join(TMP, "hostil.tar.gz")
    escribir(TMP, "fuera/environ", b"CREDENCIAL")
    escribir(TMP, "fuera/x.db", b"SQLite format 3\0CREDENCIAL")
    for rel in ("a/environ", "a/x.db", "b"):
        escribir(home, rel, b"x" * 10)
    planes = [r for rel, st in m.recorrer() for r in m.trozos(rel, st)]
    shutil.rmtree(os.path.join(home, "a"))
    os.symlink(os.path.join(TMP, "fuera"), os.path.join(home, "a"))
    os.unlink(os.path.join(home, "b"))
    os.symlink(os.path.join(TMP, "fuera/environ"), os.path.join(home, "b"))
    assert not m.es_sqlite("a/x.db") and m.huella_de("a/environ", 5) is None
    m.empaquetar(tar, planes)
    with tarfile.open(tar) as t:
        assert not [e.name for e in t if e.isreg()], "ha leído a través de un enlace"
    os.mkfifo(os.path.join(home, "tuberia"))
    m.empaquetar(tar, [(rel, "1:10:1:1", 0, 10, 10, None) for rel in ("a/environ", "tuberia")])
    assert not tarfile.open(tar).getnames()


def prueba_enlaces_fuera():
    """INFRA-1884: en un workspace, los enlaces que salen del home vuelven (un venv los lleva) y nada se escribe,
    borra ni cambia de permisos a través de ellos; en un daemon se siguen ignorando."""
    m = cargar(ESTADO_MODO_WORKSPACE="1")
    fuera = os.path.join(TMP, "ajeno-enlaces")
    escribir(fuera, "f", b"intacto")
    os.chmod(fuera, 0o755)
    casa(m, "enlaces", "enlaces")

    def parte(*entradas):
        b = io.BytesIO()
        with tarfile.open(fileobj=b, mode="w:gz") as t:
            for nombre, tipo, dato, modo in entradas:
                info = tarfile.TarInfo(nombre)
                info.type, info.mode = tipo, modo
                if tipo == tarfile.REGTYPE:
                    info.size = len(dato)
                    t.addfile(info, io.BytesIO(dato))
                else:
                    info.linkname = dato
                    t.addfile(info)
        return b.getvalue()

    F, D, S = tarfile.REGTYPE, tarfile.DIRTYPE, tarfile.SYMTYPE
    base = parte(
        ("x", S, fuera, 0o777), ("x/fichero", F, b"a traves", 0o600),
        ("venv", D, "", 0o500), ("venv/python3", S, sys.executable, 0o777),
        ("venv/python", S, "python3", 0o777), ("solo", S, fuera, 0o777),
        ("modo", D, "", 0o500), ("borrado", S, fuera, 0o777),
    )
    delta = parte(
        (".orca-pods-estado/borrados.json", F, json.dumps(["borrado", "solo/f"]).encode(), 0o600),
        ("modo", S, fuera, 0o777), ("solo/otro", S, "/etc", 0o777),
    )
    for n, datos in (("b", base), ("d", delta)):
        objetos["/b/enlaces/objetos/g/" + n] = (datos, '"x"')
    objetos["/b/enlaces/manifiesto.json"] = (json.dumps({
        "version": 1, "escritor": "otro", "base": [["objetos/g/b", 1]], "deltas": [["objetos/g/d", 1]],
        "dbs": []}).encode(), '"y"')
    m.restaurar()

    home = m.HOME
    assert os.listdir(fuera) == ["f"] and open(os.path.join(fuera, "f"), "rb").read() == b"intacto"
    assert stat.S_IMODE(os.stat(fuera).st_mode) == 0o755
    assert open(os.path.join(home, "x/fichero"), "rb").read() == b"a traves" and not os.path.islink(home + "/x")
    assert not os.path.lexists(os.path.join(home, "borrado"))
    assert os.readlink(os.path.join(home, "modo")) == fuera
    # `solo` pasó a ser carpeta en el delta: su enlace pendiente no la pisa.
    assert not os.path.islink(home + "/solo") and os.readlink(home + "/solo/otro") == "/etc"
    assert subprocess.check_output([os.path.join(home, "venv/python"), "-c", "print(1)"]).strip() == b"1"
    os.chmod(os.path.join(home, "venv"), 0o700)
    shutil.rmtree(home)

    daemon = cargar()
    casa(daemon, "enlaces", "enlaces")
    daemon.restaurar()
    assert not os.path.lexists(os.path.join(daemon.HOME, "venv/python3"))
    os.chmod(os.path.join(daemon.HOME, "venv"), 0o700)
    shutil.rmtree(daemon.HOME)


def prueba_fotos():
    """INFRA-1903: casos de una SQLite en un workspace que la copia no puede estropear."""
    m = cargar(ESTADO_MODO_WORKSPACE="1")
    home = casa(m, "fotos", "fotos")
    m.restaurar()

    def vuelta():
        m.subir_una_vez()
        destino = os.path.join(TMP, "fotos-vuelta")
        if os.path.exists(destino):
            tirar(destino)
        restaurado(m, "fotos-vuelta", "fotos")
        casa(m, "fotos", "fotos")
        return destino

    # Un -wal que subió como fichero antes de que la base tuviera cabecera no queda junto a la foto.
    escribir(home, "x.db", b"")
    escribir(home, "x.db-wal", b"wal de otra vida")
    assert set(arbol(vuelta())) == {"x.db", "x.db-wal"}
    os.unlink(os.path.join(home, "x.db"))
    os.unlink(os.path.join(home, "x.db-wal"))
    con = sqlite(home, "x.db")
    copia = vuelta()
    assert set(arbol(copia)) == {"x.db"} and filas(copia, "x.db") == [1]
    # Con otro proceso escribiendo sin parar, la foto siempre es coherente.
    con.close()
    escritor = subprocess.Popen([sys.executable, "-c", "import sqlite3, sys\ncon = sqlite3.connect(sys.argv[1], timeout=30)"
                                 "\nfor i in range(2, 10**9):\n con.execute('INSERT INTO t VALUES (?)', (i,)); con.commit()",
                                 os.path.join(home, "x.db")])
    try:
        for _ in range(3):
            time.sleep(0.2)
            with m.foto_sqlite("x.db") as f:
                shutil.copyfile(f.name, os.path.join(TMP, "foto.db"))
            tiene = filas(TMP, "foto.db")
            assert tiene == list(range(1, len(tiene) + 1)) and len(tiene) > 1, "faltan escrituras de en medio"
    finally:
        escritor.kill()
        escritor.wait()
    # Una bloqueada o ilegible para SQLite va tal cual, sin parar la copia.
    escribir(home, "rota.db", b"SQLite format 3\0" + b"basura" * 100)
    con = sqlite3.connect(os.path.join(home, "bloqueada.db"), isolation_level=None)
    con.executescript("CREATE TABLE t (x); INSERT INTO t VALUES (1); PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE")
    copia = vuelta()
    assert open(os.path.join(copia, "rota.db"), "rb").read() == open(os.path.join(home, "rota.db"), "rb").read()
    assert os.path.exists(os.path.join(copia, "bloqueada.db"))
    con.close()
    # Borrada aquí, borrada en la copia.
    for n in ("x.db", "x.db-wal", "x.db-shm"):
        if os.path.exists(os.path.join(home, n)):
            os.unlink(os.path.join(home, n))
    assert set(arbol(vuelta())) == {"rota.db", "bloqueada.db"}


def prueba_marca_restauracion():
    """INFRA-1871: la marca dentro del volumen decide si se restaura; no viaja en la copia."""
    m = cargar(ESTADO_MODO_WORKSPACE="1")
    prefijo = "pods/workspaces/marca"
    origen = casa(m, "marca-origen", prefijo)
    escribir(origen, "repo/a", b"datos buenos")
    escribir(origen, "repo/b", b"m\xc3\xa1s")
    m.marcar_restaurado()
    m.subir_una_vez()
    # Restauración cortada: queda un fichero a medias y no hay marca.
    casa(m, "marca-corte", prefijo)
    real = m.abrir_copia

    def cortada(_):
        escribir(m.HOME, "repo/a", b"datos")
        raise RuntimeError("restauración cortada")

    m.abrir_copia = cortada
    try:
        m.restaurar()
        raise AssertionError("restaurar no falló")
    except RuntimeError:
        pass
    marca = os.path.join(m.HOME, m.PROPIO, "restaurado")
    assert not os.path.exists(marca), "la marca se escribió con la restauración a medias"
    # Subir un home sin marca falla y no toca S3: el PVC se queda y resume repite la restauración.
    en_s3 = {k: v for k, v in objetos.items() if k.startswith("/b/{}/".format(prefijo))}
    puts_antes = len(puts)
    try:
        m.subir_una_vez()
        raise AssertionError("subir un home sin marca no falló")
    except SystemExit as e:
        assert "el home no terminó de restaurarse: no lo subo" in str(e), e
    assert {k: v for k, v in objetos.items() if k.startswith("/b/{}/".format(prefijo))} == en_s3
    assert len(puts) == puts_antes
    # Repetida: restaura entera y deja la marca.
    m.abrir_copia = real
    m.restaurar()
    igual(origen, m.HOME)
    assert os.path.isfile(marca)
    # Home con marca: S3 tiene otra copia y no se toca.
    escribir(m.HOME, "local.txt", b"bueno")
    casa(m, "marca-otra", prefijo)
    escribir(m.HOME, "otra.txt", b"de S3")
    m.marcar_restaurado()
    m.subir_una_vez()
    casa(m, "marca-corte", prefijo)
    m.restaurar()
    assert open(os.path.join(m.HOME, "local.txt"), "rb").read() == b"bueno"
    assert not os.path.exists(os.path.join(m.HOME, "otra.txt")), "restauró encima de un home con marca"
    # La marca no viaja en la copia: subir el home restaurado no la incluye.
    os.unlink(os.path.join(m.HOME, "local.txt"))
    os.environ["ESTADO_PREFIJO"] = "pods/workspaces/marca-subida"
    m.subir_una_vez()
    subido = rutas("pods/workspaces/marca-subida")
    assert "repo/a" in subido and not any(".orca-pods-estado" in r for r in subido), subido
    # S3 vacío: arranque en limpio y también deja la marca.
    os.environ["ESTADO_PREFIJO"] = "pods/workspaces/vacio"
    casa(m, "marca-vacio", "pods/workspaces/vacio")
    m.restaurar()
    assert os.path.isfile(os.path.join(m.HOME, m.PROPIO, "restaurado"))


def prueba_firma_de_ovh():
    """Lo que el S3 falso no comprueba y OVH sí: sin `Expect:` vacío (403, 15-12) ni consulta desordenada."""
    m = cargar()
    casa(m, "firma", "firma")
    escribir(m.HOME, "f", b"x")
    visto, real = [], m._curl
    m._curl = lambda args, renovar=None: visto.append(args) or real(args, renovar)
    m.subir_una_vez()
    m.borrar()
    assert visto and not any("Expect:" in a for args in visto for a in args), visto
    consultas = [a.partition("?")[2].split("&") for args in visto for a in args if "list-type" in a]
    assert consultas and all(q == sorted(q) for q in consultas), consultas


def prueba_restaurar_acotado():
    """INFRA-1899: ESTADO_RESTAURAR_HILOS fija solo el paralelismo de la restauración (abrir_copia); las tandas
    de deltas se agrupan por bytes comprimidos conservando el orden y la subida sigue con HILOS."""
    m = cargar(ESTADO_RESTAURAR_HILOS="1")
    assert m.HILOS_RESTAURAR == 1 and m.HILOS == min(8, os.cpu_count() or 1), (m.HILOS_RESTAURAR, m.HILOS)
    assert cargar().HILOS_RESTAURAR == m.HILOS, "sin la variable, la restauración usa HILOS"
    assert cargar(ESTADO_RESTAURAR_HILOS="999").HILOS_RESTAURAR == m.HILOS, "no pasa de HILOS"
    assert cargar(ESTADO_RESTAURAR_HILOS="0").HILOS_RESTAURAR == 1

    def tar_gz(ficheros):
        b = io.BytesIO()
        with tarfile.open(fileobj=b, mode="w:gz") as t:
            for rel, datos in ficheros.items():
                info = tarfile.TarInfo(rel)
                info.size, info.mode, info.mtime = len(datos), 0o644, 1700000000
                t.addfile(info, io.BytesIO(datos))
        return b.getvalue()

    def copia(prefijo, base, deltas):
        m = {"version": 1, "escritor": "x", "base": [], "deltas": [], "dbs": []}
        for i in range(base):
            datos = tar_gz({"base-{}/f{}".format(i, i): b"x" * 100})
            objeto = "objetos/g/b{:05d}.tar.gz".format(i)
            objetos["/b/{}/{}".format(prefijo, objeto)] = (datos, '"e"')
            m["base"].append([objeto, len(datos)])
        for i, tam in enumerate(deltas):
            datos = tar_gz({"deltas-{}/f{}".format(i, i): b"x" * 100})
            objeto = "objetos/g/d{:05d}.tar.gz".format(i)
            objetos["/b/{}/{}".format(prefijo, objeto)] = (datos, '"e"')
            m["deltas"].append([objeto, tam])
        return m

    def espiar(m, eventos):
        reales = {}
        for nombre in ("ProcessPoolExecutor", "ThreadPoolExecutor"):
            real = getattr(m.concurrent.futures, nombre)
            reales[nombre] = real

            def fabrica(*a, _real=real, _n=nombre, **k):
                p = _real(*a, **k)
                eventos.append((_n, p._max_workers))
                if _n == "ThreadPoolExecutor":
                    om = p.map

                    def map_espia(fn, *its, _om=om, **k2):
                        eventos.extend(("tanda", [x[1] for x in it]) for it in its if isinstance(it, list))
                        return _om(fn, *its, **k2)

                    p.map = map_espia
                return p

            setattr(m.concurrent.futures, nombre, fabrica)
        return reales

    def desespiar(m, reales):
        for nombre, real in reales.items():
            setattr(m.concurrent.futures, nombre, real)

    def objeto(i):
        return "objetos/g/d{:05d}.tar.gz".format(i)

    # 32 MiB por tanda: d0 (20) sola; d1 (20) + d2 (1); d3 (35, mayor que el tope) sola; d4 (2) sola.
    tamanos = [20 * 2 ** 20, 20 * 2 ** 20, 1 * 2 ** 20, 35 * 2 ** 20, 2 * 2 ** 20]
    esperadas = [[objeto(0)], [objeto(1), objeto(2)], [objeto(3)], [objeto(4)]]
    for hilos in (1, 2):
        m = cargar(ESTADO_RESTAURAR_HILOS=str(hilos))
        casa(m, "acotada-{}".format(hilos), "acotada-{}".format(hilos))
        eventos, orden = [], []
        m.syncfs = lambda ruta: eventos.append(("syncfs", ruta))
        real_abrir = m.Abridor.abrir

        def abrir_espia(self, origen):
            with tarfile.open(origen, "r:gz") as t:
                orden.extend(x.name for x in t.getmembers() if x.name.startswith("deltas-"))
            return real_abrir(self, origen)

        m.Abridor.abrir = abrir_espia
        reales = espiar(m, eventos)
        try:
            m.abrir_copia(copia("acotada-{}".format(hilos), 2, tamanos))
        finally:
            desespiar(m, reales)
            m.Abridor.abrir = real_abrir
        assert [e for e in eventos if e[0] == "ProcessPoolExecutor"] == [("ProcessPoolExecutor", hilos)], eventos
        assert [e for e in eventos if e[0] == "ThreadPoolExecutor"] == [("ThreadPoolExecutor", max(8, 4 * hilos))], eventos
        assert [e[1] for e in eventos if e[0] == "tanda"] == esperadas, eventos
        assert [e for e in eventos if e[0] == "syncfs"] == [("syncfs", m.HOME)], eventos
        assert orden == ["deltas-{}/f{}".format(i, i) for i in range(5)], orden
        assert os.path.exists(os.path.join(m.HOME, "base-0/f0"))
        assert all(os.path.exists(os.path.join(m.HOME, "deltas-{0}/f{0}".format(i))) for i in range(5))

    # La subida no cambia: hacer_base sigue con HILOS aunque la restauración esté en 1.
    m = cargar(ESTADO_RESTAURAR_HILOS="1")
    casa(m, "subida-acotada", "subida-acotada")
    escribir(m.HOME, "u", b"x")
    eventos = []
    reales = espiar(m, eventos)
    try:
        m.hacer_base()
    finally:
        desespiar(m, reales)
    assert eventos and eventos[0] == ("ProcessPoolExecutor", m.HILOS), eventos


def prueba_restaurar_fdatasync():
    """INFRA-1899: fdatasync solo en ficheros >= FDATASYNC_MIN (cada trozo), un syncfs al final de abrir_copia
    antes de devolver, y la subida no llama a ninguna de las dos cosas."""
    m = cargar(ESTADO_MODO_WORKSPACE="1")
    home = casa(m, "fsync", "fsync")
    m.restaurar()  # deja la marca: sin ella no se sube
    m.PARTE_BYTES = 2 * 2 ** 20  # el de 4 MiB y el de 5 MiB van en trozos
    escribir(home, "chico", b"dato" * 100)             # 400 B: sin fdatasync
    escribir(home, "mediano", b"m" * (2 * 2 ** 20))    # 2 MiB: por debajo del umbral
    escribir(home, "justo", b"j" * (4 * 2 ** 21 // 2))  # 4 MiB: en el umbral, sí (2 trozos)
    escribir(home, "grande", b"g" * (5 * 2 ** 20))     # 5 MiB: sí (3 trozos)
    real, registro = os.fdatasync, os.path.join(TMP, "fdatasync.log")

    def espia(fd):
        # Los procesos hijos del pool no comparten memoria con el padre: se apunta en un fichero.
        try:
            ruta = os.readlink("/proc/self/fd/{}".format(fd))
        except OSError:
            ruta = "<cerrado>"
        with open(registro, "a") as f:
            f.write(ruta + "\n")
        return real(fd)

    if os.path.exists(registro):
        os.unlink(registro)
    os.fdatasync = espia
    try:
        m.subir_una_vez()
        assert not os.path.exists(registro), "la subida no llama a fdatasync"
        eventos, real_syncfs = [], m.syncfs

        def sync_espia(ruta):
            presentes = [n for n in ("chico", "mediano", "justo", "grande") if os.path.exists(os.path.join(ruta, n))]
            eventos.append(("syncfs", ruta, tuple(presentes)))
            return real_syncfs(ruta)

        m.syncfs = sync_espia
        real_marcar = m.marcar_restaurado
        m.marcar_restaurado = lambda: (eventos.append(("marca",)), real_marcar())
        copia = casa(m, "fsync-vuelta", "fsync")
        m.restaurar()
    finally:
        os.fdatasync = real
    assert eventos == [("syncfs", copia, ("chico", "mediano", "justo", "grande")), ("marca",)], eventos
    llamadas = open(registro).read().splitlines() if os.path.exists(registro) else []
    assert all(r.startswith(copia + "/") for r in llamadas), llamadas
    cuentas = {}
    for r in llamadas:
        rel = os.path.relpath(r, copia)
        cuentas[rel] = cuentas.get(rel, 0) + 1
    assert cuentas == {"justo": 2, "grande": 3}, cuentas


def prueba_hilos_y_limite():
    """INFRA-1871: ESTADO_HILOS y ESTADO_LIMITE por entorno; no se tocan los del daemon."""
    assert cargar().HILOS == min(8, os.cpu_count() or 1)
    assert cargar(ESTADO_HILOS="1").HILOS == 1
    assert cargar(ESTADO_HILOS="3").HILOS == 3
    os.environ["ESTADO_PREFIJO"] = "limite"
    m = cargar(ESTADO_HILOS="1", ESTADO_LIMITE="20M")
    visto = []
    m._curl = lambda args, renovar=None: visto.append(args) or subprocess.CompletedProcess(
        ["curl"], 0, b"200" if "-o" in args else b"", b"")
    m.subir("/etc/hostname", "x")
    assert m.bajar("x", "/dev/null") is True
    assert len(visto) == 2 and all(
        "--limit-rate" in a and a[a.index("--limit-rate") + 1] == "20M" for a in visto), visto
    sin = cargar()
    visto.clear()
    sin._curl = m._curl
    sin.subir("/etc/hostname", "x")
    sin.bajar("x", "/dev/null")
    assert len(visto) == 2 and not any("--limit-rate" in a for a in visto), visto
    if shutil.which("helm"):
        base = ["helm", "template", "orca-pods-test", RAIZ, "-f", os.path.join(RAIZ, "values-test.yaml")]
        cm = subprocess.run(base + ["-s", "templates/configmaps.yaml"], check=True, capture_output=True,
                            text=True).stdout
        assert 'ORCA_PODS_WS_S3_THREADS="1"' in cm and 'ORCA_PODS_WS_S3_RATE_LIMIT="20M"' in cm, cm
        daemon = subprocess.run(base + ["-s", "templates/daemon.yaml"], check=True, capture_output=True,
                                text=True).stdout
        assert "ESTADO_HILOS" not in daemon and "ESTADO_LIMITE" not in daemon


def prueba_chart():
    """A11 y A12: el techo no trae valor por defecto, y los repos y las claves están excluidos en los values."""
    def values(fichero):
        return open(os.path.join(RAIZ, fichero)).read()

    def valor(fichero, clave):
        return re.search(r"^\s+{}: (.*)$".format(clave), values(fichero), re.M).group(1).strip()

    assert valor("values.yaml", "maxBytes") == '""' and valor("values.yaml", "putTimeout") == '""'
    local = int(valor("values.yaml", "localSize").rstrip("Gi")) * 2 ** 30
    assert int(valor("values-test.yaml", "maxBytes")) >= local, "el techo de prueba puede bloquear la copia"
    assert int(valor("values-test.yaml", "putTimeout")) >= 60
    for fichero in ("values.yaml", "values-test.yaml"):
        m = cargar(ESTADO_EXCLUIR=",".join(p.strip() for p in valor(fichero, "exclude").strip("[]").split(",")))
        for rel in ("k8s", "src", "proyectos", "orca/workspaces", ".cache", "logs", ".config/orca/logs"):
            assert m.excluido(rel), (fichero, rel)
        # Solo esas carpetas, no las que se llamen igual dentro de una herramienta instalada en el home.
        for rel in (".config/orca/k.json", ".local/lib/node_modules/debug/src", "skills/workspaces", "venv/lib/logs"):
            assert not m.excluido(rel), (fichero, rel)


if __name__ == "__main__":
    endpoint(BIEN)
    for nombre, prueba in list(globals().items()):
        if nombre.startswith("prueba_") and (len(sys.argv) < 2 or nombre in sys.argv[1:]):
            inicio = time.monotonic()
            prueba()
            print("{}: ok ({:.1f} s)".format(nombre, time.monotonic() - inicio), flush=True)
