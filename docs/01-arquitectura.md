# Snippet Searcher — Documento de arquitectura

Primer entregable del trabajo práctico de Ingeniería de Sistemas (Universidad Austral, 2026).
Describe la arquitectura de la plataforma, las decisiones que la sostienen y cómo cada historia
de usuario se apoya en los componentes. Los diagramas viven en `docs/diagramas/` (sección 13);
el detalle de columnas, APIs completas y limitaciones de la librería está en los Anexos.

---

## Resumen

**Tres servicios HTTP propios**, detrás de un nginx y con la UI de la cátedra:

- **snippet-service** (8080): dueño del dominio snippet (metadata, tests, estado de lint,
  reglas por usuario, jobs masivos). Orquesta a los otros dos y es el único que aplica
  autorización.
- **permission-service** (8081): quién puede qué sobre qué recurso (genérico, `resourceType` +
  `resourceId`) y búsqueda de usuarios en Auth0.
- **printscript-service** (8082): implementación del contrato Language para PrintScript.
  Stateless, sin base ni bucket; también es el worker de los trabajos asincrónicos.

**Por qué tres** (ADR-001, sección 3):

- Cada servicio esconde una decisión de diseño distinta y cambia por razones distintas
  (producto, modelo de acceso, versión del lenguaje): criterio de Parnas.
- Lint, format y ejecución no se separan: comparten lexer, parser y AST y cambian juntos (CCP).
- Reglas, tests y usuarios no son servicios: no esconden una decisión propia o ya los resuelve
  Auth0.
- El lenguaje se aísla porque ejecuta código no confiable y porque sumar Go debe ser sumar un
  servicio, no tocar el dominio.

**Infraestructura**: PostgreSQL por servicio con base (`snippet-db`, `permission-db`), Azure
Blob Storage para el texto (Azurite en local), Redis Streams para el trabajo asincrónico (ya
necesario en este entregable, sección 8), Auth0 como IdP. La librería `printscript` se consume
desde GitHub Packages.

**Dónde está cada cosa**: servicios y repos en la sección 2; datos en la 5 (columnas en el Anexo
A); APIs en la 7 (tablas completas en el Anexo B); asincronía en la 8; autenticación y matriz de
permisos en la 9; historias → componentes en la 10; riesgos en la 12; diagramas en la 13.

---

## 1. Contexto y alcance

La consigna pide una plataforma web para **guardar, compartir, evaluar y validar snippets**.
Hoy solo PrintScript, pero **en el futuro no será el único lenguaje**. Casos de uso: guardar,
editar, compartir, ejecutar, formatear y validar; casos de prueba; **re-evaluar todos los
snippets con cada versión nueva del parser**; usuarios siempre autenticados. Se sumarán
requerimientos no funcionales, así que la arquitectura debe crecer sin rediseñarse.

Aclaraciones de la cátedra que condicionan el diseño: los roles de las historias son solo un
punto de vista (**no se habilitan funcionalidades por rol**); **la UI la provee la cátedra** y
solo se configura; los usuarios se gestionan con **Auth0**; "3 servicios o más, todos HTTP",
donde un servicio es un proceso que escucha en un puerto.

El entregable 1 pide arquitectura, user stories, diagrama de componentes y diagramas de
secuencia. Este documento cubre la arquitectura y referencia los diagramas; las user stories
están en `02-user-stories.md`.

Las historias **9, 10, 12 y 15** se implementan más adelante, pero quedan contempladas:

| Historia | Qué queda diferido | Qué queda diseñado hoy |
|---|---|---|
| 9. Correr tests | Output *a medida que se evalúa* (SSE) | Corrida sincrónica con resultado completo |
| 10. Ejecución interactiva | Sesión con estado | Tensión con un servicio stateless identificada (sección 12.5) |
| 12. Formatting automático | Implementación completa del job masivo y la tolerancia a fallos fina | Streams, fan-out, idempotencia, DLQ, `bulk_job` (sección 8) |
| 15. Linting automático | Ídem | Mismo mecanismo que la 12 |

> Más tarde: la 10 se resolvió sin estado, re-ejecutando con los inputs acumulados (ADR-012, opción B). Las 12 y 15 también están implementadas.

Redis **no** es diferido: el lint al crear y los tests automáticos al actualizar (historia 16)
ya lo usan en este entregable.

---

## 2. Vista general

Diagrama: **`diagramas/componentes.puml`**.

| Componente | Tipo | Responsabilidad | Persistencia | Puerto | Repo |
|---|---|---|---|---|---|
| UI web | Frontend (cátedra) | Interfaz; login con Auth0 | — | 5173 | fork/config de la UI |
| nginx | Reverse proxy | Entrada única, rechaza pedidos con `Origin` ajeno, ruteo por prefijo; nunca expone `/internal/**` | — | 80 | `snippet-searcher-infra` |
| snippet-service | Kotlin + Spring Boot, JDK 21 | Dominio snippet; orquesta y autoriza | `snippet-db` + bucket | 8080 | `snippet-service` |
| permission-service | Kotlin + Spring Boot | Permisos genéricos; búsqueda de usuarios | `permission-db` | 8081 | `permission-service` |
| printscript-service | Kotlin + Spring Boot | Contrato Language para PrintScript; worker | Ninguna | 8082 | `printscript-service` |
| snippet-db / permission-db | PostgreSQL | Datos de cada servicio | — | 5432 / 5433 | (infra) |
| bucket | Azure Blob Storage (Azurite en local) | Texto original y formateado | — | 10000 | (infra) |
| redis | Redis Streams | Pedidos, resultados, eventos y DLQ | — | 6379 | (infra) |
| Auth0 | IdP externo | Login, JWT, directorio de usuarios | — | — | — |
| printscript | Librería (`org.printscript:runner` + formatter, linter) | Lexer, parser, intérprete, linter, formatter | — | — | `printscript` |

Reglas estructurales:

- **Una base por servicio**: ningún servicio lee la base de otro; un dato ajeno se pide por la
  API del dueño.
- **Postgres, bucket y Redis son backing services** (12-factor IV), configurados por entorno
  (`DB_URL`, `REDIS_URL`, `BUCKET_CONNECTION_STRING`).
- **printscript-service no se expone**: solo lo llama snippet-service por HTTP o recibe trabajo
  por Redis. permission-service y printscript-service no se hablan entre sí.

---

## 3. Decisión: cantidad de servicios (ADR-001)

### 3.1 Contexto

La cátedra pide "3 servicios o más, todos HTTP" y advierte que el error típico es **separar
mal**: más servicios implican interfaces más complicadas, y un servicio por cada módulo del
dominio **baja la cohesión**, porque al cambiar un módulo se afecta a los otros. Los apuntes
sugieren una tabla de partida:

| Servicio sugerido | Base de datos | Qué guarda |
|---|---|---|
| Permisos | Sí | Los permisos |
| Snippets | Sí | Archivos, fechas, descripción, tests, cuándo se corrió |
| PrintScript | En principio no | Stateless |

La teoría de la materia da el criterio para validar o refutar esa tabla:

- **04-modulos**: cohesión alta y acoplamiento bajo; **criterio de Parnas**: cada módulo
  esconde una *decisión de diseño que puede cambiar* y no se divide por *pasos del proceso*.
  Principios de componentes: REP (la unidad de reuso es la unidad de release), CCP (lo que
  cambia junto va junto), CRP, ADP (sin ciclos), SDP (depender hacia lo estable), SAP (lo
  estable debe ser abstracto). Del ejemplo del `UserRepository` de ese apunte **inferimos**
  que cada módulo debe ser dueño de su persistencia (no es una cita textual).
- **05-scm-vcs**: cada unidad desplegable independiente tiene costos de versionado, contratos y
  cambios cruzados sin atomicidad.
- **06-automatizacion-y-entrega**: 12-factor (procesos sin estado, backing services, concurrencia
  por procesos, descartabilidad).

### 3.2 Opciones consideradas

| # | Opción | Servicios |
|---|---|---|
| A | Monolito | Uno solo con todo adentro |
| B | Dos servicios | Snippets+permisos y lenguaje, o snippets+lenguaje y permisos |
| C | **Tres servicios** | snippet-service, permission-service, printscript-service |
| D | Descomposición fina | Además: lint, format, ejecución, reglas, tests, usuarios y worker como servicios |

### 3.3 Decisión

Se adopta la **opción C**. Para cada servicio: qué decisión esconde, qué datos posee y por qué
cambia por razones distintas a los demás.

#### snippet-service

- **Decisión que esconde**: cómo se modela, almacena y gestiona un snippet en su ciclo de vida
  (metadata, dónde vive el texto, cómo se relacionan tests y resultados, cómo se orquestan la
  validación y los jobs). Nadie afuera sabe que el texto está en un bucket con keys
  `{snippetId}/original`, ni que el estado de lint se guarda como `compliance`.
- **Datos que posee**: `snippet`, `lint_violation`, `snippet_test`, `rule_config`, `bulk_job`,
  `bulk_job_item` y el contenedor `snippets` del bucket.
- **Por qué cambia**: por cambios de producto (filtros del listado, atributos del snippet, formas
  de subir contenido, cambios en la UI de la cátedra). No cambia con una versión nueva del parser
  ni con el modelo de permisos.
- **Rol adicional**: es el **único** que aplica autorización sobre snippets y tests y el único
  que conoce a los demás (orquestador). Depende del lenguaje a través del puerto `LanguageClient`
  y del almacenamiento a través del puerto `ContentStore`, nunca de la librería printscript
  (SAP/SDP: depende de abstracciones estables, no de implementaciones volátiles).

#### permission-service

- **Decisión que esconde**: cómo se representa y consulta "quién puede qué sobre qué recurso" y
  de dónde salen los usuarios (Auth0 Management API, token M2M, caché).
- **Datos que posee**: tabla `permission` en `permission-db`. No guarda usuarios.
- **Por qué cambia**: por el modelo de acceso (nuevos tipos de permiso, roles a futuro, nuevos
  recursos compartibles, cambio de IdP). Es **genérico** (`resourceType` + `resourceId`, no sabe
  qué es un snippet), así que es reusable para cualquier recurso futuro (REP).

#### printscript-service

- **Decisión que esconde**: cómo se interpreta, valida, lintea y formatea PrintScript: qué
  versión de la librería se usa, cómo se mapean sus errores al contrato, cómo se aíslan los
  timeouts de ejecución.
- **Datos que posee**: ninguno (12-factor VI). Recibe contenido y reglas en cada request o
  mensaje; no tiene base ni accede al bucket.
- **Por qué cambia**: con cada versión del lenguaje o de la librería. Lexer, parser, linter,
  formatter e intérprete cambian **juntos** en el mismo release (CCP), por eso viven juntos.
- **Rol adicional**: consume los streams de pedidos (worker) con el mismo código y release; escala
  corriendo más réplicas (12-factor VIII).

Las tres razones de cambio son ortogonales: una versión nueva del parser toca solo
printscript-service; un tipo de permiso nuevo, solo permission-service; un filtro nuevo en el
listado, solo snippet-service. Es exactamente lo que pide el criterio de Parnas.

### 3.4 Por qué no más servicios

| Alternativa descartada | Argumento |
|---|---|
| **Lint, format y ejecución separados** | Comparten lexer, parser y AST: misma librería, mismo release. Separarlos es **dividir por pasos del proceso**, lo que Parnas desaconseja. Obligaría a parsear varias veces o serializar el AST por red. Por CCP cambian juntos, así que serían tres deploys coordinados por release. |
| **Servicio de reglas** | Un CRUD chico que snippet-service consultaría en cada lint o format: agrega latencia y una interfaz **sin esconder una decisión propia**. Las reglas son configuración del usuario sobre sus snippets y viven genéricas (`language`, `type`, `name`, `value`) en snippet-service, como sugirió la cátedra. |
| **Servicio de tests** | Un test es parte del snippet: mismos permisos (READ cubre los tests, historia 7), mismo ciclo de vida y se dispara al modificarlo (historia 16). Separarlo genera acoplamiento alto y llamadas cruzadas: el caso "un servicio por módulo baja la cohesión". |
| **Servicio de usuarios** | Lo resuelve Auth0. Buscar usuarios para compartir es un proxy fino que vive en permission-service, junto al único caso de uso que lo necesita. |
| **Worker separado** | El cálculo es del lenguaje. Un worker aparte duplicaría la dependencia a la librería y obligaría a liberar dos artefactos por versión (viola REP/CCP). El worker vive en printscript-service y escala con réplicas. |

Además, **cada servicio extra tiene un costo real** que no aparece en el diagrama:

- otro repositorio, pipeline y deploy (05-scm-vcs, 08-ci-cd-automation);
- otro contrato a versionar con SemVer y testear (07-tests-en-profundidad: en microservicios el
  error está *entre* servicios);
- nuevas fallas parciales de red, timeouts y reintentos;
- más canales de comunicación. 04-modulos usa n(n-1)/2 para contar los canales potenciales entre
  n personas o módulos: crecen cuadráticamente. En este diseño hay solo **2 canales entre
  servicios** (snippet↔permission, snippet↔printscript); permission y printscript no se hablan.
  Un servicio de tests o de reglas sumaría un canal más en el camino de casi toda operación.

### 3.5 Por qué no menos servicios

- **La cátedra pide mínimo 3**, pero hay razones de diseño independientes de ese piso.
- **Permisos es un dominio distinto**: cambia por razones distintas, es reusable y tiene su
  propia persistencia. Fusionarlo en snippet-service mezclaría dos decisiones en un módulo.
- **El lenguaje debe estar aislado**:
  - Ejecuta **código de usuarios no confiable** (CPU, loops infinitos): aislarlo permite imponer
    timeouts y escalarlo sin afectar el CRUD de snippets.
  - **Extensibilidad**: sumar Go es sumar un `go-service` que implemente el mismo contrato, sin
    tocar snippet-service salvo registrar su URL.
  - Si el lenguaje fuera una librería dentro de snippet-service, **cada versión nueva del parser
    obligaría a redeployar el dominio de snippets**, y la consigna dice que habrá versiones
    nuevas que re-evaluar.
- Un **monolito** cumpliría funcionalmente, pero ata tres ritmos de cambio en un artefacto y no
  cumple la consigna.

### 3.6 Consecuencias

**Positivas**: cada servicio tiene una única razón de cambio; deploy y versionado
independientes (una versión nueva de PrintScript no toca snippets ni permisos);
printscript-service escala y se aísla según la carga; permission-service es reusable; agregar
un lenguaje es configuración.

| Consecuencia negativa | Mitigación |
|---|---|
| Operaciones que cruzan servicios sin transacción distribuida | Compensaciones explícitas (sección 7.2 y 12.1) |
| El listado necesita datos de dos servicios | Ids en permission-service, luego filtro/orden/paginado en SQL (sección 12.2) |
| Un chequeo de permiso por operación agrega latencia | Aceptable hoy; endpoint batch a futuro |
| snippet-service concentra la orquestación | Intencional: un solo lugar autoriza; los otros dos quedan simples |
| Contratos entre servicios pueden romperse | SemVer y tests de contrato (sección 4) |

---

## 4. Decisión: un repositorio por servicio (ADR-002)

Se adopta **multirepo**: un repositorio por servicio (`snippet-service`, `permission-service`,
`printscript-service`, cada uno publica una imagen), la librería `printscript` (publica
`org.printscript:runner` + formatter y linter en GitHub Packages), la configuración de la UI y
este repositorio de infraestructura (`docker-compose`, nginx, documentación).

| Pros (05-scm-vcs) | Contras | Mitigación |
|---|---|---|
| Versionado y deploy independientes, coherentes con la sección 3 | Cambios cruzados **no atómicos** (varios PRs) | **Contratos con SemVer**: cambio compatible = minor; incompatible = major, se despliega primero el proveedor aceptando ambas formas |
| Permisos por repositorio | Tentación de copiar código compartido | **Reuso = publicar, no copiar**: la librería se consume desde GitHub Packages |
| 1 repo = 1 codebase (12-factor I); CI acotado | El error aparece *entre* servicios | **Tests de contrato** (07) para Language y `/internal/**`; `./gradlew check` en cada PR (08) |
| — | Levantar todo requiere un punto de integración | Este repo: `docker-compose` con versiones acordadas (paridad dev/prod) |

---

## 5. Modelo de datos

Columnas detalladas en el **Anexo A**.

### 5.1 snippet-db (dueño: snippet-service)

- **`snippet`**: metadata, `owner_id` (solo para mostrar el autor; la fuente de verdad del
  acceso es permission-service), `content_key`, `formatted_key` (nullable), `compliance`
  (`PENDING` | `COMPLIANT` | `NON_COMPLIANT` | `FAILED`) y `evaluated_with` (versión del motor
  con que se evaluó). `updated_at` se usa como `snippetVersion` en los mensajes.
- **`lint_violation`**: `rule`, `message`, `line`, `column` (historia 6). Si el snippet no es
  válido para el parser, se guarda una violación cuyo `rule` es el tipo de error (`Lexical`,
  `Syntax`, `Semantic`).
- **`snippet_test`**: inputs y outputs esperados ordenados, `status`, último output y
  `last_run_at`.
- **`rule_config`**: solo los *overrides* del usuario; los defaults los da el servicio de
  lenguaje. **Las reglas del OWNER son las que aplican a su snippet**.
- **`bulk_job`** y **`bulk_job_item`**: progreso de los procesos masivos y estado por snippet
  (sección 8).

Semántica de `compliance`: `PENDING` mientras se espera un lint; `COMPLIANT` sin violaciones;
`NON_COMPLIANT` con violaciones de reglas **o** con error de validación del parser;
**`FAILED` solo cuando el mensaje de lint agotó sus reintentos** (DLQ). El formateo nunca toca
`compliance`.

### 5.2 permission-db (dueño: permission-service)

**`permission`** (`resource_type`, `resource_id`, `user_id`, `type` OWNER | READ) con UNIQUE
(`resource_type`, `resource_id`, `user_id`). Los usuarios **no se guardan**: se buscan en Auth0.

### 5.3 Bucket y puerto `ContentStore`

Contenedor `snippets`, keys `{snippetId}/original` y `{snippetId}/formatted`. **El original
nunca se sobrescribe por formateo**: el resultado va a `{id}/formatted` y se registra en
`formatted_key`.

Por qué un bucket (apuntes de clase y 06-automatizacion-y-entrega):

- Las bases SQL están pensadas para consultas y joins, no para archivos; el listado filtra por
  metadata y no necesita el contenido.
- En memoria o disco local rompe 12-factor VI (procesos descartables) y X (paridad dev/prod).
- El bucket devuelve una **ruta** que se guarda en `content_key` / `formatted_key`, como describe
  la cátedra.

**Se elige Azure Blob Storage**: Azurite en local y Azure Blob en la nube exponen la misma API.
snippet-service accede a través del puerto **`ContentStore`** (interfaz del dominio) con un
adaptador Azure Blob. Cambiar a S3 o MinIO implica escribir otro adaptador, pero no toca el
dominio.

### 5.4 Por qué las reglas viven en snippet-service, de forma genérica

Si printscript-service guardara las reglas de cada usuario, **al sumar Go habría que hacer otra
base con lo mismo** (observación de la cátedra). Por eso `rule_config` es genérica (`language`,
`type`, `name`, `enabled`, `value`), el servicio de lenguaje sigue stateless (expone defaults en
`GET /rules` y recibe las reglas en cada pedido) y `value` es nullable porque hay reglas
booleanas y reglas con valor entero (Anexo C).

---

## 6. Contrato Language y extensibilidad

En clase se definió que **el snippet depende de una interfaz Language** (evaluate, lint,
format), no de PrintScript. En snippet-service es el puerto **`LanguageClient`** (validar,
lintear, formatear, ejecutar, testear, reglas por defecto, versiones), implementado por un
cliente HTTP que **elige la URL según `language`** a partir de un registry por entorno
(`LANGUAGE_SERVICES_PRINTSCRIPT_URL=...`). El contrato es la abstracción estable (SAP) y cada
servicio de lenguaje una implementación volátil que depende de él (SDP), sin ciclos (ADP).

Todo servicio de lenguaje expone `POST /validate`, `/lint`, `/format`, `/execute`, `/test`,
`GET /rules` y `GET /versions` (Anexo B.3), con errores siempre de la forma
`{type, message, line, column}`: así snippet-service informa "qué regla incumplió y en qué línea
y columna" (historias 1 y 2) sin saber qué lenguaje es.

Para sumar Go: (1) repo `go-service` que implemente el contrato; (2) que consuma los streams de
pedidos con su propio consumer group y publique los mismos resultados; (3) que exponga sus reglas
y versiones y emita `language-events`; (4) agregarlo a `docker-compose`; (5) en snippet-service,
**solo configuración** (`LANGUAGE_SERVICES_GO_URL=...`). No se toca el dominio, ni
permission-service, ni se crea una base. Único punto abierto: el ruteo por lenguaje en los
streams (sección 12.4).

---

## 7. APIs y flujos principales

### 7.1 Superficie de las APIs

Tablas completas en el **Anexo B**. Los paths finales se ajustarán al contrato que espere la UI
de la cátedra.

| Servicio | Quién lo llama | Endpoints |
|---|---|---|
| snippet-service (público) | UI vía nginx | CRUD de snippets, listado, descarga, compartir, CRUD y corrida de tests, reglas (`GET/PUT /rules/{type}` → `202 {jobId}`), `GET /jobs/{jobId}`, `GET /languages` |
| permission-service (público) | UI vía nginx | `GET /users?search=&page=` |
| permission-service (interno) | snippet-service | `POST /internal/permissions`, `GET /internal/permissions/check` → `{type: OWNER \| READ \| NONE}`, `GET /internal/permissions/resources`, `DELETE /internal/permissions` |
| printscript-service (interno) | snippet-service | Contrato Language (sección 6) |

Enrutamiento de nginx (único punto de entrada; rechaza con 403 los pedidos con `Origin` de otro dominio, y los
servicios vuelven a validar el origen con su `CorsConfig` (ADR-004); no valida tokens, solo reenvía
`Authorization`):

| Prefijo público | Destino |
|---|---|
| `/api/snippets/**`, `/api/rules/**`, `/api/jobs/**`, `/api/languages` | snippet-service (8080), sin el prefijo `/api` |
| `/api/users/**` | permission-service (8081) |
| `/internal/**` y printscript-service | **Nunca se exponen** |

### 7.2 Flujos sincrónicos

- **Crear** (historias 1 y 3): validar en `/validate` (inválido → `400` con tipo, mensaje,
  línea y columna; no se guarda nada) → `PUT {id}/original` → `INSERT` (`compliance = PENDING`)
  → `POST /internal/permissions` OWNER → `XADD lint-requests` (con `jobId = null`) → `201`. Si
  falla la base: se borra el blob y `500`. Si permission-service no responde: se borran fila y
  blob y `503`.
- **Actualizar** (historias 2 y 4, 16): check OWNER. Si solo cambia metadata (nombre,
  descripción) → solo `UPDATE`, sin validar. Si cambia el contenido o la versión (si solo cambia
  la versión, se lee el original del bucket): validar → leer el contenido anterior →
  `PUT {id}/original` → `UPDATE` (`updated_at`, `formatted_key = null`, `compliance = PENDING`);
  si falla la base se restaura el contenido anterior en el bucket y `500`. Antes de responder
  `200` se hace `XADD lint-requests`, se marca cada test en `PENDING` y se hace un
  `XADD test-requests` por test; lo que no se espera es la ejecución (milisegundos).
- **Listar** (historia 5): `GET /internal/permissions/resources?relation=` → ids → `SELECT` con
  filtros, orden y paginado.
- **Ver** (historia 6): check (≥ READ) → base + bucket.
- **Compartir** (historia 7): la UI busca con `GET /users?search=` → `POST /snippets/{id}/share`
  → check OWNER → `userId == sub` → `400` → `POST /internal/permissions` READ; permission-service
  verifica en Auth0 (`GET /api/v2/users/{id}` de la Management API) que el usuario exista
  (`400` si no) e inserta con `ON CONFLICT DO NOTHING` (compartir dos veces no duplica) → `204`.
- **Correr test** (historias 6 y 9): check (≥ READ) → test por `id` **y** `snippet_id` (si no,
  `404`) → bucket → `/test` → se guarda `status`, `last_output`, `last_run_at`. snippet-service
  corta la llamada a los 10 s y printscript-service además limita la ejecución internamente.
- **Descargar** (historia 13): check (≥ READ). `formatted=false` → original. `formatted=true` →
  si `formatted_key` no es null, el blob formateado; si no, `/format` on demand con las reglas
  del owner (no se persiste). `formatted_key` se invalida (`null`) al cambiar el contenido y al
  cambiar las reglas de formato del owner, así que "no null" equivale a "al día".
- **Borrar**: check OWNER → borrar fila, tests, blobs y `DELETE /internal/permissions`.

---

## 8. Procesamiento asincrónico (Redis Streams)

### 8.1 Por qué asincrónico y por qué Redis

Las historias 12 y 15 piden aplicar un cambio de regla a **todos** los snippets del usuario,
**sin que el administrador espere** y **tolerando fallos** ("reanudar desde donde falló o
saltear el snippet que causó la falla"); la consigna suma la re-evaluación con cada versión del
parser. Un loop de llamadas HTTP no cumple: el request espera todo, un crash pierde el progreso
(12-factor IX), un snippet problemático corta el loop y escalar es manual. Redis Streams da
consumer groups, confirmación explícita (`XACK`), lista de pendientes (`XPENDING`) y reclamo de
huérfanos (`XAUTOCLAIM`): justo las primitivas que se necesitan. Varias réplicas de
printscript-service en el mismo grupo se reparten la carga (12-factor VIII).

### 8.2 Streams

| Stream | Productor | Consumidor (group) | Contenido |
|---|---|---|---|
| `bulk-job-requests` | snippet-service | snippet-service (`snippet-service`) | `{jobId, userId, type, language}` |
| `lint-requests` | snippet-service | printscript-service (`printscript-workers`) | `{jobId, userId, snippetId, snippetVersion, language, version, content, rules}` |
| `format-requests` | snippet-service | printscript-service (`printscript-workers`) | Ídem con reglas de formato |
| `test-requests` | snippet-service | printscript-service (`printscript-workers`) | `{jobId, userId, snippetId, snippetVersion, testId, language, version, content, test}` |
| `lint-results` / `format-results` | printscript-service | snippet-service (`snippet-service`) | Violaciones o error / contenido formateado o error; `jobId`, `snippetId`, `snippetVersion`, `engineVersion` |
| `test-results` | printscript-service | snippet-service (`snippet-service`) | Resultado con `testId`, `jobId`, `snippetVersion`, `engineVersion` |
| `language-events` | printscript-service (al arrancar) | snippet-service (`snippet-service`) | `{language, engineVersion}` |
| `lint-requests-dlq`, `format-requests-dlq`, `test-requests-dlq` | printscript-service (reintentos agotados) | snippet-service (`snippet-service`) | Mensaje original; queda además para inspección |

El **contenido viaja en el mensaje**: printscript-service no toca el bucket y sigue stateless.
Todo pedido lleva `userId` (el owner), porque en el camino asincrónico no hay token (sección 9).
Todo resultado lleva `engineVersion`, de donde se toma `evaluated_with`.

### 8.3 Mecanismo

**Fan-out durable.** `PUT /rules/{type}` guarda `rule_config`, (si es format) pone
`formatted_key = null` en los snippets del usuario, crea el `bulk_job` (`RUNNING`), hace
`XADD bulk-job-requests` y responde **`202 {jobId}`**; nada más ocurre antes del 202.
snippet-service consume `bulk-job-requests`: pide los ids OWNED a permission-service, filtra por
`language`, fija `total`, crea las filas `bulk_job_item` y, por cada snippet, lee el blob, lo
marca `PENDING` y hace `XADD` a `lint-requests` o `format-requests`; **recién al final hace
`XACK`**. Si muere en el medio, el mensaje se re-entrega y el fan-out se repite sin duplicar
(idempotencia). Si `total = 0`, el job pasa directo a `DONE`.

**Procesamiento.** Un worker de `printscript-workers` procesa el pedido (función pura del
mensaje), hace `XADD` al stream de resultados y **recién después `XACK`**: se prefiere procesar
dos veces antes que perder un resultado (al menos una vez).

**Aplicación de resultados (idempotente).** snippet-service ignora un resultado si su
`bulk_job_item` ya no está `PENDING` (reentrega). Si su `snippetVersion` no coincide con el
`updated_at` actual (hubo un update mientras corría el job), no toca el snippet, porque ese
update ya encoló su propio pedido, pero igual cierra el `bulk_job_item` como `DONE` para que
el job pueda terminar. En lint: `DELETE
lint_violation WHERE snippet_id = ?`, inserta las nuevas, fija `compliance` y `evaluated_with`.
En format: sube `{id}/formatted` y actualiza `formatted_key`; un formateo fallido no toca
`compliance` y cuenta como failed. En test: actualiza el `snippet_test` por `testId`. Si hay
`jobId`, el `bulk_job_item` pasa de `PENDING` a `DONE` o `FAILED` y solo esa transición mueve
`done`/`failed` (reentregas no cuentan dos veces); cuando `done + failed = total`, el job pasa
a `DONE`. Los mensajes sin job (crear, actualizar) llevan `jobId = null` y solo aplica el
criterio de `snippetVersion`.

**Reintentos y DLQ.** Redis no tiene DLQ nativa: es un stream que maneja la aplicación. El
worker consulta `XPENDING <stream> printscript-workers` (forma extendida, que da el contador de
entregas) y reclama con `XAUTOCLAIM` los mensajes de un worker caído, **reanudando desde donde
falló**. Si un mensaje superó las entregas máximas, hace `XADD <stream>-dlq` y `XACK` en el
original: **se saltea el snippet que causó la falla** y el job sigue. snippet-service consume
las DLQ: lint → `compliance = FAILED`; test → `status = ERROR`; format → nada en `compliance`;
si el mensaje tenía `jobId`, el `bulk_job_item` pasa a `FAILED`. Si snippet-service muere, los resultados
esperan en su stream y se aplican al volver (o los toma otra réplica).

**Re-evaluación con versión nueva del parser.** Cada réplica de printscript-service publica al
arrancar `{language, engineVersion}` en `language-events`. snippet-service ignora el evento si ya
existe un `bulk_job` `REEVALUATE` con ese `engine_version` (en cualquier estado); si no, crea uno
(`user_id = null`) y hace el mismo fan-out sobre los snippets de ese lenguaje con
`evaluated_with` distinto, encolando un lint con las reglas de cada owner (el lint incluye la
validación). **Los inválidos quedan `NON_COMPLIANT` con la violación del parser, no se borran.**
Los jobs `REEVALUATE` no se exponen por `GET /jobs/{id}`.

### 8.4 Valores iniciales (decisión del equipo)

| Parámetro | Valor |
|---|---|
| `min-idle` de `XAUTOCLAIM` | 30 s |
| Entregas máximas antes de la DLQ | 3 |
| Timeout de un test sincrónico (en snippet-service) | 10 s |

En este entregable ya se implementan el lint al crear y los tests al actualizar (historia 16);
el job masivo completo de las historias 12 y 15 y el ajuste fino de la tolerancia a fallos
quedan para más adelante.

---

## 9. Autenticación y autorización

Diagrama: **`diagramas/secuencia-autenticacion.puml`**.

### 9.1 Login y validación del JWT

La UI usa el **Universal Login** de Auth0 con **Authorization Code + PKCE** (adecuado para una
SPA sin client secret) y obtiene un **access token JWT** con `audience` = API de Snippet
Searcher, que envía como `Authorization: Bearer` en cada request. No hay acceso anónimo.

**snippet-service y permission-service** son resource servers de Spring Security y validan el
token por su cuenta: firma con el JWKS de Auth0, `iss`, `aud` y `exp`. En Spring Security el
`aud` **no** se valida solo con `issuer-uri`: se configura
`spring.security.oauth2.resourceserver.jwt.audiences` o un `OAuth2TokenValidator` propio. La
identidad es el claim `sub` (`owner_id`, `permission.user_id`, `rule_config.user_id`). Validar en
cada servicio, y no solo en el borde, evita que alguien en la red interna opere como cualquier
usuario.

**printscript-service no valida JWT**: no autoriza nada, solo computa; el camino asincrónico no
tiene token, y solo es alcanzable en la red interna (nginx no lo expone). snippet-service lo
llama sin reenviar el token. Así el servicio que se va a replicar por cada lenguaje no se acopla
a Auth0.

### 9.2 Llamadas entre servicios y tokens M2M

- **Sincrónicas** snippet-service → permission-service: se propaga el JWT del usuario, que
  permission-service valida; además `/internal/**` solo es alcanzable en la red interna.
- **Asincrónicas** (fan-out de un job): no hay token de usuario (pudo haber vencido). La
  autorización se hizo al aceptar el pedido; el mensaje lleva `userId`, y para consultar
  `/internal/permissions/resources` snippet-service usa un token **M2M propio** (client
  credentials), cacheado hasta que expira.
- permission-service usa otro token **M2M** con el scope mínimo de la Management API
  (`read:users`) para buscar y verificar usuarios; los resultados de búsqueda se cachean poco
  tiempo para no llamar a Auth0 por cada tecla. La UI nunca ve estos tokens.

### 9.3 Dónde se aplica la autorización

La decisión (los datos) vive en permission-service; **la aplica snippet-service antes de cada
operación**, con `/internal/permissions/check` (devuelve `{type: OWNER | READ | NONE}`; OWNER
incluye READ) o `/internal/permissions/resources`. Sin roles por ahora (aclaración de la
cátedra); a futuro, roles de Auth0 en el JWT sin cambiar el modelo por recurso.

| Operación | Endpoint | OWNER | READ | NONE |
|---|---|---|---|---|
| Crear snippet | `POST /snippets` | Cualquier usuario autenticado; queda como OWNER | — | — |
| Listar | `GET /snippets` | Ve los propios (`OWNED`/`ALL`) | Ve los compartidos (`SHARED`/`ALL`) | No aparece |
| Ver, descargar | `GET /snippets/{id}`, `/download` | Sí | Sí | 404 |
| Actualizar, borrar, compartir | `PUT`, `DELETE /snippets/{id}`, `POST /share` | Sí | 403 | 404 |
| Ver tests, correr test | `GET /tests`, `POST /tests/{testId}/run` | Sí | Sí | 404 |
| Crear, modificar, borrar test | `POST /tests`, `PUT\|DELETE /tests/{testId}` | Sí | 403 | 404 |
| Reglas | `GET\|PUT /rules/{type}` | Siempre las propias (`user_id = sub`) | ídem | ídem |
| Progreso de job | `GET /jobs/{jobId}` | Solo quien lanzó el job (si no, 404) | ídem | ídem |
| Lenguajes | `GET /languages` | Cualquier usuario autenticado | ídem | ídem |

Sin token válido: `401`. `NONE` responde `404` para no revelar la existencia del snippet; `READ`
cuando la operación exige OWNER responde `403`. En ambos casos no se toca la base ni el bucket.
READ sobre un snippet **cubre sus tests**.

### 9.4 Variables de entorno (12-factor III)

| Variable | Servicios | Tratamiento |
|---|---|---|
| `AUTH0_DOMAIN` (issuer y JWKS) | snippet-service, permission-service | Configuración |
| `AUTH0_AUDIENCE` | snippet-service, permission-service | Configuración |
| `AUTH0_M2M_CLIENT_ID`, `AUTH0_M2M_CLIENT_SECRET` | snippet-service, permission-service (cada uno su aplicación M2M) | **Secreto** |
| `DB_URL` | snippet-service, permission-service | Configuración (credenciales como secreto) |
| `REDIS_URL` | snippet-service, printscript-service | Configuración |
| `BUCKET_CONNECTION_STRING` | snippet-service | **Secreto** (incluye la clave de la cuenta) |
| `BUCKET_CONTAINER` (`snippets`) | snippet-service | Configuración |
| `LANGUAGE_SERVICES_PRINTSCRIPT_URL` | snippet-service | Configuración |
| `PERMISSION_SERVICE_URL` | snippet-service | Configuración |

Los secretos **nunca se commitean**: en local, un `.env` ignorado por git (con `.env.example`
sin valores reales); en las VMs, Docker secrets de Swarm, que el contenedor ve como archivos en
`/run/secrets` y no como variables (ADR-008).

---

## 10. Mapeo user story → componentes

Todas pasan por Auth0 (login en la UI y validación del JWT en snippet-service o
permission-service).

| # | Historia | Componentes | Notas |
|---|---|---|---|
| 1 / 3 | Crear snippet (archivo / editor) | nginx, snippet-service, printscript (`/validate`), bucket, snippet-db, permission-service, redis (`lint-requests`) | Multipart o JSON. Inválido: `400`, no se guarda nada |
| 2 / 4 | Actualizar snippet (archivo / editor) | ídem + check OWNER, redis (`test-requests`) | Solo metadata: sin validar |
| 5 | Ver todos | snippet-service, permission-service (`/resources`), snippet-db | Filtros y orden por nombre, lenguaje, `compliance` |
| 6 | Ver uno | snippet-service, permission-service (check), snippet-db, bucket | Contenido, violaciones y tests |
| 7 | Compartir | permission-service (`/users`, Auth0), snippet-service, permission-service (READ) | READ cubre los tests |
| 8 | Crear tests | snippet-service, permission-service (check OWNER), snippet-db | Se aceptan tests con outputs que no coinciden |
| 9 | Correr tests | snippet-service, permission-service, bucket, printscript (`/test`), snippet-db | Hoy sincrónico; SSE más adelante |
| 10 | Ejecución interactiva | snippet-service, permission-service, bucket, printscript-service (`/executions`), UI | Parcial: ADR-012, opción B (sin streaming) |
| 11 / 14 | Reglas de formato / lint | snippet-service (`rule_config`), printscript (`GET /rules`) | Reglas predeterminadas de PrintScript (Anexo C) |
| 12 / 15 | Formatting / linting automático | snippet-service, redis (`bulk-job-requests`, pedidos, resultados, DLQ), printscript (worker), bucket, snippet-db | `202` inmediato; tolerante a fallos |
| 13 | Descargar | snippet-service, permission-service, bucket, printscript (`/format` si `formatted_key` es null) | Con las reglas del owner |
| 16 | Testing automático | snippet-service, redis (`test-requests` / `test-results`), printscript (worker), snippet-db | El resultado nunca modifica el update |

---

## 11. Requerimientos no funcionales considerados

| Requerimiento | Cómo se aborda |
|---|---|
| Escalabilidad | printscript-service sin estado: réplicas en el mismo consumer group (12-factor VIII) |
| Timeouts de ejecución | 10 s en snippet-service para `/test` y límite interno en printscript-service; en jobs, un timeout es una entrega fallida (DLQ) |
| Aislamiento de fallas | Un snippet problemático afecta solo a printscript-service; CRUD y permisos siguen respondiendo |
| 12-factor | I repo por servicio; III config en entorno; IV backing services; VI sin estado; VIII réplicas; IX lo no confirmado vuelve vía `XAUTOCLAIM`; X paridad dev/prod |
| Paridad dev/prod | `docker-compose` con PostgreSQL, Redis y Azurite (misma API que Azure Blob) |
| Seguridad | JWT en snippet y permission, `/internal/**` y printscript-service fuera del proxy, secretos fuera del repo, M2M con scope mínimo |
| Extensibilidad | Contrato Language, `ContentStore`, reglas genéricas, permisos por `resourceType` |
| Calidad en CI | `./gradlew check` en cada PR y tests de contrato (07, 08) |
| Observabilidad | New Relic: APM, logs y trazas distribuidas, que cruzan Redis Streams (ADR-015): cada log lleva el `trace.id` del pedido original y los de camino feliz llevan `snippetId`, `jobId` o `testId`. Alertas en ADR-016. A futuro: métricas de streams y DLQ |

---

## 12. Riesgos y trade-offs

### 12.1 Consistencia distribuida

Crear, actualizar y borrar tocan bucket, snippet-db y permission-service sin transacción común.
El orden (validar → bucket → base → permisos → encolar) minimiza estados inválidos y cada paso
tiene su compensación (sección 7.2). Riesgo residual: que falle la propia compensación y quede
un blob o fila huérfana, invisible para todos; se acepta y se limpiaría con una reconciliación
futura.

### 12.2 Listados y chequeos que cruzan servicios

El listado pide primero los ids a permission-service; con muchísimos snippets la lista crece.
Cada operación hace un `check` (N+1 si la UI pidiera muchos detalles). Aceptable al volumen de
la cursada; a futuro, paginar los ids, un `check` batch o una proyección local de permisos
alimentada por eventos.

### 12.3 Ejecución de código no confiable

Loops infinitos, consumo de CPU y memoria, y `readEnv` (1.1). Mitigación: ejecución en
printscript-service (sin base ni credenciales del bucket), timeouts y límites por contenedor.
Queda por revisar qué entorno ve `readEnv`: no debe exponer la configuración real del proceso.

### 12.4 Streams: ruteo por lenguaje y entrega al menos una vez

Con un segundo lenguaje, un consumer group por lenguaje sobre el mismo stream recibiría mensajes
ajenos: se decidirá entre un stream por lenguaje o filtrar por `language`, sin impacto en el
dominio. `XACK` después del `XADD` del resultado implica posibles reprocesos, compensados por
la idempotencia (`snippetVersion` + `bulk_job_item`). La DLQ crece si nadie la revisa: se
monitoreará su tamaño.

### 12.5 Historias 9 y 10: streaming y estado

La librería emite cada línea al `println` y pide inputs de forma bloqueante y lazy. La historia
9 se resuelve con SSE desde snippet-service (compatible con servicios sin estado). La 10 exige
una **ejecución viva esperando inputs** (sesión con estado, WebSocket o SSE + canal de entrada),
que choca con un printscript-service stateless y descartable: queda como **decisión futura**.

> Resuelto en ADR-012: se re-ejecuta con los inputs acumulados, sin estado. Está implementada la
> opción B (respuesta completa); el streaming queda pendiente.

### 12.6 Limitaciones de la librería

La más importante: el `Warning` del linter **no trae el id de la regla**, necesario para
`lint_violation.rule` (historia 6); hay que agregarlo en la librería y publicar una versión.
Además `Engine` reporta solo el primer error. Detalle y plan en el **Anexo C**.

---

## 13. Diagramas

| Diagrama | Archivo | Qué muestra |
|---|---|---|
| Componentes | `diagramas/componentes.puml` | Componentes, puertos, repos, backing services, streams y dependencias |
| Autenticación | `diagramas/secuencia-autenticacion.puml` | Login con PKCE, validación del JWT en snippet y permission, llamada interna a printscript sin token |
| Crear snippet | `diagramas/secuencia-crear-snippet.puml` | Validación, bucket, base, OWNER, `XADD lint-requests` y compensaciones (`500`/`503`) |
| Actualizar snippet | `diagramas/secuencia-actualizar-snippet.puml` | Check OWNER, validación, restauración del bucket, tests automáticos antes del `200` (historia 16) |
| Listar snippets | `diagramas/secuencia-listar-snippets.puml` | Ids desde permission-service y filtro/orden/página en snippet-db |
| Compartir snippet | `diagramas/secuencia-compartir-snippet.puml` | Búsqueda en Auth0 (M2M), check OWNER, verificación del usuario y alta de READ |
| Correr test | `diagramas/secuencia-correr-test.puml` | Historias 6 y 9: check, bucket, `/test` con timeout y persistencia |
| Cambiar regla de lint | `diagramas/secuencia-cambiar-regla-lint.puml` | Historias 14 y 15 (análogo para formato, 11 y 12): `202`, `bulk-job-requests`, fan-out, workers, idempotencia, `XAUTOCLAIM` y DLQ |
| Re-evaluar por versión | `diagramas/secuencia-reevaluar-version.puml` | `language-events`, deduplicación por `engine_version` y job `REEVALUATE` |
| Descargar snippet | `diagramas/secuencia-descargar-snippet.puml` | Historia 13: original, formateado desde el bucket o `/format` on demand |

---

## Anexo A. Columnas de las tablas

| Tabla | Columnas | Notas |
|---|---|---|
| `snippet` | `id` (uuid, PK), `name`, `description`, `language`, `language_version` (`1.0` \| `1.1`), `owner_id`, `content_key`, `formatted_key` (nullable), `compliance`, `evaluated_with`, `created_at`, `updated_at` | `owner_id` = `sub`, solo para mostrar el autor; `formatted_key = null` = no hay formateado al día; `evaluated_with` = `engineVersion` del último lint; `updated_at` = `snippetVersion` |
| `lint_violation` | `id`, `snippet_id` (FK), `rule`, `message`, `line`, `column` | `rule` = id de regla o tipo de error (`Lexical` \| `Syntax` \| `Semantic`) |
| `snippet_test` | `id` (uuid, PK), `snippet_id` (FK), `name`, `inputs text[]`, `expected_outputs text[]`, `status` (`PENDING` \| `PASSED` \| `FAILED` \| `ERROR`), `last_output text[]`, `last_run_at` | Arrays ordenados (orden de pedido de inputs y de los `println`); `ERROR` también si el pedido terminó en la DLQ |
| `rule_config` | `user_id`, `language`, `type` (`LINT` \| `FORMAT`), `name`, `enabled`, `value` (nullable) | PK (`user_id`, `language`, `type`, `name`) |
| `bulk_job` | `id` (uuid, PK), `user_id` (nullable), `type` (`LINT` \| `FORMAT` \| `TEST` \| `REEVALUATE`), `engine_version` (nullable), `total`, `done`, `failed`, `status` (`RUNNING` \| `DONE`), `created_at` | `user_id = null` en jobs del sistema; `engine_version` solo en `REEVALUATE` (deduplicación); `done`/`failed` se derivan de los items |
| `bulk_job_item` | `job_id` (FK), `snippet_id`, `status` (`PENDING` \| `DONE` \| `FAILED`) | PK (`job_id`, `snippet_id`) |
| `permission` | `id`, `resource_type`, `resource_id`, `user_id`, `type` (`OWNER` \| `READ`), `created_at` | UNIQUE (`resource_type`, `resource_id`, `user_id`) |

---

## Anexo B. APIs completas

Todos los endpoints de snippet-service y permission-service requieren JWT (sección 9). Paths
públicos sin el prefijo `/api`.

### B.1 snippet-service (público)

| Método | Path | Permiso | Descripción |
|---|---|---|---|
| POST | `/snippets` | Autenticado | JSON `{name, description, language, version, content}` o multipart. `201`, `400` con `{errors:[{type, message, line, column}]}`, `500`, `503` |
| GET | `/snippets?relation=OWNED\|SHARED\|ALL&name=&language=&compliance=&sort=name\|language\|compliance&dir=&page=&size=` | Autenticado | Listado (historia 5) |
| GET | `/snippets/{id}` | READ | Metadata, contenido, violaciones y tests |
| PUT | `/snippets/{id}` | OWNER | JSON o multipart. `200`, `400`, `500`. Dispara los tests (historia 16) |
| DELETE | `/snippets/{id}` | OWNER | Borra snippet, tests, blobs y permisos |
| GET | `/snippets/{id}/download?formatted=true\|false` | READ | Historia 13 |
| POST | `/snippets/{id}/share` | OWNER | `{userId}`. `204`; `400` si es uno mismo o el usuario no existe |
| GET | `/snippets/{id}/tests` | READ | Tests con su último resultado |
| POST | `/snippets/{id}/tests` | OWNER | Crea un test |
| PUT / DELETE | `/snippets/{id}/tests/{testId}` | OWNER | Modifica o borra (`404` si el test no es de ese snippet) |
| POST | `/snippets/{id}/tests/{testId}/run` | READ | Corrida sincrónica (historia 9 sin streaming) |
| POST | `/snippets/{id}/executions` | READ | `{inputs[]}` → `{outputs[], errors[], waitingForInput, inputPrompt}`. Corre la última versión guardada; `404` sin permiso (historia 10, ADR-012 opción B) |
| GET | `/rules/{type}?language=printscript` | Autenticado | `lint` \| `format`: defaults + overrides del usuario |
| PUT | `/rules/{type}?language=printscript` | Autenticado | `[{name, enabled, value}]` → `202 {jobId}` (historias 11, 12, 14, 15) |
| GET | `/jobs/{jobId}` | Quien lanzó el job | `{total, done, failed, status}` |
| GET | `/languages` | Autenticado | Lenguajes y versiones |

### B.2 permission-service

| Método | Path | Lo llama | Descripción |
|---|---|---|---|
| GET | `/users?search=&page=` | UI | Búsqueda a medida que se escribe; excluye a quien pregunta; caché corta |
| POST | `/internal/permissions` | snippet-service | `{resourceType, resourceId, userId, type}`. READ verifica el usuario en Auth0 (`400` si no existe); `ON CONFLICT DO NOTHING` |
| GET | `/internal/permissions/check?resourceType=&resourceId=&userId=` | snippet-service | `{type: OWNER \| READ \| NONE}` |
| GET | `/internal/permissions/resources?resourceType=&userId=&relation=OWNED\|SHARED\|ALL` | snippet-service | `[{resourceId, type}]` |
| DELETE | `/internal/permissions?resourceType=&resourceId=` | snippet-service | Borra los permisos de un recurso |

### B.3 printscript-service (contrato Language, interno, sin JWT)

| Método | Path | Request → Response |
|---|---|---|
| POST | `/validate` | `{content, version}` → `{valid, errors:[{type, message, line, column}]}` |
| POST | `/lint` | `{content, version, rules:[{name, value}]}` → `{violations:[{rule, message, line, column}]}` |
| POST | `/format` | `{content, version, rules}` → `{formatted}` o error de sintaxis |
| POST | `/execute` | `{content, version, inputs[]}` → `{outputs[], error?}` |
| POST | `/test` | `{content, version, inputs[], expectedOutputs[]}` → `{passed, outputs[], error?}` |
| GET | `/rules?type=LINT\|FORMAT` | Reglas por defecto con su tipo de valor |
| GET | `/versions` | `{language:"printscript", versions:["1.0","1.1"], engineVersion:"1.1.0"}` |

---

## Anexo C. Librería printscript: limitaciones y reglas

| Limitación | Impacto | Plan |
|---|---|---|
| `Engine` reporta **solo el primer error** (Lexical/Syntax/Semantic/Runtime, línea/columna 1-based) | Un error por vez al crear o actualizar | Aceptable; el contrato ya devuelve una lista `errors` |
| `Warning` del linter sin **id de regla** | No se puede llenar `lint_violation.rule` (historia 6) | Agregarlo en la librería y publicar versión nueva |
| Reglas de formato con valor entero | No alcanza con prendido/apagado | `rule_config.value` y tipo de valor en `GET /rules` |
| 1.1 agrega if/else, const, boolean, `readInput`, `readEnv` | Validación y reglas dependen de la versión | `language_version` en el snippet y `version` en cada pedido |
| `runner` expone formatter y linter como `implementation` | No se ven transitivamente | Declararlos explícitamente en printscript-service |
| `InputProvider.readInput(prompt)` bloqueante y `Output.emit(line)` inmediato | Habilita streaming (9) e interactiva (10) | Sección 12.5 |

Reglas predeterminadas (historias 11 y 14):

- **Formato**: `enforce-spacing-before-colon-in-declaration`,
  `enforce-spacing-after-colon-in-declaration`, `enforce-spacing-around-equals`,
  `enforce-no-spacing-around-equals`, `line-breaks-after-println` (0..2),
  `mandatory-single-space-separation`, `mandatory-space-surrounding-operations`,
  `mandatory-line-break-after-statement`, `indent-inside-if` (≥ 0), `if-brace-same-line`,
  `if-brace-below-line`.
- **Lint**: `identifier_format` (camel case o snake case),
  `mandatory-variable-or-literal-in-println`, `mandatory-variable-or-literal-in-readInput`
  (solo 1.1).
