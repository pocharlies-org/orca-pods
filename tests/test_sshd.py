#!/usr/bin/env python3
"""INFRA-2028: lo que arranque.py le escribe a sshd. Con sshd y ssh-keygen en la máquina, además lo lee sshd -T."""
import importlib.util
import pathlib
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

GUION = pathlib.Path(__file__).resolve().parent.parent / "chart/orca-pods/files/sshd/arranque.py"
spec = importlib.util.spec_from_file_location("arranque", GUION)
arranque = importlib.util.module_from_spec(spec)
spec.loader.exec_module(arranque)

ENTORNO = {"PATH": "/opt/a:/usr/bin", "RARO": 'con "comillas" \\ y $x', "HOME": "/x", "MULTI": "a\nPermitRootLogin yes",
           "MAL-NOMBRE": "x"}


class ArranqueTest(unittest.TestCase):
    def test_entorno_para_ssh_y_para_la_shell_de_login(self):
        config, shell = arranque.generar(ENTORNO, 2222)
        self.assertEqual([x for x in config.splitlines() if x.startswith("SetEnv ")],
                         ['SetEnv PATH="/opt/a:/usr/bin" RARO="con \\"comillas\\" \\\\ y $x"'])
        self.assertNotIn("PermitRootLogin yes", config + shell)
        salida = subprocess.run(["sh", "-c", shell + 'printf %s "$RARO"'], capture_output=True, text=True, check=True)
        self.assertEqual(salida.stdout, ENTORNO["RARO"])

    @unittest.skipUnless(shutil.which("sshd", path="/usr/sbin") and shutil.which("ssh-keygen"), "sin sshd")
    def test_sshd_acepta_la_configuracion(self):
        with tempfile.TemporaryDirectory() as tmp:
            run = pathlib.Path(tmp)
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(run / "ssh_host_ed25519_key")], check=True)
            (run / "sshd_config").write_text(arranque.generar(ENTORNO, 2222, run)[0])
            r = subprocess.run(["/usr/sbin/sshd", "-T", "-f", str(run / "sshd_config")], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("passwordauthentication no", r.stdout)

    def test_al_arrancar_suelta_el_lock_del_orca_anterior(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = pathlib.Path(tmp)
            (base / ".orca").mkdir()
            (base / "clave").write_text("x")
            lock = base / ".orca/orcad.lock"
            lock.write_text("{}")
            with mock.patch.object(arranque, "RUN", base), mock.patch.object(arranque, "CLAVE", base / "clave"), \
                    mock.patch.dict("os.environ", {"HOME": tmp}), mock.patch("os.execv") as execv:
                arranque.main(2222)
                self.assertFalse(lock.exists())
                arranque.main(2222)  # sin lock también arranca
            self.assertEqual(execv.call_count, 2)


if __name__ == "__main__":
    unittest.main()
