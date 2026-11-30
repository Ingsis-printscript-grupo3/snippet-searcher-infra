# ADR-004: Rutas públicas: la UI y la API en el mismo dominio, con la API bajo `/api`, y sin CORS

- **Estado**: aceptada (2026-11-29)
- **Implementación**: parcial. Desde snippet-searcher-infra#15 (2026-11-29) la UI está en el stack y el proxy la sirve en el mismo dominio que la API: todo lo que no es una ruta del backend va a la UI. Falta el resto: nginx enruta `/snippets`, `/jobs/<id>`, `/file-types`, `/rules/<algo>` y `/users` sin el prefijo `/api`, y el CORS sigue activo en snippet-service (`common/CorsConfig.kt`), que toma los orígenes de `CORS_ALLOWED_ORIGINS` en `docker-stack.yml`: dev, prod y `http://localhost:5173`.
- **Resuelve**: la parte de rutas de E2 en `auditoria/01-faltantes.md` (N09, N10, y la falta de ruta de F18 y F19). La parte de deploy de E2 va en ADR-005 a ADR-007.
- **Confirma**: `docs/01-arquitectura.md` §7.1, que ya prometía el prefijo `/api`.

## Contexto

- Cada ambiente tiene un solo dominio (`grupo3-snippet-dev.duckdns.org` y `grupo3-snippet-prod.duckdns.org`), y nginx es la única entrada (N09). nginx elige a quién mandarle cada pedido según la ruta.
- Al mismo dominio llegan dos tipos de pedido:
  - **De página**: el usuario escribe una URL o recarga. Contesta la UI. Es una SPA: su nginx interno devuelve `index.html` para cualquier ruta (`ui/nginx.conf`, `try_files ... /index.html`) y después React Router elige la pantalla.
  - **De datos**: el JavaScript de la página llama a la API.
- **Las rutas chocan.** La pantalla `/rules` (`ui/src/App.tsx`) y el endpoint `GET/PUT /rules/{type}` (`ss/rule/RuleController.kt:19`) empiezan igual.
  - El proxy de Vite lo esquiva con la regex `'^/rules/'` (`ui/vite.config.ts`). Su comentario lo admite: "/rules a secas es una pantalla de la UI".
  - En nginx, una regla `/rules` rompe una de las dos cosas: o el F5 en la pantalla (le contestaría snippet-service), o la carga de datos de esa pantalla.
- Hoy nginx solo enruta `/snippets` y `/users` (`infra/nginx/templates/default.conf.template:57-66`).
  - `/rules`, `/jobs` y `/file-types` no llegan a snippet-service en la VM.
  - La UI no está: falta `location /` (`:68`).
- **CORS hoy**:
  - snippet-service lo configura (`ss/common/CorsConfig.kt`) con tres orígenes (`infra/docker-stack.yml:99`). permission-service no tiene.
  - El comentario de `CorsConfig.kt:7-9` ya dice que, con nginx adelante, UI y backend comparten origen y la config "deja de hacer falta".
  - El de `docker-stack.yml:97-98` explica por qué igual están los dominios propios. snippet-service no tiene `forward-headers-strategy`, así que Spring ve el pedido como `http`, y un `Origin: https://...` del mismo dominio le parece cruzado.
- **Qué dice la cátedra**:
  - La consigna, los casos de uso y los apuntes no mencionan CORS, nginx ni dominios.
  - La clase `theory/06-https.pdf` (diapositivas 28 a 40) enseña CORS con código de Spring y la advertencia de `http.cors {}` con Spring Security. No tiene una tarea que lo exija; la tarea con checklist está en `05-ssh-docker-swarm.pdf` y no lo menciona.
  - La tabla de same-origin de esa clase (diapositiva 30) marca `https://snippets.duckdns.org/api/snippets` como **mismo origen** que una UI en `https://snippets.duckdns.org`. Es exactamente el diseño elegido.
  - El ejemplo de "el problema" de esa clase usa la API en otro subdominio (`api.snippets.duckdns.org`). El ejemplo de configuración permite `http://localhost:5173`.
  - El kit de la UI trae por defecto `BACKEND_URL = "http://localhost:8080/api"` (`ui@8ac3338:src/utils/constants.ts:2`). En el kit lo usan solo los specs de Cypress.
  - Con ese default, en la compu de cada uno la UI (`:5173`) y la API (`:8080`) quedan en distinto puerto, que es distinto origen. Ahí CORS sí hace falta. Es el escenario de la clase y, muy probablemente, el de la mayoría de los grupos.

## Opciones

**Rutas**

| | A. Mismo dominio, API bajo `/api` | B. Mismo dominio, sin prefijo | C. Dos dominios |
|---|---|---|---|
| Qué es | Todo pedido de datos empieza con `/api`. En nginx, `/api/...` va a los servicios y todo lo demás a la UI | Las rutas de hoy, con reglas finas en nginx (`= /rules` a la UI, `/rules/` al servicio) o renombrando la pantalla | Un subdominio para la UI y otro para la API, en cada ambiente |
| ¿Puede volver a chocar? | No. La regla solo mira el prefijo | Sí. Cada pantalla o endpoint nuevo con nombre parecido obliga a revisar nginx y el proxy de Vite | No |
| CORS | No hace falta | No hace falta | Hace falta en los dos servicios (hoy falta en permission-service). Cada pedido con `Authorization` dispara antes un preflight `OPTIONS` |
| Trabajo | Cambiar la base URL de la UI, que es configuración. Tres `location` en nginx y el proxy de Vite | Una regla por recurso, en nginx y en Vite, que se mantiene a mano. Renombrar la pantalla es tocar el kit, y la cátedra dice que la UI solo se configura | Un subdominio DuckDNS y un certificado más por ambiente, CORS, y reescribir §7.1 |

**CORS** (con A, ningún pedido de la UI es cross-origin)

| | 1. Borrar la configuración | 2. Mantener CORS para desarrollo local, como el kit y la clase |
|---|---|---|
| Qué es | Mismo origen en todos lados: en la VM lo da nginx y en la compu de cada uno, el proxy de Vite | En local, la UI le pega directo a `:8080` y `:8081`, con CORS en los dos servicios solo para `http://localhost:5173`. En la VM sigue siendo mismo origen |
| A favor | Local y VM funcionan igual. Sin configuración que nadie ejercita | Sigue al pie de la letra el escenario de la clase. Queda código de CORS para mostrar |
| En contra | Si un profe espera ver CORS configurado, hay que saber explicar por qué no hace falta | Local y VM se comportan distinto. Hay que agregarlo en permission-service. Se deja de usar el proxy de Vite, que ya anda |

## Decisión

**Rutas: opción A. CORS: opción 1, se borra.**

- **nginx** (`default.conf.template`):
  - `location /api/users` → permission-service.
  - `location /api/` → snippet-service.
  - `location /` → el contenedor de la UI (imagen `printscript-ui`). Su propio nginx ya resuelve el fallback a `index.html`, así que el proxy principal no necesita conocer las pantallas.
  - Al reenviar, nginx saca el `/api` (`rewrite ^/api/(.*)$ /$1 break;`) y agrega `X-Forwarded-Prefix: /api`.
  - `/internal/**` y printscript-service siguen sin exponerse: ninguna `location` lleva a ellos.
- **El prefijo lo saca nginx.** Los servicios no saben con qué ruta se publican, y llamarlos directo (`localhost:8080`) sigue siendo sin `/api`.
- **UI**: la base de la API es `/api` en todos los ambientes. Va como default en `getBaseUrl()` (`ui/src/utils/apiClient.ts:20-39`) y no como build-arg.
- **Proxy de Vite**: `/api/users` → permission-service y `/api` → snippet-service, en ese orden y sacando el prefijo. Se borra la regex `'^/rules/'`. Así, también en la compu de cada uno la UI le pide todo a su propio origen.
- **CORS**:
  - Se borran `CorsConfig.kt`, `CorsConfigTest.kt`, `cors.allowed-origins` y `CORS_ALLOWED_ORIGINS` del stack.
  - permission-service no necesita nada.
  - Cuando entre Spring Security (ADR-003), **no** se activa `cors {}`.

## Por qué

- **Elimina el choque de raíz.** La regla de nginx no depende de cómo se llamen las pantallas ni los endpoints.
- **Es el contrato que esperaba la cátedra.** El kit apunta a `.../api`, y la clase de HTTPS usa esa misma forma de URL como ejemplo de mismo origen.
- **Solo se configura la UI, no se desarrolla.** Cambia la base URL; no se tocan pantallas del kit.
- **De paso, enruta lo que hoy falta.** Un solo `location /api/` cubre todo snippet-service: `/rules`, `/jobs`, `/file-types` y los endpoints que vengan.
- **Sin pedidos cross-origin, CORS no tiene nada que hacer.** CORS es la forma en que un servidor le da permiso a una página de **otro** origen para leer sus respuestas. Si la página y la API comparten esquema, host y puerto, el navegador no lo consulta.
- **La misma forma de trabajar en la compu y en la VM.** Con el proxy de Vite, un problema de rutas o de origen aparece en los dos lados o en ninguno.

## Por qué no las otras

- **B. Sin prefijo, con reglas finas en nginx.**
  - Es un parche. El choque vuelve con cada pantalla o endpoint nuevo de nombre parecido, y la regla hay que mantenerla en dos lugares (nginx y Vite).
  - La variante de renombrar la pantalla `/rules` es modificar el kit, y la cátedra pide configurar la UI, no desarrollarla.
  - Además obliga a listar cada recurso de snippet-service en nginx: hoy ya faltan tres (`/rules`, `/jobs`, `/file-types`).
- **C. Dos dominios.**
  - No da nada que A no dé: nginx ya separa la UI de la API.
  - Suma un subdominio DuckDNS y un certificado por ambiente.
  - Obliga a configurar CORS en los dos servicios, y permission-service hoy no lo tiene.
  - Cada pedido con `Authorization: Bearer` deja de ser "simple", así que el navegador manda antes un `OPTIONS` de preflight. Se puede cachear, pero por URL: `/snippets/1` y `/snippets/2` preguntan cada uno.
- **`server.servlet.context-path=/api` en cada servicio, en vez de que nginx saque el prefijo.**
  - Su ventaja: los `Location` saldrían con `/api` solos.
  - Se descarta porque el prefijo es asunto de la puerta de entrada, no de cada servicio. Cambiarían las URLs de toda llamada directa: el health del compose, Postman y los tests que levantan el servidor.
  - El único `Location` que hay se resuelve con `X-Forwarded-Prefix`.
- **`VITE_API_URL` como build-arg por ambiente.** El valor es `/api` en todos los ambientes, así que no tiene por qué ser una variable. Cada build-arg de más complica usar la misma imagen de la UI en dev y en prod (ADR-006 y ADR-007).
- **CORS opción 2: mantenerlo para desarrollo local.**
  - Haría que local y VM se comporten distinto, y que un error aparezca en un lado y no en el otro.
  - Ya pasó con la config actual: Spring tomaba como cruzados pedidos del propio dominio y hubo que agregar los dominios a la lista (`docker-stack.yml:97-98`).
  - Habría que sumarlo en permission-service, más `http.cors {}` con Spring Security, para un caso que el proxy de Vite ya resuelve.
- **Dejar `CorsConfig` "por las dudas", sin usarlo.** Es configuración que nadie ejercita. Si algún día hace falta, se vuelve a agregar con el origen concreto que la necesite. No se reemplaza por `allowedOrigins("*")`, que permite que cualquier página lea la API.

## Consecuencias

**Costos aceptados**

- **Las rutas públicas y las internas difieren en `/api`.**
  - README y colecciones de Postman usan `/api/...` contra la VM o Vite, y la ruta sin prefijo contra el servicio directo.
  - Cypress: los specs del kit interceptan `BACKEND_URL + "/snippets"`. Con la base relativa, `BACKEND_URL` tiene que apuntar al origen de la UI más `/api` (por ejemplo, `http://localhost:5173/api`), si no los `cy.intercept` no coinciden.
- **Todo snippet-service queda público por defecto**, también lo que se agregue después.
  - Actuator solo expone health (`ss/application.properties:5`), así que `/api/actuator/health` queda público, y está bien.
  - Un endpoint que no deba ser público va en otro servicio o se bloquea en nginx.
- **Los servicios no saben del prefijo.** Si generan una URL para el navegador, tienen que agregárselo.
  - Hoy el único caso es el `Location: /jobs/{id}` del PUT de reglas (`ss/rule/RuleController.kt:42`). El navegador lo resolvería a `/jobs/...`, que es la UI.
  - La UI hoy no lo lee. Si lo usa, hay dos caminos: armarlo con `X-Forwarded-Prefix` (`server.forward-headers-strategy=framework` y `ServletUriComponentsBuilder`) o leer `X-Job-Id`.
- **Si en el futuro otra página de otro dominio tiene que usar la API, vuelve CORS**, con ese origen concreto y en los dos servicios.
- **El navegador habla con Auth0, que está en otro dominio.** Eso se configura en el panel de Auth0, cargando el dominio de cada ambiente en Allowed Web Origins y en las URLs de callback y de logout.

**Qué cambia en el código** (el paso a paso está en `02-arquitectura-objetivo.md`)

- **infra**:
  - `default.conf.template`: las tres `location`, el `rewrite` y `X-Forwarded-Prefix`.
  - `docker-stack.yml`: el servicio `ui` en la red `backend`, y se saca `CORS_ALLOWED_ORIGINS` (y el comentario de las líneas 97-98).
  - La UI se deploya como los demás servicios (ADR-005). Cómo se construye y se promueve su imagen se decide en ADR-006 y ADR-007.
- **snippet-service**:
  - Se borran `CorsConfig.kt`, `CorsConfigTest.kt` y `cors.allowed-origins`.
  - Al agregar Spring Security, sin `cors {}`.
- **permission-service**: nada.
- **printscript-ui**:
  - `/api` como default en `getBaseUrl()` y el proxy de Vite nuevo.
  - `BACKEND_URL` de Cypress con el origen de la UI.
  - Revisar si `VITE_API_URL` y `BACKEND_URL` siguen haciendo falta en el `Dockerfile` y en `vite.config.ts`.
- **Auth0** (un tenant por ambiente, ADR-007): en cada tenant, callback, logout y Allowed Web Origins con la raíz del dominio de ese ambiente. `http://localhost:5173` va solo en el tenant de dev.
- **Docs**:
  - §7.1: agregar `/api/file-types` (existe en vez de `/languages`) y cambiar "nginx resuelve CORS" por "UI y API comparten origen: no hay CORS".
  - Actualizar los README que muestran rutas.
- **Checklist manual**: confirmar con la cátedra que, con UI y API en el mismo dominio, está bien no configurar CORS.

## Para la defensa

- **"¿Y CORS?"**
  - No lo configuramos porque no hay pedidos cross-origin. La UI y la API comparten esquema, host y puerto: en la VM por nginx y en local por el proxy de Vite.
  - Es el caso que la clase de HTTPS marca como "mismo origin: sí" (diapositiva 30).
- **"¿Entonces cualquier página puede leer su API?"**
  - No. La same-origin policy la aplica el navegador por defecto, y la API no le da permiso a nadie de otro origen.
  - Demo: en la consola de otra página, `fetch("https://grupo3-snippet-dev.duckdns.org/api/snippets")` queda "bloqueado por la política CORS".
- **"¿Y si la UI estuviera en otro dominio?"** Ahí sí haría falta, con ese origen concreto, en los dos servicios y con `http.cors {}` en Spring Security. Es la opción C, descartada arriba.
