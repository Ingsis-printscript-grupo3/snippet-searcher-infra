# ADR-011: Re-evaluación: los snippets que dejan de ser válidos quedan marcados, y se vuelven a correr los tests

- **Estado**: aceptada (2026-11-29)
- **Implementación**: postergada, junto con ADR-010.
- **Resuelve**: el resto de E4 en `auditoria/01-faltantes.md` (F24): qué hace la re-evaluación con cada snippet.
- **Depende de**:
  - ADR-010: cómo se dispara la re-evaluación.
  - ADR-009: las violaciones de tipo `PARSE`.

## Contexto

- **El doc de arquitectura** (§8.3) ya decía: *"Los inválidos quedan `NON_COMPLIANT` con la violación del parser, no se borran."*
- **El kit de la UI conoce cuatro estados** de cumplimiento: `pending`, `failed`, `not-compliant` y `compliant` (`ui@8ac3338:src/utils/snippet.ts:4-8`).
- **Los tests de cada snippet guardan su estado**: `PENDING`, `PASSED`, `FAILED` o `ERROR` (`ss/test/SnippetTest.kt:31-35`).
  - Al editar un snippet, sus tests se encolan en `test-requests` (historia 16).
  - Correr un test a mano desde la UI es sincrónico, por HTTP.
- **Cómo trabaja el worker de printscript-service:**
  - Es un solo hilo que cada ~250 ms toma hasta 10 mensajes de cada stream (`ps/streams/RedisStreamRunner.kt:51,167`).
  - Estimado sin medir: unos 20 a 40 mensajes por segundo por stream.
  - PrintScript no tiene loops (`let`, `const`, `println`, `if`/`else`, `readInput`), así que toda ejecución termina rápido.
- **Los streams de Redis nunca se recortan.**
  - `StreamProducer` hace `XADD` sin `MAXLEN` (`ps/streams/StreamProducer.kt:25`), y snippet-service tampoco recorta.
  - Cada mensaje queda guardado para siempre, con el contenido del snippet adentro.
  - Redis tiene un límite de 256 MB en el stack (`docker-stack.yml`, `x-db-deploy`).

## Decisión 1: qué pasa con un snippet que deja de ser válido

| | 1. Queda y se marca "no cumple" | 2. Estado nuevo "inválido" | 3. Borrarlo o bloquearlo |
|---|---|---|---|
| ¿El usuario pierde algo? | No | No | Sí |
| ¿Dónde se ve que ya no es válido? | En el detalle: violación de tipo `PARSE` con su línea | En el listado y en el detalle | Ya no está |
| ¿Hay que tocar el kit? | No | Sí: tipos, columna y contrato | No |

**Se elige la 1.**
- El snippet queda guardado como `NOT_COMPLIANT` (`not-compliant` en la UI), con el error del parser guardado como violación de tipo `PARSE`, con su mensaje y su posición (ADR-009).
- El dueño lo ve en el detalle y lo puede editar para arreglarlo.

## Decisión 2: si se vuelven a correr los tests

| | 1. No correrlos | 2. Correrlos todos | 3. Marcarlos pendientes |
|---|---|---|---|
| ¿El estado del test es cierto? | No: puede decir "pasó" cuando ya no pasa | Sí | Dice "no se sabe" |
| ¿El dueño se entera solo? | No | Sí | No |
| Carga extra | Ninguna | Una ejecución corta por test | Ninguna |

**Se elige la 2.**
- En el fan-out del job `REEVALUATE`, además del lint de cada snippet, se encola un `test-requests` por cada uno de sus tests. Es el mismo camino que ya usa la historia 16.
- Esos pedidos van con `jobId = null`: no cuentan para el progreso del job, que se mide por el lint de cada snippet.
- El resultado actualiza el `snippet_test` correspondiente, por `testId`.
- Si el snippet dejó de ser válido, sus tests no se pueden ejecutar y quedan en `ERROR` con el error del parser. También es cierto.

**Condición previa, para cualquier opción: recortar los streams.**
- Todo `XADD` de los dos servicios recorta el stream, sea por largo aproximado (`MAXLEN ~ N`) o por antigüedad (`MINID ~`, Redis 7 lo soporta).
- El límite tiene que superar la cola más grande que se espere. Si no, se perderían mensajes que todavía nadie leyó.
- Es un arreglo local que hacía falta igual. La re-evaluación solo lo vuelve más urgente, porque manda un mensaje por snippet y otro por test.

## Por qué

- **Nunca se pierde el trabajo del usuario** por algo que él no hizo, que es que cambie la versión del lenguaje.
- **No hay que tocar el kit**: `not-compliant` ya existe y el detalle ya muestra las violaciones (ADR-009).
- **El estado de los tests queda cierto.** Los tests sirven para detectar si cambió el comportamiento, y una versión nueva del intérprete es justamente el caso en que puede cambiar.
- **La carga es chica.** Para 200 snippets con 3 tests cada uno son unos 600 mensajes, es decir, del orden de 15 a 30 segundos estimados.

## Por qué no las otras

- **Un estado nuevo "inválido".** Se vería en el listado, pero obliga a cambiar los tipos y la columna del kit y el contrato. La cátedra pide configurar la UI, no desarrollarla, y el detalle ya muestra el motivo.
- **Borrar o bloquear el snippet.** El usuario pierde su trabajo por un cambio que no hizo.
- **No correr los tests.** El test puede decir "pasó" cuando ya no pasa: muestra algo falso.
- **Marcar los tests como pendientes sin correrlos.** No muestra nada falso, pero obliga al dueño a correrlos a mano para saber, y "re-evaluar" queda a medias.
- **Una cola aparte, de baja prioridad, para la re-evaluación**, o más réplicas de printscript-service. Con estos volúmenes no hace falta. Quedan como salida si la fila molestara: printscript-service no guarda estado, y el consumer group reparte los mensajes entre réplicas.

## Consecuencias

**Costos aceptados**

- **Se forma una fila mientras dura la re-evaluación.** El lint y los tests automáticos de un snippet que alguien edita en ese momento esperan detrás de los que ya estaban. No afecta lo que va por HTTP: validar al crear, correr un test a mano, ejecutar.
- **En el listado, "no cumple reglas de estilo" y "ya no es válido" se ven igual.** La diferencia está en el detalle.
- **Rolling update y tests.** Un test que procesa la réplica vieja en los segundos del rolling update queda con el resultado de la versión anterior hasta su próxima corrida. El reencolado de ADR-010 cubre solo el lint, que es lo que mide el job.

**Qué cambia en el código** (el paso a paso está en `02-arquitectura-objetivo.md`)

- **snippet-service**:
  - En el fan-out de `REEVALUATE` (ADR-010), encolar también los tests de cada snippet, con `jobId = null`.
  - El lint de un snippet inválido guarda la violación `PARSE` (ADR-009) y deja `NOT_COMPLIANT`.
  - Recortar los streams en cada `XADD`.
- **printscript-service**: recortar los streams en cada `XADD` (`StreamProducer`).
- **Docs**:
  - §8.3: agregar que también se corren los tests.
  - §8.4: agregar el límite de recorte de los streams.

## Para la defensa

- **"¿Qué pasa con un snippet que con la versión nueva deja de ser válido?"** No se borra. Queda marcado como que no cumple, y en el detalle se ve el error del parser con su línea, así el dueño lo puede arreglar.
- **"¿Se vuelven a correr los tests?"** Sí. Una versión nueva del intérprete puede cambiar el comportamiento, y los tests están para detectarlo. Se encolan por el mismo camino que cuando se edita un snippet.
- **"¿Eso no sobrecarga el sistema?"** Son ejecuciones cortas, porque PrintScript no tiene loops. Para cientos de snippets son segundos. Lo que se nota es que la fila tarda un poco más mientras dura; si molestara, se agregan réplicas de printscript-service y Redis reparte.
- **"¿Qué pasa con todos esos mensajes en Redis?"** Cada stream se recorta al publicar, para que Redis no crezca sin límite.
