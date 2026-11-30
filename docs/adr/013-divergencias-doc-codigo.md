# ADR-013: Qué se corrige en cada diferencia entre `docs/01-arquitectura.md` y el código

- **Estado**: aceptada (2026-11-29)
- **Implementación**: parcial. Se corrigieron las divergencias que entraron con los cambios de observabilidad e infraestructura. Las que dependen de los ADR postergados (003, 004, 010) siguen abiertas.
- **Resuelve**: el anexo de `auditoria/01-faltantes.md`, "lo que afirma `docs/01-arquitectura.md` y el código no hace" (13 filas), y N17.

## Contexto

El doc de arquitectura del primer entregable afirma 13 cosas que el código de `origin/dev` no hace. En cada una hay que elegir:

- **cambiar el código** para que haga lo que dice el doc, o
- **corregir el doc** para que describa lo que hace el código.

La regla general es que **gana el código**, salvo que un ADR anterior haya decidido otra cosa o que el doc tenga razón por un motivo concreto.

## Decisión

| # | El doc dice | El código hace | Se corrige | Por qué |
|---|---|---|---|---|
| 1 | snippet-service es resource server JWT (§9.1) | Header `X-User-Id`, sin Spring Security | **El código** | ADR-003 |
| 2 | Token M2M solo en el fan-out; el JWT del usuario se propaga (§9.2) | No manda credenciales; `/internal/**` es `permitAll` | **El código**, y el doc pasa a decir "M2M en todas las llamadas" | ADR-003 |
| 3 | Contrato Language: `/validate`, `/lint`, `/format`, `/execute`, `/test`, `/versions` (B.3) | `/validations`, `/lintings`, `/formattings`, `/executions`, `/rules`; no hay `/test` ni `/versions` | El doc | Los nombres del código ya funcionan. `/versions` no hace falta porque la versión viaja en un evento (ADR-010). `/executions/stream` es nuevo (ADR-012) |
| 4 | `language-events`, `evaluated_with`, job `REEVALUATE` (§8.3) | No existen | **El código** | ADR-010, con el ajuste de cuándo se ignora el aviso |
| 5 | `PUT /rules/{type}` responde `202 {jobId}` (B.1) | Responde 200 con las reglas, más `X-Job-Id` y `Location` | El doc | El kit espera recibir las reglas (`modifyFormatRule` devuelve `Rule[]`), y el commit `473ea2f` alineó el contrato con la UI |
| 6 | Prefijo `/api`, y `/languages` (§7.1) | Sin prefijo, solo `/snippets` y `/users`, y `/file-types` | **El código**, y el doc usa `/file-types` | ADR-004. `/file-types` es el nombre que usa el kit |
| 7 | Azure Blob con adaptador propio (§5.3) | asset-service de la cátedra sobre Azurite | El doc | La cátedra provee asset-service. Sigue detrás del puerto `ContentStore` |
| 8 | Al crear, `XADD lint-requests` (§7.2) | Lint sincrónico por HTTP | El doc | El usuario ve el estado de cumplimiento en cuanto crea el snippet. La validación ya era sincrónica, así que no suma una dependencia nueva |
| 9 | Columna `compliance` (`PENDING`, `COMPLIANT`, `NON_COMPLIANT`, `FAILED`) | `lint_status` (`COMPLIANT`, `NOT_COMPLIANT`, `PENDING`, `FAILED`) | El doc | Es solo el nombre |
| 10 | `XAUTOCLAIM` (§8.3) | `XPENDING` + `XCLAIM` | El doc | El efecto es el mismo: reclamar los mensajes de un worker caído |
| 11 | Crear responde `201` (B.1) | Responde `200` | **El código** | `201 Created` es la respuesta correcta para un POST que crea un recurso. Es una línea, y la UI acepta cualquier 2xx |
| 12 | Caché corta de la búsqueda de usuarios (§9.2) | Solo se cachea el token M2M | El doc: se saca la promesa | No hay un problema medido que la justifique |
| 13 | Tests de contrato entre servicios (§4) | No hay (N17) | **El código**: tests de contrato **para los mensajes de Redis** | Ver abajo |

**Fila 13, en detalle:**
- Los mensajes de Redis están copiados a mano en los dos servicios: `ss/streams/StreamMessages.kt` y `ps/streams/StreamMessages.kt`.
- Los ADR 009, 010 y 011 les agregan campos (`rule`, `engineVersion`). Sin tests de contrato, un cambio de un solo lado rompe al otro sin que nadie se entere.
- Cómo se implementan:
  - Cada servicio tiene, en sus tests, un mensaje de ejemplo en JSON por cada stream que produce o consume.
  - El productor prueba que lo que serializa coincide con el ejemplo.
  - El consumidor prueba que lo deserializa.
  - Los ejemplos se copian entre los dos repos, y el test del productor falla si quedan desactualizados.
- Las APIs HTTP internas (`/internal/permissions`, el contrato Language) quedan cubiertas por los tests de integración de cada lado, como hoy.

## Por qué no las otras

- **Fila 13: sacar la promesa del doc.** Es lo más barato, pero ADR-002 (multirepo) se apoya en ella para justificar que un cambio de contrato entre repos no rompe nada sin aviso. Además, los mensajes van a cambiar tres veces con los ADR siguientes.
- **Fila 11: dejar el 200.** No rompe nada, pero un profesor lo nota, y corregirlo es una línea.
- **Fila 5: llevar el código al `202 {jobId}` del doc.** Rompería el contrato que espera el kit de la UI.
- **Fila 8: llevar el lint al crear a Redis.** El snippet quedaría `PENDING` hasta que termine el worker, y la UI no tiene cómo enterarse cuando termina.

## Consecuencias

- **El doc se actualiza** en las filas 2, 3, 5, 6 (nombre), 7, 8, 9, 10 y 12.
- **El código cambia** en las filas 1, 2, 4 y 6 (por sus ADR), en la 11 (`SnippetController.kt`, crear responde 201) y en la 13 (tests de contrato en `snippet-service` y `printscript-service`).
- El orden y los archivos están en `02-arquitectura-objetivo.md`.
