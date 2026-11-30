# ADR-017: Recuperación automática: política de restart y qué mide el healthcheck

- **Estado**: aceptada (2026-11-29).
- **Implementación**: **hecha y verificada** el 2026-11-29 en lo que toca a Swarm (puntos 1 y 2 de la decisión). El punto 3, mirar el health completo desde afuera, no está: depende del prefijo `/api` de ADR-004. Lo hecho: `restart_policy: condition: any` en todos los servicios del stack (los anchors `x-app-deploy` y `x-db-deploy`, y los bloques propios del proxy, la UI y asset-service), HEALTHCHECK contra `/actuator/health/liveness` con `start-period` de 120s, `management.endpoint.health.probes.enabled=true` en los tres servicios y `/actuator/health/**` abierto en el `SecurityConfig` de permission-service y de snippet-service.
- **Resuelve**: la prueba "tirar un container: ¿se levanta solo?". Corrige N15 de `auditoria/01-faltantes.md`, que daba los healthchecks por buenos sin mirar qué miden.
- **Depende de**: nada. Se complementa con ADR-016. La idea era que ADR-016 mirara el health completo desde afuera, pero eso depende del prefijo `/api` de ADR-004, que no está: hoy el monitor externo pide `/health` del proxy, que contesta `proxy ok` sin preguntarle a los servicios.
- **Detalle de la auditoría**: `auditoria/03-decisiones-observabilidad.md`.

## Contexto

**Un ejemplo.** En la defensa de otro grupo, el profesor hizo `docker stop` de un contenedor y se volvió a prender al toque: tenían `restart: any`. Nosotros tenemos esto en **todos** los servicios del stack:

```yaml
restart_policy:
  condition: on-failure
  delay: 5s
```

(`infra/docker-stack.yml:27-29` para los servicios propios, `:46-48` para las bases, Redis y Azurite, `:76-78` para el proxy, `:203-205` para asset-service). Está así desde el primer commit del stack (`6b405b9`, 2026-10-26), sin justificación: el comentario de las líneas 6-7 explica por qué hace falta reiniciar ("si su base todavía no está, se cae"), no por qué `on-failure` y no `any`.

**Qué significa `on-failure`.** Swarm crea una tarea nueva solo si el contenedor terminó con un código de salida distinto de 0. Y el código depende de **cómo** se lo tira y de **qué** imagen es:

| Cómo se tira | Java (los 3 servicios) | Postgres, Redis, nginx |
|---|---|---|
| `docker kill` o `docker rm -f` (SIGKILL) | 137 → se reinicia | 137 → se reinicia |
| `docker stop` (la señal de parada de la imagen) | La JVM termina por SIGTERM: 143 → se reinicia | Paran prolijamente y salen con **0** → con `on-failure`, **no se reinician** (confirmado el 2026-11-29 en la VM de dev: tras un `docker compose stop`, Postgres queda en **0** y la JVM en **143**) |
| `docker service scale x=0` o `docker service rm` | No vuelve con ninguna política: es lo que se pidió | Ídem |

Si el profesor hace `docker stop` de `snippet-db`, la base puede quedar abajo.

**El segundo problema: qué mide el healthcheck.** Los tres Dockerfiles chequean `curl -fsS http://localhost:<puerto>/actuator/health` (`snippet-service/Dockerfile:40-41`, `permission-service/Dockerfile:40-41`, `printscript-service/Dockerfile:46-47`). Ese endpoint junta los indicadores que Spring configura solo: la base de datos y Redis, si están en el classpath.
- Si Redis se cae, `/actuator/health` de snippet-service y de **printscript-service** pasa a `DOWN` (503).
- A los 3 fallos (unos 30 s), el contenedor queda `unhealthy` y Swarm lo reemplaza. Reiniciar un servicio no arregla Redis, así que **entra en un ciclo de reinicios** hasta que Redis vuelva.
- En printscript-service es peor: `/validations` y `/lintings` son HTTP y no usan Redis, pero igual se caen. Una caída de Redis termina cortando la creación de snippets.
- Combinado con lo anterior: `docker stop snippet-db` → la base no vuelve → snippet-service se reinicia en bucle.

(Qué indicadores entran por defecto en Boot 4.1 y qué hace Swarm con una tarea `unhealthy` se confirman en el ensayo: la documentación consultada no lo dice con todas las letras.)

**El tercer dato: Swarm usa un solo healthcheck para dos cosas.**
- **Para el rolling update** (`update_config` con `start-first`, `docker-stack.yml:32-38`): baja el contenedor viejo cuando el nuevo está `healthy`.
- **Para matar contenedores**: reemplaza al que queda `unhealthy`.
- No hay *liveness* y *readiness* separados como en Kubernetes.

## Opciones

### Política de restart

| | A. `on-failure` (hoy) | B. `any` (el default de Swarm) | C. `any` con `max_attempts` |
|---|---|---|---|
| `docker stop` de una base | Puede no volver | Vuelve | Vuelve, hasta N veces |
| Un servicio que se cae en bucle | Se reintenta para siempre, cada 5 s | Ídem | Deja de intentar después de N, y queda abajo hasta que alguien actúe |
| ¿Algún servicio debería terminar y quedarse terminado? | No: todos son servidores | — | — |

### Qué chequea el HEALTHCHECK de las imágenes

| | 1. `/actuator/health` completo (hoy) | 2. `/actuator/health/liveness` | 3. Liveness en el HEALTHCHECK y health completo desde afuera |
|---|---|---|---|
| Redis o la base caída | Reinicia el servicio en bucle | No reinicia. El servicio sigue sirviendo lo que no depende de eso | Ídem 2, y el monitor externo (ADR-016) avisa que algo está mal |
| Proceso colgado (sin hilos libres) | Lo detecta: el curl no responde en 3 s | Lo detecta igual: el endpoint de liveness también pasa por HTTP | Ídem |
| Deploy de una versión que no conecta a la base | Flyway falla al arrancar, el proceso termina y Swarm hace rollback | Ídem: el arranque falla antes del healthcheck | Ídem |
| Deploy que arranca pero no llega a Redis | Rollback | No hay rollback (Redis no se usa al arrancar) | Ídem 2, pero se ve en la alerta |

## Decisión

**B + 3.** Reemplaza a U1 de `auditoria/03-decisiones-redis.md` (apagar solo el indicador de Redis): no se hacen las dos.

1. **`restart_policy.condition: any`** en todos los servicios del stack, con el mismo `delay: 5s`. Sin `max_attempts`.
   - Más simple: borrar el `condition` y dejar el default. Preferimos escribirlo, así se ve que es una decisión.
2. **El HEALTHCHECK de las tres imágenes pasa a `/actuator/health/liveness`.**
   - En `application.properties`, `management.endpoint.health.probes.enabled=true`. Según la doc de Spring Boot 4.2 los grupos están prendidos por defecto, pero ponerlo explícito funciona en los dos casos.
   - Verificar con `curl localhost:<puerto>/actuator/health/liveness` dentro del contenedor antes de cambiar el Dockerfile: si da 404, falta la propiedad.
   - **Abrir la ruta en Spring Security.** permission-service permite solo la ruta exacta `/actuator/health` (`perm/common/SecurityConfig.kt:20`). `/actuator/health/liveness` daría 401, el curl fallaría y **el contenedor quedaría `unhealthy` para siempre**. Hay que pasar a `/actuator/health/**`. Lo mismo en el `SecurityConfig` nuevo de snippet-service cuando llegue ADR-003. printscript-service no tiene Spring Security.
3. **El health completo queda para mirar desde afuera.** `/api/actuator/health` (ADR-004) es el que pide el monitor de ADR-016: si la base o Redis se caen, avisa, sin que Docker reinicie nada.
4. **Healthcheck para lo que hoy no tiene** (el proxy, asset-service, Azurite y la UI que suma ADR-004): **no** por ahora. nginx con una config inválida no arranca, y eso ya hace rollback. Queda anotado como pendiente.

## Por qué

- **`any` hace que "tirar un container" funcione siempre**, sin importar con qué comando ni qué imagen. Es el default de Swarm y lo que esperan los profes.
- **No perdemos nada con `any`**: ningún servicio del stack es una tarea que termina. `on-failure` solo tiene sentido para trabajos que pueden terminar bien.
- **Reiniciar solo arregla problemas del propio proceso.** Si se cayó la base, reiniciar snippet-service no la levanta: solo suma ruido y corta lo que sí funcionaba. Lo que corresponde ahí es avisar, y eso lo hace la alerta.
- **Sigue detectando lo importante**: un proceso colgado no responde ni siquiera al liveness, y un deploy roto falla al arrancar.
- **Es lo que recomienda Spring**: su documentación dice que el liveness no debería depender de sistemas externos.

## Por qué no las otras

- **A. Seguir con `on-failure`.** Depende del código de salida de cada imagen, que no controlamos. Es justo el caso que el profesor prueba.
- **C. `any` con `max_attempts`.** Un servicio que agotó los intentos queda abajo aunque el problema (por ejemplo, la base) se arregle solo un minuto después. Para un sistema que nadie vigila de noche, es peor que reintentar.
- **Apagar solo el indicador de Redis** (`management.health.redis.enabled=false`), como propone `auditoria/03-decisiones-redis.md` (U1/D17). Es una línea y arregla el caso de Redis. Pero una base caída sigue reiniciando el servicio en bucle, y el health completo que mira la alerta deja de mostrar Redis. Si el equipo prefiere lo mínimo, sirve como primer paso.
- **1. Seguir con el health completo en el HEALTHCHECK.** Una caída de Redis o de una base se contagia a los servicios que dependen de ella, y printscript-service deja de validar aunque no necesite Redis para eso.
- **2 sin el health completo afuera.** Si nadie mira el health completo, una base caída se descubre cuando un usuario se queja. Por eso va con la alerta.
- **Un healthcheck que mire solo "¿el puerto abre?".** Detecta menos que el liveness (no ve un proceso colgado con el puerto abierto) y no ahorra nada.

## Consecuencias

**Costos aceptados**

- **Un deploy que arranca pero no llega a Redis ya no hace rollback.** Hoy no hay una alerta específica para eso: puede saltar la de tasa de errores (ADR-016) si fallan los pedidos que usan Redis. Se vuelve atrás a mano (ADR-006).
- **Con `any`, un servicio roto se reinicia cada 5 s para siempre.** Se ve en `docker service ps` y en la condición "dejó de reportar". Es lo mismo que hoy con un error que sale con código distinto de 0.
- **Rolling update con `start-first`**: durante un deploy conviven dos contenedores de 768M del mismo servicio. Ya pasa hoy, no cambia. Entra en el chequeo de memoria del checklist de `01-faltantes.md`.

**Qué hay que verificar en la VM** (checklist de `03-decisiones-observabilidad.md`)

- Antes del cambio, para tener el "antes": `docker stop` de `snippet-db` y ver si vuelve con `on-failure`.
- Después: `docker stop`, `docker kill` y `docker rm -f` contra snippet-service, snippet-db y el proxy. Los tres vuelven en todos los casos.
- `docker service scale snippet-searcher_redis=0`: snippet-service y printscript-service **no** se reinician, `/api/actuator/health` da `DOWN`, y llega la alerta (pendiente: `/api/actuator/health` no es público hasta ADR-004). Después `scale ...=1`.

**Qué cambia en el código**

| Repo | Archivo | Cambio |
|---|---|---|
| snippet-searcher-infra | `docker-stack.yml` (`x-app-deploy`, `x-db-deploy`, `proxy`, `asset-service`) | `condition: any` |
| snippet-service, permission-service, printscript-service | `Dockerfile` (HEALTHCHECK) | `/actuator/health/liveness` |
| ídem | `application.properties` | `management.endpoint.health.probes.enabled=true` |
| permission-service (y snippet-service con ADR-003) | `common/SecurityConfig.kt` | `authorize("/actuator/health/**", permitAll)` en lugar de la ruta exacta. **Sin esto, el contenedor nunca queda healthy** |
| ídem | Dockerfile, comentario del `ENTRYPOINT` | Dice "límite de 512M" y el stack da 768M (`cdd7a43`): corregirlo de paso |
| Docs | README de infra | Una línea sobre la política de restart y el healthcheck |

## Para la defensa

- **"Tiro este container. ¿Se levanta solo?"** Sí. Swarm tiene `restart_policy: any`: cualquier salida del contenedor, con el código que sea, genera una tarea nueva a los 5 segundos. Lo muestro con `docker service ps snippet-searcher_snippet-service`. Un servicio Java tarda en quedar `healthy` lo que se haya medido en el ensayo (el `start-period` es de 120 s: se subió de 40 s después de que, el 2026-11-29, los deploys a una VM recién prendida no llegaran a quedar `healthy` a tiempo).
- **"¿Por qué `any` y no `on-failure`?"** Porque con `on-failure` lo que vuelve depende del código de salida. Una base que se para prolijamente sale con 0, y Swarm la da por terminada (contar lo que dio el ensayo del "antes"). Ninguno de nuestros servicios debería terminar nunca.
- **"¿Y si se cae la base? ¿Reinician snippet-service?"** No. El healthcheck de Docker mira solo si el proceso está vivo (liveness). Reiniciarlo no arregla la base. Hoy ninguna alerta mira la base directamente: el monitor externo pide `/health` del proxy, que no la consulta. Lo que puede avisar es la alerta de tasa de errores (más de 10% en 5 minutos), si los pedidos empiezan a fallar. El health completo mirado desde afuera queda para cuando esté ADR-004.
- **"¿Qué es un healthcheck para Swarm?"** Es el comando que Docker corre cada 10 s dentro del contenedor. Swarm lo usa para dos cosas: en un deploy espera a que el nuevo esté `healthy` antes de bajar el viejo, y si uno queda `unhealthy`, lo reemplaza.
- **"Si escalo a 0, ¿vuelve?"** No, y está bien: es el estado que pedí. La política de restart cubre las caídas, no las órdenes.
