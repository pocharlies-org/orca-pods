"""INFRA-1923: mide la copia intermedia (sqlite3_rsync de la viva a una copia + Litestream sobre la copia).

Se ejecuta sobre una base RESTAURADA en un volumen aparte, nunca sobre una viva.
  python3 -I intermedia.py <base> <dir de trabajo> <sqlite3_rsync> <litestream> <intervalo s> <duración s>
Si <base> no existe, crea una recién nacida (sin tablas _litestream_*). sqlite3_rsync tiene que ser 3.53 o posterior:
el 3.47 toma el candado de escritura de la viva durante toda la pasada.
"""
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import threading
import time

base, dir_, rsync, litestream = sys.argv[1:5]
intervalo, duracion = float(sys.argv[5]), float(sys.argv[6])
copia = os.path.join(dir_, "copia.db")
replica = os.path.join(dir_, "replica")
restaurada = os.path.join(dir_, "restaurada.db")
fin = threading.Event()
escritor = {"commits": 0, "errores": [], "latencias": [], "cierres": 0, "vaciados": 0}
wal_max = [0]


def abrir(ruta, espera=5.0):
    c = sqlite3.connect(ruta, timeout=espera, isolation_level=None)
    c.execute("PRAGMA journal_mode=WAL")
    return c


def escribir():
    """Escrituras continuas; cada 30 s cierra «sesiones» (borrado grande) y vacía en incremental."""
    c = abrir(base)
    c.execute("CREATE TABLE IF NOT EXISTS infra1923_carga (id INTEGER PRIMARY KEY, sesion INT, dato BLOB)")
    n, ultimo = 0, time.monotonic()
    while not fin.is_set():
        t = time.monotonic()
        try:
            c.execute("BEGIN IMMEDIATE")
            c.execute("INSERT INTO infra1923_carga (sesion, dato) VALUES (?, ?)", (n // 500, os.urandom(8192)))
            c.execute("COMMIT")
            escritor["commits"] += 1
            if time.monotonic() - ultimo > 30:
                c.execute("DELETE FROM infra1923_carga WHERE sesion < ?", (n // 500,))
                escritor["cierres"] += 1
                c.execute("PRAGMA incremental_vacuum(2000)").fetchall()
                escritor["vaciados"] += 1
                ultimo = time.monotonic()
        except sqlite3.Error as e:
            escritor["errores"].append(f"{time.strftime('%H:%M:%SZ', time.gmtime())} {e}")
            if c.in_transaction:
                c.execute("ROLLBACK")
        escritor["latencias"].append(time.monotonic() - t)
        n += 1
        time.sleep(0.05)


def vigilar_wal():
    while not fin.is_set():
        try:
            wal_max[0] = max(wal_max[0], os.path.getsize(base + "-wal"))
        except OSError:
            pass
        time.sleep(0.2)


def publicada():
    """Hora del último fichero de la réplica."""
    horas = [os.path.getmtime(os.path.join(d, f)) for d, _, fs in os.walk(replica) for f in fs]
    return max(horas, default=0)


def pasada(cortar_tras=None):
    t, antes = time.monotonic(), len(escritor["latencias"])
    p = subprocess.Popen([rsync, base, copia], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    try:
        salida = p.communicate(timeout=cortar_tras)[0]
    except subprocess.TimeoutExpired:
        p.kill()
        salida = p.communicate()[0]
    s = round(time.monotonic() - t, 2)
    return {"s": s, "rc": p.returncode, "repuestas": reponer() if p.returncode == 0 else False, "espera max escritor s": round(max(escritor["latencias"][antes:], default=0), 3),
            "salida": salida.strip()[-300:]}


def reponer():
    """sqlite3_rsync deja la copia igual que la viva: si la viva no tiene las tablas de Litestream (base nueva), cada
    pasada las quita. Se reponen EN LA COPIA; la viva no se toca."""
    c = sqlite3.connect(copia, timeout=30)
    faltan = c.execute("SELECT count(*) FROM sqlite_master WHERE name IN ('_litestream_seq','_litestream_lock')").fetchone()[0] < 2
    if faltan:
        c.execute("CREATE TABLE IF NOT EXISTS _litestream_seq (id INTEGER PRIMARY KEY, seq INTEGER)")
        c.execute("CREATE TABLE IF NOT EXISTS _litestream_lock (id INTEGER)")
        c.commit()
    c.close()
    return faltan


def nueva():
    """Base recién nacida, sin tablas _litestream_*."""
    c = sqlite3.connect(base)
    c.execute("PRAGMA auto_vacuum=2")
    c.execute("PRAGMA journal_mode=WAL")
    c.execute("CREATE TABLE t (x BLOB)")
    c.executemany("INSERT INTO t VALUES (?)", [(os.urandom(4096),) for _ in range(35000)])
    c.commit()
    c.close()


def integridad(ruta):
    c = sqlite3.connect(f"file:{ruta}?mode=ro", uri=True)
    r = c.execute("PRAGMA integrity_check").fetchone()[0]
    c.close()
    return r


def filas(ruta):
    c = sqlite3.connect(f"file:{ruta}?mode=ro", uri=True)
    tablas = [t for (t,) in c.execute("SELECT name FROM sqlite_master WHERE type='table' AND sql NOT LIKE 'CREATE VIRTUAL%'")]
    r = {t: c.execute(f'SELECT count(*) FROM "{t}"').fetchone()[0] for t in tablas}
    c.close()
    return r


def informe(nombre, dato):
    print(json.dumps({nombre: dato}, ensure_ascii=False), flush=True)


os.makedirs(dir_, exist_ok=True)
if not os.path.exists(base):
    nueva()
informe("base", {"bytes": os.path.getsize(base), "integridad": integridad(base),
                 "tablas litestream": [t for t in filas(base) if t.startswith("_litestream")]})
registro = os.path.join(dir_, "litestream.log")
hilos = [threading.Thread(target=escribir), threading.Thread(target=vigilar_wal)]
for h in hilos:
    h.start()
ls = None
try:
    primera = pasada()
    informe("primera pasada", primera)
    config = os.path.join(dir_, "litestream.yml")
    with open(config, "w") as f:
        f.write(f"dbs:\n  - path: {copia}\n    replica:\n      type: file\n      path: {replica}\n")
    salida_ls = open(registro, "a")
    ls = subprocess.Popen([litestream, "replicate", "-config", config], stdout=salida_ls, stderr=salida_ls)
    pasadas, retrasos, empezo_antes = [], [], None
    limite = time.monotonic() + duracion
    while time.monotonic() < limite:
        time.sleep(intervalo)
        empezo, previa = time.time(), publicada()
        p = pasada()
        pasadas.append(p)
        informe("pasada", p)
        # Lo escrito justo después de empezar la pasada anterior llega con lo que publica esta.
        tope = time.monotonic() + 30
        while publicada() <= previa and time.monotonic() < tope:
            time.sleep(0.1)
        if empezo_antes and publicada() > previa:
            retrasos.append(publicada() - empezo_antes)
        empezo_antes = empezo
    informe("retraso escritura-replica s", {"peor": round(max(retrasos, default=-1), 1), "medidas": len(retrasos)})
    # Reinicio a mitad de pasada: se corta rsync y Litestream, y se vuelve a arrancar los dos.
    time.sleep(intervalo)
    informe("pasada cortada", pasada(cortar_tras=max(0.05, pasadas[-1]["s"] / 2)))
    ls.kill()
    ls.wait()
    informe("copia tras el corte", integridad(copia))
    ls = subprocess.Popen([litestream, "replicate", "-config", config], stdout=salida_ls, stderr=salida_ls)
    informe("pasada tras reiniciar", pasada())
finally:
    fin.set()
    for h in hilos:
        h.join()
informe("pasada final", pasada())
time.sleep(10)
if ls:
    ls.terminate()
    ls.wait()
subprocess.run([litestream, "restore", "-config", config, "-o", restaurada, copia], check=True)
with open(registro) as f:
    errores_ls = [l.strip() for l in f if "level=ERROR" in l]
informe("litestream", {"n errores": len(errores_ls), "primeros": errores_ls[:3], "ultimos": errores_ls[-2:]})
lat = sorted(escritor.pop("latencias"))
informe("escritor", {**escritor, "errores": escritor["errores"][:20], "n errores": len(escritor["errores"]),
                     "latencia p99 s": round(lat[int(len(lat) * 0.99)], 3), "latencia max s": round(lat[-1], 3)})
informe("wal max de la viva, bytes", wal_max[0])
informe("integridad", {"viva": integridad(base), "copia": integridad(copia), "restaurada": integridad(restaurada)})
a, b, c = filas(base), filas(copia), filas(restaurada)
informe("filas distintas viva/copia/restaurada", {t: [a.get(t), b.get(t), c.get(t)] for t in a if not a.get(t) == b.get(t) == c.get(t)})
shutil.rmtree(dir_, ignore_errors=True)
