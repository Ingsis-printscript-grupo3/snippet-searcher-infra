# ADR-007: Auth0: un tenant por ambiente, y la UI lee su configuración al arrancar

- **Estado**: aceptada (2026-11-29)
- **Implementación**: postergada. Hay **un solo tenant** para los dos ambientes: `AUTH0_DOMAIN` y `AUTH0_AUDIENCE` están fijos en `.github/workflows/cd.yml`, así que prod usaría el tenant de dev. La UI tampoco lee su configuración al arrancar: le llega como build-arg.
- **Resuelve**: Auth0 por ambiente, dentro de E2 en `auditoria/01-faltantes.md` (N01: la UI se construye sin la configuración de Auth0).
- **Depende de**:
  - ADR-003: qué se configura en Auth0.
  - ADR-006: la misma imagen corre en dev y en prod.
- **Sigue**: el manejo de secretos va en ADR-008.

## Contexto

- **La UI tiene la configuración de Auth0 pegada en la imagen.**
  - `main.tsx:12-13` lee `import.meta.env.VITE_AUTH0_DOMAIN` y `VITE_AUTH0_CLIENT_ID`. Vite reemplaza esos valores **al construir**, así que quedan escritos dentro del JavaScript de la imagen.
  - El `Dockerfile` los recibe como `ARG`.
  - Falta `VITE_AUTH0_AUDIENCE` (ADR-003).
- **Por ADR-006, la misma imagen corre en dev y en prod.** Por lo tanto, la imagen no puede traer adentro valores que cambien entre ambientes.
- **permission-service busca usuarios en todo el tenant.** Usa la Management API, `GET /api/v2/users` (`perm/user/Auth0UserDirectory.kt:34-36`). Con un tenant compartido, el buscador de "compartir" de prod mostraría los usuarios de prueba de dev.
- **Qué dice la teoría** (`theory/06-automatizacion-y-entrega.pdf`, diapositivas 11 a 14 y 24, y los apuntes del parcial):
  - dev es "donde se rompe a propósito", con datos falsos, y se puede tirar abajo y levantar de nuevo. prod es donde hay usuarios.
  - Los ambientes "son el mismo código con distinta configuración y distintos datos".
  - Paridad: cuanto más se parecen los ambientes, menos sorpresas.
  - Ejemplo de la clase: un proveedor externo de pagos usa `PAYMENTS=sandbox` en dev y `PAYMENTS=live` en prod. Un servicio de terceros se separa por ambiente con configuración.
  - Config (III): si la misma imagen no puede correr en dev y en prod cambiando solo variables de ambiente, algo quedó adentro.
- **Qué recomienda Auth0**: un tenant por ambiente, para aislarlos ([Set Up Multiple Environments](https://auth0.com/docs/get-started/create-tenants/set-up-multiple-environments)).
- **Ya hay trabajo empezado**: la rama `feat/ui-auth0` de la UI (`12f59a0`) agrega el login obligatorio y el envío del token.

## Opciones

| | 1. Un solo Auth0 para los dos ambientes | 2. Un Auth0 por ambiente |
|---|---|---|
| Qué es | Un tenant, una app de la UI con los dos dominios y una API | Un tenant para dev y otro para prod, configurados igual |
| ¿Los usuarios de prueba aparecen en prod? | Sí: comparten usuarios | No |
| ¿Un cambio o una prueba en dev afecta a prod? | Sí: es el mismo panel, con los mismos secretos y usuarios | No |
| Panel de Auth0 | Se configura una vez | Se configura dos veces, con la misma receta |
| Imagen de la UI | Los valores son iguales en los dos ambientes y pueden ir adentro | Los valores cambian, así que la UI los lee al arrancar |
| ¿Cumple la teoría y lo que recomienda Auth0? | No: los ambientes comparten datos | Sí |

## Decisión

**Opción 2.**

- **Dos tenants**, uno para dev y otro para prod. Los nombres están por definir. En la configuración general de Auth0, cada uno se marca con su tipo de ambiente (Development o Production).
- **La misma receta en los dos**, que es el checklist de ADR-003:
  - Una API con identifier igual a `AUTH0_AUDIENCE`. Puede ser el mismo texto en los dos tenants, porque el identifier es por tenant. Lleva el permiso `internal:permissions` y RBAC activado.
  - Una app SPA para la UI, con el dominio de ese ambiente en Allowed Callback URLs, Allowed Logout URLs y Allowed Web Origins. `http://localhost:5173` va solo en el tenant de dev.
  - Una app M2M para snippet-service, autorizada solo con `internal:permissions`.
  - Una app M2M para permission-service, autorizada contra la Management API para leer usuarios.
- **El desarrollo local usa el tenant de dev.**
- **Dónde viven los valores**: en los environments `dev` y `prod` de GitHub del repo de infra, como el resto de la configuración del stack (ADR-005).
  - `AUTH0_DOMAIN`, `AUTH0_AUDIENCE` y el client id de la UI: no son secretos.
  - Las credenciales M2M: son secretos (ADR-008).
- **La UI lee su configuración al arrancar, no al construirse:**
  1. Al arrancar el contenedor, se genera `/config.js` con los valores de las variables de ambiente: `window.__CONFIG__ = { auth0Domain, auth0ClientId, auth0Audience }`.
     - La imagen oficial de nginx corre al arrancar los scripts de `/docker-entrypoint.d/`, y tiene una función de templates con `envsubst`. Es el mismo mecanismo que ya usa el nginx de infra con `default.conf.template`.
  2. `index.html` carga `/config.js` antes que la app.
  3. `main.tsx` toma los valores de `window.__CONFIG__`. Si no existe, que es el caso en desarrollo con Vite, usa `import.meta.env.VITE_*` de un `.env.local` con los valores del tenant de dev.
  4. El `nginx.conf` de la UI sirve `/config.js` sin caché (`Cache-Control: no-store`). Hoy guarda todos los `.js` por 6 meses como `immutable`.
  5. El `Dockerfile` ya no recibe `VITE_AUTH0_*` (ni `VITE_API_URL`, por ADR-004). **La imagen no trae ningún valor propio de un ambiente.**
- **El servicio `ui` del stack** recibe `AUTH0_DOMAIN`, `AUTH0_CLIENT_ID` y `AUTH0_AUDIENCE` del environment de infra.
- En `config.js` van solo valores públicos. Cualquier página que usa Auth0 muestra su dominio y su client id. **Nunca** un secreto M2M.

## Por qué

- **Cada ambiente tiene sus propios datos.** Los usuarios de Auth0 son datos: los de prueba quedan en dev y los reales en prod.
- **dev se puede romper a propósito.** Probar un cambio en Auth0, rotar un secreto o borrar usuarios en dev no toca prod.
- **Es el caso `PAYMENTS=sandbox` / `live` de la clase**, aplicado a otro proveedor externo.
- **Es lo que recomienda Auth0.**
- **Paridad sin compartir.** Dos tenants armados con la misma receta se parecen todo lo posible y siguen teniendo datos separados.
- **La imagen de la UI pasa a cumplir el factor III.** La configuración entra desde el ambiente, y la misma imagen sirve en dev y en prod (ADR-006).
- **Toda la configuración por ambiente queda en un solo lugar**: los environments de GitHub de infra.

## Por qué no las otras

- **1. Un solo Auth0.**
  - Ahorra configurar el panel dos veces y el cambio en la UI.
  - Mezcla los usuarios: los de prueba aparecen al compartir en prod.
  - Cualquier prueba en el panel desde dev le pega a prod.
  - Contradice que cada ambiente tenga "distintos datos".
- **Un tenant con dos apps SPA, una por ambiente.** Separa la configuración de la UI, pero los usuarios son del tenant, así que se siguen compartiendo. Resuelve la mitad del problema y además obliga al cambio en la UI.
- **Construir la imagen de la UI una vez por ambiente, con build-args distintos.** Contradice ADR-006: en prod correría una imagen que no se probó.
- **Reemplazar los valores adentro del JavaScript ya compilado al arrancar (con `sed`, sin tocar el código).**
  - Es frágil: depende de encontrar cadenas exactas en un archivo minificado.
  - Modifica archivos que nginx entrega con caché de 6 meses, así que un cambio de valor podría no llegarles a los navegadores.
- **Un tercer tenant para staging.** No hay ambiente de staging: la tarea pide `dev` y `prod`.

## Consecuencias

**Costos aceptados**

- **El panel de Auth0 se configura dos veces.** Si un tenant queda distinto del otro, aparece un error que solo pasa en un ambiente. Para evitarlo, se sigue un checklist escrito. La Deploy CLI de Auth0 permite exportar e importar la configuración, pero para este proyecto es demasiado.
- **Las cuentas no se comparten.** Un usuario de dev no existe en prod. Para la demo hay que crear los usuarios en prod.
- **Los specs de Cypress** usan usuarios del tenant de dev, así que corren contra dev.
- **El cupo gratis de tokens M2M es por cuenta, no por tenant** (ADR-003). Dos tenants no suman cupo. Es un dato relevado para ADR-003: confirmarlo en el panel de Auth0.
- **El código del kit cambia un poco más:** `index.html`, `main.tsx` y el arranque del contenedor. Es cómo le llega la configuración, no funcionalidad nueva. Igual había que tocar `main.tsx` para activar Auth0.

**Qué cambia en el código** (el paso a paso está en `02-arquitectura-objetivo.md`)

- **printscript-ui**:
  - El template o script que genera `config.js`.
  - `<script src="/config.js">` en `index.html`.
  - `main.tsx` lee `window.__CONFIG__` (y se le agrega `audience`, por ADR-003).
  - `nginx.conf` sirve `config.js` sin caché.
  - El `Dockerfile` ya no recibe `ARG VITE_AUTH0_*`.
  - Un `.env.example` con las variables para desarrollo local.
  - Adaptar la rama `feat/ui-auth0`.
- **snippet-searcher-infra**:
  - `docker-stack.yml`: el servicio `ui` con `AUTH0_DOMAIN`, `AUTH0_CLIENT_ID` y `AUTH0_AUDIENCE`. snippet-service y permission-service, con los valores de su tenant.
  - Environments `dev` y `prod` de GitHub con los valores de cada tenant.
- **Auth0**: crear los dos tenants y seguir el checklist en cada uno.
- **Docs**: §9 de `docs/01-arquitectura.md`, sobre autenticación, y los README de la UI y de infra.

## Para la defensa

- **"¿Por qué dos tenants de Auth0?"** Porque cada ambiente tiene sus propios datos, y los usuarios son datos. En dev probamos y rompemos a propósito; si fuera el mismo tenant, lo rompíamos también en prod. Es lo que recomienda Auth0 y lo que muestra la clase con el ejemplo de pagos `sandbox` / `live`.
- **"Si usan la misma imagen en dev y en prod, ¿cómo sabe la UI a qué Auth0 ir?"** El contenedor genera `config.js` al arrancar, con las variables del ambiente, y la UI lo lee. La imagen no trae nada propio de un ambiente.
- **"¿No están exponiendo secretos en `config.js`?"** No. El dominio y el client id de una SPA son públicos: cualquier página que usa Auth0 los manda al navegador. Los secretos M2M solo los tienen los servicios.
- **"¿Los dos tenants son iguales?"** Sí, se arman con el mismo checklist. Eso es paridad: misma configuración, distintos datos.
