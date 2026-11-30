# ADR-015: La traza de New Relic cruza Redis, y el camino feliz deja logs

- **Estado**: aceptada (2026-11-29).
- **Implementación**: hecha en el código, en snippet-service#27 y printscript-service#32. Falta verificarla en New Relic después del deploy a dev: los tests prueban que el contexto viaja en el mensaje y que el worker se lo entrega al agente, pero no pueden probar lo que hace el agente de verdad. Lo que quedó, en qué difiere del plan y cómo se prueba está en la sección [Implementación](#implementación).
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

## Implementación

**Un ejemplo primero.** En la UI de dev cambio una regla de formato de PrintScript, por ejemplo el espacio alrededor del `=`, y tengo tres snippets en PrintScript.

1. `PUT /rules` llega a snippet-service. Guarda la regla, crea el job y, cuando el mensaje sale a Redis, loguea `Reglas de FORMAT actualizadas, job encolado jobId=…`.
2. El mensaje a `bulk-job-requests` lleva `payload`, como siempre, y además los campos `traceparent` y `newrelic`.
3. snippet-service lo consume en una transacción `RedisStream/bulk-job-requests` que **continúa la traza del `PUT`**. Loguea `Reparto del job jobId=… snippets=3` y, por cada snippet, `Encolado en format-requests snippetId=… jobId=…`.
4. printscript-service toma cada pedido en una transacción `RedisStream/format-requests` y loguea `Formato procesado snippetId=… jobId=… errores=0`.
5. snippet-service aplica cada resultado (`Formato aplicado snippetId=… jobId=…`) y, con el último, `Job terminado jobId=… ok=3 fallidos=0 total=3`.

Todos esos logs tienen el mismo `trace.id`. Desde cualquiera de ellos, "ver la traza" trae los demás, de los dos servicios. Lo mismo vale para los tests de un snippet: `Test encolado` → `Test procesado` → `Test aplicado`.

**La jerga.** El mensaje de Redis es un mapa de campos. El productor le pide al agente los headers de la traza actual (`insertDistributedTraceHeaders`) y los escribe al lado de `payload`. El consumidor abre una transacción por mensaje (`@Trace(dispatcher = true)`) y le devuelve esos campos al agente (`acceptDistributedTraceHeaders(TransportType.Queue, …)`). Es lo que el agente hace solo con los headers HTTP, pero a mano.

### Qué hay en el código

Está en snippet-service#27 y printscript-service#32. En los dos servicios es el mismo código, salvo los logs de negocio. `RedisStreamRunner`, `TraceContext` y sus tests difieren solo en el `package`.

| Pieza | Dónde | Qué hace |
| --- | --- | --- |
| `TraceContext` | `streams/TraceContext.kt` | Interfaz con cuatro métodos: los campos de la traza para un mensaje que sale, la transacción por mensaje, `noticeError` y los atributos. `NewRelicTraceContext` es la implementación de producción |
| Productor | `streams/StreamProducer.kt` | Escribe `traceContext.outgoingFields() + payload`. Sin traza o sin agente, los campos vienen vacíos y el record queda como antes |
| Runner | `RedisStreamRunner.processRecord` | Cada mensaje, nuevo o reclamado a un worker caído, corre en `inMessageTransaction(stream, campos)`. Un fallo pasa por `noticeError` antes del log. Un record sin `payload` deja un `warn` (antes se descartaba sin log) |
| DLQ | `RedisStreamRunner.moveToDlq` | Copia **todos** los campos del record original, no solo `payload`. Si el recorte lo borró, deja un `warn` con el id |
| Logs de camino feliz | snippet-service: `SnippetService`, `RuleService`, `TestTriggerService`, `BulkJobFanOutService`, `BulkJobResultService`, `JobTrackingStore`. printscript-service: `WorkerHandlers` | `info` con `snippetId`, y `jobId` o `testId` si hay. Solo ids y estados, nunca el código del snippet ni las reglas |
| Atributos | handlers de cada stream (`job/StreamConsumers.kt`, `streams/WorkerHandlers.kt`) y `RuleService` | `snippetId`, `jobId` y `testId` en la transacción, para buscar trazas por snippet |
| Dependencia | `build.gradle.kts` | `com.newrelic.agent.java:newrelic-api:9.5.0`, la misma versión que el agente de los Dockerfiles |

El JSON de `payload` no cambió: el diff no toca `StreamMessages.kt`, donde están los mensajes.

### En qué difiere del plan de arriba

1. **La DLQ no pasa por el productor**: `moveToDlq` hace el `XADD` con los campos del record original. Si pasara por el productor, escribiría la traza del hilo que mueve el mensaje (un poll, sin transacción), no la del pedido original. Costo: ahora hay dos lugares que hacen `XADD`. Si el recorte de ADR-011 (`MAXLEN`) se agrega en el productor, hay que agregarlo también ahí.
2. **No hay una implementación "que no hace nada" en el código de producción.** La de New Relic, sin agente, ya no hace nada. Los tests del runner que existían la usan y siguen pasando: esa es la prueba de "sin agente funciona igual". Para verificar la traza, los tests usan `RecordingTraceContext`, que anota en qué transacción pasó cada cosa. Una implementación vacía no dejaría verificar nada.
3. **Los atributos los ponen los handlers, no los servicios.** `SnippetService` y `BulkJobResultService` ya tienen seis dependencias y detekt (`LongParameterList`) corta en siete. Los handlers ya tienen el mensaje parseado. En los pedidos HTTP sobre un snippet, el id está en el log `Snippet creado` o `Snippet actualizado` de esa misma traza.
4. **"Encolado" se loguea cuando el `XADD` pasó de verdad**: `publishAfterCommit` recibe un callback que corre después de publicar. Si se logueara al registrar la publicación y la transacción hiciera rollback, el log diría algo que no pasó.
5. **"Job terminado" sale una sola vez**: `BulkJob.closeIfResolved()` ahora dice si el job se cerró recién ahora. En un reparto repetido el job puede llegar ya cerrado.

### Cómo se probó, y qué falta probar

- **`./gradlew check` en verde** en los dos servicios: ktlint, detekt, tests y JaCoCo ≥ 80 %.
- **Tests nuevos en `RedisStreamRunnerTest`**, contra Redis real e iguales en los dos servicios:
  - un mensaje publicado dentro de una traza se procesa en una transacción que la continúa;
  - los campos viajan al lado de `payload`, que queda igual;
  - sin el agente, el mensaje sale solo con `payload`;
  - un mensaje reclamado a un worker caído también continúa su traza;
  - un fallo se marca como error de su transacción;
  - la DLQ conserva la traza;
  - hacer poll sobre un stream vacío no abre transacciones.

  En printscript-service, además, un test verifica que el worker deja los ids del mensaje como atributos.
- **Mutaciones**: se rompió el código a propósito cuatro veces y en cada caso algún test se puso en rojo:
  - el productor sin los campos de traza;
  - el runner sin pasarle los campos al agente;
  - la DLQ copiando solo `payload`;
  - sin `noticeError`.
- **No verificado, porque solo se ve con el agente corriendo en New Relic**:
  - que el agente instrumente `@Trace` en la clase Kotlin;
  - que los `XADD` de `publishAfterCommit` salgan con la transacción HTTP todavía activa;
  - el nombre exacto con que APM muestra las transacciones (debería ser `OtherTransaction/RedisStream/<stream>`);
  - si el muestreo o el límite de spans esconden partes de una traza grande (un job con muchos snippets).
  - si New Relic agrupa la transacción HTTP de `PATCH /snippets/{id}` por la ruta o por la URL con el id (por eso los ids van en los logs).

  Se confirma con el guion de abajo.

### Guion de demo en dev (después del deploy)

1. **Disparar la traza.** En la UI de dev, con un usuario que tenga dos o tres snippets en PrintScript: Reglas de formato → cambiar una regla → guardar.
2. **Encontrar el primer log.** New Relic → Logs, buscar `"Reglas de FORMAT actualizadas"`. Abrir el log: tiene `jobId` en el texto y el atributo `trace.id`.
3. **Ver todos los logs de esa traza.** Clic en el `trace.id` (o filtrar `trace.id:"<valor>"`). Los logs vienen de `snippet-service-dev` y `printscript-service-dev` (`entity.name`). Tienen que aparecer, en orden: `Reglas de FORMAT actualizadas` → `Reparto del job` → `Encolado en format-requests` (uno por snippet), los de snippet-service → `Formato procesado` (uno por snippet), los de printscript-service → `Formato aplicado` → `Job terminado`. La misma consulta en NRQL:

   ```sql
   SELECT timestamp, entity.name, message FROM Log WHERE trace.id = '<valor>' SINCE 1 hour ago ORDER BY timestamp
   ```
4. **La traza en APM.** Desde el log, "ver traza distribuida": el `PUT /rules` de snippet-service y debajo los spans `RedisStream/bulk-job-requests`, `RedisStream/format-requests` (printscript-service) y `RedisStream/format-results`.
5. **Al revés, desde un log del worker.** En Logs, buscar `"snippetId=<id de uno de los snippets>"`, elegir el `Formato procesado` de printscript-service y seguir su `trace.id` hasta el `PUT /rules` original.
6. **Variante con tests.** Editar el código de un snippet que tenga tests y seguir `Test encolado` → `Test procesado` → `Test aplicado`, todos con el `trace.id` del `PATCH`.

Si en el paso 3 solo aparecen los logs de snippet-service del `PUT`, el contexto no está cruzando Redis. Primero mirar si el mensaje lleva los campos (`XRANGE format-requests - + COUNT 1` en el Redis de dev) y después si el worker tiene transacciones `RedisStream/…` en APM.

### Por qué no las otras (en la implementación)

- **Llamar a `NewRelic` directo en el runner y el productor, sin interfaz.** Es menos código, pero sin el agente las llamadas no hacen nada y no hay forma de testear que el contexto viaje. Con `TraceContext`, el test pone un agente falso que anota y verifica comportamiento: qué campos llegaron a Redis y en qué transacción corrió el handler.
- **Que el runner parsee el `payload` para sacar el `snippetId`.** El runner es genérico: lo comparten todos los streams de los dos servicios, y no sabe qué forma tiene cada mensaje. Los handlers sí, y son los que ponen los ids.
- **Mover a la DLQ con el productor**, como antes: escribiría la traza equivocada (la del poll) en vez de la original. Ver "En qué difiere del plan".
- **Un `RedisStreamProducerTest` con un Redis aparte.** Los tests del productor quedaron en `RedisStreamRunnerTest`, que ya levanta el contenedor. Así, el test de punta a punta (productor → Redis → runner) usa las clases de verdad y no un record armado a mano.

### Para la defensa (implementación)

- **"Muéstrenme dónde viaja el id."** En `StreamProducer.publish`, la línea que suma `traceContext.outgoingFields()` al mapa del `XADD`. Del otro lado, `RedisStreamRunner.processRecord` le pasa esos campos a `inMessageTransaction`. Se ve en Redis con `XRANGE <stream> - + COUNT 1`.
- **"¿Cómo saben que anda, si en los tests no hay New Relic?"** Los tests usan un *spy* del agente (`RecordingTraceContext`, un doble que además anota cómo lo llamaron) y Redis de verdad: se dobla lo que no controlamos, el agente, y lo nuestro se usa de verdad. Verifican que los campos lleguen al record y que el handler corra dentro de una transacción que los recibió. Además rompimos el código a propósito cuatro veces y algún test se puso en rojo en cada caso. Lo que hace el agente con esos campos solo se ve en New Relic, y lo mostramos en dev.
- **"¿Qué pasa con un mensaje que se va a la DLQ, o que reclama otro worker?"** Los dos conservan la traza: la DLQ copia todos los campos, y el reclamo pasa por el mismo `processRecord`. Los dos casos tienen test.
- **"¿Por qué el log de 'encolado' está en un callback?"** Porque el mensaje sale recién después del commit. Si la transacción hace rollback no sale, y un log escrito antes mentiría.
