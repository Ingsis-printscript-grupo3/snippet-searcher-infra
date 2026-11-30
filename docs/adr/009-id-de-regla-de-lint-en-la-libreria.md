# ADR-009: Las violaciones de lint traen el id de la regla desde la librería, en una versión nueva

- **Estado**: aceptada (2026-11-29). Precisada el mismo día con la revisión de calidad de la librería (`auditoria/04-calidad-printscript.md`): número de versión, `@JvmOverloads`, alcance de la migración y claves como contrato.
- **Implementación**: postergada. La librería sigue en 1.1.0 y las violaciones de lint no traen el id de la regla.
- **Resuelve**: E3 de `auditoria/01-faltantes.md`. Cubre F11 y completa la parte de "regla" de F05.
- **Se relaciona con**: E4. Deployar printscript-service con esta versión es la primera "versión nueva del parser" que dispara la re-evaluación de todos los snippets (ADR-010).

## Contexto

- **Qué pide la historia 6** (casos de uso): ver un snippet *"para poder ver el contenido del snippet y las reglas de linteo que no pasó"*.
- **La librería no dice qué regla produjo cada aviso.** `Warning(message, position)` (`printscript/linter/.../Warning.kt:5-8`, igual en 1.1.0 y en 1.2.0). El mensaje describe la regla en palabras (*"Identifier 'my_var' does not match format camel case"*), pero no trae un id.
- **printscript-service descarta lo poco que hay.** Arma `LintWarning(message, line, column)` (`ps/lint/LintingService.kt:26`, `ps/lint/LintDtos.kt`).
- **snippet-service tapa el hueco con etiquetas fijas.**
  - Guarda las violaciones en `lint_violation` con la etiqueta `"lint"` o `"Parser"` (`ss/rule/SnippetLinter.kt:53-58`).
  - **Ningún endpoint las devuelve**: `findBySnippetId` solo se usa en tests.
- **printscript-service va dos versiones atrás.**
  - Usa la librería 1.1.0 (`ps/build.gradle.kts:40-43`), mientras que la última publicada es la 1.2.0 (98 commits más) y el kit de tests de la cátedra usa la 1.2.0.
  - Entre 1.1.0 y 1.2.0 cambió cómo se crea el linter: ya no existen `LinterFactory.fromJson(json, version)` ni `create(version)`, y la configuración pasa a ser un `Map`. También cambiaron las firmas de `FormatterRulesLoader`.
  - Ese cambio rompe la API en una versión *minor*, cuando SemVer (ADR-002) pide subir *major*. Se anota entre las divergencias.
- **En la 1.2.0, cada regla ya se crea desde una factory con su clave** (`LinterRuleFactory.key`). Hay tres:
  - `identifier_format`
  - `mandatory-variable-or-literal-in-println`
  - `mandatory-variable-or-literal-in-readInput`

  Son las mismas claves que usa la pantalla de reglas.
- **Qué pide la consigna (E4)**: *"Con cada versión nueva del parser del lenguaje, se deberán re-evaluar y validar todos los snippets."* Para eso, printscript-service tiene que actualizar la librería en algún momento.
- **El kit de la UI no trae una pantalla para mostrar violaciones.**

## Opciones

| | A. Versión nueva de la librería | B. Cada regla por separado en printscript-service | C. Solo el mensaje |
|---|---|---|---|
| Qué es | Cada `Warning` trae la clave de su regla. Se publica y printscript-service migra a esa versión | printscript-service arma un linter por regla prendida y le pone esa clave a cada aviso | Se muestran mensaje y posición, sin id |
| Versión que usa printscript-service | La nueva | Sigue en 1.1.0 | Sigue en 1.1.0 |
| ¿Quién sabe qué regla falló? | La librería | Un truco en el servicio | Nadie: solo el texto |
| ¿Sirve para E4? | Sí: es la primera versión nueva | No | No |
| Trabajo | Un cambio chico en la librería, publicarla y migrar printscript-service (la migración se hace igual por E4) | Medio, y después igual hay que migrar | El más bajo |

## Decisión

**Opción A.**

**Librería (versión nueva):**
- `Warning` agrega `rule`, la clave de configuración de la regla que lo produjo.
- La clave sale de la factory que creó la regla. Puede ponerla la propia regla o el registry al crearla: se decide al implementar. La revisión de la librería recomienda que el registry envuelva cada regla con su clave (`04-calidad-printscript.md`).
- **Número de versión.** Si `rule` entra con un valor por defecto, quien construye `Warning` desde afuera no se rompe, y es **1.3.0**. Si entra obligatorio, rompe a quien registre reglas propias, y SemVer pide **2.0.0**. En estos documentos se la llama "1.3.0". Para que de verdad sea 1.3.0:
  - **Compatible también desde Java.** En la JVM, un parámetro con valor por defecto cambia la firma del constructor: desaparece `Warning(String, Position)`, y Java no ve los valores por defecto. El kit de la cátedra está en Java y ya lo sufrió con `fromStream`. Hace falta `@JvmOverloads` en el constructor de `Warning`, o un constructor secundario `(message, position)`. Hoy no hay `@JvmOverloads` en todo el repo. (Este cambio en particular no rompe al kit, que solo llama a `getMessage()`, pero el contrato tiene que ser compatible igual.)
  - **El commit tiene que ser `feat:`.** El workflow de release deduce el número del tipo de commit: con `fix:` o `refactor:` sale **1.2.1**.
  - **Si se eligiera 2.0.0**, el workflow hoy no puede publicar una *major*: hay que arreglarlo antes o etiquetar a mano.
- **Las claves pasan a ser un contrato persistido.** Cuando snippet-service guarde `rule` en `lint_violation`, renombrar una clave rompe datos guardados, no solo la API. Va un comentario en `LinterRuleFactory.kt` que lo diga, y un test que fije las tres claves.
- **Antes de esta release** (de `04-calidad-printscript.md`, no cambian la decisión):
  - Arreglar el workflow de release para que detecte cambios que rompen (`!`, `BREAKING CHANGE`) y pueda publicar una *major*. La 1.2.0 rompió la API en una *minor* justamente por eso.
  - Arreglar el bug del formatter que convierte un programa válido en uno inválido (`println('say "hi"')` sale como `"say "hi""`), con un test de *round-trip*. Va en la misma release, porque la re-evaluación de ADR-010 va a formatear todos los snippets con esta versión.
- Se verifica que el kit de tests de la cátedra siga compilando contra la versión nueva. Contra la 1.2.0 ya se verificó: compila y pasa sus 63 tests.

**printscript-service:**
- Migra de 1.1.0 a la versión nueva. Qué se rompe, según la revisión de la librería (`04-calidad-printscript.md`):
  - **`LintingService`**: desaparecen `LinterFactory.fromJson(json, version)` y `create(version)`. Se pasa a `create(config = ConfigParser.parseJson(json))` o a `fromStream`.
  - **`FormattingService`**: lo que se rompe es el constructor de `Formatter` (`FormattingService.kt:27` hace `Formatter(rules)`), que pasa a `FormatterFactory.create(rules)`. `FormatterRulesLoader.fromJson(json)` sigue compilando desde Kotlin, porque el `registry` nuevo tiene valor por defecto.
  - Más sus tests. El alcance exacto se confirma al subir la dependencia y compilar.
- **El tipo de error ya existe en la 1.1.0** (`Lexical`, `Syntax`, `Semantic`, `Runtime`, `Internal`): F05a se resuelve en printscript-service sin esperar esta versión (`04-calidad-printscript-service.md`, P1), y la violación `PARSE` de snippet-service puede guardar ese tipo.
- Verificar cómo se trata la versión del lenguaje (1.0 / 1.1) en el linter de la 1.2 en adelante.
- `LintWarning` agrega `rule` en la respuesta de `POST /lintings` y en el mensaje de `lint-results`. Son campos nuevos que no rompen a nadie.

**snippet-service:**
- `lint_violation.rule` guarda la clave real. Se borran `STYLE_RULE` y `PARSER_RULE`.
- Los errores de parseo no son una regla: se guardan con un tipo `PARSE` y sin regla.
- Mientras convivan versiones durante un deploy, `rule` puede venir vacío.
- `GET /snippets/{id}` agrega `violations: [{ rule, message, line, column }]`. Va en el detalle porque la historia 6 es "ver un snippet": una sola llamada trae todo. El listado no lo incluye.

**printscript-ui:** muestra las violaciones en el detalle del snippet. Como el kit no trae esa pantalla, se confirma con la cátedra si alcanza con algo mínimo o con exponerlas por la API.

**Orden de deploy:**
1. La librería.
2. snippet-service, aceptando `rule` vacío.
3. printscript-service con la versión nueva.
4. La UI.

Los snippets que ya estaban guardados reciben su `rule` cuando E4 los re-evalúa por la versión nueva. Si no, recién cuando alguien los edita.

## Por qué

- **La regla es la que sabe quién es.** El dato nace donde corresponde, y cualquier otro usuario de la librería también lo recibe: el CLI, el kit de tests.
- **Pone al día una dependencia atrasada.** printscript-service deja de usar una versión dos releases vieja de una librería que es del propio equipo.
- **Le da a E4 su primer caso real.** Deployar printscript-service con la versión nueva es "una versión nueva del parser", y dispara la re-evaluación de todos los snippets. En la defensa se puede mostrar de punta a punta.
- **El id es la misma clave que el usuario ve en la pantalla de reglas.** La UI puede relacionar cada violación con la regla que la causó.
- **Se analiza el snippet una sola vez.**

## Por qué no las otras

- **B. Correr cada regla por separado en printscript-service.**
  - Funciona sin publicar, porque la librería define que una regla que no está en la configuración no corre.
  - Pero deja a printscript-service en la 1.1.0, y la migración hay que hacerla igual por E4. El ahorro era solo aparente.
  - Además resuelve con un truco en el servicio algo que le corresponde a la librería.
- **C. Mostrar solo el mensaje.**
  - No hay un dato estructurado de qué regla falló: la UI no puede vincular la violación con la configuración de reglas.
  - Si cambia el texto del mensaje, se pierde la referencia.
  - Tampoco resuelve el atraso de la librería.
- **Deducir la regla del texto del mensaje en printscript-service.** Depende de frases en inglés que la librería puede cambiar sin avisar.

## Consecuencias

**Costos aceptados**

- **Hay que publicar la librería** y coordinar el orden de deploy entre cuatro repos. La librería ya publica sola al hacer push a `main` (`3ebac0e`, "automatic release and publish on push to main").
- **La migración de printscript-service cambia código que funciona** (lint y formato). Sus tests tienen que cubrir que formatear y lintear den lo mismo que antes, salvo el campo nuevo.
- **La pantalla de violaciones no viene en el kit**: hay que confirmar con la cátedra.

**Qué cambia en el código** (el paso a paso está en `02-arquitectura-objetivo.md`)

- **printscript (librería)**:
  - Antes: el workflow de release y el bug de comillas del formatter.
  - `Warning.kt` con `rule` y `@JvmOverloads`.
  - Las reglas o el registry ponen la clave, con un comentario de que las claves son un contrato persistido.
  - Tests, incluido uno que fije las tres claves.
  - Release con un commit `feat:`, y volver a correr el kit de la cátedra.
- **printscript-service**:
  - `build.gradle.kts`, con la versión nueva.
  - `LintingService.kt` y `FormattingService.kt`, adaptados a la API nueva.
  - `LintDtos.kt` y `streams/StreamMessages.kt` (`LintWarning`), con `rule`.
  - Tests.
- **snippet-service**:
  - Una migración de Flyway para el tipo de violación (`STYLE` / `PARSE`).
  - En `SnippetLinter.kt`, se borran las etiquetas fijas.
  - `streams/StreamMessages.kt`, con `rule` opcional.
  - `SnippetDtos.kt`, con `violations` en el detalle.
  - Tests.
- **printscript-ui**: `snippetOperations.ts` y `SnippetDetail.tsx`.
- **Docs**:
  - `docs/01-arquitectura.md` §12.6 y Anexo C (limitaciones de la librería).
  - Anexo B, con la respuesta de `GET /snippets/{id}`.
  - Anotar entre las divergencias la ruptura de SemVer de la 1.2.0.

## Para la defensa

- **"¿Cómo saben qué regla de lint falló?"** La librería lo informa: cada aviso trae la clave de la regla, la misma que el usuario prende o apaga en la pantalla de reglas. printscript-service la pasa, snippet-service la guarda y `GET /snippets/{id}` la devuelve.
- **"¿Qué versión de la librería usan?"** La 1.3.0. Antes printscript-service estaba en la 1.1.0. Al migrar aprovechamos para agregar el id de regla, y ese deploy fue la primera versión nueva del parser que re-evaluó todos los snippets.
- **"¿Por qué no lo resolvieron en el servicio, sin tocar la librería?"** Se podía, corriendo cada regla por separado, pero nos dejaba en una versión vieja, y la migración había que hacerla igual. Además, quien sabe qué regla es, es la regla.
- **"¿Qué pasa con los snippets que se lintearon antes del cambio?"** Se vuelven a lintear solos cuando se deploya la versión nueva (E4), y ahí reciben el id de la regla.
- **"¿Por qué 1.3.0 y no 2.0.0, si cambiaron `Warning`?"** Porque el campo nuevo tiene valor por defecto y `@JvmOverloads`: quien construía `Warning(message, position)`, desde Kotlin o desde Java, sigue compilando. SemVer pide *major* solo si se rompe a alguien. La 1.2.0 sí rompió la API en una *minor*: lo reconocemos y por eso arreglamos el workflow de release antes de esta versión.
