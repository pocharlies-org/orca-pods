#!/usr/bin/env bash
# Credential helper de git de los pods (workspaces y alta del harness del daemon): el token se lee del
# fichero del Secret montado en cada uso (un Secret que se renueva vale sin reiniciar) y nunca va en la
# URL, en .git/config ni en argv. Con credential.useHttpPath git pasa la ruta: el repo de git.write
# (GIT_WRITE_REPO) usa su token de escritura y cualquier otro, el de lectura.
# INFRA-1868: solo contesta a https://github.com; otro servidor (o http) no recibe token.
protocol="" host="" path=""
while IFS= read -r l && [ -n "$l" ]; do
  case "$l" in
    protocol=*) protocol="${l#protocol=}" ;;
    host=*) host="${l#host=}" ;;
    path=*) path="${l#path=}" ;;
  esac
done
[ "$protocol" = https ] && [ "$host" = github.com ] || exit 0
t="$GIT_TOKEN_FILE"
[ -n "${GIT_WRITE_REPO:-}" ] && [ "${path%.git}" = "$GIT_WRITE_REPO" ] && t="$GIT_WRITE_TOKEN_FILE"
echo username=x-access-token
printf 'password=%s\n' "$(cat "$t")"
