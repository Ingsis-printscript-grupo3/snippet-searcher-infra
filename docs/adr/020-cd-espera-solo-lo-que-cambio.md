# ADR-020: El CD de infra espera solo a los servicios que cambiaron

- **Estado**: aceptada (2026-11-30), al mergear este ADR.
- **Implementación**: hecha en `.github/workflows/cd.yml` y `scripts/esperar-updates.sh`. **Probada en un Swarm de prueba** y **verificada en dev** el 2026-11-30 con un deploy que no cambió nada: 55 s en vez de 9 min 28 s, sin reiniciar ningún servicio (ver "Verificación"). **En prod desde el 2026-11-30** (infra#36), y verificada ahí con un deploy que sí cambió un servicio: esperó solo a permission-service, `completed (171 s)`, y el job terminó en verde en 4 minutos.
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

Tampoco los secrets cambian de un deploy a otro: el nombre lleva un hash del contenido (ADR-008), y los cuatro hashes son los mismos en los últimos 6 CD de dev (de las 07:50 a las 14:42 UTC del 2026-11-30, mirado en los logs). El texto de la imagen no se comparó campo por campo: que no cambió se deduce de que Swarm no recreó ninguna tarea, porque un texto distinto la habría recreado (ADR-018).

**Entonces, ¿en qué se iban los 9 minutos?** En la CLI de Docker, no en Swarm. Con `detach: false`, `docker stack deploy` espera a cada servicio, uno detrás del otro. Para cada uno, una vez que sus tareas están corriendo, espera además su `monitor`, aunque Swarm no haya cambiado nada. El código es así, en dos repos:

- **docker/cli** (`cli/command/service/progress/progress.go`, `ServiceProgress`): cuando las tareas convergen, espera `monitor` (5 s si el servicio no define uno) antes de imprimir "Service … converged". Solo corta antes si el estado del update es `completed`.
- **moby/swarmkit**:
  - `manager/controlapi/service.go`, `UpdateService`: cada vez que se actualiza la definición de un servicio, el estado del update vuelve a vacío (`service.UpdateStatus = nil`).
  - `manager/orchestrator/update/updater.go`, `Run`: si ninguna tarea cambió, sale sin empezar un update. El estado queda vacío, nunca llega a `completed`, y la CLI espera el `monitor` entero.

Eso da 150 s por cada servicio propio (snippet, permission y printscript), 30 s por el proxy y la UI y 5 s por cada uno de los otros cinco. Que se esperan uno detrás del otro se ve en el log: cada "Waiting" empieza cuando termina el anterior.

**Lo que no se puede romper:**
- **Un deploy que termina en rollback queda en rojo.** `revisar-stack.sh` lo detecta mirando el estado del update de cada servicio, así que tiene que correr cuando los updates ya terminaron.
- **Un servicio caído deja el deploy en rojo, aunque el deploy no lo haya tocado.** Con `detach: false` pasaba sin que nadie lo hubiera pensado: la CLI se quedaba esperando a que convergiera, hasta el `timeout-minutes` del job.

## Opciones

Los tiempos con cambios son estimados: lo que tarda en arrancar el servicio (hasta 120 s) más su `monitor`.

| | Qué es | Deploy sin cambios | Deploy que cambia snippet-service | Rollback en rojo | Servicio caído en rojo |
|---|---|---|---|---|---|
| A. `detach: false` (lo de antes) | La CLI espera a cada servicio, uno detrás del otro | ~9 min (medido) | ~9 a 11 min | Sí | Sí, por timeout (20 min) |
| B. `detach: true` y nada más | La CLI manda los cambios y vuelve | Segundos | Segundos | **No**: `revisar-stack.sh` corre con el update en curso | **No** |
| C. Bajar el `monitor` | Por ejemplo, a 30 s | ~3 min | ~3 a 5 min | Depende de algo que no se probó (ver abajo) | Sí, por timeout |
| D. `detach: true`, esperar solo a lo que cambió y mirar el stack 30 s | Una foto de cada servicio antes del deploy. Después se espera, todos a la vez, a los que cambiaron, y al final 30 s a todo el stack | ~35 s | ~4 a 5 min | Sí | Sí, a los 30 s |

## Decisión

**Opción D.** El CD queda así:

1. **Foto de los servicios antes del deploy.** `esperar-updates.sh antes` imprime, por cada servicio, un hash de su plantilla de tareas (imagen, variables, secrets, recursos) y de sus puertos. Es lo que Swarm compara para decidir si recrea una tarea.
2. **Deploy stack**, con `detach: true`.
3. **Esperar a los servicios que cambiaron.** `esperar-updates.sh despues <la foto>` vuelve a calcular cada hash:
   - **Mismo hash:** Swarm no le toca las tareas, y no se espera.
   - **Otro hash:** se espera hasta que su update termine: `completed`, o `rollback_completed` / `paused` si salió mal. A todos a la vez, cada 5 s.
   - **Servicio nuevo:** no tiene update, porque lo crea Swarm. Se espera a que pasen 30 s y tenga todas sus réplicas.
   - **Si a los 15 minutos alguno no terminó**, el paso falla y dice cuál.
4. **Mirar 30 s que el stack siga entero.** Al final, el mismo script mira que todos los servicios (no solo los que cambiaron) tengan sus réplicas, y que ninguna tarea se reemplace en esos 30 s. Si un servicio está caído, o se reinicia dentro de esos 30 s, el paso falla y dice cuál.
5. **Revisar el stack en la VM** (`revisar-stack.sh`), sin cambios. Si hubo rollback, ahora ya terminó, y el job queda en rojo como antes.

Además:
- La llave SSH se escribe una sola vez, en un paso "Preparar SSH" (con `if: always()`, porque "Revisar el stack" la necesita aunque falle algo antes).
- El ssh de la espera lleva `ServerAliveInterval=30`: mientras espera un update, el script puede pasar 4 o 5 minutos sin imprimir nada.
- El job tiene `concurrency` por rama, sin cancelar el que está corriendo. Si dos merges llegan seguidos, la foto del segundo se saca cuando el primero ya terminó.

## Por qué

- **Un merge de solo docs pasa de ~9 minutos a ~35 s**, y antes tampoco reiniciaba nada: solo esperaba.
- **Cuando un servicio cambia, se espera lo mismo que antes para ese servicio**, más los 30 s del final. Si cambian varios, se esperan en paralelo y no en fila.
- **El rollback sigue quedando en rojo**: el estado final del update lo da Swarm, y lo sigue mirando `revisar-stack.sh`.
- **Un servicio caído también queda en rojo**, y a los 30 s en vez de a los 20 minutos.
- **No toca el stack ni el `monitor`.** La regla de ADR-017 (`monitor` mayor que el `start-period`) sigue igual.

## Por qué no las otras

- **A. Dejar `detach: false`.** Es lo de antes: 9 minutos por cada merge, también los de solo docs. Si coincide con el CD de un servicio, son más: una tarea nueva dentro de la ventana del `monitor` reinicia la espera (11 min medidos en ADR-019).
- **B. `detach: true` sin esperar.** Es rápido, pero `revisar-stack.sh` correría con el update todavía en `updating`. Un deploy que después vuelve a la versión anterior quedaría en verde. Es justo lo que ADR-008 y ADR-018 cerraron.
- **C. Bajar el `monitor`.** Sigue esperando a todos, uno detrás del otro: baja de 9 minutos a unos 3, pero no a segundos. Además, ADR-017 lo puso en 150 s para que el rollback funcione mientras el contenedor arranca (`start-period` de 120 s). Puede que no haga falta: si Swarm recién da la tarea por corriendo cuando el healthcheck da `healthy`, alcanzaría con un `monitor` corto. **No está probado**, y cambia cuándo se dispara un rollback. Queda como pendiente aparte.
- **Comparar `Spec` con `PreviousSpec`, sin foto.** Sería un paso menos. Pero en la VM de dev, después de un deploy que no cambió nada, el hash de las dos dio distinto en los 10 servicios. En los dos que se compararon campo por campo (azurite y snippet-service, este sin mirar las líneas de secrets), la diferencia era que `PreviousSpec` no trae `StopGracePeriod` ni `DNSConfig`. Se esperaría siempre.
- **Sin foto: esperar a cualquier servicio que quede en `updating`.** Funcionaría en el caso normal: en las pruebas, el estado ya era `updating` apenas volvía la CLI. Pero depende de que Swarm haya empezado el update antes de que el script mire, y un servicio que todavía no empezó se ve igual que uno que no cambió. Con la foto, eso no depende de tiempos, y además el log dice qué cambió en cada deploy.
- **No deployar si el commit no toca `stack/`** (filtro `paths` en el workflow). El deploy de infra también hace otras cosas aunque no cambie el stack: baja una imagen nueva de un tag que se movió, crea un secret nuevo si cambió su valor en GitHub (ADR-008) y arregla un servicio cuyo CD falló (ADR-018). Con el filtro, esas cosas dejarían de pasar con un merge de infra.

## Consecuencias

**Costos aceptados**

- **Un script más**, `esperar-updates.sh`, y dos pasos más en el CD (la foto y la espera). Hay que entenderlo para explicar por qué el CD tarda lo que tarda.
- **Todo deploy tarda al menos ~35 s**, por los 30 s del final.
- **Un servicio nuevo espera 30 s más**: no tiene update que mirar, así que se espera un rato fijo y que tenga sus réplicas. Pasa en una VM nueva o al agregar un servicio al stack.
- **Si el CD de un servicio deploya al mismo tiempo, el de infra puede quedar en rojo**: en los 30 s del final ve una tarea reemplazada, y no distingue un reinicio de un deploy. Lo mismo con un `docker service update --force` a mano (el que pide `revisar-stack.sh` para el proxy). El `concurrency` no lo evita: ordena solo los runs del CD de infra, no los de otros repos. El mensaje lo dice; se vuelve a correr el job.
- **Un servicio que se cae cada más de 30 s puede pasar.** Por ejemplo, uno que arranca bien y muere al minuto: la ventana de 30 s lo agarra más o menos la mitad de las veces. Para eso están las alertas (ADR-016), no el CD.
- **Si docker no responde en la VM, el paso falla** ("No se pudieron leer los servicios…"), en vez de leerlo como "nada cambió".
- **El job ya no muestra el progreso de cada tarea**, como mostraba la CLI. Muestra qué servicios cambiaron, en qué estado terminó cada uno y cuánto tardó.
- **Lo que no detecta la foto:** un cambio en la cantidad de réplicas (`Spec.Mode`) no entra en el hash, así que no se espera como un update. Hoy todo el stack es `replicas: 1`. Igual, si faltan réplicas, lo ve el paso 4.
- **El límite de 15 minutos corta updates que no fallan solos.** Los tres servicios propios, la UI y el proxy tienen `failure_action: rollback`. Las bases, Redis, azurite y asset-service tienen el default de Swarm (`pause`): si un update suyo falla, queda `paused`, el script lo da por terminado y `revisar-stack.sh` lo marca en rojo. Pero una tarea que queda `pending` (por ejemplo, sin memoria en la VM) no cuenta como falla para Swarm: ahí lo único que corta es el límite.

**Pendiente**

- **Verificar en dev** con el primer deploy después del merge (ver "Verificación").
- **Probar si el `monitor` de 150 s hace falta** (opción C). Ese ensayo sería: una imagen con HEALTHCHECK que tarde en dar `healthy`, un `monitor` corto, y ver si Swarm igual vuelve a la versión anterior cuando la imagen nunca levanta. Si funciona, los updates reales también serían más cortos. Cambia ADR-017, así que va aparte.

## Verificación

**Swarm de prueba (2026-11-30).** Un contenedor `docker:29-dind` (la VM de dev tiene Docker 29.1.3). Un servicio `app` con healthcheck, `start-first`, `failure_action: rollback` y `monitor: 20s`, y otro `db` con `stop-first`. Cada paso: foto, `docker stack deploy --detach=true --resolve-image always --with-registry-auth` (lo que corre la action) y `esperar-updates.sh despues`.

Primera ronda, con la espera de los que cambiaron (todavía sin el paso 4):

| Paso | Cambiaron | Espera | Tareas de `app` | Estado de `app` |
|---|---|---|---|---|
| 1. Primer deploy (el stack no existía) | `app`, `db` | 33 s | 1 | (sin update) |
| 2. Sin cambios | ninguno | 2 s | 1 | (sin update) |
| 3. Otra vez sin cambios | ninguno | 3 s | 1 | (sin update) |
| 4. Cambia una variable de `app` | `app` | 28 s | 2 | `completed` |
| 5. Imagen rota: el healthcheck falla | `app` | 28 s | 4 | `rollback_completed` |
| 6. `service update` con la misma imagen (como el CD de un servicio), y después `stack deploy` sin cambios | ninguno | 2 s | 4 (no reinició) | (sin update) |
| 7. Servicio nuevo en otro archivo | `nuevo` | 33 s | 4 | (sin update) |
| 8. Sin cambios, con el servicio nuevo | ninguno | 3 s | 4 | (sin update) |

- **Rollback en rojo:** después de otro deploy roto, `revisar-stack.sh` salió con 1 y mostró `Swarm volvio a la version anterior de: snippet-searcher_app:rollback_completed`.
- **Límite de tiempo:** con `LIMITE=8` y un cambio real, el script salió con 1 y nombró el servicio.
- **Comparación:** en el mismo Swarm, un deploy sin cambios con `--detach=false` tardó 34 s, sin reiniciar nada: 20 s del `monitor` de `app` más 5 s por cada uno de los otros dos.

Segunda ronda, con el paso 4 (los 30 s del final), en un Swarm nuevo:

| Paso | Resultado | Tiempo |
|---|---|---|
| Primer deploy | Verde | 63 s |
| Sin cambios | Verde | 33 s |
| Cambio real en `app` | Verde, `completed` | 63 s |
| Servicio nuevo que se cae a los 4 s y Swarm lo levanta (en bucle) | **Rojo**: "Cambiaron tareas en los ultimos 30 s (se reinician, o hubo otro deploy al mismo tiempo): snippet-searcher_roto" | 64 a 85 s |
| Sin cambios, con ese servicio en bucle desde antes | **Rojo**, mismo mensaje | 34 s |
| Sin cambios, después de borrarlo | Verde | 33 s |
| `db` sin poder correr (0/1) y un deploy que no la toca | **Rojo**: "Servicios con otra cantidad de replicas corriendo que la que piden (caidos, o en medio de otro deploy): snippet-searcher_db(0/1)" | 30 s |
| Un `docker` falso que siempre falla | **Rojo** (sale con 1 en cuanto docker falla) | 0 s |

Los mensajes de la tabla son los de la versión final del script: la segunda ronda se repitió después de la segunda review.

**Cómo llegan los argumentos:** el paso del CD pasa la foto como un solo texto, y el shell de la VM lo separa en un argumento por servicio. En la prueba se hizo igual, con `sh -c "… despues $antes"`.

**En la VM de dev, por SSH, sin deployar (2026-11-30).** Se corrió el script tal como está en git, con el mismo `ssh … sh -s -- antes` y `despues "$antes"` del CD, contra el stack real de 10 servicios. Es de solo lectura: `inspect` y 30 s de espera.
- Dos fotos seguidas dieron los mismos 10 hashes.
- `despues`: "Cambiaron en este deploy: ninguno", "Todo el stack con sus replicas, sin reinicios en 30 s", salida 0, en 33 s.

Con eso quedan probados el paso de argumentos por SSH y el `sh` de Ubuntu. No se probó un deploy real: eso lo da el primer merge.

**En dev, con el merge de este ADR (2026-11-30, run 46449405458).** El merge no tocó el stack. El job completo tardó 55 s, contra 9 min 28 s del run 46433942199 (infra#25), que tampoco lo tocaba:

| Paso | Antes (infra#25) | Ahora |
|---|---|---|
| Deploy stack | 9 min 10 s | 12 s |
| Esperar a los servicios que cambiaron | (no existía) | 31 s: "Cambiaron en este deploy: ninguno" y "Todo el stack con sus replicas, sin reinicios en 30 s" |
| Job completo | 9 min 28 s | 55 s |

- **No reinició nada:** las tareas que corren en la VM de dev se crearon antes del deploy (snippet-service a las 13:08 UTC, permission-service a las 14:37, printscript-service a las 07:30, la UI a las 07:21 y el proxy a las 07:50), aunque cada servicio recibió su definición a las 15:21–15:22.
- **La tabla de `revisar-stack.sh`** muestra los 10 servicios en `1/1`, y la columna "Último update" vacía.
- **En dev no se vio todavía** un deploy de infra que cambie un servicio; ese caso se vio en prod (abajo).

**En prod, con el release de infra#36 (2026-11-30, run 46463226339).** Fue el primer deploy de infra con ADR-020 en el que un servicio sí cambiaba: permission-service recibió `CORS_ALLOWED_ORIGINS` (ADR-004).
- "Cambiaron en este deploy:" listó un solo servicio. En el log sale como `***-searcher_***-service`, porque `PERMISSION_DB_USER` está cargado como secret de GitHub; se sabe que es permission-service porque en la tabla de `revisar-stack.sh` es la fila con el secret M2M, con `completed` y `CORS_ALLOWED_ORIGINS` entre sus variables.
- Lo esperó hasta `completed (171 s)`, miró 30 s que todo el stack siguiera entero y terminó en verde. El job completo tardó 4 minutos.
- Ningún otro servicio tuvo update: en la tabla, la columna "Último update" está vacía en las otras filas.


El comando para mirar qué tareas siguen siendo las de antes:

```
for s in snippet-service permission-service printscript-service ui proxy; do echo "$s: $(docker inspect --format '{{.CreatedAt}}' $(docker service ps -q --filter desired-state=running snippet-searcher_$s))"; done
```

## Para la defensa

- **"¿Por qué el deploy de infra tardaba 9 minutos si no cambiaba nada?"** No reiniciaba nada: las tareas que corrían en dev eran de horas antes del deploy. Era la CLI de Docker: con `--detach=false` espera el `monitor` de cada servicio, uno detrás del otro, aunque Swarm no tenga nada que hacer. Son 150 s por cada uno de los tres servicios propios, 30 s por el proxy y la UI, y 5 s por el resto: 535 s, lo mismo que mide el log.
- **"¿Y ahora cómo saben si el deploy salió bien?"** Antes del deploy se saca una foto de cada servicio. Después se espera solo a los que cambiaron, hasta que Swarm diga `completed` o `rollback_completed`. Al final se mira 30 s que todo el stack tenga sus réplicas y nada se reinicie. Recién ahí corre `revisar-stack.sh`, que falla si hubo rollback.
- **"¿El CD les avisa si un servicio está caído aunque el deploy no lo haya tocado?"** Sí: los 30 s del final miran todo el stack, no solo lo que cambió. Lo probamos con una base que no podía correr y con un servicio que se reiniciaba cada pocos segundos: los dos dejan el job en rojo. Uno que se cae cada varios minutos puede pasar: eso lo avisan las alertas.
- **"¿Por qué no esperan a cualquier servicio que esté en `updating`, sin foto?"** Andaría casi siempre, pero un servicio cuyo update Swarm todavía no empezó se ve igual que uno que no cambió. La foto no depende de tiempos, y deja en el log qué cambió.
- **"¿Por qué no bajaron el `monitor`?"** Porque igual espera a todos en fila: 9 minutos pasarían a 3, no a segundos. Y el `monitor` es parte de cómo funciona el rollback (ADR-017). Si se puede bajar o no está pendiente de probar.
- **"¿Por qué no saltean el deploy si no cambió `stack/`?"** Porque el deploy de infra también baja imágenes nuevas, crea los secrets que cambiaron en GitHub y arregla un servicio cuyo CD falló. Ahora corre siempre y, si no hay nada que hacer, tarda unos 35 s.
- **"¿Cómo lo probaron?"** En un Swarm de prueba: sin cambios, verde en 33 s y ninguna tarea nueva; con un cambio, espera hasta `completed`; con una imagen rota, espera el rollback y el job queda en rojo; con un servicio caído o en bucle, rojo. En dev, el primer deploy después del merge tardó 55 s en vez de 9 min 28 s y no reinició nada.
