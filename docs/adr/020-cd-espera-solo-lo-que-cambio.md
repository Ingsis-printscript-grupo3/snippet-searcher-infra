# ADR-020: El CD de infra espera solo a los servicios que cambiaron

- **Estado**: aceptada (2026-11-30), al mergear este ADR.
- **Implementación**: hecha en `.github/workflows/cd.yml` y `scripts/esperar-updates.sh`. **Probada en un Swarm de prueba** (ver "Verificación"). **Falta verificarla en dev**: el primer deploy después del merge.
- **Resuelve**: el costo que ADR-019 había aceptado: "cada deploy de infra tarda unos 10 minutos, aunque no cambie nada".
- **Respeta**: ADR-017 (el `monitor: 150s` y el rollback no se tocan), ADR-018 (el CD de cada servicio sigue igual) y ADR-008 (el control de rollbacks de `revisar-stack.sh` sigue igual).

## Contexto

**Un ejemplo.** El PR #25 solo agregó un script y docs, sin tocar `stack/`. Su CD a dev tardó 9 min 28 s, y casi todo fue el paso "Deploy stack" (13:59:10 → 14:08:20 UTC, run 46433942199). En el log, cada servicio dice "1 out of 1 tasks" en el primer segundo, y después:

```
13:59:22  verify: Waiting 150 seconds to verify that tasks are stable...   (printscript-service)
14:01:52  verify: Service wx0vimks… converged
14:01:57  verify: Waiting 150 seconds ...                                   (permission-service)
14:04:28  verify: Waiting 30 seconds ...                                    (ui)
...
14:08:20  verify: Service oyhuyxx… converged                                (la última base)
```

Sumando las esperas: 150 + 5 + 150 + 30 + 5 + 5 + 150 + 30 + 5 + 5 = **535 s**. Entre 13:59:22 y 14:08:20 hay 538 s.

**¿Reiniciaba los servicios? No.** Se miró de tres formas:

- **En la VM de dev**, después de ese deploy: los servicios tienen `UpdatedAt` 13:59 (el deploy les mandó la definición), pero las tareas que corren son de antes. snippet-service es de las 13:08 UTC; permission-service y printscript-service, de las 07:30; la UI, de las 07:21; el proxy, de las 07:50.
- **En el resumen del job**, la columna "Último update" está vacía en los 10 servicios. Si Swarm hubiera hecho un rolling update, diría `completed`.
- **En el log**, "1 out of 1 tasks" aparece enseguida. Un reemplazo de verdad tarda lo que el healthcheck (hasta 120 s).

Tampoco los secrets cambian de un deploy a otro: el nombre lleva un hash del contenido (ADR-008) y fue el mismo que en el deploy anterior.

**Entonces, ¿en qué se iban los 9 minutos?** En la CLI de Docker, no en Swarm. Con `detach: false`, `docker stack deploy` espera a cada servicio, uno detrás del otro. Para cada uno, una vez que sus tareas están corriendo, espera además su `monitor`, aunque Swarm no haya cambiado nada. El código es así, en dos repos:

- **docker/cli** (`cli/command/service/progress/progress.go`, `ServiceProgress`): cuando las tareas convergen, espera `monitor` (5 s si el servicio no define uno) antes de imprimir "Service … converged". Solo corta antes si el estado del update es `completed`.
- **moby/swarmkit**:
  - `manager/controlapi/service.go`, `UpdateService`: cada vez que se actualiza la definición de un servicio, el estado del update vuelve a vacío (`service.UpdateStatus = nil`).
  - `manager/orchestrator/update/updater.go`, `Run`: si ninguna tarea cambió, sale sin empezar un update. El estado queda vacío, nunca llega a `completed`, y la CLI espera el `monitor` entero.

Eso da 150 s por cada servicio propio (snippet, permission y printscript), 30 s por el proxy y la UI y 5 s por cada uno de los otros cinco. Que se esperan uno detrás del otro se ve en el log: cada "Waiting" empieza cuando termina el anterior.

**Lo que no se puede romper:** que un deploy que termina en rollback quede en rojo. `revisar-stack.sh` lo detecta mirando el estado del update de cada servicio, así que tiene que correr cuando los updates ya terminaron.

## Opciones

Los tiempos con cambios son estimados: lo que tarda en arrancar el servicio (hasta 120 s) más su `monitor`.

| | Qué es | Deploy sin cambios | Deploy que cambia snippet-service | ¿Un rollback queda en rojo? |
|---|---|---|---|---|
| A. `detach: false` (lo de antes) | La CLI espera a cada servicio, uno detrás del otro | ~9 min (medido) | ~9 a 11 min | Sí |
| B. `detach: true` y nada más | La CLI manda los cambios y vuelve | Segundos | Segundos | **No**: `revisar-stack.sh` corre con el update en curso |
| C. Bajar el `monitor` | Por ejemplo, a 30 s | ~3 min | ~3 a 5 min | Depende de algo que no se probó (ver abajo) |
| D. `detach: true` y esperar solo a lo que cambió | Una foto de cada servicio antes del deploy. Después se espera, todos a la vez, a los que cambiaron | Segundos | ~3 a 5 min (lo que tarda ese update) | Sí |

## Decisión

**Opción D.** El CD queda así:

1. **Foto de los servicios antes del deploy.** `esperar-updates.sh antes` imprime, por cada servicio, un hash de su plantilla de tareas (imagen, variables, secrets, recursos) y de sus puertos. Es lo que Swarm compara para decidir si recrea una tarea.
2. **Deploy stack**, con `detach: true`.
3. **Esperar a los servicios que cambiaron.** `esperar-updates.sh despues <la foto>` vuelve a calcular cada hash:
   - **Mismo hash:** Swarm no le toca las tareas, y no se espera.
   - **Otro hash, o un servicio nuevo:** se espera hasta que su update termine: `completed`, o `rollback_completed` / `paused` si salió mal. A todos a la vez, cada 5 s.
   - **Si a los 30 s el estado sigue vacío y el servicio tiene todas sus réplicas,** se da por terminado: el hash cambió pero no había tareas que recrear (ver "Consecuencias").
   - **Si a los 15 minutos alguno no terminó**, el paso falla y dice cuál.
4. **Revisar el stack en la VM** (`revisar-stack.sh`), sin cambios. Si hubo rollback, ahora ya terminó, y el job queda en rojo como antes.

La llave SSH se escribe una sola vez, en un paso "Preparar SSH", y la usan los tres pasos que entran a la VM fuera de la action.

## Por qué

- **Un merge de solo docs pasa de ~9 minutos a segundos**, y antes tampoco reiniciaba nada: solo esperaba.
- **Cuando un servicio cambia, se espera lo mismo que antes para ese servicio**, y nada más. Si cambian varios, se esperan en paralelo y no en fila.
- **El rollback sigue quedando en rojo**: el estado final del update lo da Swarm, y lo sigue mirando `revisar-stack.sh`.
- **No toca el stack ni el `monitor`.** La regla de ADR-017 (`monitor` mayor que el `start-period`) sigue igual.

## Por qué no las otras

- **A. Dejar `detach: false`.** Es lo de antes: 9 minutos por cada merge, también los de solo docs. Si coincide con el CD de un servicio, son más: una tarea nueva dentro de la ventana del `monitor` reinicia la espera (11 min medidos en ADR-019).
- **B. `detach: true` sin esperar.** Es rápido, pero `revisar-stack.sh` correría con el update todavía en `updating`. Un deploy que después vuelve a la versión anterior quedaría en verde. Es justo lo que ADR-008 y ADR-018 cerraron.
- **C. Bajar el `monitor`.** Sigue esperando a todos, uno detrás del otro: baja de 9 minutos a unos 3, pero no a segundos. Además, ADR-017 lo puso en 150 s para que el rollback funcione mientras el contenedor arranca (`start-period` de 120 s). Puede que no haga falta: si Swarm recién da la tarea por corriendo cuando el healthcheck da `healthy`, alcanzaría con un `monitor` corto. **No está probado**, y cambia cuándo se dispara un rollback. Queda como pendiente aparte.
- **Comparar `Spec` con `PreviousSpec`, sin foto.** Sería un paso menos. Pero en la VM de dev las dos difieren en todos los servicios aunque no cambie nada: `PreviousSpec` no trae `StopGracePeriod` ni `DNSConfig`. Se esperaría siempre.
- **Esperar a todos, a la vez, un tiempo fijo.** Por ejemplo, "si en 30 s no empezó un update, no cambió". Depende de que Swarm empiece el update a tiempo. Con la foto, el caso normal (no cambió) no depende de tiempos. Los 30 s quedan solo como red para un caso raro.
- **No deployar si el commit no toca `stack/`** (filtro `paths` en el workflow). El deploy de infra también hace otras cosas aunque no cambie el stack: baja una imagen nueva de un tag que se movió, crea un secret nuevo si cambió su valor en GitHub (ADR-008) y arregla un servicio cuyo CD falló (ADR-018). Con el filtro, esas cosas dejarían de pasar con un merge de infra.

## Consecuencias

**Costos aceptados**

- **Un script más**, `esperar-updates.sh`, y dos pasos más en el CD (la foto y la espera). Hay que entenderlo para explicar por qué el CD tarda lo que tarda.
- **Un falso "cambió" cuesta 30 s.** Si el JSON de un servicio cambia sin cambiar lo que Swarm compara, el script espera la gracia de 30 s y sigue. Puede pasar si el último que tocó el servicio fue su propio CD con `docker service update`: en la VM se vio que dos updates hechos de formas distintas guardan la misma definición con distinto JSON (`StopGracePeriod`, `DNSConfig`). En el Swarm de prueba, después de un `service update` con la misma imagen, el hash no cambió (caso 6 de la tabla).
- **Un servicio nuevo también espera 30 s.** Un servicio que no existía no tiene update (lo crea Swarm), así que se espera la gracia y que tenga sus réplicas. Pasa en una VM nueva o al agregar un servicio al stack.
- **El job ya no muestra el progreso de cada tarea**, como mostraba la CLI. Muestra qué servicios cambiaron y en qué estado terminó cada uno, y cuánto tardó.
- **Si un update queda colgado más de 15 minutos**, el paso falla aunque Swarm siga intentando. Con `failure_action: rollback`, un update que no levanta termina en rollback mucho antes.

**Pendiente**

- **Verificar en dev** con el primer deploy después del merge (ver "Verificación").
- **Probar si el `monitor` de 150 s hace falta** (opción C). Ese ensayo sería: una imagen con HEALTHCHECK que tarde en dar `healthy`, un `monitor` corto, y ver si Swarm igual vuelve a la versión anterior cuando la imagen nunca levanta. Si funciona, los updates reales también serían más cortos. Cambia ADR-017, así que va aparte.

## Verificación

**Swarm de prueba (2026-11-30).** Un contenedor `docker:29-dind` (la VM de dev tiene Docker 29.1.3). Un servicio `app` con healthcheck, `start-first`, `failure_action: rollback` y `monitor: 20s`, y otro `db` con `stop-first`. Cada paso: foto, `docker stack deploy --detach=true --resolve-image always --with-registry-auth` (lo que corre la action) y `esperar-updates.sh despues`.

| Paso | Cambiaron | Espera | Tareas de `app` | Estado de `app` |
|---|---|---|---|---|
| 1. Primer deploy (el stack no existía) | `app`, `db` | 33 s | 1 | (sin update) |
| 2. Sin cambios | ninguno | **2 s** | 1 | (sin update) |
| 3. Otra vez sin cambios | ninguno | 3 s | 1 | (sin update) |
| 4. Cambia una variable de `app` | `app` | 28 s | 2 | `completed` |
| 5. Imagen rota: el healthcheck falla | `app` | 28 s | 4 | `rollback_completed` |
| 6. `service update` con la misma imagen (como el CD de un servicio), y después `stack deploy` sin cambios | ninguno | 2 s | 4 (no reinició) | (sin update) |
| 7. Servicio nuevo en otro archivo | `nuevo` | 33 s | 4 | (sin update) |
| 8. Sin cambios, con el servicio nuevo | ninguno | 3 s | 4 | (sin update) |

- **Rollback en rojo:** después de otro deploy roto, `revisar-stack.sh` salió con 1 y mostró `Swarm volvio a la version anterior de: snippet-searcher_app:rollback_completed`.
- **Límite de tiempo:** con `LIMITE=8` y un cambio real, el script salió con 1 y nombró el servicio.
- **Comparación:** en el mismo Swarm, un deploy sin cambios con `--detach=false` tardó 34 s, sin reiniciar nada: 20 s del `monitor` de `app` más 5 s por cada uno de los otros dos.
- **Cómo llegan los argumentos:** el paso del CD pasa la foto como un solo texto, y el shell de la VM lo separa en un argumento por servicio. En la prueba se hizo igual, con `sh -c "… despues $antes"`. Por SSH no se probó: se ve en el primer deploy.

**En dev, pendiente.** El primer merge después de este ADR tiene que mostrar:

- En "Esperar a los servicios que cambiaron", la lista de los que cambiaron y lo que tardó cada uno.
- Si el merge no toca el stack, el paso "Deploy stack" y la espera en segundos, y las tareas de antes todavía corriendo:

```
for s in snippet-service permission-service printscript-service ui proxy; do echo "$s: $(docker inspect --format '{{.CreatedAt}}' $(docker service ps -q --filter desired-state=running snippet-searcher_$s))"; done
```

## Para la defensa

- **"¿Por qué el deploy de infra tardaba 9 minutos si no cambiaba nada?"** No reiniciaba nada: las tareas que corrían en dev eran de horas antes del deploy. Era la CLI de Docker: con `--detach=false` espera el `monitor` de cada servicio, uno detrás del otro, aunque Swarm no tenga nada que hacer. Son 150 s por cada uno de los tres servicios propios, 30 s por el proxy y la UI, y 5 s por el resto: 535 s, lo mismo que mide el log.
- **"¿Y ahora cómo saben si el deploy salió bien?"** Antes del deploy se saca una foto de cada servicio. Después se espera solo a los que cambiaron, hasta que Swarm diga `completed` o `rollback_completed`. Recién ahí corre `revisar-stack.sh`, que falla si hubo rollback.
- **"¿Por qué no bajaron el `monitor`?"** Porque igual espera a todos en fila: 9 minutos pasarían a 3, no a segundos. Y el `monitor` es parte de cómo funciona el rollback (ADR-017). Si se puede bajar o no está pendiente de probar.
- **"¿Por qué no saltean el deploy si no cambió `stack/`?"** Porque el deploy de infra también baja imágenes nuevas, crea los secrets que cambiaron en GitHub y arregla un servicio cuyo CD falló. Ahora corre siempre y, si no hay nada que hacer, tarda segundos.
- **"¿Cómo lo probaron?"** En un Swarm de prueba: sin cambios, 2 s y ninguna tarea nueva; con un cambio, espera hasta `completed`; con una imagen rota, espera el rollback y el job queda en rojo. En dev se confirma con el primer deploy.
