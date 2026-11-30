#!/bin/sh
# Corre en la VM: el CD lo manda por SSH dos veces, antes y despues de docker stack deploy (ADR-020).
# Espera solo a los servicios que este deploy cambio, y a todos juntos, no uno detras del otro.
#
#   sh esperar-updates.sh antes
#       Imprime una linea "servicio=hash" por servicio del stack. El hash es de la plantilla de sus
#       tareas (imagen, variables, secrets, recursos...) y de sus puertos: lo que Swarm compara para
#       decidir si recrea una tarea.
#
#   sh esperar-updates.sh despues servicio=hash servicio=hash ...
#       Con lo que imprimio "antes":
#       1. Un servicio con el mismo hash no cambio: Swarm no le toca las tareas y no hay nada que
#          esperar. Uno con otro hash, o nuevo, se espera hasta que su update termine: completed, o
#          rollback_completed / paused si salio mal (eso lo marca despues revisar-stack.sh).
#       2. Al final, mira $QUIETO segundos que todo el stack tenga sus replicas y que ninguna tarea
#          cambie. Falla si un servicio esta caido o se esta reiniciando, aunque este deploy no lo
#          haya tocado.
#
# Por que no alcanza con docker stack deploy --detach=false: la CLI espera el monitor de cada servicio
# (150 s en los servicios propios), uno detras del otro, aunque el servicio no haya cambiado.
#
# Sale con 1 si algun servicio no termino en $LIMITE segundos, o si el stack no quedo entero y quieto.
# GRACIA, LIMITE y QUIETO son para probar a mano: el CD no los pasa (las variables no viajan por ssh).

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

# los servicios que no tienen corriendo todas las replicas que piden
incompletos() {
    docker stack services "$stack" --format '{{.Name}} {{.Replicas}}' \
        | awk '{ split($2, r, "/"); if (r[1] != r[2]) printf " %s(%s)", $1, $2 }'
}

# las tareas que deberian estar corriendo, una por linea: si una se cae y Swarm la reemplaza, cambia
tareas() {
    docker stack ps "$stack" --filter desired-state=running --format '{{.Name}} {{.ID}}' | sort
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
pendientes=""
for servicio in $(servicios); do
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
    echo "::error::Servicios sin todas sus replicas:$faltan" >&2
    exit 1
fi
if [ "$tareas_antes" != "$tareas_despues" ]; then
    # las tareas nuevas, con el nombre del servicio (sin el .1 de la replica)
    nuevas=$(printf '%s\n' "$tareas_despues" | grep -vxF "$tareas_antes" | cut -d' ' -f1 | sed 's/\.[0-9]*$//' | sort -u | tr '\n' ' ')
    echo "::error::Se reemplazaron tareas en los ultimos $quieto s (se reinician, o hubo otro deploy al mismo tiempo): $nuevas" >&2
    exit 1
fi
echo "Todo el stack con sus replicas, sin reinicios en $quieto s"
