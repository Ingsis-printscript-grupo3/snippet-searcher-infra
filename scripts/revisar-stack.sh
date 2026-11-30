#!/bin/sh
# Corre en la VM: el CD lo manda por SSH despues de cada deploy. Muestra, por cada servicio del stack,
# lo que se ve con docker service inspect, pero sin ningun valor: sus replicas corriendo, el estado de
# su ultimo update, los Docker secrets que recibe y los nombres de sus variables de entorno. Sale en
# el resumen del job.
#
# Falla si:
# - alguna variable tiene nombre de secreto (termina en PASSWORD, SECRET o LICENSE_KEY): los secretos
#   van como Docker secrets, nunca en el environment (ADR-008);
# - algun servicio volvio a la version anterior (rollback) en un update que empezo despues de $1, un
#   timestamp Unix. docker stack deploy sale con 0 aunque haya habido rollback, igual que
#   docker service update (ADR-018), asi que hay que preguntarle a cada servicio.
#
# Avisa, sin fallar, si nginx no rechaza un Origin ajeno (ADR-004). El template se monta desde el
# clon de la VM y el deploy no lo actualiza: hace falta git pull en el clon y
# docker service update --force del proxy. No falla porque el CD corre antes de que alguien pueda
# hacer ese paso.
#
# Tambien se puede correr a mano en la VM: sh scripts/revisar-stack.sh [desde]

set -eu
stack=snippet-searcher
desde=${1:-0}
en_el_env=""
con_rollback=""

echo "### Lo que muestra docker service inspect despues del deploy"
echo
echo "| Servicio | Réplicas | Último update | Docker secrets (nombre en Swarm → archivo en el contenedor) | Variables de entorno (solo los nombres) |"
echo "|---|---|---|---|---|"
docker stack services "$stack" --format '{{.Name}} {{.Replicas}}' | sort | while read -r servicio replicas; do
    secrets=$(docker service inspect "$servicio" \
        --format '{{range .Spec.TaskTemplate.ContainerSpec.Secrets}}`{{.SecretName}}` → `{{.File.Name}}`<br>{{end}}')
    variables=$(docker service inspect "$servicio" \
        --format '{{range .Spec.TaskTemplate.ContainerSpec.Env}}{{println .}}{{end}}' | cut -d= -f1 | sort | tr '\n' ' ')
    # estado y comienzo (timestamp Unix) del ultimo update; vacio si nunca se actualizo
    update=$(docker service inspect "$servicio" \
        --format '{{with .UpdateStatus}}{{.State}} {{with .StartedAt}}{{.Unix}}{{else}}0{{end}}{{end}}')
    echo "| \`$servicio\` | $replicas | ${update%% *} | ${secrets:-ninguno} | ${variables:-ninguna} |"
done

# la tabla va por un pipe (otro proceso), asi que los controles se hacen en un segundo recorrido
for servicio in $(docker stack services "$stack" --format '{{.Name}}'); do
    for variable in $(docker service inspect "$servicio" \
        --format '{{range .Spec.TaskTemplate.ContainerSpec.Env}}{{println .}}{{end}}' | cut -d= -f1); do
        case "$variable" in
            *PASSWORD | *SECRET | *LICENSE_KEY) en_el_env="$en_el_env $servicio:$variable" ;;
        esac
    done
    update=$(docker service inspect "$servicio" \
        --format '{{with .UpdateStatus}}{{.State}} {{with .StartedAt}}{{.Unix}}{{else}}0{{end}}{{end}}')
    if [ -n "$update" ]; then
        estado=${update% *}
        empezo=${update#* }
        case "$estado" in
            rollback_* | paused) [ "$empezo" -lt "$desde" ] || con_rollback="$con_rollback $servicio:$estado" ;;
        esac
    fi
done

# El pedido sale de adentro del contenedor del proxy, contra 127.0.0.1:443. Desde la VM, localhost:443
# no contesta (en el primer deploy dio timeout): el puerto lo publica la red de Swarm. La imagen
# nginx:alpine trae curl. El 443 tiene un solo server, asi que contesta aunque no se use el dominio;
# -k porque el certificado es del dominio. Se espera 403: un Origin que no es el del ambiente
echo
proxy=$(docker ps -q -f "name=${stack}_proxy" | head -n 1)
if [ -z "$proxy" ]; then
    origen_ajeno="sin contenedor del proxy"
else
    origen_ajeno=$(docker exec "$proxy" curl -sk -o /dev/null -w '%{http_code}' --max-time 10 \
        -H 'Origin: https://sitio-ajeno.com' https://127.0.0.1/health || true)
fi
case "$origen_ajeno" in
    403)
        echo "nginx rechaza un \`Origin\` ajeno: 403."
        ;;
    200)
        echo "nginx contesto 200 a un \`Origin\` ajeno, y se esperaba 403."
        echo "::warning::nginx no rechaza un Origin ajeno. Falta git pull en el clon de la VM y docker service update --force ${stack}_proxy (ADR-004)" >&2
        ;;
    *)
        # otra respuesta o ninguna: el chequeo no pudo medir, no es que nginx deje pasar
        echo "No se pudo chequear si nginx rechaza un \`Origin\` ajeno (${origen_ajeno:-sin respuesta})."
        echo "::warning::No se pudo chequear el rechazo de Origin ajeno en nginx (${origen_ajeno:-sin respuesta})" >&2
        ;;
esac

fallo=0
if [ -n "$en_el_env" ]; then
    echo "::error::Hay secretos en el environment de los contenedores:$en_el_env" >&2
    fallo=1
fi
if [ -n "$con_rollback" ]; then
    echo "::error::Swarm volvio a la version anterior de:$con_rollback" >&2
    # por que: el error de las ultimas tareas que no llegaron a quedar corriendo
    for item in $con_rollback; do
        servicio=${item%%:*}
        echo "Ultimas tareas de $servicio:" >&2
        docker service ps "$servicio" --no-trunc --format "{{.CurrentState}} | {{.Error}}" | head -n 4 >&2
    done
    fallo=1
fi
exit "$fallo"
