# ADR-003: Identidad de punta a punta y autenticación entre servicios

- **Estado**: aceptada (2026-11-28)
- **Implementación**: parcial. La PR snippet-service#21 (mergeada el 2026-11-29, junto con printscript-ui#6 y #7) valida el JWT y toma el usuario del claim `sub`; en dev, `/snippets` sin token responde 401. Falta el token M2M entre servicios: hoy `/internal/**` de permission-service no pide token y snippet-service manda `X-User-Id`.
- **Resuelve**: E1 de `auditoria/01-faltantes.md` (F13, F14, F25, F26, N18)
- **Modifica**: `docs/01-arquitectura.md` §9.2. El doc prometía propagar el JWT del usuario a permission-service; eso se reemplaza por un token M2M.
- Numeración: ADR-001 (cantidad de servicios) y ADR-002 (multirepo) están en `docs/01-arquitectura.md`.

## Contexto

La consigna exige que los usuarios no sean anónimos, y los casos de uso delegan los usuarios en Auth0. En `origin/dev`:

- snippet-service toma al usuario del header `X-User-Id` (`ss/common/CurrentUser.kt:11,29`) y no usa Spring Security. Cualquiera que llegue al servicio puede hacerse pasar por otro usuario.
- La UI no hace login y manda siempre `test-user-id` (`ui/src/utils/apiClient.ts:69-71`; `withAuthenticationRequired` comentado en `ui/src/App.tsx`).
- permission-service ya valida el JWT en `/users`, pero `/internal/**` está en `permitAll` (`perm/common/SecurityConfig.kt:23`).
- El fan-out de los jobs masivos llama a permission-service desde un consumidor de Redis (`ss/job/BulkJobFanOutService.kt:37`). Ahí no hay un pedido de usuario en curso, así que tampoco hay token.

Hay dos tramos:

1. **Navegador → servicios expuestos.**
2. **snippet-service → permission-service.** La API interna recibe el `userId` como parámetro, y en un grant ese `userId` es el destinatario, no quien llama (`perm/permission/PermissionController.kt:22-30`). permission-service siempre va a confiar en el `userId` que le manda snippet-service. Lo que hay que decidir es **cómo sabe que quien llama es snippet-service**.

En la red overlay `backend` también están printscript-service, que ejecuta código de los usuarios, y asset-service, que es una imagen de la cátedra.

## Decisiones sin alternativa realista (tramo 1)

- **UI**: Universal Login con Authorization Code + PKCE (una SPA no puede guardar un secreto), con `audience` igual a la API de Snippet Searcher.
  - Manda `Authorization: Bearer` con `getAccessTokenSilently()`.
  - La app va envuelta en `withAuthenticationRequired`. El kit trae esto comentado, con la instrucción de activarlo.
- **snippet-service y permission-service validan el JWT por su cuenta**: firma con el JWKS, `iss`, `aud` y `exp`.
  - La identidad es el claim `sub`.
  - En snippet-service se lee solo en `CurrentUserResolver`.
  - *Descartado*: validar en nginx e inyectar un header. nginx OSS no valida JWT sin un módulo o un `auth_request` a otro servicio, y los servicios seguirían confiando en un header, que es justamente el problema actual.
- **printscript-service no autentica**: no guarda datos, no autoriza nada y nginx no lo expone.
  - El motor se construye con `MapEnvProvider()`, que es un mapa vacío (`ps/execute/ExecutionService.kt:19`). Por eso `readEnv` no ve el entorno real del proceso.
- **Los mensajes de Redis siguen llevando el `userId` del owner.** La autorización se hace al aceptar el pedido HTTP.

## Opciones (tramo 2: snippet-service → `/internal/**`)

| | A. Token M2M de snippet-service | B. Propagar el JWT del usuario + M2M en el fan-out | C. Confiar en la red interna |
|---|---|---|---|
| Qué es | Client credentials. El token va cacheado en toda llamada interna, sincrónica o asincrónica. `/internal/**` exige un scope que solo tiene esa app | Las llamadas sincrónicas reenvían el token del usuario. El fan-out, que no tiene usuario, usa M2M | `/internal/**` sigue en `permitAll`. Lo protege que nginx no lo expone |
| Un usuario logueado que llega a `/internal` | Rechazado: su token no tiene el scope | Pasa: su token es válido y `authenticated` alcanza | Pasa sin token |
| Código dentro de la red overlay | Necesita el secreto M2M, que solo tiene snippet-service | Le alcanza con el token de cualquier usuario | Se da OWNER sobre cualquier snippet con un POST |
| Trabajo | Un scope y una app M2M en Auth0, un cliente de token en snippet-service y una regla en permission-service | Todo lo de A, más la propagación, más dos tipos de token en permission-service | Casi nada |

## Decisión

**Opción A.**

- **snippet-service** pide un access token a Auth0 por client credentials, con su propia app M2M y `audience` igual a la API de Snippet Searcher.
  - Lo cachea hasta poco antes de que venza.
  - Lo manda en **toda** llamada a permission-service, tanto las sincrónicas como las del fan-out.
- **La API de Auth0** define un permiso, por ejemplo `internal:permissions` (el nombre está por confirmar), autorizado solo para esa app M2M.
- **permission-service**:
  - `/internal/**` exige la authority `SCOPE_internal:permissions`.
  - `/users` sigue exigiendo un token de usuario.
  - `/actuator/health` queda abierto.
- **Un usuario no tiene que poder conseguir ese scope.**
  - Se activa RBAC en la API de Auth0. Sin RBAC, Auth0 puede incluir en el token de un usuario los scopes que la SPA pida (verificarlo en el panel).
  - Como defensa barata, permission-service exige además que el claim `azp` sea el client id de snippet-service.
- **Respuestas de error**: sin token, 401; con un token válido sin el scope, 403.

## Por qué

- Usa un solo mecanismo para el camino sincrónico y el asincrónico. El fan-out necesita M2M sí o sí, porque ahí no hay usuario.
- Cada servicio valida un token. Eso responde la pregunta que la cátedra les hizo a otros grupos: "¿se valida en cada servicio o se confía en otro?".
- permission-service ya tiene el mismo patrón de token M2M cacheado para la Management API (`perm/user/Auth0ManagementToken.kt`).

## Por qué no las otras

- **B. Propagar el JWT del usuario.**
  - Como el fan-out necesita M2M igual, B es A más un segundo mecanismo, y permission-service tendría que aceptar dos tipos de token.
  - Además no protege más: el `userId` sigue viajando como parámetro, y un token de usuario lo tiene cualquiera que haya iniciado sesión.
- **C. Confiar en la red interna.**
  - Cualquier contenedor de la red podría darse OWNER con un POST. Hoy el riesgo es bajo, porque PrintScript no abre conexiones, pero asset-service es una imagen de terceros. "nginx no lo expone" sería una justificación débil.
  - Tampoco respondería bien la pregunta de si se valida en cada servicio.
- **Validar el JWT en nginx e inyectar un header**: ver "Decisiones sin alternativa realista".

## Consecuencias

**Costos aceptados**

- **Confused deputy**: si snippet-service tiene un bug de autorización, permission-service no lo frena. Se acepta porque, por diseño, snippet-service es el único que autoriza (ADR-001).
- **Cuota M2M de Auth0**: el plan gratuito permite unos 1000 tokens por mes, sumando todos los tenants de la suscripción. Los de la Management API no cuentan.
  - Con caché se gasta alrededor de 1 token por día por réplica.
  - Si la caché fallara (un token por request), la cuota se agota en minutos y **toda** llamada a permission-service falla, no solo el fan-out. Por eso la caché lleva un test propio.
  - El panel de uso de Auth0 entra en el checklist.
- **Auth0 queda en el camino de cada operación**, pero solo al renovar el token (dura 24 h por defecto).
- **Secretos nuevos**: `AUTH0_M2M_CLIENT_ID` y `AUTH0_M2M_CLIENT_SECRET` de snippet-service. Se cargan en los environments de GitHub del repo infra, uno por tenant (ADR-007). El client id va como variable y el client secret como Docker secret (ADR-008).

**Qué cambia en el código** (el paso a paso está en `02-arquitectura-objetivo.md`)

- **snippet-service**
  - Resource server JWT con issuer y audience.
  - `CurrentUserResolver` lee `sub`. Se borran `USER_HEADER` y `MissingUserException`.
  - Cliente de token M2M con un interceptor en el `RestClient` de permission-service. Ojo: Auth0 exige el parámetro `audience` en el pedido de client credentials y el cliente estándar de Spring no lo manda solo. Hay que agregarlo con un customizer o reusar el patrón manual de permission-service.
  - Los ~64 tests de integración que mandan el header pasan a `jwt()` de spring-security-test.
- **permission-service**: regla por scope (y `azp`) en `SecurityConfig`, y tests de `/internal` con token con scope (2xx), sin scope (403) y sin token (401). Se actualiza el comentario de `SecurityConfig.kt:21-22`.
- **printscript-ui**
  - `audience` en `Auth0Provider`, `withAuthenticationRequired`, Bearer en `apiClient`, y login y logout.
  - Se borran `getUserId`, `setUserId`, `test-user-id` y el uso de localStorage.
  - La configuración de Auth0 (dominio, client id y `audience`) ya no va como build-arg: la UI la lee al arrancar desde `config.js` (ADR-007).
- **infra**: `AUTH0_DOMAIN` y `AUTH0_AUDIENCE` para los dos servicios, y las credenciales M2M de cada uno (permission-service usa la de la Management API). Se cargan en los environments `dev` y `prod`, cada uno con los valores de su tenant (ADR-007). Los client secrets van como Docker secrets (ADR-008).
- **Auth0** (checklist, **en cada tenant**: hay uno por ambiente, ADR-007):
  - Una API con identifier igual a `AUTH0_AUDIENCE`, con el permiso `internal:permissions` y RBAC activado.
  - La app M2M de snippet-service autorizada solo con ese permiso.
  - Las callback URLs de la SPA.
- **Docs**: `docs/01-arquitectura.md` §9.2 y los README que describen el header.
