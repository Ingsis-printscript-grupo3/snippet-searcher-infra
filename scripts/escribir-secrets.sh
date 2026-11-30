#!/usr/bin/env bash
# Escribe los secretos de la aplicacion en secrets/, para que docker stack deploy los cree como
# Docker secrets (ADR-008). Los valores entran por variables de entorno, solo en el paso que corre
# este script: el CD se las pasa desde los secrets del environment de GitHub.
#
# Imprime un hash corto de cada archivo, como NOMBRE_HASH=valor. El stack lo pone en el nombre del
# secret: Swarm no deja editar un secret, asi que si cambia un valor cambia el nombre, se crea uno
# nuevo y Swarm reinicia solo a los servicios que lo usan. Si no cambia, el deploy no toca nada.
#
# El CD guarda esa salida como outputs del paso. Para deployar a mano desde la VM, ver el README.

set -euo pipefail
cd "$(dirname "$0")/.."

faltan=""
for variable in SNIPPET_DB_PASSWORD PERMISSION_DB_PASSWORD AUTH0_M2M_CLIENT_SECRET NEW_RELIC_LICENSE_KEY; do
    [ -n "${!variable:-}" ] || faltan="$faltan $variable"
done
if [ -n "$faltan" ]; then
    echo "::error::Faltan secretos:$faltan" >&2
    exit 1
fi

# solo el usuario que corre el script puede leerlos
umask 077
rm -rf secrets
mkdir secrets

# printf y no echo: sin salto de linea al final, que pasaria a ser parte de la contraseña
printf '%s' "$SNIPPET_DB_PASSWORD" > secrets/snippet_db_password
printf '%s' "$PERMISSION_DB_PASSWORD" > secrets/permission_db_password
printf '%s' "$AUTH0_M2M_CLIENT_SECRET" > secrets/auth0_m2m_client_secret
# la config de New Relic del repo con la license key adentro. Solo se reemplaza esa variable: las
# comillas simples son a proposito, envsubst recibe el nombre de la variable y no su valor
# shellcheck disable=SC2016
envsubst '$NEW_RELIC_LICENSE_KEY' < newrelic/newrelic.yml > secrets/newrelic.yml

# 12 caracteres alcanzan para que dos valores distintos no den el mismo nombre
hash_de() { sha256sum "secrets/$1" | cut -c1-12; }
echo "SNIPPET_DB_PASSWORD_HASH=$(hash_de snippet_db_password)"
echo "PERMISSION_DB_PASSWORD_HASH=$(hash_de permission_db_password)"
echo "AUTH0_M2M_CLIENT_SECRET_HASH=$(hash_de auth0_m2m_client_secret)"
echo "NEWRELIC_CONFIG_HASH=$(hash_de newrelic.yml)"
