"""estado.py sin S3: qué entra en el tar, la lista de bases y que abrir() no deja salir del home."""
import io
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
