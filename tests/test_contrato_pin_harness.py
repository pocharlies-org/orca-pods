#!/usr/bin/env python3
"""INFRA-1883: pruebas del contrato de la PR automática de pin del harness en orca-pods."""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

RAIZ = Path(__file__).resolve().parent.parent
SCRIPT = RAIZ / ".github" / "scripts" / "contrato-pin-harness.py"
FICHERO = "chart/orca-pods/values-test.yaml"
VIEJO = "12e1065220c41f6b6a3226a1c768a44d6fbe1f18"
NUEVO = "ab" * 20
OTRO = "cd" * 20

BASE = f"""# values de prueba
harness:
  managedSettings:
    extraKnownMarketplaces:
      charlies-harness:
        source:
          source: github
          repo: pocharlies-org/charlies-harness
          ref: {VIEJO}
        autoUpdate: false
  setup:
    repoUrl: https://github.com/pocharlies-org/charlies-harness.git
    ref: {VIEJO}
    script: alta.sh
"""


class ContratoPinHarnessTest(unittest.TestCase):
    def _run(self, cambio, texto_base=BASE):
        with tempfile.TemporaryDirectory() as d:
            repo = Path(d)
            fichero = repo / FICHERO
            fichero.parent.mkdir(parents=True)
            fichero.write_text(texto_base)

            def git(*a):
                return subprocess.run(["git", "-C", str(repo), *a], check=True, capture_output=True, text=True).stdout

            git("init", "-q")
            git("add", "-A")
            git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base")
            base = git("rev-parse", "HEAD").strip()
            cambio(repo, fichero)
            git("add", "-A")
            git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "head")
            head = git("rev-parse", "HEAD").strip()
            return subprocess.run([sys.executable, str(SCRIPT), "--repo", str(repo), "--base", base, "--head", head],
                                  capture_output=True, text=True)

    def test_diff_bueno_pasa(self):
        def cambio(repo, fichero):
            fichero.write_text(BASE.replace(VIEJO, NUEVO))
        r = self._run(cambio)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("ok:", r.stdout)

    def test_comentario_cambiado_falla(self):
        def cambio(repo, fichero):
            fichero.write_text(BASE.replace(VIEJO, NUEVO) + "# comentario nuevo\n")
        r = self._run(cambio)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("2 líneas", r.stderr)

    def test_auto_update_true_falla(self):
        base_true = BASE.replace("autoUpdate: false", "autoUpdate: true")

        def cambio(repo, fichero):
            fichero.write_text(base_true.replace(VIEJO, NUEVO))
        r = self._run(cambio, texto_base=base_true)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("autoUpdate", r.stderr)

    def test_activar_auto_update_en_la_pr_falla(self):
        def cambio(repo, fichero):
            fichero.write_text(BASE.replace(VIEJO, NUEVO).replace("autoUpdate: false", "autoUpdate: true"))
        r = self._run(cambio)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("2 líneas", r.stderr)

    def test_shas_distintos_fallan(self):
        def cambio(repo, fichero):
            texto = BASE.replace(f"ref: {VIEJO}", f"ref: {NUEVO}", 1)
            fichero.write_text(texto.replace(f"ref: {VIEJO}", f"ref: {OTRO}", 1))
        r = self._run(cambio)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("mismo SHA", r.stderr)

    def test_otro_fichero_tocado_falla(self):
        def cambio(repo, fichero):
            fichero.write_text(BASE.replace(VIEJO, NUEVO))
            (repo / "chart/orca-pods/values.yaml").write_text("otro: cambio\n")
        r = self._run(cambio)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("solo", r.stderr)

    def test_otra_hoja_cambiada_falla(self):
        def cambio(repo, fichero):
            fichero.write_text(BASE.replace(VIEJO, NUEVO).replace("script: alta.sh", "script: otra.sh"))
        r = self._run(cambio)
        self.assertNotEqual(r.returncode, 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
