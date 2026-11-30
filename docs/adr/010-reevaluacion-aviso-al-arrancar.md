# ADR-010: Re-evaluación con cada versión nueva del parser: printscript-service avisa al arrancar

- **Estado**: aceptada (2026-11-29)
- **Implementación**: postergada. printscript-service no publica `language-events` y snippet-service no re-evalúa al cambiar la versión del parser.
- **Resuelve**: E4 de `auditoria/01-faltantes.md` (F24), en la parte de cómo se detecta la versión nueva. Qué pasa con los snippets que dejan de ser válidos se decide en ADR-011.
- **Confirma**, con un ajuste: `docs/01-arquitectura.md` §8.2 y §8.3. Ya describían el stream `language-events`, `evaluated_with` y el job `REEVALUATE`.
- **Se relaciona con**: ADR-009. El deploy de printscript-service con la librería nueva es el primer caso real.

## Contexto

- **Qué pide la consigna**: *"Con cada versión nueva del parser del lenguaje, se deberán re-evaluar y validar todos los snippets."*
- **No hay nada implementado.** En el código no existen `language-events`, `evaluated_with`, `engineVersion` ni un job `REEVALUATE`.
- **Lo que sí existe, y se reusa**, es el mecanismo de los trabajos masivos de las historias 12 y 15:
  - `bulk_job` y `bulk_job_item`.
  - El fan-out por `bulk-job-requests`.
  - Los workers que consumen `lint-requests` y publican en `lint-results`.
  - La aplicación idempotente de resultados, por item y por `snippetVersion`.
- **Ese mecanismo tiene hoy dos fallas** (F19 a y b):
  - La cola de mensajes fallidos (DLQ) de snippet-service no funciona: un mensaje que siempre falla se reintenta para siempre.
  - Un job puede quedar en `RUNNING` para siempre.
- **El fan-out actual es por usuario.** Pide a permission-service los snippets OWNED de quien cambió sus reglas (`ss/job/BulkJobFanOutService.kt:37`). La re-evaluación es del sistema, no de un usuario: recorre todos los snippets del lenguaje.
- **snippet-service ya sabe de quién es cada snippet** (`Snippet.ownerId`), así que puede lintear cada uno con las reglas de su dueño.
- **El deploy hace rolling update con `start-first`** (`docker-stack.yml`, `x-app-deploy`). Durante unos segundos conviven la réplica vieja y la nueva de printscript-service.

## Opciones

| | A. Aviso al arrancar | B. snippet-service pregunta cada tanto | C. A mano |
|---|---|---|---|
| Qué es | Al arrancar, printscript-service publica `{language, engineVersion}` en el stream `language-events`. snippet-service lo consume y lanza la re-evaluación | snippet-service consulta `GET /versions` cada X minutos y compara con la última versión conocida | Después del deploy, alguien (o el CD) llama a un endpoint de administración |
| ¿Arranca solo? | Sí, apenas arranca la versión nueva | Sí, con la demora del intervalo | No |
| Qué agrega | Un stream en Redis, que ya está | Un endpoint, un timer y guardar la última versión vista | Un endpoint de administración protegido |
| Riesgo | Avisos repetidos (réplicas, reinicios) | Consultas en vano y demora | Que nadie se acuerde. Si lo hace el CD, el deploy queda atado a una regla de negocio |

## Decisión

**Opción A.**

**Qué versión se informa (`engineVersion`):**
- Es la versión de la librería PrintScript con la que corre printscript-service, por ejemplo `1.3.0`.
- Sale del build, no se escribe a mano: Gradle copia la versión de la dependencia a un recurso de la aplicación.

**El aviso:**
- Cuando cada réplica de printscript-service termina de arrancar (`ApplicationReadyEvent`), hace `XADD language-events {language: "printscript", engineVersion}`.

**`engineVersion` también viaja en cada resultado:**
- En los mensajes de `lint-results`, `format-results` y `test-results`, y en la respuesta de `POST /lintings`, que snippet-service usa al crear y al actualizar.
- snippet-service lo guarda en `snippet.evaluated_with` cada vez que aplica un lint.

**snippet-service, al consumir `language-events`:**
1. Si no hay un job `REEVALUATE` **en curso** para ese lenguaje y esa `engineVersion`, crea el `bulk_job` `REEVALUATE`, con `user_id = null` y su `engine_version`.
2. **El consumidor no hace el fan-out.** Encola un mensaje en `bulk-job-requests` con el id del job, que es el mismo camino durable de las historias 12 y 15: el mensaje se confirma recién al final, se re-entrega si el servicio se cae, y el fan-out es idempotente.
3. Si ya había un job en curso para esa versión, no crea otro, pero **vuelve a encolar su fan-out**. Como es idempotente, repetirlo no duplica nada.
   - Así se cubren los avisos repetidos por dos réplicas o un reinicio.
   - Y si snippet-service se cayó justo entre crear el job y encolarlo, el próximo aviso lo destraba.
4. **El fan-out**, como consumidor de `bulk-job-requests`, toma los snippets de ese lenguaje cuyo `evaluated_with` es distinto de esa versión o es `null`.
   - Encola un `lint-requests` por cada uno, con las reglas de su dueño (`Snippet.ownerId`). El lint incluye la validación de sintaxis.
   - No pasa por permission-service.
5. Si no hay ninguno, el job queda `DONE` con `total = 0`. Por eso un aviso repetido después de terminar no cuesta nada.
6. Si un item se pierde y el job queda `RUNNING`, lo cierra el arreglo de F19 b, que pone un tiempo máximo a los jobs. Por eso F19 b es un prerrequisito.

**Rolling update:**
- Mientras conviven las dos réplicas, un pedido de la re-evaluación puede caerle a la vieja.
- Al aplicar el resultado de un item `REEVALUATE`, si su `engineVersion` no es la del job, el item no se cierra: se vuelve a encolar.
- Se vuelve a encolar **a lo sumo 3 veces**. Después, el item queda `FAILED`, para que un desfasaje que no se resuelve no deje el job abierto para siempre.

**Visibilidad:** los jobs `REEVALUATE` no se exponen por `GET /jobs/{id}`, que sigue devolviendo solo los jobs del usuario.

**Antes de implementar esto**, hay que arreglar F19 a y b (la DLQ de snippet-service y los jobs que quedan en `RUNNING`). Este job recorre todos los snippets, y un mensaje que siempre falla lo trabaría.

**Ajuste al doc §8.3:** el doc ignoraba el aviso si existía un `REEVALUATE` para esa versión "en cualquier estado". Acá, si hay uno **en curso**, no se crea otro, pero se vuelve a encolar su fan-out. Además, el fan-out se filtra por `evaluated_with`. Así, volver atrás a una versión anterior también re-evalúa: los snippets tienen otro `evaluated_with`.

## Por qué

- **Arranca solo, apenas está la versión nueva.** Cumple "con cada versión nueva" sin depender de que alguien se acuerde.
- **No agrega infraestructura.** Redis y los consumer groups ya están, y el job reusa el mecanismo de las historias 12 y 15.
- **No se pierde el aviso.** Si snippet-service está caído, el mensaje lo espera en el stream y se procesa cuando vuelve.
- **Repetirlo no tiene costo.** Varias réplicas o un reinicio generan avisos repetidos. Esos avisos no crean otro job: vuelven a encolar un fan-out idempotente, o terminan con `total = 0`.
- **Era lo que prometía el doc de arquitectura.**

## Por qué no las otras

- **B. Preguntar cada tanto.**
  - Hay que elegir un intervalo: o se pregunta muy seguido y casi siempre en vano, o la re-evaluación arranca tarde.
  - Agrega un endpoint y un timer para algo que el propio servicio puede avisar en el momento justo.
- **C. A mano o desde el CD.**
  - La consigna habla de "cada versión nueva": dejarlo a la memoria de alguien hace que tarde o temprano no se haga.
  - Si lo llama el CD, el pipeline de deploy pasa a saber de reglas del negocio, y además tendría que autenticarse contra un endpoint de administración.
- **Comparar al leer: re-evaluar un snippet recién cuando alguien lo abre.**
  - No cumple "todos": los que nadie abre nunca se re-evalúan.
  - El listado mostraría un estado viejo.
- **Re-evaluar en cada arranque, sin mirar la versión.** Cada reinicio relintearía todo. El filtro por `evaluated_with` lo evita.

## Consecuencias

**Costos aceptados**

- **Un job del sistema convive con los de los usuarios.** `bulk_job.user_id` pasa a aceptar `null`, y las consultas de `GET /jobs` tienen que excluir esos jobs.
- **La re-evaluación carga a los workers** en proporción a la cantidad de snippets. Usa la misma cola que los jobs de los usuarios, así que esos jobs pueden demorarse mientras dura.
- **La primera vez re-evalúa todo**: al crear la columna, `evaluated_with` empieza en `null` para todos los snippets. Es lo esperado, y coincide con el deploy de la librería nueva (ADR-009).

**Qué cambia en el código** (el paso a paso está en `02-arquitectura-objetivo.md`)

- **printscript-service**:
  - La versión de la librería, inyectada desde Gradle.
  - Un publicador de `language-events` que se dispara al arrancar.
  - `engineVersion` en `lint-results`, `format-results`, `test-results` y en la respuesta de `/lintings`.
- **snippet-service**:
  - Migración de Flyway: `snippet.evaluated_with` (nullable), `bulk_job.user_id` nullable, `bulk_job.engine_version` y el tipo de job `REEVALUATE`.
  - Un consumidor de `language-events`.
  - Un fan-out por lenguaje y `evaluated_with`, usando `ownerId`.
  - Al aplicar el lint, guardar `evaluated_with` y volver a encolar el item si la versión no coincide.
  - Excluir los jobs `REEVALUATE` de `GET /jobs/{id}`.
  - Antes de todo esto: arreglar F19 a y b.
- **infra**: nada. El stream y el consumer group los crea la aplicación.
- **Docs**: §8.2 y §8.3, con el ajuste de cuándo se ignora el aviso.

## Para la defensa

- **"¿Cómo se entera el sistema de que hay una versión nueva del parser?"** Cuando printscript-service arranca, publica en Redis qué versión de PrintScript tiene. snippet-service lo lee y, si hay snippets evaluados con otra versión, lanza un trabajo que los relintea a todos, cada uno con las reglas de su dueño.
- **"¿Y si hay dos réplicas, o el servicio se reinicia?"** Llegan avisos repetidos. Si ya hay una re-evaluación en curso para esa versión, no se crea otra: se vuelve a encolar su fan-out, que no duplica nada. Si ya terminó, no queda ningún snippet con otra versión y el trabajo termina vacío.
- **"¿Y si snippet-service está caído cuando sale el aviso?"** El aviso queda en el stream y se procesa cuando vuelve. Es la ventaja de un stream con consumer group frente a un pub/sub.
- **"¿Y si snippet-service se cae en medio de la re-evaluación?"**
  - El fan-out va por `bulk-job-requests`, que se confirma recién al final y se re-entrega si el servicio se cae. Además, el fan-out es idempotente, así que repetirlo no duplica nada.
  - Si se cae justo después de crear el job, el próximo aviso vuelve a encolar su fan-out.
  - Si un item se pierde, el tiempo máximo de los jobs (F19 b) lo cierra.
- **"¿Por qué no lo dispara el CD?"** Porque el deploy no tendría que conocer reglas del negocio, y porque así funciona igual con cualquier forma de deployar, incluido un rollback.
