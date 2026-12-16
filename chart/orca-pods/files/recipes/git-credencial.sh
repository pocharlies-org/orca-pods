#!/usr/bin/env bash
# Credential helper de git de los pods (workspaces y alta del harness del daemon): el token se lee del
# fichero del Secret montado en cada uso (un Secret que se renueva vale sin reiniciar) y nunca va en la
# URL, en .git/config ni en argv. Con credential.useHttpPath git pasa la ruta: el repo de git.write
# (GIT_WRITE_REPO) usa su token de escritura y cualquier otro, el de lectura.
t="$GIT_TOKEN_FILE"
while IFS= read -r l && [ -n "$l" ]; do
  [ -n "${GIT_WRITE_REPO:-}" ] && [ "${l%.git}" = "path=$GIT_WRITE_REPO" ] && t="$GIT_WRITE_TOKEN_FILE"
done
echo username=x-access-token
printf 'password=%s\n' "$(cat "$t")"
