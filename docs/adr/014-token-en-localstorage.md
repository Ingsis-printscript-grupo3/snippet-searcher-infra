# ADR-014: La UI guarda la sesión de Auth0 en `localStorage`

- **Estado**: aceptada (2026-11-29). La tomó la PR printscript-ui#6 (Feli) y se documenta acá después.
- **Implementación**: hecha el 2026-11-29 con las PRs printscript-ui#6 y #7. El Cypress de la cátedra pasa 13 de 13 en local. Falta bajar *Token Expiration* de la API a 1 o 2 h en el panel de Auth0, que es parte del argumento de este ADR.
- **Resuelve**: dónde guarda la UI el access token. Ningún ADR anterior lo cubría.
- **Depende de**:
  - ADR-003: la UI manda el JWT como Bearer en cada pedido.
  - ADR-007: la UI usa el SDK de Auth0 para SPA (`@auth0/auth0-react`) contra el tenant de su ambiente.

## Contexto

- **El SDK de Auth0 guarda el token en memoria por defecto.** Al recargar la página, lo vuelve a pedir en silencio con un iframe al dominio de Auth0. Ese iframe necesita cookies de terceros: donde están bloqueadas (Safari, modo incógnito, Chrome con la opción activada) el usuario vuelve a pasar por el login.
- **El Cypress de la cátedra exige el token en `localStorage`.** El comando `loginToAuth0` del kit (`ui@8ac3338:cypress/support/e2e.ts:20-42`) guarda la sesión con `cy.session` y la da por válida solo si existe `localStorage.authAccessToken`. Los profesores corren esos specs en la defensa.
- **Qué hace la PR #6:**
  - `cacheLocation="localstorage"` en el `Auth0Provider` (`src/main.tsx`).
  - Cada vez que pide un token, deja una copia en `localStorage.authAccessToken` (`src/utils/useAccessToken.ts`).
  - Al cerrar sesión borra esa copia (`src/components/navbar/Navbar.tsx`).
- **El riesgo conocido**: cualquier JavaScript que corra en la página puede leer `localStorage`. Si hubiera un XSS, el atacante se llevaría el token y podría usarlo desde afuera hasta que venza.
- **Dónde podría haber un XSS en esta UI:**
  - React escapa todo lo que se muestra como texto.
  - El único lugar que inserta HTML es el editor de código (`react-simple-code-editor`), que muestra lo que devuelve `highlight()` de Prism. Prism escapa el código antes de colorearlo, así que el contenido de un snippet compartido no se ejecuta.
  - No hay `dangerouslySetInnerHTML` en el código del equipo.

## Opciones

| | 1. Memoria (default del SDK) | 2. `localStorage` (la PR) | 3. Memoria + refresh tokens | 4. Sesión en cookie `httpOnly` (BFF) |
|---|---|---|---|---|
| ¿Pasa el Cypress de la cátedra? | No: `validate` falla | Sí | No: `validate` falla | No |
| Al recargar con cookies de terceros bloqueadas | Vuelve al login | Sigue la sesión hasta que vence el token | Sigue la sesión (con rotación) | Sigue la sesión |
| Exposición ante un XSS | Baja: el token no queda guardado | El access token | Baja | Ninguna: JavaScript no ve la cookie |
| Trabajo | Ninguno | Ya está hecho | Activar rotación en Auth0 y `useRefreshTokens` | Un backend nuevo que maneje la sesión, CSRF, y cambiar ADR-003 |

## Decisión

**Se elige la 2**, como está en la PR:
- `cacheLocation="localstorage"` y la copia en `authAccessToken` que pide el kit.
- Al cerrar sesión se borran las dos (el SDK borra su caché con `logout`, y la Navbar borra la copia).
- Mitigación: el access token de la API dura poco. En la API de cada tenant (ADR-007), *Token Expiration* baja del default de Auth0 (24 h) a algo del orden de 1 a 2 horas. **A confirmar en el panel.** Cuando vence, el SDK pide otro en silencio, y donde las cookies de terceros están bloqueadas se vuelve al login.

## Por qué

- **Los specs de la cátedra son el criterio de aceptación de la UI** y exigen el token en `localStorage`. Cualquier otra opción obliga a cambiar el kit, que la cátedra pide configurar, no desarrollar.
- **El riesgo es real pero acotado:** la única vía de XSS con contenido de usuarios (el editor) escapa el código, y un token corto limita cuánto sirve uno robado.
- **Es lo más simple que cumple:** ya está hecho y probado.

## Por qué no las otras

- **Memoria.** Es lo más seguro de las opciones del SDK, pero rompe el `validate` del Cypress del kit y, con cookies de terceros bloqueadas, cada recarga manda al login.
- **Memoria + refresh tokens.** Resuelve las recargas, pero el Cypress del kit sigue fallando porque el token no está en `localStorage`. Y si se guardaran los refresh tokens en `localStorage` para que pase, se expone un token que dura mucho más que el access token.
- **Sesión en cookie `httpOnly` con un backend propio (BFF).** Es lo que se recomienda para apps con datos sensibles, pero agrega un servicio, obliga a manejar CSRF, cambia cómo viaja la identidad (ADR-003) y deja afuera al SDK que trae el kit. Para este proyecto es demasiado.
- **Cambiar los specs de Cypress.** Los corren los profesores tal como vienen en el kit.

## Consecuencias

**Costos aceptados**

- Un XSS permitiría robar un access token válido hasta que venza.
- Con cookies de terceros bloqueadas, al vencer el token se vuelve a pasar por el login.

**Qué cambia en el código**

- **printscript-ui**: nada nuevo; es lo que hace la PR #6. Opcional: un comentario en `useAccessToken.ts` que apunte a este ADR.
- **Auth0**: bajar *Token Expiration* de la API en cada tenant (checklist de ADR-007).
- **Docs**: `docs/01-arquitectura.md` §9.1, mencionar dónde guarda la UI el token y por qué.

## Para la defensa

- **"¿Dónde guardan el token?"** En `localStorage`, con el SDK de Auth0 para SPA. Lo pide el Cypress de la cátedra, que verifica que exista `authAccessToken` ahí.
- **"¿Y si hay un XSS?"** Se podrían robar el token. Por eso: React escapa todo lo que muestra, el único HTML que insertamos es el resaltado del editor y Prism escapa el código, y el token dura poco.
- **"¿Por qué no una cookie `httpOnly`?"** Es más segura, pero necesita un backend que maneje la sesión y protección contra CSRF, y deja afuera el SDK que trae el kit. Para este proyecto elegimos el riesgo acotado.
- **"¿Qué pasa si recargo la página?"** La sesión sigue, porque el token está guardado. Cuando vence, se pide otro en silencio; si el navegador bloquea cookies de terceros, vuelve al login.
