#!/usr/bin/env python3
"""INFRA-2028: deja en /run/sesiones la clave de host, sshd_config y el entorno del contenedor, y se vuelve sshd.

Una sesión que entra por ssh no hereda el entorno del contenedor (PATH, LiteLLM, KUBECONFIG, lo de extraEnv): `SetEnv`
se lo da a `ssh host orden` y entorno.sh, a las shells de login, a las que /etc/profile rehace el PATH."""
from __future__ import annotations

import os
import pathlib
import re
import shlex
import shutil
import sys

RUN = pathlib.Path("/run/sesiones")
CLAVE = pathlib.Path("/etc/sesiones/clave-de-host/ssh_host_ed25519_key")
# Los pone sshd o la propia shell en cada sesión.
PROPIAS = {"HOME", "HOSTNAME", "TERM", "SHLVL", "PWD", "OLDPWD", "_"}

CONFIG = """Port {puerto}
HostKey {run}/ssh_host_ed25519_key
PidFile none
UsePAM no
# authorized_keys viene de un ConfigMap de solo lectura, con los permisos que pone el kubelet.
StrictModes no
AuthorizedKeysFile /opt/orca-pods/sshd/authorized_keys
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
AllowUsers orca
AllowAgentForwarding no
# Los reenvíos de puertos de Orca; sin GatewayPorts, uno remoto solo escucha en el loopback del pod.
AllowTcpForwarding yes
X11Forwarding no
PermitTunnel no
GatewayPorts no
# Un cliente Orca abre un canal por terminal sobre la misma conexión.
MaxSessions 100
ClientAliveInterval 30
ClientAliveCountMax 6
LogLevel VERBOSE
Subsystem sftp internal-sftp
SetEnv {entorno}
"""


def generar(entorno: dict[str, str], puerto: int, run: pathlib.Path = RUN) -> tuple[str, str]:
    """(sshd_config, entorno.sh). Un valor con salto de línea no cabe en sshd_config y se queda fuera de los dos."""
    pares = [(k, v) for k, v in sorted(entorno.items())
             if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", k) and k not in PROPIAS and not set(v) & {"\n", "\r", "\0"}]
    citado = " ".join('%s="%s"' % (k, v.replace("\\", "\\\\").replace('"', '\\"')) for k, v in pares)
    shell = "".join(f"export {k}={shlex.quote(v)}\n" for k, v in pares)
    return CONFIG.format(puerto=puerto, run=run, entorno=citado), shell


def main(puerto: int) -> None:
    antes = os.umask(0o077)
    config, shell = generar(dict(os.environ), puerto)
    # El volumen del Secret es root:fsGroup; sshd quiere su clave privada solo suya.
    shutil.copyfile(CLAVE, RUN / "ssh_host_ed25519_key")
    (RUN / "sshd_config").write_text(config)
    (RUN / "entorno.sh").write_text(shell)
    os.umask(antes)  # las sesiones heredan el de sshd
    # Aquí no queda vivo ningún servidor de Orca del contenedor anterior, pero su lock sigue en el home: con el mismo boot del
    # nodo y otro namespace de PID, Orca no puede probarlo y se niega a arrancar otro («launch check F:REFUSED»).
    (pathlib.Path.home() / ".orca/orcad.lock").unlink(missing_ok=True)
    os.execv("/usr/sbin/sshd", ["/usr/sbin/sshd", "-D", "-e", "-f", str(RUN / "sshd_config")])


if __name__ == "__main__":
    main(int(sys.argv[1]))
