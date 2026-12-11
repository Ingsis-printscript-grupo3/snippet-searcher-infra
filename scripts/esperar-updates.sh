#!/bin/sh
# Corre en la VM: el CD lo manda por SSH antes y despues de docker stack deploy (ADR-020).
# Espera solo a los servicios que el deploy cambio, y a todos juntos.
#
# "antes" imprime una linea servicio=hash por servicio.
# "despues", con esos hashes, espera a los que cambiaron y al final mira unos segundos que el
# stack siga quieto. Sale con 1 si alguno no termina a tiempo.
#
# GRACIA, LIMITE y QUIETO son para probar a mano: el CD no los pasa

set -eu
stack=snippet-searcher
# un servicio nuevo no tiene update: lo crea Swarm y su estado queda vacio. Se da por listo cuando
# pasaron $GRACIA segundos y tiene todas sus replicas
gracia=${GRACIA:-30}
limite=${LIMITE:-900}
quieto=${QUIETO:-30}

servicios() {
    # en una VM nueva el stack todavia no existe: docker avisa por stderr y sale con 0, sin servicios
    docker stack services "$stack" --format '{{.Name}}'
}

hash_de() {
    docker service inspect "$1" --format '{{json .Spec.TaskTemplate}} {{json .Spec.EndpointSpec}}' \
        | sha256sum | cut -c1-12
}

# los servicios que no tienen corriendo las replicas que piden: menos (caido) o mas (un reemplazo a
# mitad de camino). Primero en una variable: si docker falla, set -e corta aca y no se lee como "todo bien"
incompletos() {
    replicas=$(docker stack services "$stack" --format '{{.Name}} {{.Replicas}}')
    printf '%s\n' "$replicas" | awk 'NF { split($2, r, "/"); if (r[1] != r[2]) printf " %s(%s)", $1, $2 }'
}

# las tareas que deberian estar corriendo, una por linea: si una se cae y Swarm la reemplaza, cambia
tareas() {
    lista=$(docker stack ps "$stack" --filter desired-state=running --format '{{.Name}} {{.ID}}')
    printf '%s\n' "$lista" | sort
}

case "${1:-}" in
    antes)
        for servicio in $(servicios); do
            echo "$servicio=$(hash_de "$servicio")"
        done
        exit 0
        ;;
    despues)
        shift
        ;;
    *)
        echo "uso: $0 antes | despues servicio=hash ..." >&2
        exit 2
        ;;
esac

# 1. los que cambiaron
inicio=$(date +%s)
# en una variable: si docker falla, set -e corta aca. Despues del deploy el stack tiene que existir
todos=$(servicios)
if [ -z "$todos" ]; then
    echo "::error::No se pudieron leer los servicios del stack $stack despues del deploy" >&2
    exit 1
fi
pendientes=""
for servicio in $todos; do
    case " $* " in
        *" $servicio=$(hash_de "$servicio") "*) ;;
        *) pendientes="$pendientes $servicio" ;;
    esac
done
echo "Cambiaron en este deploy:${pendientes:- ninguno}"

while [ -n "$pendientes" ]; do
    paso=$(( $(date +%s) - inicio ))
    quedan=""
    for servicio in $pendientes; do
        estado=$(docker service inspect "$servicio" --format '{{with .UpdateStatus}}{{.State}}{{end}}')
        case "$estado" in
            completed | rollback_completed | paused | rollback_paused)
                echo "$servicio: $estado (${paso} s)"
                ;;
            "")
                # servicio nuevo (ver $gracia), o un update que Swarm todavia no empezo
                if [ "$paso" -ge "$gracia" ] && [ -z "$(incompletos | grep -F " $servicio(" || true)" ]; then
                    echo "$servicio: sin update, con todas sus replicas (${paso} s)"
                else
                    quedan="$quedan $servicio"
                fi
                ;;
            *)
                # updating o rollback_started
                quedan="$quedan $servicio"
                ;;
        esac
    done
    pendientes=$quedan
    [ -n "$pendientes" ] || break
    if [ "$paso" -ge "$limite" ]; then
        echo "::error::Despues de $limite s siguen sin terminar:$pendientes" >&2
        exit 1
    fi
    sleep 5
done

# 2. todo el stack entero y quieto
echo "Mirando $quieto s que todo el stack siga entero..."
tareas_antes=$(tareas)
sleep "$quieto"
tareas_despues=$(tareas)
faltan=$(incompletos)
if [ -n "$faltan" ]; then
    echo "::error::Servicios con otra cantidad de replicas corriendo que la que piden (caidos, o en medio de otro deploy):$faltan" >&2
    exit 1
fi
if [ "$tareas_antes" != "$tareas_despues" ]; then
    # las tareas que aparecieron o dejaron de correr, con el nombre del servicio (sin el .1 de la replica)
    distintas=$( { printf '%s\n' "$tareas_despues" | grep -vxF "$tareas_antes" || true
                   printf '%s\n' "$tareas_antes" | grep -vxF "$tareas_despues" || true; } \
        | cut -d' ' -f1 | sed 's/\.[0-9]*$//' | sort -u | tr '\n' ' ')
    echo "::error::Cambiaron tareas en los ultimos $quieto s (se reinician, o hubo otro deploy al mismo tiempo): $distintas" >&2
    exit 1
fi
echo "Todo el stack con sus replicas, sin reinicios en $quieto s"
