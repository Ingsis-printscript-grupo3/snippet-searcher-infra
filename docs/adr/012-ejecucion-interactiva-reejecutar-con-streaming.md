# ADR-012: Ejecución interactiva y output en vivo: re-ejecutar con los inputs acumulados, transmitiendo la salida línea por línea

- **Estado**: aceptada (2026-11-29)
- **Implementación**: parcial (2026-11-30). Se implementó la opción B (printscript-service#36, snippet-service#31 y printscript-ui#16) (re-ejecutar con respuesta completa) para la historia 10 y para "ejecutar un snippet". El streaming de la opción C sigue pendiente. Ver la [enmienda](#enmienda-2026-11-30-primero-la-opción-b).
- **Resuelve**: E5 de `auditoria/01-faltantes.md` (F16, F17 y F23): historias 9 y 10, y ejecutar un snippet.
- **Resuelve también**: el conflicto que dejó abierto `docs/01-arquitectura.md` §12.5, que decía que la historia 10 exigía una sesión con estado, y que eso chocaba con un printscript-service sin estado.
- **Depende de**:
  - ADR-003: el token viaja como en cualquier pedido.
  - ADR-004: todo pasa por `/api` y nginx.

## Contexto

**Qué piden las historias:**
- **Historia 9**: correr un test y *"ver el output del test a medida que es evaluado"*.
- **Historia 10**: ejecutar *"proporcionando los inputs a medida que hacen falta y viendo los outputs a medida que son impresos"*.
- Las dos estaban postergadas para más adelante en la cursada (`docs/02-user-stories.md`). El documento de casos de uso de la cátedra dice que *"más tarde en la cursada"* se ve cómo implementar las historias 9, 10, 12 y 15. La consigna, en cambio, lista *ejecutar* un snippet entre los casos de uso que se deben soportar.

**Qué hay hoy:**
- printscript-service junta todo el output y responde al final (`CollectingOutput`, `ps/common/Outputs.kt:11-17`), con todos los inputs de entrada (`QueueInput`).
- En la UI, el botón Run solo cambia el ícono, con el tooltip "Run (not available yet)" (`SnippetDetail.tsx`).
- La pantalla de ejecución del kit solo repite lo que se escribe (`SnippetExecution.tsx`).

**Qué trae el kit de la cátedra (la UI):**
- `SnippetExecution.tsx` viene con TODOs y el comentario *"Here you should provide all the logic to connect to your sockets"*. Es una sugerencia, no un requisito escrito.
- Para los tests, `testSnippet()` devuelve solo `"success" | "fail"` (`queries.tsx:105`).

**Qué ofrece la librería:**
- `Output.emit(line)` se llama en cada `println`, así que el output se puede mandar a medida que sale.
- `InputProvider.readInput(prompt)` recibe el mensaje del `readInput`. Si devuelve `null`, la ejecución corta con `MissingInputError`.
- Esto vale en la 1.2.0, a la que se migra por ADR-009.

**Qué dicen las consignas y la teoría:**
- **PrintScript 1.1 no tiene loops, ni azar, ni funciones de hora.** Tiene `let`, `const`, `boolean`, `if`/`else`, `readInput` y `readEnv` (consigna de PrintScript, segunda parte).
- **`readEnv` corre con un entorno vacío** (`MapEnvProvider()`). Por eso, **con los mismos inputs, un programa siempre imprime lo mismo.**
- **La consigna de PrintScript, parte 1**, dice que las fuentes pueden ser muy extensas y que *"la información entre los mismos va fluyendo"*.
- **12-factor** (`theory/06-automatizacion-y-entrega.pdf`):
  - VI: no guardar estado en memoria entre pedidos.
  - IX: al apagarse, terminar o devolver el trabajo en curso.
- **Los apuntes de Snippet Searcher** describen al servicio de PrintScript como *"stateless"*.

**Qué hace nginx con esto:**
- No ejecuta nada ni guarda sesiones. Sí puede dejar pasar una respuesta "en vivo": por defecto junta la respuesta del servicio antes de mandarla, pero si el servicio responde con el header `X-Accel-Buffering: no`, pasa cada pedazo apenas llega.
- Existe el módulo Nchan, que convierte a nginx en un servidor de mensajes en vivo, pero no viene en la imagen oficial.

## Antecedentes en otros grupos

Relevados el 2026-11-29.

- **TEF-Austral (Language-Service y Snippet-Service)** implementó la opción A:
  - WebSocket UI → snippet-service (un proxy que valida el JWT por query param, chequea permisos y pide un token M2M) → Language-Service.
  - Un hilo y una `BlockingQueue` por ejecución.
  - Los mensajes `Output`, `InputRequest`, `InputResponse`, `ExecutionFinished` y `Error`.
  - Tiene `setAllowedOrigins("*")` en Language-Service, y no limita ni el tiempo ni la cantidad de hilos.
- **IngsisPrintScript** ejecuta con todos los inputs juntos al principio. No cumple las historias 9 ni 10, así que no sirve como referencia.

## Opciones

| | A. Sesión con WebSocket | B. Re-ejecutar, respuesta completa | C. Re-ejecutar con streaming |
|---|---|---|---|
| Qué es | El programa queda pausado en printscript-service esperando cada input. Una conexión abierta lleva el output y los inputs | En cada input se re-ejecuta todo con los inputs acumulados, y la respuesta llega completa hasta el próximo `readInput` | Igual que B, pero la respuesta llega línea por línea a medida que el programa imprime (SSE sobre HTTP) |
| ¿El output llega línea por línea? | Sí | No, de a tramos | Sí |
| ¿El servidor guarda estado? | Sí, mientras dura la conexión | No | No |
| Autenticación | Hace falta otro mecanismo: el navegador no manda headers en un WebSocket | El token de siempre | El token de siempre (con `fetch`) |
| nginx | Configurar WebSocket | Nada | Nada: el servicio manda `X-Accel-Buffering: no` |
| ¿Sigue la sugerencia del kit (sockets)? | Sí | No | No |
| Trabajo | Alto | Bajo | Medio |

## Decisión

**Opción C: re-ejecutar con los inputs acumulados, transmitiendo la salida línea por línea.**

**printscript-service: `POST /executions/stream`**
- Recibe `{ language, version, content, inputs: [...], skip }` y responde `text/event-stream`.
- Ejecuta el programa **desde el principio**:
  - Los `readInput` toman los `inputs` en orden.
  - Cada `println` se manda al momento como evento `output`, con su número de orden.
  - Los primeros `skip` eventos no se mandan, porque el cliente ya los tiene.
- Si se acaban los inputs, el `InputProvider` guarda el mensaje del `readInput` y corta. Último evento: `input-request { prompt }`.
- Los otros eventos finales posibles son `finished` y `error { message, line, column }`.
- Tiene un **tiempo máximo por pedido** (como los 10 s del test sincrónico, §8.4) y un máximo de inputs por pedido.

**snippet-service: `POST /api/snippets/{id}/executions`**
- Con el Bearer de siempre. Chequea que el usuario tenga permiso de lectura, toma el contenido del bucket, llama a printscript-service y **reenvía la transmisión** tal como llega.
- Responde con `X-Accel-Buffering: no`, para que nginx no junte la respuesta. Ninguna otra respuesta cambia.
- El pedido lleva la versión del snippet (`snippetVersion`). Si el snippet cambió entre un input y el siguiente, responde `error` ("el snippet cambió, ejecutá de nuevo"), en lugar de mezclar dos versiones.

**Historia 9 (tests):**
- Correr un test usa la misma transmisión. Como los inputs del test se conocen de antemano, una sola ejecución manda cada línea en vivo.
- El evento `finished` trae el resultado: pasó o no, con lo esperado y lo obtenido.
- Los tests automáticos de la historia 16 y de la re-evaluación (ADR-011) siguen por Redis, porque nadie los mira en vivo.

**UI:**
- `SnippetExecution.tsx` implementa sus TODOs con `fetch` y lee la respuesta a medida que llega. `EventSource` no sirve, porque no permite POST ni mandar el header `Authorization`.
- Guarda los inputs dados y cuántos eventos ya mostró (`skip`).
- Al recibir `input-request`, muestra la pregunta. Cuando el usuario contesta, agrega su respuesta a la pantalla y vuelve a pedir.
- Se conecta el botón Run, y la pantalla del test muestra el output.

**El supuesto del que depende todo, escrito:**
- Con los mismos inputs, un programa PrintScript imprime siempre lo mismo.
- Si una versión futura agrega loops, azar, hora, o `readEnv` con el entorno real, esta decisión se revisa (opción A).

## Por qué

- **Cumple el "a medida que" al pie de la letra.** El output llega línea por línea, en los tests y en cada tramo de la ejecución interactiva.
- **printscript-service sigue sin estado**, como lo describen los apuntes de la cátedra:
  - Cumple el factor VI de 12-factor: no queda nada en memoria entre pedidos.
  - Cumple el factor IX: un deploy corta, como mucho, un pedido en curso, y el usuario vuelve a ejecutar.
  - Funciona con cualquier cantidad de réplicas.
- **Si el usuario nunca contesta, no pasa nada.** No queda ningún hilo esperando. Es la falla principal de la implementación de TEF-Austral.
- **La seguridad no cambia.** El token viaja como en cualquier pedido, y no se abren orígenes.
- **Resuelve el conflicto del doc (§12.5)** sin elegir entre "sin estado" y "en vivo".
- **El trabajo es medio**: más que B, bastante menos que A.

## Por qué no las otras

- **A. Sesión con WebSocket.**
  - Es lo que sugiere el kit y lo que hizo TEF-Austral. Su implementación muestra el costo:
    - un hilo y una `BlockingQueue` por ejecución, que quedan esperando mientras el usuario no conteste;
    - cinco tipos de mensaje;
    - el JWT por query param, que queda en los logs de nginx;
    - `setAllowedOrigins("*")`;
    - sin límite de tiempo ni de hilos.
  - Hacerlo bien implica resolver todo eso: autenticar en el primer mensaje, poner tiempos máximos, limitar sesiones y cerrar prolijo en cada deploy. Además, hay que configurar nginx para WebSocket y mantener dos conexiones (UI ↔ snippet-service ↔ printscript-service).
  - Lo que A da y C no: no re-ejecuta en cada input. Con PrintScript, re-ejecutar tarda milisegundos y da lo mismo, así que no compensa.
- **B. Re-ejecutar con respuesta completa.** Es lo más simple, pero el output llega de a tramos: todo junto hasta el próximo `readInput`. No cumple el "a medida que" al pie de la letra.
- **Mandar todos los inputs al principio, como IngsisPrintScript.** No es interactivo: el usuario tiene que adivinar de antemano qué le van a pedir. No cumple la historia 10.
- **El módulo Nchan de nginx.** Hay que armar una imagen propia de nginx, y printscript-service igual tiene que ejecutar y publicar cada línea. Suma una pieza poco común para ahorrar poco.
- **`EventSource` en la UI.** Solo hace GET, y no deja mandar el token en un header. Habría que mandarlo en la URL, que es el mismo problema que tiene TEF-Austral.

## Consecuencias

**Riesgos y costos aceptados**

- **No sigue la sugerencia del kit (sockets).** Queda pendiente confirmar con la cátedra que se acepta la ejecución interactiva sin WebSocket, re-ejecutando con los inputs acumulados y, por ahora, sin transmitir la salida (ver la enmienda).
- **Depende de que el programa dé siempre lo mismo.**
  - `readEnv` tiene que seguir con un entorno vacío, y el lenguaje no puede tener hora ni azar.
  - Si eso cambia, la re-ejecución podría mostrar una salida distinta de la que el usuario ya vio.
  - Lo cubre un test de printscript-service (`ExecutionServiceTest`): ejecutar dos veces con los mismos inputs da la misma respuesta.
- **No repetir la salida al re-ejecutar.** Lo resuelve `skip`: el servidor ejecuta todo, pero no manda lo que el cliente ya tiene. Si la UI calcula mal `skip`, se verían líneas repetidas o faltantes, así que lleva un test propio.
- **El costo crece con el tamaño del programa y la cantidad de inputs**, porque cada input re-ejecuta desde el principio. La consigna de PrintScript contempla fuentes muy extensas. Con snippets normales son milisegundos, y el tiempo máximo por pedido acota el peor caso.
- **El usuario puede notar una pausa breve** después de contestar, mientras se re-ejecuta hasta donde estaba. Con snippets normales no se percibe.

**Qué cambia en el código** (el paso a paso está en `02-arquitectura-objetivo.md`)

- **printscript-service**:
  - `POST /executions/stream`.
  - Un `Output` que manda cada línea al momento.
  - Un `InputProvider` sobre los inputs acumulados que, al quedarse sin datos, guarda el `prompt` y corta.
  - `skip`, tiempo máximo y máximo de inputs.
  - Tests, incluido el de que todo sale igual.
- **snippet-service**:
  - `POST /api/snippets/{id}/executions`, con permiso de lectura y `snippetVersion`, que reenvía la transmisión con `X-Accel-Buffering: no`.
  - Correr un test pasa a transmitir en vivo y a cerrar con el resultado.
- **printscript-ui**:
  - `SnippetExecution.tsx`, con `fetch` y lectura progresiva.
  - El botón Run descomentado.
  - El output visible en la pantalla del test.
- **snippet-searcher-infra**: nada. Si el header no alcanzara, `proxy_buffering off` en `location /api/`.
- **Docs**: `docs/01-arquitectura.md` §12.5 (el conflicto queda resuelto) y Anexo B (endpoints nuevos).

## Para la defensa

> Esta sección describe la opción C completa. Hoy está implementada la B: lo que se puede decir en la defensa sobre lo que corre está en la [enmienda](#enmienda-2026-11-30-primero-la-opción-b). En particular, todavía no hay transmisión (SSE) ni tiempo máximo por pedido.

- **"¿Cómo hicieron la ejecución interactiva?"** Cada vez que el usuario contesta un `readInput`, volvemos a ejecutar el programa desde el principio con todas las respuestas que dio, y transmitimos la salida línea por línea. El servidor no guarda nada entre un pedido y otro.
- **"¿Por qué siempre da lo mismo?"** PrintScript no tiene loops, ni azar, ni hora, y `readEnv` ve un entorno vacío. Con los mismos inputs, el programa siempre imprime lo mismo, y re-ejecutarlo tarda milisegundos.
- **"¿Es en vivo de verdad?"** Sí. La respuesta es una transmisión (SSE): cada `println` llega al navegador apenas se ejecuta. nginx no la junta porque el servicio responde con `X-Accel-Buffering: no`.
- **"¿Por qué no WebSocket, si el kit lo sugería?"**
  - Porque obliga a dejar un programa pausado en el servidor por cada usuario, con un hilo esperando: hay que limitarlo, ponerle tiempo máximo y cerrarlo en cada deploy.
  - Además, el navegador no manda el token en un WebSocket. Otro grupo lo hizo así, terminó con el token en la URL y sin límites de hilos.
  - Nosotros logramos lo mismo sin estado.
- **"¿Qué pasa si el usuario nunca contesta?"** Nada. No queda ningún recurso ocupado en el servidor: el próximo pedido llega cuando conteste, y si no contesta, nunca llega.
- **"¿Y si el programa es enorme?"** Cada input lo re-ejecuta, así que cuesta más. Lo acota un tiempo máximo por pedido. Para los snippets de la plataforma son milisegundos. Si el lenguaje agregara loops, cambiaríamos a una sesión con WebSocket.

## Enmienda (2026-11-30): primero la opción B

**Qué pasó.** La consigna pide que el usuario pueda "ejecutar" un snippet, y no se podía: el botón Run solo cambiaba el ícono, y la caja de output repetía lo que se escribía. El test de Cypress "Can run snippets" pasaba igual, porque solo hace clic y mira que exista la caja. Faltaba poco para la entrega, y C toca tres repos con streaming de punta a punta.

**Qué se implementó: la opción B.** Mismo modelo que C (re-ejecutar desde cero con los inputs acumulados, sin estado), pero la respuesta llega completa.

Ejemplo: el snippet es `let n: string = readInput("Nombre?"); println("Hola " + n);`.
1. El usuario aprieta Run. La UI manda `inputs: []`. El programa se frena en el `readInput` y la respuesta dice `waitingForInput: true, inputPrompt: "Nombre?"`.
2. El usuario escribe "Feli". La UI manda `inputs: ["Feli"]`, se re-ejecuta desde el principio, y la respuesta trae `outputs: ["Hola Feli"]` y `waitingForInput: false`.

- **printscript-service, `POST /executions`** (el mismo de siempre, no `/executions/stream`):
  - La respuesta suma `waitingForInput` (booleano) e `inputPrompt` (el texto del `readInput`, que puede ser `""`; por eso hay un booleano aparte).
  - Un `InputProvider` propio guarda el `prompt` cuando se acaban los inputs y corta. Hace falta porque el `Engine` convierte cualquier excepción en un `Failure` genérico, y de ahí no se puede saber por qué cortó.
  - Cuando falta un input, `errors` **sigue trayendo** un error. Así, un test con menos inputs de los que pide el snippet sigue dando ERROR, en la corrida a pedido y en la automática de la historia 16.
- **snippet-service, `POST /snippets/{id}/executions`** (sin `/api`, como el resto hoy, ADR-004):
  - Body `{ inputs: [...] }`. Permiso de lectura: el owner o alguien a quien se lo compartieron. Sin permiso, 404.
  - Ejecuta la **última versión guardada**, como los tests.
  - Si el snippet espera un input, devuelve `errors: []`: para quien ejecuta no es un error, es la pregunta siguiente.
- **printscript-ui**: el botón Run ejecuta y frena (`useSnippetRun`). La caja de output muestra lo impreso, los errores, el `prompt` que espera y los inputs dados. El campo de texto solo se habilita cuando el snippet espera un input.

**Por qué B y no C ahora**
- **B cubre casi toda la historia 10.** Los inputs se piden a medida que hacen falta, y el usuario ve lo que se imprimió antes de cada pregunta. Lo que no cumple al pie de la letra es "a medida que son evaluados": el output llega por tramos, no línea por línea. Como PrintScript tarda milisegundos, en pantalla no se nota.
- **B es el primer paso de C, no un desvío.** El `InputProvider`, el endpoint de snippet-service y el estado de la UI se reutilizan. Lo que C agrega es lo que está en la lista de pendientes de abajo: transmitir cada línea con `skip`, `snippetVersion`, los límites y el streaming de los tests.
- **B no toca nginx ni el formato de respuesta de los tests**, así que no puede romper lo que ya funciona antes de la entrega.

**Qué sigue pendiente de la decisión original**
- **Historia 9 en vivo:** correr un test sigue devolviendo el resultado al final.
- **Historia 10, output línea por línea:** los inputs se piden a medida que hacen falta (cumple), pero el output llega por tramos hasta el próximo `readInput` (cumple a medias).
- **`snippetVersion`:** si el owner guarda el snippet entre un input y el siguiente, la próxima re-ejecución usa la versión nueva. No mezcla dos versiones en una misma ejecución, pero el output puede no coincidir con lo que ya se vio.
- **Tiempo máximo y máximo de inputs por pedido:** no están (el tiempo máximo es el N19 de la auditoría). Con PrintScript sin loops, el riesgo es bajo.

**Para la defensa**
- **"¿El output es en vivo?"** Llega por tramos: todo lo que se imprime hasta el próximo `readInput`. Como el programa tarda milisegundos, en pantalla no se distingue de una transmisión línea por línea. La transmisión (C) está decidida y es el paso siguiente: en snippet-service, el mismo endpoint respondiendo SSE; en printscript-service, `/executions/stream`.
- **"¿Cumplen la historia 10?"** Casi toda. Los inputs se piden a medida que hacen falta y se ve lo impreso antes de cada pregunta. El output llega por tramos y no línea por línea: eso es lo que falta, y es la opción C.
- **"¿Y si el usuario frena y vuelve a ejecutar?"** Cada corrida tiene un número en la UI, y la respuesta de una corrida frenada se descarta. En el servidor no hay nada que cancelar, porque no queda nada abierto.
- **"¿Por qué no lo hicieron en vivo directamente?"** Priorizamos que ejecutar funcione, que es lo que pide la consigna, sin tocar el proxy ni los tests antes de la entrega. Todo lo de B queda en C.
