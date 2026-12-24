"""Baja las fuentes de SQLite y deja sqlite3.c, sqlite3.h y sqlite3_rsync.c en el directorio dado."""
import hashlib
import io
import os
import sys
import urllib.request
import zipfile

FUENTES = {
    "https://www.sqlite.org/2026/sqlite-amalgamation-3550000.zip":
        ("d1ae05ff834bde94ce8d795034d3727ea12fae09711b96703539ba580b824214", ("sqlite3.c", "sqlite3.h", "sqlite3ext.h")),
    "https://www.sqlite.org/2026/sqlite-src-3550000.zip":
        ("1f452f4ec87773effe57e6cb21a437383b90837d4ad68873de3cecca3c193f0f", ("tool/sqlite3_rsync.c",)),
}

os.makedirs(sys.argv[1], exist_ok=True)
for url, (sha3, miembros) in FUENTES.items():
    datos = urllib.request.urlopen(url, timeout=120).read()
    if hashlib.sha3_256(datos).hexdigest() != sha3:
        sys.exit("no es el esperado: " + url)
    z = zipfile.ZipFile(io.BytesIO(datos))
    for m in miembros:
        nombre = next(n for n in z.namelist() if n.endswith("/" + m))
        with open(os.path.join(sys.argv[1], os.path.basename(m)), "wb") as f:
            f.write(z.read(nombre))
