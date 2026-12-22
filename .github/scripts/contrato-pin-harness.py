#!/usr/bin/env python3
"""INFRA-1883: contrato de la PR automática de pin del harness (`pin-harness-ref`).

Solo se ejecuta en PRs de esa rama (el workflow pone la condición). Comprueba sobre base...head:
- el diff toca exactamente este fichero y solo cambia 2 líneas quitadas y 2 añadidas;
- al parsear el YAML de base y de head, las únicas hojas distintas son las dos `ref`;
- las dos llevan el mismo SHA de 40 hex y `autoUpdate` sigue siendo `false`.
"""
import argparse
import re
import subprocess
import sys
from pathlib import Path

import yaml

FICHERO = "chart/orca-pods/values-test.yaml"
RUTA_MERCADO = ("harness", "managedSettings", "extraKnownMarketplaces", "charlies-harness")
REF = RUTA_MERCADO + ("source", "ref")
SETUP = ("harness", "setup", "ref")
AUTO = RUTA_MERCADO + ("autoUpdate",)
SHA = re.compile(r"^[0-9a-f]{40}$")


def git(repo, *args):
    return subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True, text=True).stdout


def hojas(doc, ruta=()):
    if isinstance(doc, dict):
        for k, v in doc.items():
            yield from hojas(v, ruta + (k,))
    elif isinstance(doc, list):
        for i, v in enumerate(doc):
            yield from hojas(v, ruta + (i,))
    else:
        yield ruta, doc


def comprobar(repo, base, head):
    merge = git(repo, "merge-base", base, head).strip()
    tocados = git(repo, "diff", "--name-only", merge, head).split()
    if tocados != [FICHERO]:
        raise ValueError(f"el diff debe tocar solo {FICHERO}; toca {tocados}")
    numstat = git(repo, "diff", "--numstat", merge, head, "--", FICHERO).strip()
    if numstat != f"2\t2\t{FICHERO}":
        raise ValueError(f"el diff debe ser 2 líneas quitadas y 2 añadidas; es {numstat!r}")
    viejo = yaml.safe_load(git(repo, "show", f"{merge}:{FICHERO}"))
    nuevo = yaml.safe_load(git(repo, "show", f"{head}:{FICHERO}"))
    hv, hn = dict(hojas(viejo)), dict(hojas(nuevo))
    distintas = {k for k in hv.keys() | hn.keys() if hv.get(k) != hn.get(k)}
    if distintas != {REF, SETUP}:
        raise ValueError(f"las únicas hojas que pueden cambiar son {REF} y {SETUP}; cambian {sorted(distintas)}")
    sha_mercado, sha_setup = hn.get(REF), hn.get(SETUP)
    if not (isinstance(sha_mercado, str) and SHA.fullmatch(sha_mercado)):
        raise ValueError(f"la ref del marketplace no es un SHA de 40 hex: {sha_mercado!r}")
    if sha_setup != sha_mercado:
        raise ValueError(f"las dos refs no llevan el mismo SHA: {sha_setup!r} != {sha_mercado!r}")
    if hn.get(AUTO) is not False:
        raise ValueError(f"autoUpdate debe seguir siendo false: {hn.get(AUTO)!r}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True)
    ap.add_argument("--head", required=True)
    ap.add_argument("--repo", default=".")
    args = ap.parse_args()
    try:
        comprobar(args.repo, args.base, args.head)
    except (ValueError, subprocess.CalledProcessError) as e:
        print(f"::error::contrato del pin del harness: {e}", file=sys.stderr)
        return 1
    print("ok: contrato del pin del harness (solo las dos refs al mismo SHA, autoUpdate false)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
