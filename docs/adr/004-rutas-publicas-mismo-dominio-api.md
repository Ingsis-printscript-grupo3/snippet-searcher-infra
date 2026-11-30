# ADR-004: Rutas públicas: la UI y la API en el mismo dominio, con la API bajo `/api`, y validando el origen

- **Estado**: aceptada (2026-11-29). La parte de CORS se revisó el 2026-11-30, después de la consulta por Discord: pasó de "se borra" a "se valida el origen" (ver "Decisión").
- **Implementación**: parcial.
  - **Rutas**: desde snippet-searcher-infra#15 (2026-11-29) la UI está en el stack y el proxy la sirve en el mismo dominio que la API: todo lo que no es una ruta del backend va a la UI. Falta el prefijo: nginx enruta `/snippets`, `/jobs/<id>`, `/file-types`, `/rules/<algo>` y `/users` sin `/api`.
  - **Origen**: **hecha y verificada en dev y en prod** (2026-11-30). Llegó a prod con infra#36 y permission-service#21, en ese orden, y después se recargó el proxy en cada VM (`git pull` del clon de infra y `docker service update --force` del proxy). Con un `Origin` ajeno, `/health`, la UI, `/snippets` y `/users` dan 403, y el preflight también; sin `Origin` o con el propio, todo responde como antes (ver "Consecuencias"). snippet-service ya tenía `common/CorsConfig.kt`; permission-service lo suma con la misma lista blanca, y nginx rechaza con 403 los pedidos con un `Origin` ajeno. Los dos servicios toman `CORS_ALLOWED_ORIGINS` de su archivo en `stack/` (solo `https://${DOMAIN}`).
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
- **CORS al 2026-11-29**, antes de la revisión (desde entonces cambió: ver "Implementación"):
  - snippet-service lo configuraba (`ss/common/CorsConfig.kt`) con tres orígenes, en el `docker-stack.yml` de ese momento. Desde ADR-019 el stack está en `stack/` y la lista es solo `https://${DOMAIN}`. permission-service no tenía.
  - El comentario de `CorsConfig.kt:7-9` en snippet-service dice que, con nginx adelante, UI y backend comparten origen y la config "deja de hacer falta".
  - El comentario de `stack/snippet-service.yml` explica por qué igual está el dominio propio. snippet-service no tiene `forward-headers-strategy`, así que Spring ve el pedido como `http`, y un `Origin: https://...` del mismo dominio le parece cruzado.
- **Qué dice la cátedra**:
  - La consigna, los casos de uso y los apuntes no mencionan CORS, nginx ni dominios.
  - La clase `theory/06-https.pdf` (diapositivas 28 a 40) enseña CORS con código de Spring y la advertencia de `http.cors {}` con Spring Security. No tiene una tarea que lo exija; la tarea con checklist está en `05-ssh-docker-swarm.pdf` y no lo menciona.
  - La tabla de same-origin de esa clase (diapositiva 30) marca `https://snippets.duckdns.org/api/snippets` como **mismo origen** que una UI en `https://snippets.duckdns.org`. Es exactamente el diseño elegido.
  - El ejemplo de "el problema" de esa clase usa la API en otro subdominio (`api.snippets.duckdns.org`). El ejemplo de configuración permite `http://localhost:5173`.
  - El kit de la UI trae por defecto `BACKEND_URL = "http://localhost:8080/api"` (`ui@8ac3338:src/utils/constants.ts:2`). En el kit lo usan solo los specs de Cypress.
  - Con ese default, en la compu de cada uno la UI (`:5173`) y la API (`:8080`) quedan en distinto puerto, que es distinto origen. Ahí CORS sí hace falta. Es el escenario de la clase y, muy probablemente, el de la mayoría de los grupos.
- **La consulta por Discord** (Juanse Zanelli, 2026-11-29). Se le preguntó si hacía falta CORS con la UI y la API en el mismo dominio. Respondió:
  - En teoría no: con todo en el mismo origen no pasaría nada, y hoy el navegador casi seguro no deja hacer un pedido desde otro dominio, aunque depende del navegador.
  - **Pero igual lo deberían validar**: el header de allow origin desde nginx y un bean de validación en Spring.

## Opciones

**Rutas**

| | A. Mismo dominio, API bajo `/api` | B. Mismo dominio, sin prefijo | C. Dos dominios |
|---|---|---|---|
| Qué es | Todo pedido de datos empieza con `/api`. En nginx, `/api/...` va a los servicios y todo lo demás a la UI | Las rutas de hoy, con reglas finas en nginx (`= /rules` a la UI, `/rules/` al servicio) o renombrando la pantalla | Un subdominio para la UI y otro para la API, en cada ambiente |
| ¿Puede volver a chocar? | No. La regla solo mira el prefijo | Sí. Cada pantalla o endpoint nuevo con nombre parecido obliga a revisar nginx y el proxy de Vite | No |
| CORS | No hace falta | No hace falta | Hace falta en los dos servicios (hoy falta en permission-service). Cada pedido con `Authorization` dispara antes un preflight `OPTIONS` |
| Trabajo | Cambiar la base URL de la UI, que es configuración. Tres `location` en nginx y el proxy de Vite | Una regla por recurso, en nginx y en Vite, que se mantiene a mano. Renombrar la pantalla es tocar el kit, y la cátedra dice que la UI solo se configura | Un subdominio DuckDNS y un certificado más por ambiente, CORS, y reescribir §7.1 |

**CORS** (con A, ningún pedido de la UI es cross-origin)

| | 1. Borrar la configuración | 2. Mantener CORS para desarrollo local, como el kit y la clase | 3. Validar el origen en nginx y en los dos servicios |
|---|---|---|---|
| Qué es | Mismo origen en todos lados: en la VM lo da nginx y en la compu de cada uno, el proxy de Vite | En local, la UI le pega directo a `:8080` y `:8081`, con CORS en los dos servicios solo para `http://localhost:5173`. En la VM sigue siendo mismo origen | Mismo origen como en la 1, más una lista blanca con un solo origen: el dominio del ambiente (y `localhost:5173` en local). nginx corta con 403 lo que trae otro `Origin`, y cada servicio lo vuelve a chequear con su `CorsConfig` |
| A favor | Local y VM funcionan igual. Sin configuración que nadie ejercita | Sigue al pie de la letra el escenario de la clase. Queda código de CORS para mostrar | Es lo que pidió la consulta. Un pedido que una página ajena dispara desde el navegador se corta en el servidor, sin depender solo de que el navegador no deje leer la respuesta. Local y VM funcionan igual |
| En contra | Contradice la consulta. Toda la protección queda del lado del navegador | Local y VM se comportan distinto. Se deja de usar el proxy de Vite, que ya anda | Configuración en tres lugares, que tiene que coincidir con el dominio. Ya pasó que no coincidía (ADR-008, "Verificación") |

## Decisión

**Rutas: opción A. CORS: opción 3, se valida el origen.** Al principio se había elegido la opción 1; se cambió después de la consulta por Discord.

- **nginx** (`default.conf.template`):
  - `location /api/users` → permission-service.
  - `location /api/` → snippet-service.
  - `location /` → el contenedor de la UI (imagen `printscript-ui`). Su propio nginx ya resuelve el fallback a `index.html`, así que el proxy principal no necesita conocer las pantallas.
  - Al reenviar, nginx saca el `/api` (`rewrite ^/api/(.*)$ /$1 break;`) y agrega `X-Forwarded-Prefix: /api`.
  - `/internal/**` y printscript-service siguen sin exponerse: ninguna `location` lleva a ellos.
- **El prefijo lo saca nginx.** Los servicios no saben con qué ruta se publican, y llamarlos directo (`localhost:8080`) sigue siendo sin `/api`.
- **UI**: la base de la API es `/api` en todos los ambientes. Va como default en `getBaseUrl()` (`ui/src/utils/apiClient.ts:20-39`) y no como build-arg.
- **Proxy de Vite**: `/api/users` → permission-service y `/api` → snippet-service, en ese orden y sacando el prefijo. Se borra la regex `'^/rules/'`. Así, también en la compu de cada uno la UI le pide todo a su propio origen.
- **Origen**:
  - **nginx**: un `map` sobre `$http_origin` y un `if (...) { return 403; }` en el server del 443. Pasa el pedido sin `Origin` (curl, Postman, navegar, un GET del mismo origen) y el que trae exactamente `https://${DOMAIN}`. Todo lo demás es 403, también el preflight `OPTIONS`.
  - **nginx no agrega `Access-Control-Allow-Origin`.** Ese header da permiso a otro origen, no lo quita. Además Spring ya lo pone cuando corresponde, y con los dos la respuesta saldría con el header repetido, que el navegador descarta.
  - **snippet-service**: queda `common/CorsConfig.kt` como está, con `cors {}` en Spring Security.
  - **permission-service**: suma `common/CorsConfig.kt` (solo `GET`, que es lo único que llama la UI, y los headers `Authorization` y `Content-Type`, que la UI manda en todo pedido) y `cors {}` en su `SecurityConfig`.
  - **Los dos** toman la lista de `cors.allowed-origins`: `CORS_ALLOWED_ORIGINS=https://${DOMAIN}` en el stack, y `http://localhost:5173` por default en local.

## Por qué

- **Elimina el choque de raíz.** La regla de nginx no depende de cómo se llamen las pantallas ni los endpoints.
- **Es el contrato que esperaba la cátedra.** El kit apunta a `.../api`, y la clase de HTTPS usa esa misma forma de URL como ejemplo de mismo origen.
- **Solo se configura la UI, no se desarrolla.** Cambia la base URL; no se tocan pantallas del kit.
- **De paso, enruta lo que hoy falta.** Un solo `location /api/` cubre todo snippet-service: `/rules`, `/jobs`, `/file-types` y los endpoints que vengan.
- **Con la UI en el mismo origen, el navegador no necesita permiso de CORS.** CORS es la forma en que un servidor le da permiso a una página de **otro** origen para leer sus respuestas. Si la página y la API comparten esquema, host y puerto, el navegador no lo consulta.
- **Pero igual se valida el origen, del lado del servidor.** La same-origin policy la aplica el navegador, y no impide que el pedido salga: un pedido "simple" de otra página llega igual al servidor, y lo que el navegador bloquea es leer la respuesta. Con la lista blanca, un pedido que llega con el `Origin` de otra página se rechaza antes de tocar la API, aunque traiga token. Es una sola regla ("solo nuestro dominio"), y está en nginx y en cada servicio, así un servicio sigue protegido si algún día se lo expone por otro camino.
- **Es una capa más, no el control de acceso.** El `Origin` lo pone el navegador: curl o un script lo omiten y pasan la validación. Lo que protege la API es el JWT, y otra página no lo puede adjuntar porque está en el `localStorage` de nuestro origen (ADR-014), que es también por qué no hace falta CSRF. La validación de origen frena a páginas de otro origen dentro de un navegador.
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
- **CORS opción 1: borrar la configuración** (la que se había elegido el 2026-11-29).
  - Contradice la consulta: "igual lo deberían validar".
  - Deja toda la protección en manos del navegador. El servidor contestaría a cualquier `Origin`, y lo único que impide que otra página lea la respuesta es que el navegador cumpla la same-origin policy.
- **CORS opción 2: mantenerlo solo para desarrollo local.**
  - Haría que local y VM se comporten distinto, y que un error aparezca en un lado y no en el otro.
  - Ya pasó con la config de antes: Spring tomaba como cruzados pedidos del propio dominio y hubo que agregar los dominios a la lista (comentario de `stack/snippet-service.yml`).
  - Deja de usar el proxy de Vite, que ya resuelve el caso local.
- **`add_header Access-Control-Allow-Origin` en nginx**, como sugería la consulta.
  - El header no valida nada: le **da permiso** a ese origen para leer la respuesta. Con la UI en el mismo origen, no cambia nada.
  - Spring ya lo agrega cuando el origen está en su lista. Con los dos, la respuesta saldría con el header repetido y el navegador la descartaría. Habría que sacarlo de un lado con `proxy_hide_header`.
  - Lo que sí valida en nginx es rechazar el `Origin` ajeno, que es lo que se hizo.
- **La validación solo en nginx, o solo en Spring.**
  - Solo en nginx: un servicio que se exponga por otro camino (un puerto publicado para probar, otro proxy) quedaría sin control.
  - Solo en Spring: el pedido ajeno llega hasta el servicio. nginx lo corta antes y con una regla que cubre sola cualquier `location` nueva.
- **`allowedOrigins("*")`.** Permite que cualquier página lea la API: es lo contrario de validar.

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
- **Si en el futuro otra página de otro dominio tiene que usar la API**, hay que sumar ese origen en tres lugares: el `map` de nginx y `CORS_ALLOWED_ORIGINS` de los dos servicios.
- **El dominio tiene que coincidir en los tres lugares.** Si `DOMAIN` sale mal, la UI no puede escribir (ya pasó: ADR-008, "Verificación"). Lo cubre que los tres lean la misma variable `DOMAIN` del stack.
- **Orden del deploy**: primero infra (el stack con `CORS_ALLOWED_ORIGINS` para permission-service), después la imagen nueva de permission-service. Al revés, permission-service arrancaría con el default `http://localhost:5173` y rechazaría al dominio propio. El riesgo es chico: la UI solo le hace `GET /users`, y un GET del mismo origen no lleva `Origin`.
- **El template de nginx no viaja con el deploy**: se monta desde el clon de la VM. Después de mergear, en cada VM hay que correr `git pull` en el clon y `docker service update --force snippet-searcher_proxy` (igual que en `docs/checklist-release-prod.md`). Si no, nginx sigue sin la regla del 403. Para que no pase en silencio, `scripts/revisar-stack.sh` le pega a `/health` con un `Origin` ajeno después de cada deploy y deja un warning en el job si no recibe 403. No falla el CD, porque el CD corre antes de que alguien pueda hacer el `git pull`.
- **Verificado en dev y en prod** (2026-11-30) con los cuatro casos: sin `Origin` y con el propio, 200 en `/health` y en la UI (401 en la API, por falta de token); con uno ajeno, 403 en `/health`, la UI, `/snippets` y `/users`; el preflight desde un origen ajeno, 403, y desde el propio, 200. Antes se habían probado localmente con `nginx:1.27-alpine` y un certificado de prueba.
- **El navegador habla con Auth0, que está en otro dominio.** Eso se configura en el panel de Auth0, cargando el dominio de cada ambiente en Allowed Web Origins y en las URLs de callback y de logout.

**Qué cambia en el código** (el paso a paso está en `02-arquitectura-objetivo.md`)

- **infra**:
  - `default.conf.template`: las tres `location`, el `rewrite` y `X-Forwarded-Prefix`.
  - `default.conf.template`: el `map` de `$http_origin` y el `if` con `return 403` (hecho).
  - `stack/permission-service.yml`: `CORS_ALLOWED_ORIGINS: https://${DOMAIN}`, como en `stack/snippet-service.yml` (hecho).
  - La UI se deploya como los demás servicios (ADR-005). Cómo se construye y se promueve su imagen se decide en ADR-006 y ADR-007.
- **snippet-service**: nada, ya tiene `CorsConfig.kt` y `cors {}`.
- **permission-service**: `CorsConfig.kt`, `CorsConfigTest.kt`, `cors.allowed-origins` y `cors {}` en `SecurityConfig` (hecho).
- **printscript-ui**:
  - `/api` como default en `getBaseUrl()` y el proxy de Vite nuevo.
  - `BACKEND_URL` de Cypress con el origen de la UI.
  - Revisar si `VITE_API_URL` y `BACKEND_URL` siguen haciendo falta en el `Dockerfile` y en `vite.config.ts`.
- **Auth0** (un tenant por ambiente, ADR-007): en cada tenant, callback, logout y Allowed Web Origins con la raíz del dominio de ese ambiente. `http://localhost:5173` va solo en el tenant de dev.
- **Docs**:
  - §7.1: agregar `/api/file-types` (existe en vez de `/languages`). "nginx resuelve CORS" ya se cambió por la validación de origen.
  - Actualizar los README que muestran rutas.

## Para la defensa

- **"¿Y CORS?"**
  - La UI y la API comparten esquema, host y puerto: en la VM por nginx y en local por el proxy de Vite. El navegador no necesita permiso de CORS. Es el caso que la clase de HTTPS marca como "mismo origin: sí" (diapositiva 30).
  - Igual validamos el origen, como nos recomendaron: hay una lista blanca con un solo origen, el dominio del ambiente. nginx rechaza con 403 cualquier pedido con otro `Origin`, y cada servicio lo vuelve a chequear con su `CorsConfig`.
- **"¿Por qué no pusieron `Access-Control-Allow-Origin` en nginx?"**
  - Ese header no restringe: le **da permiso** a un origen para leer la respuesta. Lo que restringe es rechazar el pedido, y eso es lo que hace nginx.
  - Spring ya lo agrega para los orígenes de su lista. Si nginx también lo pusiera, saldría repetido y el navegador descartaría la respuesta.
- **"¿Entonces cualquier página puede leer su API?"**
  - No, por dos lados. El navegador aplica la same-origin policy, y además el servidor rechaza el pedido.
  - Demo: `curl -i -H "Origin: https://sitio-ajeno.com" https://grupo3-snippet-dev.duckdns.org/health` da 403; sin el header, o con `Origin: https://grupo3-snippet-dev.duckdns.org`, da 200.
- **"¿Y si la UI estuviera en otro dominio?"** Habría que sumar ese origen al `map` de nginx y a `CORS_ALLOWED_ORIGINS` de los dos servicios. Es la opción C, descartada arriba.
