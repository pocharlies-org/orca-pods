"""estado.py: qué entra en el tar, la lista de bases y que abrir() no deja salir del home; y vigilar
contra un S3 falso: lease del tar, reintento de la subida fallida, techo y rutas de repos fuera."""
import io
import json
import os
import socket
import sys
import tarfile
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "chart", "orca-pods", "files", "estado"))
import estado  # noqa: E402

with tempfile.TemporaryDirectory() as tmp:
    home = os.path.join(tmp, "home")
    for rel, datos in {
        ".config/orca/orca-e2ee-keypair.json": "k",
        ".config/orca/agent-session-domain.db": "db",
        ".config/orca/agent-session-domain.db-wal": "wal",
        ".config/orca/agent-hooks/last-status.db": "db",
        ".config/orca/daemon/x.json.63.1.tmp": "tmp",
        ".config/orca/orcad.lock": "l",
        "lost+found/basura": "b",
    }.items():
        ruta = os.path.join(home, rel)
        os.makedirs(os.path.dirname(ruta), exist_ok=True)
        with open(ruta, "w") as f:
            f.write(datos)
    os.symlink("orca-e2ee-keypair.json", os.path.join(home, ".config/orca/enlace"))
    s = socket.socket(socket.AF_UNIX)
    s.bind(os.path.join(home, ".config/orca/d.sock"))

    tar = os.path.join(tmp, "f.tar.gz")
    dbs = estado.empaquetar(home, tar)
    assert dbs == [".config/orca/agent-hooks/last-status.db", ".config/orca/agent-session-domain.db"], dbs
    with tarfile.open(tar) as t:
        nombres = sorted(t.getnames())
    assert nombres == [".config/orca/enlace", ".config/orca/orca-e2ee-keypair.json",
                       ".orca-pods-estado/dbs.txt"], nombres

    destino = os.path.join(tmp, "nuevo")
    os.makedirs(destino)
    estado.abrir(tar, destino)
    assert open(os.path.join(destino, ".config/orca/orca-e2ee-keypair.json")).read() == "k"
    assert os.readlink(os.path.join(destino, ".config/orca/enlace")) == "orca-e2ee-keypair.json"
    assert open(os.path.join(destino, ".orca-pods-estado/dbs.txt")).read().split() == dbs

    # Un tar hostil: ruta con .., enlace absoluto hacia fuera. Se ignoran; lo válido se abre.
    malo = os.path.join(tmp, "malo.tar.gz")
    with tarfile.open(malo, "w:gz") as t:
        for nombre in ("../fuera.txt", "bien.txt"):
            info = tarfile.TarInfo(nombre)
            info.size = 1
            t.addfile(info, io.BytesIO(b"x"))
        enlace = tarfile.TarInfo("enlace-fuera")
        enlace.type, enlace.linkname = tarfile.SYMTYPE, "/etc/passwd"
        t.addfile(enlace)
    otro = os.path.join(tmp, "otro")
    os.makedirs(otro)
    estado.abrir(malo, otro)
    assert sorted(os.listdir(otro)) == ["bien.txt"], os.listdir(otro)
    assert not os.path.exists(os.path.join(tmp, "fuera.txt"))

print("test_estado: ok")

# --- vigilar contra un S3 falso (http, ETag y escrituras condicionales como S3) ---------------------
import hashlib  # noqa: E402
import multiprocessing  # noqa: E402
import re  # noqa: E402
import subprocess  # noqa: E402
import threading  # noqa: E402
import time  # noqa: E402
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer  # noqa: E402

objetos, puts_tar, cerrojo = {}, [], threading.Lock()
retraso_tar = [0]  # segundos que tarda un PUT del tar en el S3 falso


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
        with cerrojo:
            obj = objetos.get(self.path)
        self._responder(200, *obj) if obj else self._responder(404)

    def do_PUT(self):
        cuerpo = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.path.endswith("/ficheros.tar.gz"):
            time.sleep(retraso_tar[0])
        with cerrojo:
            actual = objetos.get(self.path)
            if self.headers.get("If-None-Match") == "*" and actual:
                return self._responder(412)
            if self.headers.get("If-Match") is not None and (not actual or actual[1] != self.headers["If-Match"]):
                return self._responder(412)
            objetos[self.path] = (cuerpo, '"{}"'.format(hashlib.md5(cuerpo).hexdigest()))
            if self.path.endswith("/ficheros.tar.gz"):
                puts_tar.append((self.path, cuerpo))
        self._responder(200)


    def do_DELETE(self):
        with cerrojo:
            objetos.pop(self.path, None)
        self._responder(204)


servidor = ThreadingHTTPServer(("127.0.0.1", 0), S3Falso)
threading.Thread(target=servidor.serve_forever, daemon=True).start()
BIEN = "127.0.0.1:{}".format(servidor.server_address[1])
MAL = "127.0.0.1:1"  # nada escucha: curl falla al conectar

TMP = tempfile.mkdtemp()
ENDPOINT = os.path.join(TMP, "endpoint")  # el hijo lo relee en cada petición: se cambia en caliente
os.environ.update(ESTADO_BUCKET="b", ESTADO_REGION="r", LITESTREAM_ACCESS_KEY_ID="x",
                  LITESTREAM_SECRET_ACCESS_KEY="y")
estado._url = lambda nombre="ficheros.tar.gz": "http://{}/b/{}/{}".format(
    open(ENDPOINT).read(), os.environ["ESTADO_PREFIJO"], nombre)
estado.EXCLUIR = estado.EXCLUIR_BASE
estado.MAX_BYTES = 0


def endpoint(e):
    with open(ENDPOINT, "w") as f:
        f.write(e)


def nombres(datos):
    with tarfile.open(fileobj=io.BytesIO(datos)) as t:
        return sorted(t.getnames())


def tar_en_s3(prefijo):
    with cerrojo:
        obj = objetos.get("/b/{}/ficheros.tar.gz".format(prefijo))
    return nombres(obj[0]) if obj else None


def esperar(cond, segundos=8):
    fin = time.monotonic() + segundos
    while time.monotonic() < fin:
        if cond():
            return True
        time.sleep(0.2)
    return False


def escribir(ruta, datos):
    os.makedirs(os.path.dirname(ruta), exist_ok=True)
    with open(ruta, "wb") as f:
        f.write(datos)


def vigilante(nombre, prefijo, escritor):
    home = os.path.join(TMP, nombre)
    escribir(os.path.join(home, nombre + ".txt"), b"x")
    estado.HOME, estado.ESCRITOR = home, escritor
    os.environ["ESTADO_PREFIJO"] = prefijo
    p = multiprocessing.get_context("fork").Process(target=estado.vigilar, daemon=True)
    p.start()
    return p, home


# A6: dos vigilantes contra el mismo prefijo: solo sube el dueño del lease, el otro no hace PUT.
endpoint(BIEN)
a, home_a = vigilante("a", "doble", "escritor-a")
assert esperar(lambda: tar_en_s3("doble")), "A no subió al arrancar"
b, home_b = vigilante("b", "doble", "escritor-b")
escribir(os.path.join(home_b, "b2.txt"), b"x")
escribir(os.path.join(home_a, "a2.txt"), b"x")
assert esperar(lambda: "a2.txt" in tar_en_s3("doble")), "A no subió su cambio"
time.sleep(3)  # B ha tenido arranque, un evento y un reintento para intentarlo
de_b = [n for p_, c in puts_tar if p_ == "/b/doble/ficheros.tar.gz" for n in nombres(c) if n.startswith("b")]
assert not de_b, "B subió el tar sin el lease: {}".format(de_b)
b.kill()
a.terminate()
a.join(10)
assert a.exitcode == 0, a.exitcode
assert json.loads(objetos["/b/doble/ficheros.lock"][0])["caduca"] <= time.time(), "A no soltó el lease"

# A8: S3 caído durante el único evento; vuelve S3 y la subida sale sin un segundo evento.
endpoint(BIEN)
v, home_v = vigilante("v", "reintento", "escritor-v")
assert esperar(lambda: tar_en_s3("reintento")), "no subió al arrancar"
endpoint(MAL)
escribir(os.path.join(home_v, "nuevo.txt"), b"x")
time.sleep(3)  # la subida del evento falla
assert "nuevo.txt" not in tar_en_s3("reintento")
endpoint(BIEN)
assert esperar(lambda: "nuevo.txt" in tar_en_s3("reintento")), "no reintentó la subida fallida"
v.terminate()
v.join(10)

# A11: techo pequeño y un fichero nuevo: el vigilante sale con error y el bucket no cambia.
endpoint(BIEN)
estado.MAX_BYTES = 4096
t_, home_t = vigilante("t", "techo", "escritor-t")
assert esperar(lambda: tar_en_s3("techo")), "no subió al arrancar"
antes = objetos["/b/techo/ficheros.tar.gz"]
escribir(os.path.join(home_t, "grande.bin"), os.urandom(64 * 1024))
t_.join(10)
assert t_.exitcode not in (None, 0), "el vigilante no reventó al pasar el techo: {}".format(t_.exitcode)
assert objetos["/b/techo/ficheros.tar.gz"] == antes, "el bucket cambió por encima del techo"
estado.MAX_BYTES = 0

# A11: el techo vive en los values, sin default en el chart, y el de la instancia de prueba deja
# pasar lo que el techo pequeño rechaza y no queda por debajo del disco local (no bloquea la copia).
raiz = os.path.join(os.path.dirname(__file__), "..", "chart", "orca-pods")


def valor(values, clave):
    return re.search(r"^\s+{}: (.*)$".format(clave), open(os.path.join(raiz, values)).read(), re.M).group(1).strip()


assert valor("values.yaml", "maxBytes") == '""' and valor("values.yaml", "putTimeout") == '""', \
    "values.yaml no trae techo ni tiempo de PUT por defecto: los pone cada instancia"
local = int(valor("values.yaml", "localSize").rstrip("Gi")) * 2 ** 30
holgado = int(valor("values-test.yaml", "maxBytes"))
assert holgado >= local, "el techo de prueba ({}) por debajo del disco local ({}) puede bloquear la copia".format(holgado, local)
assert int(valor("values-test.yaml", "putTimeout")) >= 60
endpoint(BIEN)
estado.MAX_BYTES = holgado
h_, home_h = vigilante("h", "holgado", "escritor-h")
escribir(os.path.join(home_h, "grande.bin"), os.urandom(64 * 1024))
assert esperar(lambda: "grande.bin" in (tar_en_s3("holgado") or [])), "el techo de values-test.yaml bloqueó la copia"
assert h_.is_alive()
h_.terminate()
h_.join(10)
estado.MAX_BYTES = 0

# A6: con un PUT más largo que el TTL, el lease se renueva mientras dura y no caduca a mitad.
endpoint(BIEN)
estado.LEASE_TTL, retraso_tar[0] = 3, 6
l_, home_l = vigilante("l", "largo", "escritor-l")
assert esperar(lambda: "/b/largo/ficheros.lock" in objetos), "no tomó el lease"
vigente, fin = [], time.monotonic() + 5
while time.monotonic() < fin:
    vigente.append(json.loads(objetos["/b/largo/ficheros.lock"][0])["caduca"] > time.time())
    time.sleep(0.2)
assert all(vigente), "el lease caducó durante el PUT"
assert esperar(lambda: tar_en_s3("largo"), 10), "el PUT largo no llegó"
retraso_tar[0] = 0
l_.terminate()
l_.join(10)
estado.LEASE_TTL = 30

# A12: con el exclude del chart, ninguna ruta de repos entra en el tar (`tar -tzf`).
REPOS = ["k8s", "src", "proyectos", "orca/workspaces", ".cache"]
for values in ("values.yaml", "values-test.yaml"):
    patrones = re.search(r"^\s+exclude: \[(.*)\]", open(os.path.join(raiz, values)).read(), re.M).group(1)
    estado.EXCLUIR = estado.EXCLUIR_BASE + [p.strip() for p in patrones.split(",")]
    home = os.path.join(TMP, "repos-" + values)
    for r in REPOS:
        escribir(os.path.join(home, r, "repo", ".git", "HEAD"), b"ref")
    escribir(os.path.join(home, ".config/orca/k.json"), b"k")
    tar = os.path.join(TMP, values + ".tar.gz")
    estado.empaquetar(home, tar)
    listado = subprocess.run(["tar", "-tzf", tar], capture_output=True, text=True, check=True).stdout.split()
    fuera = [n for n in listado if any(n == r or n.startswith(r + "/") for r in REPOS)]
    assert not fuera and ".config/orca/k.json" in listado, (values, fuera)
estado.EXCLUIR = estado.EXCLUIR_BASE

# INFRA-1794: copia de un workspace de Mac al suspenderlo (modo workspace, orden `subir`): con el pod
# parado, el tar lleva las bases y los `*.lock` de los repos (solo fuera sockets), suelta el lease y
# `restaurar` lo devuelve entero en otro home (el del nodo donde se reanuda).
import importlib.util  # noqa: E402
os.environ["ESTADO_MODO_WORKSPACE"] = "1"
spec = importlib.util.spec_from_file_location("estado_ws", estado.__file__)
ws = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ws)
del os.environ["ESTADO_MODO_WORKSPACE"]
ws._url, ws.MAX_BYTES = estado._url, 0
endpoint(BIEN)
os.environ["ESTADO_PREFIJO"] = "orca-pods-test/workspaces/orca-ws-mac"
home_ws = os.path.join(TMP, "ws")
for rel in ("repo/yarn.lock", "repo/.git/HEAD", ".orca/orca.db", ".orca/orca.db-wal", "tmp/x.tmp"):
    escribir(os.path.join(home_ws, rel), b"x")
sock = socket.socket(socket.AF_UNIX)
sock.bind(os.path.join(home_ws, "s.sock"))
ws.HOME = home_ws
ws.subir_una_vez()
assert tar_en_s3("orca-pods-test/workspaces/orca-ws-mac") == [
    ".orca-pods-estado/dbs.txt", ".orca/orca.db", ".orca/orca.db-wal", "repo/.git/HEAD", "repo/yarn.lock",
    "tmp/x.tmp"], tar_en_s3("orca-pods-test/workspaces/orca-ws-mac")
lease = json.loads(objetos["/b/orca-pods-test/workspaces/orca-ws-mac/ficheros.lock"][0])
assert lease["caduca"] <= time.time(), "subir no soltó el lease"
otro_home = os.path.join(TMP, "ws-reanudado")
os.makedirs(otro_home)
ws.HOME, ws.LISTA_DB = otro_home, os.path.join(otro_home, ".orca-pods-estado", "dbs.txt")
ws.restaurar()
assert open(os.path.join(otro_home, "repo/yarn.lock")).read() == "x"
assert os.path.exists(os.path.join(otro_home, ".orca/orca.db"))
assert open(ws.LISTA_DB).read().split() == [], "las bases ya vienen en el tar: nada para Litestream"
assert estado.EXCLUIR_BASE[0] == "*.db", "el modo del daemon no cambia"

# Destroy (Dani 15-12): borrar se lleva el tar y el lease; con otro escritor vivo no borra nada.
ws.borrar()
assert not [k for k in objetos if k.startswith("/b/orca-pods-test/workspaces/orca-ws-mac/")], objetos.keys()
os.environ["ESTADO_PREFIJO"] = "ocupado"
ws.subir_ahora()  # deja el lease tomado por este proceso
ajeno = json.dumps({"escritor": "otro", "caduca": time.time() + 60}).encode()
objetos["/b/ocupado/ficheros.lock"] = (ajeno, '"x"')
try:
    ws.borrar()
    raise AssertionError("borró con el lease de otro")
except RuntimeError:
    pass
assert "/b/ocupado/ficheros.tar.gz" in objetos, "con el lease de otro, el tar se queda"

# INFRA-1794: el lease no manda `Expect:` vacío (el S3 falso no comprueba firmas; OVH sí, y con él da 403).
visto = []
real = estado._curl
estado._curl = lambda args, renovar=None: visto.append(args) or real(args, renovar)
os.environ["ESTADO_PREFIJO"] = "sin-expect"
estado.tomar_lease()
estado._curl = real
assert visto and not any("Expect:" in a for a in visto), visto

servidor.shutdown()
print("test_estado: vigilar ok")
