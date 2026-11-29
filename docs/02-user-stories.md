# Snippet Searcher: user stories

## 1. Introducción

Este documento baja a criterios verificables las 16 user stories que publicó la cátedra, y agrega las historias técnicas que la plataforma necesita para cumplir la consigna. Los nombres de servicios, endpoints, tablas y estados son los del documento de arquitectura.

Aclaraciones que condicionan todo el documento:

- **Los roles son solo un punto de vista.** Las historias hablan de administrador, desarrollador, investigador y owner, pero la cátedra aclaró que **no hay que habilitar funcionalidades por tipo de usuario**. Sirven para entender la motivación de cada caso de uso. Cualquier usuario autenticado puede hacer todo lo que se describe. Lo único que limita una acción es el **permiso sobre el recurso** (OWNER o READ sobre un snippet), que guarda permission-service. Más adelante se podrían habilitar o deshabilitar funcionalidades por rol (roles y permissions de Auth0 en el JWT), pero hoy no.
- **Las historias 9, 10, 12 y 15 se implementan más adelante en la cursada.** En el primer entregable quedan diseñadas: tienen criterios, componentes y mecanismo asincrónico definidos, pero no se construyen todavía. Redis sí hace falta desde el primer entregable, porque el lint al crear o actualizar un snippet y la historia 16 ya son asincrónicos; lo que queda para más adelante es la implementación completa de 12 y 15 y la tolerancia a fallos fina.
- **La UI la da la cátedra.** No desarrollamos pantallas: solo configuramos la UI para que hable con nuestros servicios a través de nginx. Cuando un criterio dice "la UI muestra", quiere decir que la API devuelve los datos que la UI necesita para mostrarlo.
- **La gestión de usuarios se delega en Auth0.** No hay registro ni tabla de usuarios propios.

Convenciones:

- Los endpoints se escriben con el prefijo público de nginx (`/api/...`). nginx enruta `/api/snippets/**`, `/api/rules/**`, `/api/jobs/**` y `/api/languages` a snippet-service, y `/api/users/**` a permission-service. Las rutas `/internal/**` y printscript-service nunca se exponen.
- Todas las requests públicas llevan `Authorization: Bearer <JWT de Auth0>`. Sin token, o con un token inválido o vencido, la respuesta es **401** (ver T1). Los criterios de cada historia no repiten este caso.
- **403 o 404.** Si el usuario no tiene ningún permiso sobre el snippet, se responde **404**, igual que si el snippet no existiera. Así no se revela que existe. Si el usuario tiene READ pero intenta una operación reservada al OWNER, se responde **403**.
- Las posiciones de los errores (línea y columna) empiezan en 1, como las reporta el `Engine` de la librería printscript. Los ejemplos de error de este documento se verificaron con la librería.
- **Los criterios (Gherkin) describen comportamiento observable por la API**: códigos de respuesta, cuerpos y estados que se pueden consultar (compliance, status de tests, progreso de jobs, contenido descargado). Cómo se logra por dentro (streams, keys del bucket, reintentos de Redis) va en "Componentes y endpoints" y en el documento de arquitectura.
- Lo que no pide la cátedra y agrega el equipo (paginación, largo mínimo de búsqueda, timeouts, cantidad de reintentos, tiempos de respuesta) se marca **(decisión del equipo)**. Los códigos HTTP concretos también son decisión del equipo, y no se marcan uno por uno.
- Estimación en story points con la serie de Fibonacci (1, 2, 3, 5, 8, 13). La referencia es: 1 punto equivale a un endpoint CRUD simple sin llamadas a otros servicios.

## 2. Glosario

| Término | Definición |
|---|---|
| Snippet | Fragmento de código con nombre, descripción, lenguaje y versión del lenguaje. La metadata vive en snippet-db (tabla `snippet`). El texto vive en el bucket: `{snippetId}/original` es lo que subió el usuario y nunca se sobrescribe por formatear; `{snippetId}/formatted`, si existe, es la versión formateada al día con el contenido y las reglas actuales del owner. |
| Owner | Usuario que creó el snippet. Tiene permiso `OWNER` en permission-service: puede editar, borrar, compartir y gestionar los tests. Las reglas de lint y formato que se aplican a un snippet son las de su owner. |
| Compartido | Snippet sobre el que el usuario tiene permiso `READ` porque el owner se lo compartió. Puede verlo, descargarlo y correr sus tests, pero no modificarlo. |
| Test | Caso de prueba de un snippet (tabla `snippet_test`): una lista ordenada de inputs (se consumen en el orden en que el programa los pide con `readInput`) y una lista ordenada de outputs esperados (en el orden en que se llama a `println`). Estado: `PENDING`, `PASSED`, `FAILED` o `ERROR`. |
| Regla de lint | Regla predeterminada del linter de PrintScript que se puede prender o apagar por usuario y a veces tiene valor, por ejemplo `identifier_format` (camel case o snake case), `mandatory-variable-or-literal-in-println` o `mandatory-variable-or-literal-in-readInput` (solo 1.1). |
| Regla de formato | Regla predeterminada del formatter de PrintScript, booleana o con valor entero, por ejemplo `enforce-spacing-around-equals`, `line-breaks-after-println` (0 a 2) o `indent-inside-if` (mayor o igual a 0). |
| Override de regla | Configuración de un usuario que difiere del default (tabla `rule_config`). Los defaults los provee el servicio de lenguaje. |
| Compliance | Estado del snippet respecto de las reglas de lint de su owner. Solo lo cambia el lint (formatear no lo toca). `PENDING`: todavía no se evaluó con la configuración o versión actual. `COMPLIANT`: no tiene violaciones. `NON_COMPLIANT`: tiene al menos una violación, guardada en `lint_violation` con regla, mensaje, línea y columna. Un snippet que resulta inválido para el parser (por ejemplo, al re-evaluarlo con una versión nueva del motor) también queda `NON_COMPLIANT`, con una violación cuya regla es el tipo de error (`Lexical`, `Syntax` o `Semantic`). `FAILED`: la evaluación no se pudo completar después de agotar los reintentos (3 entregas, decisión del equipo). No indica que el código esté mal, sino que no se pudo evaluar. |
| Job masivo | Proceso asincrónico que aplica una operación (LINT, FORMAT, TEST o REEVALUATE) a muchos snippets. Lo registran `bulk_job` (total, done, failed, status `RUNNING` o `DONE`) y `bulk_job_item` (un ítem por snippet) y se ejecuta con Redis Streams consumidos por printscript-service. Quien lo dispara recibe 202 con un `jobId` al instante: el reparto del trabajo también es asincrónico. Solo el usuario que lanzó un job puede consultarlo; los jobs REEVALUATE son del sistema y no se consultan por API. |
| Versión del lenguaje | Versión de PrintScript con la que está escrito el snippet: `1.0` o `1.1`. La 1.1 agrega `if`/`else`, `const`, `boolean`, `readInput` y `readEnv`. |
| Versión del motor | Versión de la librería printscript que usa printscript-service (`engineVersion`, por ejemplo `1.1.0`). Cada snippet guarda en `evaluated_with` la versión del motor con la que se evaluó por última vez, tomada del resultado de la evaluación; `GET /api/snippets/{id}` la informa como `evaluatedWith`. |

## 3. User stories de la cátedra

### Historia 1: Crear un nuevo snippet mediante archivo

**Como** desarrollador
**Quiero** crear un snippet usando subidas de archivo
**Para** tener disponible el código más adelante, para operarlo, verlo o poder modificarlo.

**Notas de la cátedra**
- Al crear el snippet hay que proveer nombre, descripción, lenguaje en el que está escrito y versión.
- El usuario no puede subir snippets que no sean válidos según su parser.
- Si el snippet es inválido, hay que informar qué regla del lenguaje incumplió y en qué línea y columna.

**Criterios de aceptación**

```gherkin
Escenario: creación exitosa desde un archivo válido
  Dado un usuario autenticado
  Y un archivo "doble.ps" con el contenido:
    """
    let x: number = 5;
    println(x * 2);
    """
  Cuando envía POST /api/snippets en multipart con el archivo, name "Doble", description "Imprime el doble", language "printscript" y version "1.0"
  Entonces la respuesta es 201 con el id del snippet, sin esperar a que corra el lint
  Y GET /api/snippets/{id} devuelve ese contenido, los datos enviados, el usuario como autor y compliance PENDING
  Y el snippet aparece en GET /api/snippets?relation=OWNED del usuario
  Y más tarde, sin que el usuario haga nada, GET /api/snippets/{id} muestra compliance COMPLIANT o NON_COMPLIANT según las reglas de lint del usuario

Escenario: archivo con error de sintaxis
  Dado un archivo con el contenido "let x: number = ;"
  Cuando el usuario lo sube con POST /api/snippets indicando la versión "1.0"
  Entonces la respuesta es 400 con errors: [{type: "Syntax", message: <descripción>, line: 1, column: 17}]
  Y no se crea ningún snippet: no aparece en el listado del usuario

Escenario: construcción no soportada por la versión elegida
  Dado un archivo con el contenido:
    """
    const x: number = 5;
    println(x);
    """
  Cuando el usuario lo sube indicando la versión "1.0"
  Entonces la respuesta es 400 con un error de tipo "Syntax" en línea 1, columna 1, porque "const" no existe en PrintScript 1.0
  Y si lo sube indicando la versión "1.1", la respuesta es 201

Escenario: faltan datos obligatorios
  Cuando el usuario sube un archivo válido sin name, sin language o sin version
  Entonces la respuesta es 400 indicando qué campo falta
  Y no se crea ningún snippet

Escenario: lenguaje o versión no soportados
  Cuando el usuario sube un archivo con language "go" o con version "2.0" de printscript
  Entonces la respuesta es 400 indicando que el lenguaje o la versión no están soportados
  Y la lista de lenguajes y versiones válidos es la que devuelve GET /api/languages

Escenario: falla el guardado después de validar
  Dado un archivo válido
  Y que la base de snippets falla al guardar la fila
  Cuando el usuario lo sube con POST /api/snippets
  Entonces la respuesta es 500
  Y no queda nada guardado a medias: el snippet no aparece en el listado del usuario

Escenario: el servicio de permisos no está disponible
  Dado un archivo válido
  Y que permission-service no responde al registrar el permiso OWNER
  Cuando el usuario lo sube con POST /api/snippets
  Entonces la respuesta es 503
  Y no queda nada guardado a medias: el snippet no aparece en el listado del usuario
```

**Componentes y endpoints**
- UI, nginx, snippet-service, printscript-service, bucket, snippet-db, permission-service, redis.
- `POST /api/snippets` (multipart), `GET /api/languages`.
- Internos: `POST /validate` (printscript-service), PUT del blob `{id}/original`, INSERT en `snippet` (compliance PENDING), `POST /internal/permissions` (type OWNER), XADD a `lint-requests` antes de responder 201 (lo que no se espera es la ejecución del lint). Ante una falla de la DB (500) o de permission-service (503), snippet-service compensa borrando el blob y, si ya existía, la fila.

**Prioridad:** Must. **Estado:** Entregable 1: diseño.

**Estimación:** 8 puntos. Es el flujo con más pasos entre servicios: validación, bucket, DB, permisos, encolado del lint y compensación ante fallas parciales. Además sienta la base que reusan las historias 2, 3 y 4.

---

### Historia 2: Actualizar snippet mediante archivo

**Como** desarrollador
**Quiero** actualizar un snippet usando subidas de archivo
**Para** replicar en Snippet Searcher los cambios que hice en mis snippets en mi entorno local.

**Notas de la cátedra**
- Además del contenido, el usuario (owner) puede actualizar todos los datos del snippet.
- Toda actualización tiene que respetar las reglas del lenguaje especificado.
- Si el snippet es inválido, hay que informar qué regla del lenguaje incumplió y en qué línea y columna.

**Criterios de aceptación**

```gherkin
Escenario: actualización exitosa del contenido y los datos
  Dado un snippet "Doble" del que el usuario es OWNER
  Cuando envía PUT /api/snippets/{id} en multipart con un archivo cuyo contenido es:
    """
    let x: number = 7;
    println(x * 2);
    """
  Y además cambia name a "Doble de siete" y description a "Versión con 7"
  Entonces la respuesta es 200 con la metadata actualizada, sin esperar a que corran el lint ni los tests
  Y GET /api/snippets/{id} devuelve el contenido nuevo, un updated_at posterior y compliance PENDING
  Y más tarde el lint se vuelve a ejecutar sobre el contenido nuevo y compliance pasa a COMPLIANT o NON_COMPLIANT
  Y la versión formateada que se descargue desde ahora corresponde al contenido nuevo (historia 13)

Escenario: actualización solo de metadata
  Dado un snippet del que el usuario es OWNER
  Cuando envía PUT /api/snippets/{id} cambiando solo description, sin archivo ni version
  Entonces la respuesta es 200
  Y el contenido no cambia, y como el código no cambió no se vuelve a validar, ni a lintear, ni a correr los tests (decisión del equipo)

Escenario: cambio de versión que invalida el contenido
  Dado un snippet con version "1.1" y el contenido:
    """
    let flag: boolean = true;
    if (flag) { println(1); }
    """
  Cuando el owner envía PUT /api/snippets/{id} cambiando version a "1.0" sin cambiar el contenido
  Entonces la respuesta es 400 con errors: [{type: "Syntax", message: <descripción>, line: 1, column: 11}], porque "boolean" no existe en PrintScript 1.0
  Y el snippet queda exactamente como estaba antes del PUT, con version "1.1"

Escenario: contenido nuevo inválido
  Dado un snippet del que el usuario es OWNER
  Cuando sube un archivo con el contenido "println(x" (sin salto de línea final)
  Entonces la respuesta es 400 con errors: [{type: "Syntax", message: <descripción>, line: 1, column: 10}]
  Y el snippet conserva su contenido, su metadata y su updated_at anteriores

Escenario: falla el guardado a mitad de la actualización
  Dado un snippet del que el usuario es OWNER
  Y que la base de snippets falla al guardar el cambio, después de haber guardado el contenido nuevo
  Cuando envía PUT /api/snippets/{id} con contenido válido
  Entonces la respuesta es 500
  Y GET /api/snippets/{id} sigue devolviendo el contenido y la metadata anteriores (no quedan cambios a medias)

Escenario: usuario con permiso de lectura intenta actualizar
  Dado un snippet que le compartieron al usuario (permiso READ)
  Cuando envía PUT /api/snippets/{id}
  Entonces la respuesta es 403 y no se modifica nada

Escenario: snippet inexistente o sin permiso
  Cuando el usuario envía PUT /api/snippets/{id} con un id que no existe o sobre el que no tiene ningún permiso
  Entonces la respuesta es 404
```

**Componentes y endpoints**
- UI, nginx, snippet-service, permission-service, printscript-service, bucket, snippet-db, redis.
- `PUT /api/snippets/{id}` (multipart o JSON).
- Internos: `GET /internal/permissions/check` (devuelve `{type: OWNER | READ | NONE}`; NONE → 404, READ → 403). Si viene contenido nuevo o cambia la versión: GET del original si solo cambia la versión, `POST /validate`, lectura del contenido anterior, PUT de `{id}/original`, UPDATE de la fila (`updated_at`, `formatted_key = null`, compliance PENDING); si falla la DB, se restaura el contenido anterior en el bucket y se responde 500. Antes de responder 200 se hace XADD a `lint-requests` y uno por test a `test-requests` (historia 16), con los tests marcados PENDING. Si solo cambia nombre o descripción, solo el UPDATE de la fila.

**Prioridad:** Must. **Estado:** Entregable 1: diseño.

**Estimación:** 5 puntos. Reusa la validación y el guardado de la historia 1. Suma el chequeo de OWNER, la actualización parcial (solo metadata sin revalidar) y la restauración del contenido anterior para que un error no deje cambios a medias.

---

### Historia 3: Crear snippet en editor

**Como** desarrollador
**Quiero** crear un snippet en el editor
**Para** subir snippets a la plataforma sin necesidad de codearlo en mi IDE primero.

**Notas de la cátedra**
- Se usa un editor embebido en el browser para escribir el código del snippet. La nota menciona al administrador, pero es solo el punto de vista.
- Debe cumplir los mismos requisitos que la creación mediante archivo.

**Criterios de aceptación**

```gherkin
Escenario: creación exitosa desde el editor
  Dado un usuario autenticado que escribió en el editor de la UI:
    """
    let saludo: string = "hola";
    println(saludo);
    """
  Cuando la UI envía POST /api/snippets con JSON {name: "Saludo", description: "Imprime hola", language: "printscript", version: "1.0", content: <texto del editor>}
  Entonces la respuesta es 201
  Y el resultado observable es idéntico al de la historia 1: GET /api/snippets/{id} devuelve el contenido con compliance PENDING, el usuario figura como autor y el lint corre después en segundo plano

Escenario: error de sintaxis desde el editor
  Cuando la UI envía POST /api/snippets con version "1.0" y content "let x: number = ;"
  Entonces la respuesta es 400 con errors: [{type: "Syntax", line: 1, column: 17, message}]
  Y la UI puede marcar la posición del error en el editor con esos datos
  Y no se crea ningún snippet

Escenario: error de tipos
  Cuando la UI envía POST /api/snippets con version "1.0" y content 'let x: number = "hola";'
  Entonces la respuesta es 400 con errors: [{type: "Semantic", message: <descripción>, line: 1, column: 1}]

Escenario: contenido vacío
  Cuando la UI envía POST /api/snippets con content vacío
  Entonces la respuesta es 400 indicando que el contenido es obligatorio
```

**Componentes y endpoints**
- Los mismos que la historia 1. Cambia solo el formato del body: JSON en lugar de multipart.
- `POST /api/snippets` (JSON).

**Prioridad:** Must. **Estado:** Entregable 1: diseño.

**Estimación:** 2 puntos. Es el mismo caso de uso que la historia 1 con otro formato de entrada. El trabajo es aceptar JSON en el mismo endpoint y cubrirlo con tests.

---

### Historia 4: Actualizar snippet en editor

**Como** desarrollador
**Quiero** actualizar un snippet en el editor
**Para** hacer cambios rápidos en mi snippet sin tener que hacerlo en mi IDE local.

**Notas de la cátedra**
- Se usa un editor embebido en el browser para escribir el código del snippet. La nota menciona al administrador, pero es solo el punto de vista.
- Debe cumplir los mismos requisitos que la actualización mediante archivo.

**Criterios de aceptación**

```gherkin
Escenario: edición exitosa
  Dado un snippet del que el usuario es OWNER, abierto en el editor
  Cuando cambia "println(x * 2);" por "println(x * 3);" y la UI envía PUT /api/snippets/{id} con JSON {content: <texto nuevo>}
  Entonces la respuesta es 200
  Y GET /api/snippets/{id} devuelve el contenido nuevo

Escenario: edición inválida
  Cuando la UI envía PUT /api/snippets/{id} con content "let y: number = 3 +;"
  Entonces la respuesta es 400 con errors: [{type: "Syntax", message: <descripción>, line: 1, column: 20}]
  Y GET /api/snippets/{id} sigue devolviendo el contenido anterior

Escenario: edición sin permiso de owner
  Dado un snippet compartido con el usuario (READ)
  Cuando la UI envía PUT /api/snippets/{id}
  Entonces la respuesta es 403
```

**Componentes y endpoints**
- Los mismos que la historia 2.
- `PUT /api/snippets/{id}` (JSON).

**Prioridad:** Must. **Estado:** Entregable 1: diseño.

**Estimación:** 2 puntos. Es la historia 2 con body JSON. El trabajo real está en la historia 2.

---

### Historia 5: Visualización de todos los snippets

**Como** administrador de snippets
**Quiero** visualizar todos los snippets a los que tengo acceso
**Para** tener una visión rápida de todos los snippets a los que puedo acceder.

**Notas de la cátedra**
- Se puede elegir qué snippets ver según la relación con ellos: si es autor del snippet, si el snippet es compartido, o ambos.
- Hay que mostrar si cada snippet es válido o no según las reglas de linteo que le apliquen.
- La lista debe ser navegable: permitir filtrar por nombre, lenguaje y validez, y ordenar por esos mismos campos.

**Criterios de aceptación**

```gherkin
Antecedentes:
  Dado que el usuario A es owner de "Suma" (printscript, COMPLIANT) y de "Resta" (printscript, NON_COMPLIANT)
  Y que el usuario B le compartió "Saludo" (printscript, PENDING)
  Y que existe "Secreto", de B, que no está compartido con A

Escenario: ver todos los accesibles
  Cuando A envía GET /api/snippets?relation=ALL
  Entonces recibe "Suma", "Resta" y "Saludo", y no recibe "Secreto"
  Y cada ítem incluye id, name, language, version, autor y compliance (la "validez" que pide la cátedra)

Escenario: solo los propios
  Cuando A envía GET /api/snippets?relation=OWNED
  Entonces recibe "Suma" y "Resta"

Escenario: solo los compartidos
  Cuando A envía GET /api/snippets?relation=SHARED
  Entonces recibe solo "Saludo"

Escenario: filtro por nombre
  Cuando A envía GET /api/snippets?relation=ALL&name=su
  Entonces recibe solo "Suma" (coincidencia parcial y sin distinguir mayúsculas, decisión del equipo)

Escenario: filtro por validez
  Cuando A envía GET /api/snippets?relation=ALL&compliance=NON_COMPLIANT
  Entonces recibe solo "Resta"

Escenario: filtro por lenguaje
  Cuando A envía GET /api/snippets?relation=ALL&language=printscript
  Entonces recibe los tres snippets accesibles

Escenario: orden y paginación (la paginación es decisión del equipo)
  Cuando A envía GET /api/snippets?relation=ALL&sort=name&dir=asc&page=0&size=2
  Entonces recibe "Resta" y "Saludo", en ese orden
  Y la respuesta informa el total (3) para que la UI pagine

Escenario: parámetros inválidos
  Cuando A envía GET /api/snippets?relation=OTRO o sort=fecha
  Entonces la respuesta es 400

Escenario: usuario sin snippets
  Dado un usuario que no es owner de ningún snippet y no tiene ninguno compartido
  Cuando envía GET /api/snippets?relation=ALL
  Entonces la respuesta es 200 con una lista vacía
```

**Componentes y endpoints**
- UI, nginx, snippet-service, permission-service, snippet-db.
- `GET /api/snippets?relation=OWNED|SHARED|ALL&name=&language=&compliance=&sort=name|language|compliance&dir=&page=&size=`.
- Interno: `GET /internal/permissions/resources?resourceType=SNIPPET&userId=&relation=`.

**Prioridad:** Must. **Estado:** Entregable 1: diseño.

**Estimación:** 5 puntos. Hay que combinar datos de dos servicios (ids accesibles en permission-service, filtros, orden y página en snippet-db) sin romper la paginación, y pensar cómo escala cuando la lista de ids es larga.

---

### Historia 6: Visualización de un snippet

**Como** administrador de snippets
**Quiero** ver un snippet en particular
**Para** poder ver el contenido del snippet y las reglas de linteo que no pasó.

**Notas de la cátedra**
- Se ve el nombre, la descripción, el lenguaje y el contenido del snippet.
- Además se ven los tests del snippet y se pueden ejecutar.

**Criterios de aceptación**

```gherkin
Escenario: ver un snippet propio con violaciones de lint
  Dado que el usuario es owner de un snippet con el contenido:
    """
    let my_var: number = 1;
    println(my_var + 1);
    """
  Y que su configuración de lint tiene identifier_format = camel case y mandatory-variable-or-literal-in-println habilitada
  Y que el lint ya terminó
  Cuando envía GET /api/snippets/{id}
  Entonces la respuesta es 200 con name, description, language, version, content y compliance NON_COMPLIANT
  Y violations incluye {rule: "identifier_format", line: 1, column: 5, message}
  Y violations incluye {rule: "mandatory-variable-or-literal-in-println", line: 2, column: 1, message} (la librería reporta la posición del println)
  Y tests incluye la lista de tests del snippet con su status y last_run_at, y cada uno se puede correr (historia 9)

Escenario: ver un snippet compartido
  Dado un snippet compartido con el usuario (READ)
  Cuando envía GET /api/snippets/{id}
  Entonces la respuesta es 200 con los mismos datos, incluidos los tests
  Y las violaciones son las calculadas con las reglas del owner, no con las del usuario que mira

Escenario: lint pendiente
  Dado un snippet recién creado cuyo lint todavía no se procesó
  Cuando el owner envía GET /api/snippets/{id}
  Entonces compliance es PENDING y violations es una lista vacía

Escenario: snippet que dejó de ser válido
  Dado un snippet que la re-evaluación con una versión nueva del parser encontró inválido (T2)
  Cuando el owner envía GET /api/snippets/{id}
  Entonces compliance es NON_COMPLIANT y violations incluye {rule: "Syntax", message, line, column} con el error del parser

Escenario: snippet inexistente o sin permiso
  Cuando el usuario envía GET /api/snippets/{id} con un id inexistente o de un snippet que no le compartieron
  Entonces la respuesta es 404
```

**Componentes y endpoints**
- UI, nginx, snippet-service, permission-service, snippet-db, bucket.
- `GET /api/snippets/{id}`, `GET /api/snippets/{id}/tests`. La ejecución de tests se detalla en la historia 9.
- Interno: `GET /internal/permissions/check` (alcanza READ; OWNER incluye READ; NONE → 404).

**Prioridad:** Must. **Estado:** Entregable 1: diseño. La ejecución de tests desde esta vista depende de la historia 9.

**Estimación:** 3 puntos. Es una lectura con chequeo de permiso y una composición de DB y bucket. Para que la regla que no pasó aparezca, hay que agregar el id de la regla al `Warning` de la librería (limitación conocida).

---

### Historia 7: Compartir snippet

**Como** owner de un snippet
**Quiero** poder compartir mis snippets con otros usuarios
**Para** que ellos puedan visualizar los snippets que creé.

**Notas de la cátedra**
- El usuario con el que se comparte se elige de un listado.
- El listado de posibles usuarios se va filtrando a medida que se escribe.
- El usuario con el que se comparte tiene permiso de lectura sobre el snippet y sobre sus tests.

**Criterios de aceptación**

```gherkin
Escenario: compartir con un usuario elegido del listado
  Dado que A es owner del snippet S
  Y que A buscó "mar" y eligió a "maria@example.com" del listado (ver T3)
  Cuando A envía POST /api/snippets/{S}/share con {userId: <sub de María>}
  Entonces la respuesta es 204
  Y S aparece en GET /api/snippets?relation=SHARED de María
  Y María puede ver S con GET /api/snippets/{S}

Escenario: el compartido lee el snippet y sus tests, pero no los modifica
  Dado que S está compartido con María
  Cuando María envía GET /api/snippets/{S} y GET /api/snippets/{S}/tests
  Entonces ambas respuestas son 200
  Y cuando María envía PUT /api/snippets/{S}, POST /api/snippets/{S}/tests o POST /api/snippets/{S}/share
  Entonces cada respuesta es 403

Escenario: compartir de nuevo con el mismo usuario
  Dado que S ya está compartido con María
  Cuando A vuelve a enviar POST /api/snippets/{S}/share con el mismo userId
  Entonces la respuesta es 204, sin error (operación idempotente, decisión del equipo)
  Y S aparece una sola vez en GET /api/snippets?relation=SHARED de María

Escenario: compartir consigo mismo
  Cuando A envía POST /api/snippets/{S}/share con su propio userId
  Entonces la respuesta es 400
  Y A sigue siendo owner de S: puede editarlo y S sigue en su GET /api/snippets?relation=OWNED

Escenario: quien no es owner intenta compartir
  Dado que S está compartido con María (READ)
  Cuando María envía POST /api/snippets/{S}/share con el userId de un tercero
  Entonces la respuesta es 403

Escenario: usuario destino inexistente
  Cuando A envía POST /api/snippets/{S}/share con un userId que no existe en Auth0
  Entonces la respuesta es 400 y S no queda compartido con nadie nuevo

Escenario: snippet inexistente o sin permiso
  Cuando un usuario sin ningún permiso sobre S envía POST /api/snippets/{S}/share
  Entonces la respuesta es 404
```

**Componentes y endpoints**
- UI, nginx, snippet-service, permission-service, permission-db, Auth0 (Management API).
- `GET /api/users?search=&page=` (T3), `POST /api/snippets/{id}/share`.
- Internos: `GET /internal/permissions/check` (requiere OWNER: NONE → 404, READ → 403). snippet-service rechaza con 400 si `userId` es el `sub` del que comparte. `POST /internal/permissions` (type READ) verifica en Auth0 (`GET /api/v2/users/{id}` de la Management API) que el usuario exista, y si no, 400. El alta es `INSERT ... ON CONFLICT DO NOTHING`, por eso compartir dos veces no duplica.

**Prioridad:** Must. **Estado:** Entregable 1: diseño.

**Estimación:** 3 puntos. El endpoint en sí es chico (chequeo de OWNER, verificación del usuario en Auth0 y alta idempotente del permiso). La búsqueda de usuarios en Auth0 se estima aparte en T3.

---

### Historia 8: Crear tests para un snippet

**Como** desarrollador
**Quiero** crear tests para un snippet mío
**Para** probar si el snippet funciona bien y documentar su comportamiento.

**Notas de la cátedra**
- Un test se compone de una serie de inputs y una serie de outputs. Los inputs se consumen en el orden en que son pedidos. Los outputs se comparan en el orden en que se llama a `println`.
- Se pueden crear tests "inválidos": tests que, dados los inputs, no producen los outputs esperados.

**Criterios de aceptación**

```gherkin
Escenario: crear un test con inputs y outputs
  Dado que el usuario es owner de un snippet versión 1.1 con el contenido:
    """
    let nombre: string = readInput("Nombre?");
    println("Hola " + nombre);
    """
  Cuando envía POST /api/snippets/{id}/tests con {name: "saluda a Ana", inputs: ["Ana"], expectedOutputs: ["Hola Ana"]}
  Entonces la respuesta es 201 con el id del test y status PENDING
  Y GET /api/snippets/{id}/tests lo lista con inputs y outputs en el orden en que se cargaron

Escenario: crear un test sin inputs
  Dado un snippet versión 1.0 con el contenido:
    """
    let x: number = 5;
    println(x);
    println(x * 2);
    """
  Cuando el owner crea un test con inputs: [] y expectedOutputs: ["5", "10"]
  Entonces la respuesta es 201

Escenario: se permite crear un test "inválido"
  Dado el snippet del saludo
  Cuando el owner crea un test con inputs: ["Ana"] y expectedOutputs: ["Chau Ana"]
  Entonces la respuesta es 201, porque el test no se ejecuta al crearlo
  Y cuando se corra (historia 9), su status será FAILED

Escenario: editar y borrar un test
  Dado un test existente del snippet
  Cuando el owner envía PUT /api/snippets/{id}/tests/{testId} con expectedOutputs nuevos
  Entonces la respuesta es 200, el test se guarda con los outputs nuevos y su status vuelve a PENDING
  Y cuando envía DELETE /api/snippets/{id}/tests/{testId}, la respuesta es 204 y el test deja de listarse

Escenario: quien no es owner intenta crear un test
  Dado un snippet compartido con el usuario (READ)
  Cuando envía POST /api/snippets/{id}/tests
  Entonces la respuesta es 403

Escenario: datos incompletos
  Cuando el owner envía POST /api/snippets/{id}/tests sin name, o con inputs o expectedOutputs que no son listas
  Entonces la respuesta es 400

Escenario: test de otro snippet
  Cuando el owner envía PUT o DELETE /api/snippets/{id}/tests/{testId} con un testId que pertenece a otro snippet (aunque también sea suyo) o no existe
  Entonces la respuesta es 404 y ningún test cambia
```

**Componentes y endpoints**
- UI, nginx, snippet-service, permission-service, snippet-db.
- `POST /api/snippets/{id}/tests`, `GET /api/snippets/{id}/tests`, `PUT /api/snippets/{id}/tests/{testId}`, `DELETE /api/snippets/{id}/tests/{testId}`.
- Internos: `GET /internal/permissions/check` (GET alcanza READ; crear, editar y borrar requieren OWNER). El test se busca con `WHERE id = ? AND snippet_id = ?`.

**Prioridad:** Must. **Estado:** Entregable 1: diseño.

**Estimación:** 3 puntos. Es un CRUD con chequeo de permisos y listas ordenadas. No llama al lenguaje.

---

### Historia 9: Correr tests de un snippet

**Como** investigador
**Quiero** correr un test de un snippet al que tengo acceso
**Para** ver su ejecución.

**Notas de la cátedra**
- Los tests se ven cuando se visualiza el snippet.
- Se corre un test a la vez.
- Se ve el output del test a medida que es evaluado.

**Criterios de aceptación**

```gherkin
Escenario: test que pasa
  Dado un snippet versión 1.0 con el contenido:
    """
    let x: number = 5;
    println(x * 2);
    """
  Y un test con inputs: [] y expectedOutputs: ["10"]
  Y un usuario con permiso READ u OWNER sobre el snippet
  Cuando envía POST /api/snippets/{id}/tests/{testId}/run
  Entonces la respuesta es 200 con {status: PASSED, outputs: ["10"]}
  Y GET /api/snippets/{id}/tests muestra el test con status PASSED, last_output ["10"] y last_run_at actualizado

Escenario: test que no pasa
  Dado el snippet del saludo (versión 1.1) y un test con inputs: ["Ana"] y expectedOutputs: ["Chau Ana"]
  Cuando se corre el test
  Entonces la respuesta es 200 con {status: FAILED, outputs: ["Hola Ana"]}
  Y la UI puede mostrar lo esperado junto a lo obtenido

Escenario: error en tiempo de ejecución
  Dado un snippet versión 1.1 con el contenido:
    """
    println("Inicio");
    let edad: number = readInput("Edad?");
    println(edad + 1);
    """
  Y un test con inputs: ["abc"] y expectedOutputs: ["Inicio", "21"]
  Cuando se corre el test
  Entonces la respuesta es 200 con {status: ERROR, outputs: ["Inicio"], error: {type: "Runtime", message: <no se puede convertir "abc" a number>, line: 2, column: 5}}

Escenario: ejecución que excede el tiempo máximo
  Dado un test cuya ejecución no termina en 10 segundos (decisión del equipo)
  Cuando se corre el test
  Entonces la respuesta llega a los 10 segundos, sin esperar más, con status ERROR y un mensaje de timeout
  Y GET /api/snippets/{id}/tests muestra el test con status ERROR

Escenario: una request corre un solo test
  Dado un snippet con los tests T1 y T2
  Cuando el usuario envía POST /api/snippets/{id}/tests/{T1}/run
  Entonces la respuesta trae solo el resultado de T1
  Y el status, last_output y last_run_at de T2 no cambian

Escenario: test de otro snippet
  Cuando el usuario envía POST /api/snippets/{id}/tests/{testId}/run con un testId que no existe o pertenece a otro snippet
  Entonces la respuesta es 404

Escenario: sin acceso
  Cuando un usuario sin permiso sobre el snippet envía POST /api/snippets/{id}/tests/{testId}/run
  Entonces la respuesta es 404

Escenario (más adelante): output a medida que se evalúa
  Dado un test cuyo snippet imprime varias líneas
  Cuando se corre el test en la versión con streaming
  Entonces cada línea impresa por println llega a la UI por SSE en el momento en que se emite
  Y al final llega un evento con el status del test
```

**Componentes y endpoints**
- UI, nginx, snippet-service, permission-service, bucket, printscript-service, snippet-db.
- `POST /api/snippets/{id}/tests/{testId}/run`. A futuro, la variante SSE para ver el output en streaming.
- Internos: `GET /internal/permissions/check` (alcanza READ), el test se busca con `WHERE id = ? AND snippet_id = ?`, GET del original en el bucket, `POST /test` (printscript-service). El timeout de 10 s lo corta snippet-service en el cliente HTTP (decisión del equipo); además printscript-service limita la ejecución internamente para no dejar hilos colgados.

**Prioridad:** Should. **Estado:** Más adelante en la cursada. En el Entregable 1 queda diseñada la versión sincrónica. El streaming del output (SSE, a partir de `Output.emit` de la librería) se implementa cuando la cátedra lo vea.

**Estimación:** 5 puntos. La versión sincrónica es simple. El streaming por SSE, el timeout y el aislamiento de la ejecución de código de terceros suman complejidad.

---

### Historia 10: Ejecución interactiva de un snippet

**Como** investigador
**Quiero** ejecutar un snippet proporcionando los inputs a medida que hacen falta y viendo los outputs a medida que son impresos
**Para** probar el snippet y ver cómo corre.

**Notas de la cátedra**
- Los inputs se proporcionan a medida que son pedidos.
- El usuario ve los outputs a medida que son evaluados.
- Se corre una ejecución a la vez. La nota original dice "un test a la vez".

**Criterios de aceptación**

```gherkin
Escenario: ejecución con input pedido en el momento
  Dado un usuario con permiso READ sobre un snippet versión 1.1 con el contenido:
    """
    println("Inicio");
    let nombre: string = readInput("Nombre?");
    println("Hola " + nombre);
    """
  Cuando inicia la ejecución interactiva
  Entonces recibe el output "Inicio"
  Y luego recibe un pedido de input con el prompt "Nombre?"
  Y cuando envía "Ana", recibe el output "Hola Ana"
  Y al final recibe un evento de fin de ejecución

Escenario: error durante la ejecución
  Dado el snippet versión 1.1 de la historia 9 que pide "Edad?" con readInput y lo guarda en una variable number
  Cuando se ejecuta de forma interactiva y el usuario responde "abc"
  Entonces recibe el output "Inicio" y luego un evento de error {type: "Runtime", message, line: 2, column: 5}

Escenario: el usuario abandona la ejecución
  Dado una ejecución que espera un input
  Cuando el usuario cierra la conexión o no responde durante el tiempo máximo (decisión del equipo, a definir)
  Entonces la ejecución se cancela y el usuario puede iniciar una nueva

Escenario: una ejecución a la vez
  Dado un usuario con una ejecución interactiva en curso sobre el snippet
  Cuando intenta iniciar otra sobre el mismo snippet
  Entonces se rechaza hasta que termine o se cancele la primera

Escenario: sin acceso
  Cuando un usuario sin permiso sobre el snippet intenta ejecutarlo
  Entonces la respuesta es 404
```

**Componentes y endpoints**
- UI, nginx, snippet-service, permission-service, bucket, printscript-service.
- Endpoint a definir: canal bidireccional (WebSocket, o SSE para outputs más POST para inputs). Se apoya en `InputProvider.readInput(prompt)` y `Output.emit(line)` de la librería. Queda como decisión futura porque exige una sesión con estado, y eso choca con que printscript-service sea stateless.

**Prioridad:** Could. **Estado:** Más adelante en la cursada.

**Estimación:** 13 puntos. Exige sesión con estado, comunicación bidireccional, cancelación y límites de recursos. Además tensiona el diseño stateless de printscript-service.

---

### Historia 11: Habilitar reglas de formatting de un snippet

**Como** administrador
**Quiero** habilitar reglas de formateo
**Para** que todos los snippets que administro cumplan las reglas de estilo acordadas.

**Notas de la cátedra**
- Se deben poder habilitar y deshabilitar reglas.
- Por el momento solo se pueden habilitar las reglas predeterminadas de PrintScript.

**Criterios de aceptación**

```gherkin
Escenario: ver las reglas de formato disponibles
  Dado un usuario que nunca configuró reglas
  Cuando envía GET /api/rules/format?language=printscript
  Entonces recibe las reglas predeterminadas (enforce-spacing-around-equals, line-breaks-after-println, indent-inside-if, if-brace-same-line, etc.)
  Y cada regla indica si está habilitada, su valor por defecto y el tipo de valor (booleano o entero)

Escenario: habilitar una regla booleana y configurar una con valor
  Cuando el usuario envía PUT /api/rules/format?language=printscript con [{name: "enforce-spacing-around-equals", enabled: true}, {name: "line-breaks-after-println", enabled: true, value: "1"}]
  Entonces la respuesta es 202 con un jobId (el reformateo masivo es la historia 12)
  Y un GET /api/rules/format posterior refleja los cambios
  Y desde ese momento la descarga formateada de sus snippets usa las reglas nuevas (historia 13)

Escenario: deshabilitar una regla
  Dado que el usuario tiene habilitada enforce-spacing-around-equals
  Cuando envía PUT /api/rules/format con [{name: "enforce-spacing-around-equals", enabled: false}]
  Entonces la respuesta es 202 y GET /api/rules/format la muestra deshabilitada

Escenario: la configuración es por usuario
  Dado que A habilitó enforce-spacing-around-equals
  Cuando B envía GET /api/rules/format
  Entonces B ve los defaults, no la configuración de A

Escenario: regla inexistente
  Cuando el usuario envía PUT /api/rules/format con [{name: "tabs-en-vez-de-espacios", enabled: true}]
  Entonces la respuesta es 400 indicando que la regla no es una regla predeterminada de PrintScript
  Y no se aplica ningún cambio del lote: GET /api/rules/format devuelve lo mismo que antes

Escenario: valor fuera de rango
  Cuando el usuario envía line-breaks-after-println con value "5", o indent-inside-if con value "-1"
  Entonces la respuesta es 400 con el rango válido

Escenario: reglas incompatibles
  Cuando el usuario habilita a la vez if-brace-same-line e if-brace-below-line, o enforce-spacing-around-equals y enforce-no-spacing-around-equals
  Entonces la respuesta es 400 indicando el conflicto
```

**Componentes y endpoints**
- UI, nginx, snippet-service, snippet-db, printscript-service (defaults).
- `GET /api/rules/format?language=printscript`, `PUT /api/rules/format?language=printscript`.
- Interno: `GET /rules?type=FORMAT` (printscript-service). El PUT guarda `rule_config`, pone `formatted_key = null` en los snippets del owner y crea el job (historia 12) antes de responder 202.

**Prioridad:** Must. **Estado:** Entregable 1: diseño. La reformateada masiva que dispara el PUT es la historia 12.

**Estimación:** 3 puntos. Es un CRUD de configuración genérico (language, type, name, value) con validación contra los defaults que da el servicio de lenguaje: reglas booleanas y con valor, rangos y reglas incompatibles. Se estima igual que la historia 14, que usa el mismo mecanismo con sus propias validaciones.

---

### Historia 12: Formatting automático de snippets

**Como** administrador
**Quiero** que al habilitar una regla de formateo se formateen todos los snippets automáticamente
**Para** que todos los snippets siempre cumplan las reglas de estilo.

**Notas de la cátedra**
- El administrador no debe tener que esperar a que se formateen los snippets cada vez que habilita una regla.
- Como el proceso puede ser largo y el administrador tiene muchos snippets, el proceso debe ser tolerante a fallos: si falla, debe reanudar desde donde falló o saltear el snippet que causó la falla.

**Criterios de aceptación**

```gherkin
Escenario: el cambio de regla no bloquea
  Dado que el usuario es owner de 500 snippets
  Cuando envía PUT /api/rules/format?language=printscript habilitando enforce-spacing-around-equals
  Entonces recibe 202 con un jobId al instante, sin esperar a que se formatee ningún snippet (menos de 1 segundo, decisión del equipo)
  Y GET /api/jobs/{jobId} muestra type FORMAT y status RUNNING, y una vez repartido el trabajo informa total 500

Escenario: resultado del formateo
  Dado un snippet con el contenido "let x:number=5;"
  Y reglas del owner con enforce-spacing-around-equals, enforce-spacing-after-colon-in-declaration y sin espacio antes de los dos puntos
  Cuando el job procesa ese snippet
  Entonces GET /api/snippets/{id}/download?formatted=true devuelve "let x: number = 5;"
  Y GET /api/snippets/{id}/download?formatted=false sigue devolviendo "let x:number=5;": el original nunca se sobrescribe
  Y el compliance del snippet no cambia (formatear no es lintear)

Escenario: consultar el progreso
  Cuando el usuario que lanzó el job envía GET /api/jobs/{jobId}
  Entonces recibe total, done, failed y status
  Y cuando done + failed llega a total, status es DONE
  Y si otro usuario consulta ese jobId, la respuesta es 404

Escenario: owner sin snippets en ese lenguaje
  Dado un usuario que no es owner de ningún snippet printscript
  Cuando cambia sus reglas de formato
  Entonces recibe 202 y GET /api/jobs/{jobId} muestra total 0 y status DONE

Escenario: se cae una réplica de printscript-service a mitad del job
  Dado un job en curso
  Cuando una réplica de printscript-service se cae con snippets a medio procesar
  Entonces esos snippets los procesa otra réplica pasados 30 segundos de inactividad (decisión del equipo)
  Y el job termina en DONE con done + failed = total: ningún snippet queda sin procesar ni se cuenta dos veces

Escenario: se reinicia snippet-service mientras reparte el trabajo
  Dado un job recién creado cuyo reparto quedó a medias
  Cuando snippet-service vuelve a arrancar
  Entonces el reparto se retoma y el job termina en DONE con el total correcto, sin snippets duplicados ni contados dos veces

Escenario: un snippet que siempre falla
  Dado un snippet cuyo formateo falla en cada intento
  Cuando se agotan los reintentos (3 entregas, decisión del equipo)
  Entonces el job cuenta un failed más, sigue con los demás snippets y termina en DONE
  Y el compliance de ese snippet no cambia
  Y su descarga formateada se sigue calculando en el momento (historia 13)

Escenario: el snippet cambió mientras esperaba su turno
  Dado un job en curso que todavía no procesó el snippet S
  Y que el owner actualiza el contenido de S antes de que se procese
  Cuando llega el resultado calculado sobre el contenido anterior
  Entonces ese resultado se descarta: la descarga formateada de S corresponde siempre al contenido vigente
```

**Componentes y endpoints**
- snippet-service, redis (streams `bulk-job-requests`, `format-requests`, `format-results`, `format-requests-dlq`), printscript-service (consumer group `printscript-workers`), bucket, snippet-db (`bulk_job`, `bulk_job_item`).
- `PUT /api/rules/format?language=printscript` (202 con jobId), `GET /api/jobs/{jobId}`.
- Mecanismo: el PUT guarda `rule_config`, pone `formatted_key = null`, crea el `bulk_job` (RUNNING), hace XADD a `bulk-job-requests` y responde 202. snippet-service consume ese stream, pide los ids OWNED a permission-service, fija `total`, crea los `bulk_job_item` y hace XADD de cada snippet a `format-requests`; recién al final hace XACK, así un reinicio repite el reparto sin duplicar. printscript-service reclama mensajes huérfanos con `XAUTOCLAIM` (min-idle 30 s) y, con más de 3 entregas, los pasa a `format-requests-dlq`; snippet-service consume la DLQ y marca el ítem FAILED. Los resultados se ignoran si su `snippetVersion` no coincide con el `updated_at` actual. El resultado va a `{id}/formatted` y actualiza `formatted_key`; `{id}/original` no se toca.
- Interno: `POST /format` (en el worker, el mismo cálculo se hace desde el stream).

**Prioridad:** Should. **Estado:** Más adelante en la cursada. En el Entregable 1 queda diseñado el mecanismo de streams, reintentos y DLQ.

**Estimación:** 8 puntos. Suma procesamiento asincrónico distribuido, reintentos, DLQ, idempotencia y seguimiento de progreso.

---

### Historia 13: Descarga de snippet

**Como** investigador
**Quiero** descargar un snippet
**Para** evitar copiar y pegar, y así no cometer errores.

**Notas de la cátedra**
- Se puede descargar la versión original y la versión formateada del snippet.

**Criterios de aceptación**

```gherkin
Escenario: descargar la versión original
  Dado un usuario con permiso READ u OWNER sobre un snippet con el contenido "let x:number=5;"
  Cuando envía GET /api/snippets/{id}/download?formatted=false
  Entonces recibe 200 con el archivo "let x:number=5;" byte a byte
  Y el header Content-Disposition trae un nombre de archivo derivado del nombre del snippet

Escenario: descargar la versión formateada
  Dado un snippet con el contenido "let x:number=5;"
  Y que su owner tiene habilitadas enforce-spacing-around-equals y enforce-spacing-after-colon-in-declaration, sin espacio antes de los dos puntos
  Cuando un usuario con permiso READ u OWNER envía GET /api/snippets/{id}/download?formatted=true
  Entonces recibe 200 con "let x: number = 5;"
  Y el resultado es el mismo si ya lo había formateado el job de la historia 12 o si nunca se formateó

Escenario: la versión formateada está siempre al día
  Dado un snippet que ya se formateó
  Cuando el owner cambia su contenido (historia 2) o cambia sus reglas de formato (historia 11)
  Y alguien envía GET /api/snippets/{id}/download?formatted=true antes de que corra un nuevo formateo
  Entonces recibe el contenido vigente formateado con las reglas vigentes del owner, nunca una versión vieja

Escenario: las reglas son las del owner
  Dado un snippet compartido con María, cuyas reglas de formato son distintas de las del owner
  Cuando María descarga la versión formateada
  Entonces el resultado usa las reglas del owner

Escenario: descargar no modifica el snippet
  Cuando cualquier usuario descarga la versión formateada
  Entonces GET /api/snippets/{id}/download?formatted=false sigue devolviendo el original byte a byte

Escenario: sin acceso
  Cuando un usuario sin permiso envía GET /api/snippets/{id}/download
  Entonces la respuesta es 404
```

**Componentes y endpoints**
- UI, nginx, snippet-service, permission-service, bucket, printscript-service.
- `GET /api/snippets/{id}/download?formatted=true|false`.
- Internos: `GET /internal/permissions/check` (alcanza READ). `formatted=false`: GET de `{id}/original`. `formatted=true`: si `formatted_key` no es null, GET de `{id}/formatted`; si es null (se invalida al cambiar el contenido y al cambiar las reglas de formato del owner), `POST /format` con el original y las reglas del owner, sin persistir el resultado.

**Prioridad:** Should. **Estado:** Entregable 1: diseño.

**Estimación:** 3 puntos. Es una lectura del bucket con permiso. El formateo en el momento cuando no hay versión al día agrega un caso.

---

### Historia 14: Habilitar reglas de linting de un snippet

**Como** administrador
**Quiero** habilitar reglas de linteo
**Para** que todos los snippets que administro cumplan con las reglas de linting.

**Notas de la cátedra**
- Se deben poder habilitar y deshabilitar reglas.
- Por el momento solo se pueden habilitar las reglas predeterminadas de PrintScript.

**Criterios de aceptación**

```gherkin
Escenario: ver las reglas de lint disponibles
  Cuando el usuario envía GET /api/rules/lint?language=printscript
  Entonces recibe identifier_format (valores: camel case, snake case), mandatory-variable-or-literal-in-println y mandatory-variable-or-literal-in-readInput (marcada como solo para 1.1)
  Y cada regla indica si está habilitada y su valor, sea override del usuario o default

Escenario: habilitar y configurar
  Cuando el usuario envía PUT /api/rules/lint?language=printscript con [{name: "identifier_format", enabled: true, value: "snake case"}, {name: "mandatory-variable-or-literal-in-println", enabled: true}]
  Entonces la respuesta es 202 con un jobId (el re-lint masivo es la historia 15)
  Y un GET /api/rules/lint posterior muestra esos valores como overrides del usuario

Escenario: deshabilitar
  Dado que mandatory-variable-or-literal-in-println está habilitada
  Cuando el usuario la deshabilita con PUT /api/rules/lint
  Entonces sus snippets dejan de reportar esa violación cuando se re-lintean (historia 15)

Escenario: regla o valor inválido
  Cuando el usuario envía una regla que no existe, o identifier_format con value "kebab case"
  Entonces la respuesta es 400 y no se aplica ningún cambio del lote: GET /api/rules/lint devuelve lo mismo que antes

Escenario: la configuración es por usuario
  Dado que A cambió identifier_format a "snake case"
  Cuando B envía GET /api/rules/lint
  Entonces B ve los defaults, no la configuración de A
```

**Componentes y endpoints**
- UI, nginx, snippet-service, snippet-db, printscript-service (defaults).
- `GET /api/rules/lint?language=printscript`, `PUT /api/rules/lint?language=printscript`.
- Interno: `GET /rules?type=LINT`.

**Prioridad:** Must. **Estado:** Entregable 1: diseño. El re-lint masivo que dispara el PUT es la historia 15.

**Estimación:** 3 puntos. Usa el mismo mecanismo genérico de la historia 11 con type LINT y se estima igual: cambian las reglas, sus valores válidos y la marca de reglas que solo aplican a 1.1.

---

### Historia 15: Linting automático de snippets

**Como** administrador
**Quiero** que al modificar una regla de linting se evalúen todos los snippets automáticamente
**Para** poder ver cuáles de mis snippets respetan las reglas y cuáles no.

**Notas de la cátedra**
- El administrador no debe tener que esperar a que se linteen los snippets cada vez que habilita una regla.
- Mismo requisito de tolerancia a fallos que la historia 12: si falla, reanudar desde donde falló o saltear el snippet que causó la falla.

**Criterios de aceptación**

```gherkin
Escenario: el cambio de regla dispara un re-lint asincrónico
  Dado que el usuario es owner de 300 snippets
  Cuando envía PUT /api/rules/lint?language=printscript cambiando identifier_format a "snake case"
  Entonces recibe 202 con un jobId al instante, sin esperar el resultado
  Y GET /api/jobs/{jobId} muestra type LINT y status RUNNING, y una vez repartido el trabajo informa total 300
  Y a medida que el job los toma, los snippets figuran con compliance PENDING hasta que se evalúan

Escenario: resultado por snippet
  Dado un snippet con "let miVar: number = 1;" y identifier_format = snake case
  Cuando el job lo procesa
  Entonces GET /api/snippets/{id} muestra compliance NON_COMPLIANT y una única violación {rule: "identifier_format", line: 1, column: 5}
  Y las violaciones de la evaluación anterior ya no aparecen
  Y un snippet sin violaciones queda COMPLIANT

Escenario: snippet inválido para el parser
  Dado un snippet que no pasa la validación del parser al lintearlo
  Cuando el job lo procesa
  Entonces queda NON_COMPLIANT con una violación cuya rule es el tipo de error ("Syntax", "Lexical" o "Semantic"), con mensaje, línea y columna

Escenario: el listado refleja el avance
  Dado un job LINT en curso
  Cuando el usuario envía GET /api/snippets?relation=OWNED&compliance=PENDING
  Entonces ve los snippets que todavía no se procesaron
  Y GET /api/jobs/{jobId} muestra done y failed crecientes hasta status DONE

Escenario: se cae una réplica de printscript-service
  Dado un job en curso en el que se cae una réplica de printscript-service
  Entonces los snippets que tenía a medio procesar los procesa otra réplica pasados 30 segundos de inactividad (decisión del equipo)
  Y el job termina en DONE con done + failed = total

Escenario: un snippet que siempre falla
  Dado un snippet cuya evaluación falla en cada intento
  Cuando se agotan los reintentos (3 entregas, decisión del equipo)
  Entonces el snippet queda con compliance FAILED, el job cuenta un failed más y sigue con el resto

Escenario: los snippets compartidos se evalúan con las reglas de su owner
  Dado que B tiene un snippet compartido con A
  Cuando A cambia sus reglas de lint
  Entonces el job de A no incluye el snippet de B y su compliance no cambia
```

**Componentes y endpoints**
- snippet-service, redis (`bulk-job-requests`, `lint-requests`, `lint-results`, `lint-requests-dlq`), printscript-service (`printscript-workers`), permission-service (ids OWNED), snippet-db (`lint_violation`, `bulk_job`, `bulk_job_item`).
- `PUT /api/rules/lint?language=printscript` (202 con jobId), `GET /api/jobs/{jobId}`.
- Mecanismo: el mismo reparto durable de la historia 12 con `lint-requests` (el reparto marca cada snippet PENDING). Al aplicar un resultado: `DELETE lint_violation WHERE snippet_id = ?` y luego se insertan las nuevas. Un mensaje que pasa a `lint-requests-dlq` deja el snippet en FAILED.

**Prioridad:** Should. **Estado:** Más adelante en la cursada. En el Entregable 1 queda diseñado. El mismo stream `lint-requests` ya se usa en el Entregable 1 para el lint individual al crear o actualizar.

**Estimación:** 5 puntos. Reusa la infraestructura de la historia 12. Lo nuevo es persistir las violaciones y el cambio de compliance.

---

### Historia 16: Testing automático de snippets

**Como** desarrollador
**Quiero** que al modificar un snippet se corran todos mis tests automáticamente
**Para** saber de forma automática qué tests pasan y cuáles fallan.

**Notas de la cátedra**
- El resultado de los tests no modifica el update del snippet.

**Criterios de aceptación**

```gherkin
Escenario: la actualización dispara los tests
  Dado un snippet con 3 tests del que el usuario es owner
  Cuando envía un PUT /api/snippets/{id} válido
  Entonces recibe 200 sin esperar a que corran los tests
  Y un GET /api/snippets/{id}/tests inmediatamente posterior muestra los 3 tests con status PENDING
  Y más tarde cada test muestra PASSED, FAILED o ERROR según su resultado sobre el contenido nuevo

Escenario: resultados de los tests
  Dado un snippet versión 1.0 con el contenido:
    """
    let x: number = 5;
    println(x * 2);
    """
  Y un test con inputs: [] y expectedOutputs: ["10"]
  Cuando el owner cambia "println(x * 2);" por "println(x * 3);" con PUT /api/snippets/{id}
  Entonces, una vez procesado, GET /api/snippets/{id}/tests muestra el test con status FAILED, last_output ["15"] y last_run_at actualizado

Escenario: un test que falla no revierte el update
  Dado que todos los tests fallan después del PUT
  Entonces el contenido nuevo del snippet se mantiene
  Y el PUT ya había respondido 200

Escenario: update inválido no dispara tests
  Cuando el owner envía un PUT con contenido inválido
  Entonces la respuesta es 400 y los tests conservan su status, last_output y last_run_at

Escenario: resultados viejos se descartan
  Dado que el owner actualiza el snippet dos veces seguidas
  Cuando llega el resultado de un test calculado sobre la primera versión
  Entonces ese resultado se ignora: el test termina mostrando el resultado sobre la versión vigente

Escenario: un test que no se puede ejecutar
  Dado un test cuya ejecución falla en cada intento por un problema de la plataforma
  Cuando se agotan los reintentos (3 entregas, decisión del equipo)
  Entonces el test queda con status ERROR y los demás tests siguen su curso

Escenario: snippet sin tests
  Cuando el owner actualiza un snippet sin tests
  Entonces la respuesta es 200 igual que con tests
```

**Componentes y endpoints**
- snippet-service, redis (`test-requests`, `test-results`, `test-requests-dlq`), printscript-service (worker), snippet-db (`snippet_test`).
- `PUT /api/snippets/{id}` (dispara), `GET /api/snippets/{id}/tests` (consulta).
- Mecanismo: antes de responder 200, snippet-service marca cada test PENDING y hace un XADD por test a `test-requests` (con `testId`, `jobId = null` y la nueva `snippetVersion`); lo que no se espera es la ejecución. Los resultados con `snippetVersion` distinta del `updated_at` actual se ignoran. Un mensaje que pasa a `test-requests-dlq` deja el test en ERROR.

**Prioridad:** Should. **Estado:** Entregable 1: diseño.

**Estimación:** 5 puntos. Usa el mismo esquema de streams de las historias 12 y 15. Lo específico es disparar desde el update y descartar resultados viejos por snippetVersion.

## 4. Historias técnicas y habilitadoras (agregadas por el equipo)

> **Estas historias no están en la lista de la cátedra.** Las agrega el equipo porque la consigna las exige (autenticación y re-evaluación con cada versión nueva del parser) o porque sin ellas las historias de la cátedra no funcionan o no se pueden entregar (búsqueda de usuarios, borrado, librería publicada, entorno local, CI).

### T1: Autenticación obligatoria con Auth0

**Como** usuario de la plataforma
**Quiero** iniciar sesión con Auth0
**Para** que mis snippets estén asociados a mi identidad y nadie anónimo pueda usar la plataforma.

**Origen:** consigna ("los usuarios no pueden ser anónimos") y aclaración de la cátedra (usuarios en Auth0).

```gherkin
Escenario: login
  Dado un usuario no autenticado que abre la UI
  Cuando inicia sesión con Auth0 Universal Login (Authorization Code con PKCE)
  Entonces la UI obtiene un access token JWT con audience igual a la API de Snippet Searcher
  Y lo envía en el header Authorization en cada request a /api/**

Escenario: request sin token
  Cuando llega a cualquier endpoint /api/** una request sin header Authorization
  Entonces la respuesta es 401

Escenario: token inválido
  Cuando llega a /api/** un JWT vencido, con firma inválida, con otro issuer o con otra audience
  Entonces la respuesta es 401, tanto en los endpoints de snippets como en los de usuarios

Escenario: identidad del usuario
  Dado un JWT válido
  Entonces los snippets que crea figuran con el sub del token como autor, y sus reglas y permisos quedan asociados a ese sub
  Y ningún endpoint acepta el userId del usuario actual como parámetro

Escenario: endpoints internos
  Cuando se intenta acceder a /internal/** o a printscript-service a través de nginx
  Entonces la respuesta es 404, porque esas rutas solo son alcanzables dentro de la red interna
```

**Componentes:** UI, Auth0, nginx, snippet-service y permission-service (resource servers de Spring Security: validan firma con el JWKS de Auth0, `iss`, `aud` y `exp`; el `aud` no se valida solo con `issuer-uri`, hay que configurar `spring.security.oauth2.resourceserver.jwt.audiences` o un `OAuth2TokenValidator` propio). snippet-service propaga el JWT del usuario a permission-service. printscript-service no valida JWT: no autoriza nada, solo computa, el camino asincrónico no tiene token y solo es alcanzable en la red interna; así el servicio que se replica por cada lenguaje no se acopla a Auth0.
**Prioridad:** Must. **Estado:** Entregable 1: diseño.
**Estimación:** 5 puntos. Hay que configurar el tenant, la API y la aplicación en Auth0, sumar el resource server en snippet-service y permission-service (con la validación de audience), propagar el JWT entre ellos y probar los casos de rechazo.

### T2: Re-evaluación de todos los snippets con cada versión nueva del parser

**Como** mantenedor de la plataforma
**Quiero** que al desplegar una versión nueva del motor de PrintScript se re-evalúen y validen todos los snippets
**Para** saber qué snippets siguen siendo válidos y cumplen las reglas con el parser nuevo.

**Origen:** consigna ("con cada versión nueva del parser del lenguaje, se deberán re-evaluar y validar todos los snippets").

```gherkin
Escenario: arranca una versión nueva del motor
  Dado que todos los snippets fueron evaluados con el motor "1.1.0"
  Cuando se despliega printscript-service con engineVersion "1.2.0"
  Entonces, sin que nadie lo pida, cada snippet se vuelve a validar y lintear con las reglas de su owner
  Y durante el proceso los snippets figuran con compliance PENDING
  Y al terminar, GET /api/snippets/{id} de cada snippet evaluado muestra evaluatedWith "1.2.0" y compliance COMPLIANT o NON_COMPLIANT (los que no se pudieron evaluar quedan FAILED, ver abajo)

Escenario: un snippet que deja de ser válido
  Dado un snippet que con el parser nuevo tiene un error de sintaxis
  Cuando se re-evalúa
  Entonces el snippet no se borra: queda con compliance NON_COMPLIANT y una violación {rule: "Syntax", message, line, column}
  Y su owner lo ve en GET /api/snippets?relation=OWNED&compliance=NON_COMPLIANT

Escenario: reinicio sin cambio de versión
  Cuando printscript-service se reinicia con la misma engineVersion
  Entonces ningún snippet vuelve a PENDING ni cambia su compliance

Escenario: varias réplicas arrancan a la vez
  Cuando arrancan 3 réplicas con la misma engineVersion nueva
  Entonces cada snippet se re-evalúa una sola vez para esa versión

Escenario: un snippet que no se puede evaluar
  Dado un snippet cuya re-evaluación falla en cada intento
  Cuando se agotan los reintentos (3 entregas, decisión del equipo)
  Entonces queda con compliance FAILED y la re-evaluación sigue con el resto, como en las historias 12 y 15

Escenario: el job es del sistema
  Entonces la re-evaluación no la lanzó ningún usuario y no se consulta por GET /api/jobs/{jobId}
```

**Componentes:** printscript-service, redis (`language-events`, `lint-requests`, `lint-results`, `lint-requests-dlq`), snippet-service, snippet-db (`bulk_job` con `engine_version` y `user_id` nulo, `bulk_job_item`).
**Mecanismo:** al arrancar, printscript-service publica en `language-events` `{language, engineVersion}`. snippet-service lo consume; si ya existe un `bulk_job` con `type = REEVALUATE` y ese `engine_version` (en cualquier estado), ignora el evento, porque cada réplica publica el mismo. Si no, crea el job y encola en `lint-requests` (que incluye la validación) cada snippet con `evaluated_with` distinto. `evaluated_with` se toma del `engineVersion` que trae cada resultado.
**Prioridad:** Must, porque la pide la consigna. **Estado:** Entregable 1: diseño. Comparte la implementación asincrónica con las historias 12 y 15.
**Estimación:** 5 puntos. Reusa la infraestructura de los jobs masivos. Lo nuevo es el evento de versión, la deduplicación entre réplicas y el campo evaluated_with.

### T3: Búsqueda de usuarios para compartir

**Como** owner de un snippet
**Quiero** buscar usuarios por nombre o email mientras escribo
**Para** elegir con quién compartir (habilita la historia 7).

```gherkin
Escenario: búsqueda incremental
  Dado que en Auth0 existen "maria@example.com", "mario@example.com" y "juan@example.com"
  Cuando el usuario envía GET /api/users?search=mar&page=0
  Entonces recibe María y Mario con userId (sub), nombre y email
  Y no recibe a Juan

Escenario: no se lista a sí mismo
  Cuando el usuario busca un texto que coincide con su propio email
  Entonces no aparece en los resultados

Escenario: Auth0 no disponible o con rate limit
  Cuando la Management API de Auth0 falla o responde 429
  Entonces la respuesta es 503 con un mensaje claro y la UI puede reintentar

Escenario: sin texto se lista a todos
  Dado que en Auth0 existen "maria@example.com", "mario@example.com" y "juan@example.com"
  Cuando el usuario envía GET /api/users?page=0 sin search
  Entonces recibe la primera página de todos los usuarios
  Y no se recibe a sí mismo

Escenario: filtra desde la primera letra
  Cuando el usuario envía GET /api/users?search=j&page=0
  Entonces recibe a Juan
  Y no recibe a María ni a Mario
```

**Componentes:** UI, nginx, permission-service, Auth0 Management API.
**Notas técnicas (no son criterios de aceptación):** permission-service reusa el token M2M (client credentials, scope `read:users`) hasta que vence y cachea los resultados de búsqueda durante un período corto (decisión del equipo), para no pegarle a Auth0 en cada tecla. Sin search se devuelve la primera página en vez de una lista vacía, porque la consigna (historia 7) pide elegir de un listado que se va filtrando a medida que se escribe.
**Endpoint:** `GET /api/users?search=&page=`.
**Prioridad:** Must, porque sin ella no se puede hacer la historia 7. **Estado:** Entregable 1: diseño.
**Estimación:** 3 puntos. Integración con una API externa, token M2M y caché.

### T4: Eliminar snippet

**Como** owner de un snippet
**Quiero** eliminarlo
**Para** no acumular snippets que ya no uso.

```gherkin
Escenario: borrado por el owner
  Dado un snippet del que el usuario es owner, con 2 tests y compartido con María
  Cuando envía DELETE /api/snippets/{id}
  Entonces la respuesta es 204
  Y GET /api/snippets/{id}, GET /api/snippets/{id}/tests y GET /api/snippets/{id}/download responden 404, tanto para el owner como para María
  Y el snippet deja de aparecer en los listados del owner y de María

Escenario: usuario con permiso de lectura
  Cuando María envía DELETE /api/snippets/{id}
  Entonces la respuesta es 403 y el snippet sigue disponible

Escenario: snippet inexistente o sin permiso
  Cuando el usuario envía DELETE /api/snippets/{id} con un id inexistente o sobre el que no tiene ningún permiso
  Entonces la respuesta es 404

Escenario: se borra un snippet con trabajo asincrónico pendiente
  Dado un snippet con un lint, un formateo o un test todavía en curso
  Cuando el owner lo borra
  Entonces el snippet no reaparece en ningún listado cuando llega ese resultado
```

**Componentes:** snippet-service, permission-service, snippet-db, bucket. Se borran la fila, sus tests y violaciones, los blobs `{id}/original` y `{id}/formatted` y los permisos de (SNIPPET, id). Los resultados asincrónicos de un snippet borrado se descartan sin error.
**Endpoint:** `DELETE /api/snippets/{id}`. Interno: `DELETE /internal/permissions?resourceType=&resourceId=`.
**Prioridad:** Should. **Estado:** Entregable 1: diseño.
**Estimación:** 3 puntos. Borrado distribuido en tres lugares (DB, bucket y permisos) con orden y compensación.

### T5: Publicar la librería printscript y consumirla desde printscript-service

**Como** equipo de desarrollo
**Queremos** publicar la librería printscript como artefacto versionado y consumirla desde printscript-service
**Para** reusar el lenguaje sin copiar código y poder actualizar el parser de forma controlada (lo que dispara T2).

```gherkin
Escenario: publicación en release
  Dado un tag de release "v1.1.0" en el repo printscript
  Cuando corre el pipeline de release
  Entonces se publican org.printscript:runner, formatter y linter versión 1.1.0 en GitHub Packages

Escenario: consumo desde el servicio
  Dado que printscript-service declara org.printscript:runner:1.1.0, además de formatter y linter (runner los expone como implementation)
  Cuando se compila con credenciales de lectura de GitHub Packages tomadas de variables de entorno
  Entonces el build resuelve las dependencias sin copiar código de la librería

Escenario: reporte de la regla incumplida
  Dado el linter publicado
  Cuando reporta un Warning
  Entonces incluye el id de la regla, además del mensaje y la posición (necesario para la historia 6)

Escenario: versión expuesta
  Cuando se consulta GET /versions en printscript-service
  Entonces devuelve {language: "printscript", versions: ["1.0", "1.1"], engineVersion: <versión de la librería>}

Escenario: snippet-service no depende de la librería
  Entonces el build de snippet-service no tiene ninguna dependencia org.printscript
```

**Componentes:** repo printscript, GitHub Packages, printscript-service.
**Prioridad:** Must. **Estado:** Entregable 1: diseño.
**Estimación:** 3 puntos. Configurar la publicación con Gradle y las credenciales, y agregar el id de regla al Warning.

### T6: Levantar el entorno local con docker-compose

**Como** desarrollador del equipo
**Quiero** levantar toda la plataforma con un solo comando
**Para** desarrollar y probar con paridad dev/prod (12-factor X).

```gherkin
Escenario: levantar todo
  Dado el repo snippet-searcher-infra clonado y un archivo .env a partir de .env.example
  Cuando corro docker compose up
  Entonces quedan corriendo nginx (80), snippet-service (8080), permission-service (8081), printscript-service (8082), snippet-db (5432), permission-db (5433), Azurite (10000) y redis (6379)
  Y la UI (5173) accede a los servicios solo a través de nginx

Escenario: configuración por entorno
  Entonces cada servicio recibe sus backing services por variables de entorno (DB_URL, REDIS_URL, BUCKET_CONNECTION_STRING, BUCKET_CONTAINER=snippets, LANGUAGE_SERVICES_PRINTSCRIPT_URL, datos de Auth0)
  Y ningún secreto real queda versionado en el repo

Escenario: arranque ordenado
  Entonces los servicios esperan a que sus bases, Redis y el bucket estén sanos (healthchecks) antes de aceptar tráfico
  Y el contenedor "snippets" de Azurite y los streams (pedidos, resultados, DLQ, bulk-job-requests y language-events) con sus consumer groups se crean si no existen

Escenario: aislamiento de red
  Entonces solo nginx publica un puerto hacia la UI en el perfil que simula producción
  Y printscript-service y las rutas /internal/** no son accesibles desde afuera de la red de compose
```

**Componentes:** snippet-searcher-infra (compose, nginx.conf), imágenes de los tres servicios.
**Prioridad:** Must. **Estado:** Entregable 1: diseño.
**Estimación:** 5 puntos. Compose con 8 contenedores, healthchecks, inicialización del bucket y de todos los streams con sus consumer groups, configuración de nginx y un perfil que simula producción. Es más trabajo de integración de lo que parece y bloquea al resto del equipo si sale mal.

### T7: CI por repo

**Como** equipo de desarrollo
**Queremos** que cada repo tenga su pipeline de integración continua
**Para** detectar errores antes de mergear y mantener versionado y deploy independientes (multirepo).

```gherkin
Escenario: chequeo en cada pull request
  Dado un PR abierto en snippet-service, permission-service, printscript-service o printscript
  Cuando se crea o actualiza el PR
  Entonces GitHub Actions corre ./gradlew check (build, tests, linters y cobertura configurados)
  Y el PR no se puede mergear si el check falla

Escenario: tests de integración entre servicios
  Entonces el CI de cada servicio incluye tests de integración o de contrato contra las APIs que consume (por ejemplo, el contrato Language para snippet-service)

Escenario: imagen en release
  Cuando se hace un release de un servicio
  Entonces se construye y publica su imagen Docker con la versión SemVer

Escenario: infra
  Cuando se abre un PR en snippet-searcher-infra
  Entonces se valida la sintaxis del compose y de la configuración de nginx
```

**Componentes:** GitHub Actions en los cinco repos, GitHub Packages.
**Prioridad:** Must. **Estado:** Entregable 1: diseño.
**Estimación:** 5 puntos. Son pipelines similares en cinco repos, pero suman los tests de integración o de contrato entre servicios, la publicación de imágenes y las credenciales para GitHub Packages.

## 5. Resumen de prioridades y estimaciones

| # | Historia | Prioridad | Estado | Puntos |
|---|---|---|---|---|
| 1 | Crear un nuevo snippet mediante archivo | Must | Entregable 1: diseño | 8 |
| 2 | Actualizar snippet mediante archivo | Must | Entregable 1: diseño | 5 |
| 3 | Crear snippet en editor | Must | Entregable 1: diseño | 2 |
| 4 | Actualizar snippet en editor | Must | Entregable 1: diseño | 2 |
| 5 | Visualización de todos los snippets | Must | Entregable 1: diseño | 5 |
| 6 | Visualización de un snippet | Must | Entregable 1: diseño | 3 |
| 7 | Compartir snippet | Must | Entregable 1: diseño | 3 |
| 8 | Crear tests para un snippet | Must | Entregable 1: diseño | 3 |
| 9 | Correr tests de un snippet | Should | Más adelante en la cursada | 5 |
| 10 | Ejecución interactiva de un snippet | Could | Más adelante en la cursada | 13 |
| 11 | Habilitar reglas de formatting de un snippet | Must | Entregable 1: diseño | 3 |
| 12 | Formatting automático de snippets | Should | Más adelante en la cursada | 8 |
| 13 | Descarga de snippet | Should | Entregable 1: diseño | 3 |
| 14 | Habilitar reglas de linting de un snippet | Must | Entregable 1: diseño | 3 |
| 15 | Linting automático de snippets | Should | Más adelante en la cursada | 5 |
| 16 | Testing automático de snippets | Should | Entregable 1: diseño | 5 |
| T1 | Autenticación obligatoria con Auth0 | Must | Entregable 1: diseño | 5 |
| T2 | Re-evaluación con versión nueva del parser | Must | Entregable 1: diseño | 5 |
| T3 | Búsqueda de usuarios para compartir | Must | Entregable 1: diseño | 3 |
| T4 | Eliminar snippet | Should | Entregable 1: diseño | 3 |
| T5 | Publicar y consumir la librería printscript | Must | Entregable 1: diseño | 3 |
| T6 | Entorno local con docker-compose | Must | Entregable 1: diseño | 5 |
| T7 | CI por repo | Must | Entregable 1: diseño | 5 |

## 6. Trazabilidad

| Historia | Endpoint(s) | Diagrama de secuencia |
|---|---|---|
| 1. Crear snippet mediante archivo | `POST /api/snippets` (multipart), `GET /api/languages` | diagramas/secuencia-crear-snippet.puml |
| 2. Actualizar snippet mediante archivo | `PUT /api/snippets/{id}` (multipart) | diagramas/secuencia-actualizar-snippet.puml |
| 3. Crear snippet en editor | `POST /api/snippets` (JSON) | diagramas/secuencia-crear-snippet.puml |
| 4. Actualizar snippet en editor | `PUT /api/snippets/{id}` (JSON) | diagramas/secuencia-actualizar-snippet.puml |
| 5. Visualización de todos los snippets | `GET /api/snippets?relation=&name=&language=&compliance=&sort=&dir=&page=&size=` | diagramas/secuencia-listar-snippets.puml |
| 6. Visualización de un snippet | `GET /api/snippets/{id}`, `GET /api/snippets/{id}/tests` | diagramas/secuencia-correr-test.puml (ver el snippet y correr sus tests) |
| 7. Compartir snippet | `GET /api/users?search=`, `POST /api/snippets/{id}/share` | diagramas/secuencia-compartir-snippet.puml |
| 8. Crear tests para un snippet | `POST /api/snippets/{id}/tests`, `PUT` y `DELETE /api/snippets/{id}/tests/{testId}` | — |
| 9. Correr tests de un snippet | `POST /api/snippets/{id}/tests/{testId}/run` | diagramas/secuencia-correr-test.puml |
| 10. Ejecución interactiva | a definir (WebSocket o SSE) | — |
| 11. Habilitar reglas de formatting | `GET` y `PUT /api/rules/format?language=printscript` | diagramas/secuencia-cambiar-regla-lint.puml (análogo con type FORMAT) |
| 12. Formatting automático | `PUT /api/rules/format`, `GET /api/jobs/{jobId}` | diagramas/secuencia-cambiar-regla-lint.puml (análogo con el stream `format-requests`) |
| 13. Descarga de snippet | `GET /api/snippets/{id}/download?formatted=` | diagramas/secuencia-descargar-snippet.puml |
| 14. Habilitar reglas de linting | `GET` y `PUT /api/rules/lint?language=printscript` | diagramas/secuencia-cambiar-regla-lint.puml |
| 15. Linting automático | `PUT /api/rules/lint`, `GET /api/jobs/{jobId}` | diagramas/secuencia-cambiar-regla-lint.puml |
| 16. Testing automático | `PUT /api/snippets/{id}`, `GET /api/snippets/{id}/tests` | diagramas/secuencia-actualizar-snippet.puml |
| T1. Autenticación con Auth0 | todos los `/api/**` (header Authorization) | diagramas/secuencia-autenticacion.puml |
| T2. Re-evaluación con versión nueva | stream `language-events`, `GET /versions` (interno) | diagramas/secuencia-reevaluar-version.puml |
| T3. Búsqueda de usuarios | `GET /api/users?search=&page=` | diagramas/secuencia-compartir-snippet.puml |
| T4. Eliminar snippet | `DELETE /api/snippets/{id}` | — |
| T5. Librería printscript | `GET /versions` (interno) | — |
| T6. docker-compose | — | — |
| T7. CI por repo | — | — |
