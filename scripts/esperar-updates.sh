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
#       Con lo que imprimio "antes". Un servicio con el mismo hash no cambio: Swarm no le toca las
#       tareas y no hay nada que esperar. Uno con otro hash, o nuevo, se espera hasta que su update
#       termine: completed, o rollback_completed / paused si salio mal (eso lo marca despues
#       revisar-stack.sh, no este script).
#
# Por que no alcanza con docker stack deploy --detach=false: la CLI espera el monitor de cada servicio
# (150 s en los servicios propios), uno detras del otro, aunque el servicio no haya cambiado.
#
# Sale con 1 si algun servicio no termino en $LIMITE segundos (900 por default).

set -eu
stack=snippet-searcher
# si el hash cambio pero a los $GRACIA segundos Swarm todavia no empezo ningun update, y el servicio
# tiene todas sus replicas, es que no habia tareas que recrear. Pasa, por ejemplo, despues del CD de
# un servicio: docker service update guarda la misma plantilla con otro JSON (StopGracePeriod,
# DNSConfig) y el hash difiere sin que cambie nada
gracia=${GRACIA:-30}
limite=${LIMITE:-900}

servicios() {
    # en una VM nueva el stack todavia no existe: no hay servicios
    docker stack services "$stack" --format '{{.Name}}' 2>/dev/null || true
}

hash_de() {
    docker service inspect "$1" --format '{{json .Spec.TaskTemplate}} {{json .Spec.EndpointSpec}}' \
        | sha256sum | cut -c1-12
}

# "si" cuando las replicas corriendo son las que pide el servicio
replicas_completas() {
    replicas=$(docker stack services "$stack" --format '{{.Name}} {{.Replicas}}' | awk -v s="$1" '$1 == s { print $2 }')
    [ -n "$replicas" ] && [ "${replicas%%/*}" = "${replicas#*/}" ] && echo si || echo no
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
                # todavia sin update: o no empezo, o no habia tareas que recrear (ver $gracia)
                if [ "$paso" -ge "$gracia" ] && [ "$(replicas_completas "$servicio")" = si ]; then
                    echo "$servicio: sin update de Swarm, con todas sus replicas (${paso} s)"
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
