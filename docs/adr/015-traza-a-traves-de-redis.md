# ADR-015: La traza de New Relic cruza Redis, y el camino feliz deja logs

- **Estado**: aceptada (2026-11-29).
- **Implementación**: postergada. La traza **sincrónica** sí funciona entera: un `POST /snippets` se ve en New Relic con 167 spans cruzando snippet-service, printscript-service, asset-service y permission-service, con sus logs asociados. Lo que falta es que el contexto de la traza viaje dentro del mensaje de Redis, así que se corta al entrar a la cola.
- **Resuelve**: la prueba de "a partir de un log, encontrar todos los logs de la misma traza, aunque el pedido pase por Redis". Completa N13 de `auditoria/01-faltantes.md` y el "id de correlación" que `docs/01-arquitectura.md` (línea 592 del commit `0685fda`) deja "a futuro".
- **Depende de**: nada. Toca los mismos archivos que la robustez de los streams (paso 5 de `02-arquitectura-objetivo.md`), así que conviene hacerlo en el mismo paso o justo después.
- **Detalle de la auditoría**: `auditoria/03-decisiones-observabilidad.md`.

## Contexto

**Un ejemplo.** Edito un snippet que tiene dos tests.
1. snippet-service recibe el `PATCH`, valida y lintea por HTTP contra printscript-service.
2. Después del commit, publica un mensaje por test en `test-requests` (`ss/test/TestTriggerService.kt:27`).
3. Un worker de printscript-service corre el test y publica en `test-results` (`ps/streams/WorkerHandlers.kt:65-79`).
4. snippet-service lo lee y guarda el resultado (`ss/job/BulkJobResultService.kt:58`).

En New Relic hoy se ven los pasos 1 y 2 como una traza: el agente pasa el id de la traza en los headers HTTP. Los pasos 3 y 4 **no aparecen en ninguna traza**. Si el test falla con un error, el log de ese error no tiene `trace.id` y no hay forma de saltar desde ahí al `PATCH` que lo originó.

**Por qué pasa** (tres huecos distintos, los tres hacen falta para pasar la prueba):

1. **El contexto no viaja en el mensaje.** El productor escribe un solo campo, `payload` (`ss/streams/StreamProducer.kt:44`; ídem en printscript-service). El agente de New Relic instrumenta los comandos de Lettuce como llamadas a una base, pero no propaga la traza por Redis.
2. **Del lado del consumidor no hay transacción.** Los consumidores corren en un hilo propio que hace polling cada 250 ms (`RedisStreamRunner.kt:51-54`, idéntico en los dos servicios). El agente crea transacciones solas para pedidos HTTP, no para un `ScheduledExecutorService` propio. Un log fuera de una transacción llega a New Relic, pero con `trace.id` vacío.
3. **El camino feliz no loguea nada.** En `origin/dev` hay 12 logs en todo el código, y todos son `warn` o `error`. Ninguna lleva `snippetId` ni `jobId`: el error del worker loguea el id del record de Redis (`RedisStreamRunner.kt:103`), que no aparece en ningún otro log. Aunque la traza estuviera, no habría "otros logs" para encontrar.

**Qué ya está bien y no cambia:** el agente 9.5.0 en las tres imágenes, las trazas distribuidas y el envío de logs prendidos en `x-newrelic` (`infra/docker-stack.yml:11-18`).

## Opciones

| | A. Propagar el contexto de New Relic en el mensaje | B. Un `correlationId` propio en el mensaje y en el MDC | C. Pasar a OpenTelemetry |
|---|---|---|---|
| Qué es | El productor le pide al agente los headers de la traza (`insertDistributedTraceHeaders`) y los escribe en el record, al lado de `payload`. El consumidor abre una transacción **por mensaje** (`@Trace(dispatcher = true)`) y acepta esos headers (`acceptDistributedTraceHeaders(TransportType.Queue, …)`) | Un filtro HTTP genera un id por pedido y lo pone en el MDC. Viaja en el mensaje, y el consumidor lo vuelve a poner en el MDC. Se busca en New Relic por ese atributo | Reemplazar el agente de New Relic por el de OpenTelemetry, que exporta a New Relic por OTLP |
| ¿Une los logs por `trace.id`? | Sí: los logs del worker quedan en la misma traza que el `PATCH` | No por `trace.id`. Se unen por otro atributo (`correlationId`) | Sí, pero OpenTelemetry tampoco propaga solo por Redis Streams: el código manual es el mismo que en A |
| ¿El worker aparece en APM (tiempos, errores)? | Sí, como transacción `OtherTransaction/RedisStream/<stream>` | No: sigue sin transacción | Sí |
| Trabajo | La dependencia `newrelic-api` en dos servicios. Unas 20 líneas en cada `RedisStreamRunner` y en cada productor | Un filtro, MDC en el productor y el consumidor, y prender el envío del MDC en el agente | Cambiar el agente en las tres imágenes, reconfigurar todo y volver a probar lo que ya anda |
| Dependencia de New Relic en el código | Sí: la API, que sin agente no hace nada (los tests corren igual) | No | No |

## Decisión

**Opción A**, más logs de camino feliz con ids de negocio.

1. **Productor** (`StreamProducer.publish` en los dos servicios):
   - Antes del `XADD`, pedirle al agente los headers de la traza actual y agregarlos al mapa del record: `traceparent`, `tracestate` y `newrelic`, al lado de `payload`.
   - Si no hay transacción o no hay agente, el mapa queda vacío y se publica como hoy.
   - Para poder testearlo, la llamada al agente queda detrás de una interfaz chica (`TraceContext`), con una implementación de New Relic y otra que no hace nada.
2. **Consumidor** (`RedisStreamRunner.processRecord`, en los dos servicios):
   - Un método con `@Trace(dispatcher = true)` que procesa **un** mensaje: abre una transacción, le pone de nombre el stream (`NewRelic.setTransactionName("RedisStream", stream)`), acepta los headers del record y llama al handler.
   - **Por mensaje y no por poll**: el poll corre 4 veces por segundo aunque no haya nada. Una transacción por poll llenaría APM de transacciones vacías.
   - Si el handler tira una excepción, `NewRelic.noticeError(ex)` antes del log, así el error cuenta en el error rate del servicio.
   - Los mensajes reclamados (`handlePendingMessage`, `RedisStreamRunner.kt:124-132`) también pasan por `processRecord`, así que quedan cubiertos sin código aparte.
   - Hoy, un record sin `payload` se confirma y se descarta sin log (`:95-98`). Ahí va un `log.warn`, dentro de la transacción, para que lleve el `trace.id` (coincide con D8 de `auditoria/03-decisiones-redis.md`).
3. **DLQ**: `moveToDlq` (`RedisStreamRunner.kt:135-147`) copia también los campos de traza, no solo `payload`. Si el mensaje pendiente ya no está en el stream porque lo borró el recorte de ADR-011, `range` no devuelve nada y se pierden el payload y la traza. En ese caso va un `log.warn` con el id del mensaje (`03-decisiones-redis.md`, sección 4).
4. **Logs de camino feliz** (pocos, en `info`), siempre con `snippetId` y, si hay, `jobId` y `testId` en el texto del mensaje:
   - snippet-service: snippet creado o actualizado, mensaje encolado (stream y snippet), resultado aplicado o descartado por versión vieja, job creado y terminado.
   - printscript-service: mensaje procesado (stream, snippet, resultado).
   - Además, `NewRelic.addCustomParameter("snippetId", …)` (y `jobId`) en la transacción, para poder buscar trazas por snippet.
5. **Dependencia**: `com.newrelic.agent.java:newrelic-api` con la misma versión que el agente (9.5.0). Sin el agente, sus métodos no hacen nada.

**Qué no cambia:** el JSON de `payload`, que es lo que cubren los tests de contrato de ADR-013. Los campos nuevos están afuera del payload, y un consumidor viejo los ignora porque solo lee `payload` (`RedisStreamRunner.kt:94`).

## Por qué

- **Es lo que pide la prueba.** Desde cualquier log del worker, `trace.id` lleva al `PATCH` original, y "ver en la traza" muestra todos los demás logs, de los dos servicios.
- **El worker pasa a ser visible.** Hoy, si los tests tardan o fallan en masa, APM no lo muestra. Con A aparecen el tiempo y los errores de cada stream.
- **Usa lo que ya tenemos.** El agente y el envío de logs ya están prendidos. No suma otro id que haya que explicar al lado del `trace.id`.
- **Es poco código** y queda en un solo lugar por servicio: el runner y el productor, que todos los streams comparten.
- **Los headers son los estándar** (`traceparent` es W3C Trace Context), no un formato inventado por nosotros.

## Por qué no las otras

- **B. `correlationId` propio.**
  - Une logs, pero no trazas: el worker seguiría sin transacción, sin tiempos ni errores en APM.
  - Habría dos ids para explicar (`trace.id` del agente y `correlationId` nuestro), y el profesor busca por la traza.
  - Además, el envío del MDC a New Relic está apagado por defecto. Hay que prenderlo (`application_logging.forwarding.context_data.enabled`), y el nombre exacto de la variable de entorno no está confirmado en la documentación.
  - Ventaja que perdemos: no depender de New Relic. Para el alcance de la materia, la cátedra pide New Relic.
- **C. OpenTelemetry.** El problema de Redis sigue igual: hay que propagar a mano. Es cambiar algo que funciona por la misma cantidad de código manual, más el riesgo de romper lo que hoy se ve.
- **No hacer nada y buscar por `snippetId` en el texto de los logs.** Sin los logs de camino feliz no hay nada que buscar, y con ellos igual falta el salto desde un log a la traza.

## Consecuencias

**Costos aceptados**

- **Un job masivo es una sola traza enorme.** `PUT /rules` → fan-out → N mensajes de lint → N resultados: todo cuelga de la misma traza. Es probable que New Relic tenga un límite de spans por traza y la muestre incompleta (a confirmar). Para un usuario con decenas de snippets alcanza. Si molesta, el fan-out puede empezar una traza nueva por item y dejar el `jobId` como atributo.
- **El código depende de la API de New Relic** en dos clases por servicio. Detrás de la interfaz `TraceContext`, cambiar de proveedor toca solo la implementación.
- **Más logs**, pocos y en `info`. Comparados con lo que ya manda el agente, son poco volumen. Confirmar en el panel (*Data management*) cuánto incluye el plan.
- **Duplicado en dos servicios**, igual que el runner (ver "Implementado pero no pedido" en `01-faltantes.md`).

**Qué hay que verificar** (checklist manual de `03-decisiones-observabilidad.md`, sección 6)

- Editar un snippet con tests, abrir la traza del `PATCH` en New Relic y ver los spans `OtherTransaction/RedisStream/test-requests` (printscript-service) y `…/test-results` (snippet-service).
- Desde el log "test procesado" del worker, filtrar por su `trace.id` y ver los logs de snippet-service del mismo pedido.
- Que los `XADD` que salen desde `afterCommit` (`publishAfterCommit`, `ss/streams/StreamProducer.kt:17-32`) lleven los headers. En los pedidos HTTP corren en el mismo hilo, con la transacción todavía activa. En el fan-out corren dentro de la transacción por mensaje. Se confirma con una traza real.

**Qué cambia en el código**

| Repo | Archivo | Cambio |
|---|---|---|
| snippet-service, printscript-service | `build.gradle.kts` | `newrelic-api:9.5.0` |
| ídem | `streams/StreamProducer.kt` | Agregar los headers de la traza al mapa del `XADD` |
| ídem | `streams/RedisStreamRunner.kt` | Transacción por mensaje, aceptar headers, `noticeError`, y copiar los campos en `moveToDlq` |
| ídem | nuevo `streams/TraceContext.kt` | La interfaz y sus dos implementaciones |
| snippet-service | `snippet/SnippetService.kt`, `test/TestTriggerService.kt`, `job/BulkJobFanOutService.kt`, `job/BulkJobResultService.kt` | Logs `info` con ids |
| printscript-service | `streams/WorkerHandlers.kt` | Un log `info` por mensaje procesado |
| Tests | — | Que el productor escriba los headers que da `TraceContext` y que el consumidor se los pase. Con la implementación vacía, todo sigue igual |
| Docs | `docs/01-arquitectura.md` (fila de observabilidad, línea 592) | Pasa de "futuro" a lo implementado |

## Para la defensa

- **"Busquen este log y muéstrenme todos los de ese pedido."**
  1. Abro el log en New Relic → Logs. Tiene `trace.id`.
  2. Clic en la traza (o filtro `trace.id:<valor>`): aparecen los logs de snippet-service y de printscript-service del mismo pedido, también los del worker que corrió el test por Redis.
- **"¿Cómo cruza Redis el id, si Redis no tiene headers?"** El mensaje de Redis es un mapa de campos. Además de `payload`, le agregamos `traceparent` y `newrelic`, que el agente nos da con `insertDistributedTraceHeaders`. El worker los lee y se los devuelve al agente con `acceptDistributedTraceHeaders`. Es lo mismo que hace el agente solo con HTTP, pero a mano.
- **"¿Por qué una transacción por mensaje y no por poll?"** Porque el poll corre cuatro veces por segundo aunque no haya mensajes. Serían miles de transacciones vacías por hora, y el tiempo de cada una no diría nada.
- **"¿Por qué no un correlation id propio?"** Une logs pero no trazas: el worker seguiría invisible en APM. Y tendríamos dos ids distintos para lo mismo.
- **"¿Y si New Relic no está, en local o en los tests?"** La API sin agente no hace nada: el mensaje sale sin los campos de traza y todo funciona igual.
