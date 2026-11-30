# ADR-019: El stack está separado en una base y un archivo por servicio

- **Estado**: aceptada (2026-11-30), al mergear este ADR.
- **Implementación**: hecha en `stack/` y en el CD de infra. **Verificada en dev** el 2026-11-30 (ver "Verificación"). **En prod desde el 2026-11-30** (infra#30, 13:50 UTC): el CD salió en verde y dejó los 10 servicios en `1/1`, sin rollbacks.
- **Resuelve**: la corrección que la cátedra les hizo a otros grupos: "el docker stack debería estar modularizado y separado por servicio".
- **Va junto con**: ADR-008 (Docker secrets), que se implementa en el mismo cambio: cada archivo declara los secretos de su servicio.
- **Respeta**: ADR-018 (cada repo deploya solo su servicio con `docker service update`).
- **Afectada por**: ADR-020, que cambia cómo espera el CD (el costo de los 10 minutos por deploy).

## Contexto

**Un ejemplo.** Para darle a snippet-service una variable nueva había que abrir `docker-stack.yml`, un archivo de 260 líneas con los diez servicios, las cuatro bases de datos, los volúmenes y los bloques compartidos (`x-newrelic`, `x-app-deploy`, `x-db-deploy`). En el PR, el diff mostraba un cambio en un archivo que también define permission-service y la base de permisos, y para saber si el cambio podía afectar a otro servicio había que leer los anchors.

**Cómo estaba:** un solo `docker-stack.yml`, deployado con `docker stack deploy -c docker-stack.yml snippet-searcher` por el CD de infra (`cssnr/stack-deploy-action`).

**Qué pide la cátedra:** a otros grupos les marcaron que el stack tiene que estar "modularizado y separado por servicio".

**Lo que no se puede romper:**
- ADR-018: el CD de cada servicio corre `docker service update --image … snippet-searcher_<servicio>`. Los nombres de los servicios y el nombre del stack tienen que seguir iguales.
- Los volúmenes de las bases se llaman `snippet-searcher_snippet-data`, etc. Si cambia el nombre del stack, Swarm crea volúmenes nuevos y vacíos: las bases de dev y prod "pierden" sus datos.

**Tres palabras que se usan abajo:**
- **Merge de archivos**: `docker stack deploy` acepta varios `-c`. Los combina en un solo stack: cada servicio, red, volumen o secret puede estar en cualquiera de los archivos.
- **Anchor de YAML** (`&nombre` y `<<: *nombre`): una forma de reusar un bloque dentro de un mismo archivo. Lo resuelve el lector de YAML antes del merge, así que no cruza de un archivo a otro.
- **`include` y `extends`**: dos formas de Compose de reusar configuración entre archivos. `docker stack` no las soporta (ver "Verificación").

## Opciones

| | A. Un solo archivo (lo de antes) | B. Una base y un archivo por servicio, en un solo `stack deploy` | C. Un stack por servicio |
|---|---|---|---|
| Qué es | `docker-stack.yml` con todo | `stack/base.yml` con lo común, y `stack/<servicio>.yml` con cada servicio y lo que es solo suyo. El CD los pasa con varios `-c` | Cada servicio es un stack aparte: `docker stack deploy -c snippet.yml snippet`, otro para permission, etc. |
| Nombres de los servicios | `snippet-searcher_<servicio>` | Los mismos | Cambian: `snippet_snippet-service` |
| CD de los servicios (ADR-018) | Sin cambios | Sin cambios | Hay que cambiar los cuatro repos |
| Volúmenes de las bases | Sin cambios | Sin cambios | Cambian de nombre: las bases arrancan vacías salvo que se fijen a mano |
| Red | Una, del stack | Una, del stack | Una red `external` creada a mano fuera de todos los stacks |
| Repetición | Ninguna (anchors) | Los bloques `deploy` de los servicios y de las bases se repiten | Ídem B |

## Decisión

**Opción B.**

```
stack/
  base.yml                 la red backend y el secret de New Relic (lo que es de todos)
  proxy.yml                nginx
  ui.yml                   la UI
  redis.yml                la cola, compartida por snippet-service y printscript-service
  snippet-service.yml      snippet-service + snippet-db + su volumen + su contraseña
  permission-service.yml   permission-service + permission-db + su volumen + sus dos secretos
  printscript-service.yml  printscript-service
  asset-service.yml        asset-service + azurite (de la cátedra, con versión fija)
```

- **La regla para saber dónde va algo:** si es de un solo servicio (su base, su volumen, sus secretos), va en el archivo de ese servicio. Si es de más de uno, va aparte: la red y la config de New Relic en `base.yml`; Redis, que usan dos servicios, en su propio archivo.
- **`base.yml` va siempre primero.** `docker stack deploy` resuelve las rutas relativas (los `file:` de los secrets) desde la carpeta del primer archivo.
- **El CD lista los archivos uno por uno** en el `file:` de la action, que acepta varios separados por espacio y les pone un `-c` a cada uno. El CI compara esa lista con lo que hay en `stack/`: un archivo nuevo que no se agrega al CD nunca se deployaría, y así el CI falla.
- **El CI valida el stack combinado** con `docker stack config`, que hace el mismo merge que `docker stack deploy`.
- **Nombre del stack, de los servicios y de los volúmenes: iguales.** El primer deploy no recrea nada por el cambio de archivos: Swarm compara la definición de cada servicio, no de qué archivo salió.
- **Los bloques `deploy` se repiten** en cada archivo (`restart_policy`, `update_config`, límites). Las explicaciones están una sola vez, en `snippet-service.yml`, y los demás remiten ahí.

**Lo que cambió en el mismo movimiento** (estaba en el archivo y la cátedra lo pide línea por línea):
- **asset-service y azurite tienen versión fija**, con tag y digest: `snippet-asset-service:main.18@sha256:63c2…` y `azurite:3.38.0@sha256:c260…`. Son las que publicaba `:latest` el 2026-11-30, así que no cambia lo que corre. Antes, `:latest` hacía que cualquier deploy de infra pudiera bajar una versión nueva sin que nadie la eligiera.
- **CORS tiene solo el dominio del ambiente**: `https://${DOMAIN}`. Antes, dev y prod aceptaban los dos dominios y además `http://localhost:5173`.
- **`AUTH0_DOMAIN` y `AUTH0_AUDIENCE` pasaron del CD al stack.** No son secretos y son los mismos en los dos ambientes: no tenía sentido que viajaran en el `env:` del CD.

## Por qué

- **Un cambio de un servicio toca el archivo de ese servicio.** El diff de un PR dice qué servicio cambia sin leer el resto, y un archivo no puede romper la definición de otro servicio por un anchor compartido.
- **Coincide con cómo está organizado el resto:** un repo por servicio (ADR-002), un CD por servicio (ADR-018), y ahora un archivo de stack por servicio. Cada archivo tiene todo lo que su servicio necesita (base, volumen, secretos) y nada más.
- **No cambia nada de lo que ya funciona.** Mismo stack, mismos nombres, mismos volúmenes, mismo CD de servicios.
- **Se puede deployar una parte.** `docker stack deploy -c stack/base.yml -c stack/redis.yml snippet-searcher` actualiza solo Redis y no borra los demás servicios (sin `--prune`, que la action no pasa). Igual hace falta correr antes `scripts/escribir-secrets.sh`: `base.yml` declara el secret de New Relic y pide su hash. Sirve, por ejemplo, para probar un cambio de un servicio a mano en la VM.

## Por qué no las otras

- **`DOMAIN` desde un secret o una variable de environment de GitHub.** Hasta infra#27 salía del secret `VM_HOST`, que es para SSH y en dev es la IP: nginx no encontraba su certificado y CORS rechazaba al propio dominio (ADR-008, "Verificación"). Una variable de environment funcionaría, pero hay que cargarla a mano en cada ambiente y no queda en el repo. Armarlo desde la rama deja la convención versionada y revisable. El costo: el CD depende de que los dominios sigan el patrón `grupo3-snippet-<ambiente>.duckdns.org` y de que las ramas se llamen como los ambientes (`dev`, `prod`), que hoy es así.

- **A. Un solo archivo.** Es lo que la cátedra marcó. Además, los anchors hacían que un cambio en `x-app-deploy` cambiara tres servicios a la vez sin que el diff lo dijera.
- **C. Un stack por servicio.**
  - Cambian los nombres de los servicios (`<stack>_<servicio>`), así que hay que cambiar el CD de los cuatro repos (ADR-018).
  - Cambian los nombres de los volúmenes. Las bases de dev y prod arrancarían vacías, salvo que se fije el `name:` de cada volumen al nombre viejo. Es un riesgo grande sobre datos que ya existen.
  - La red tiene que ser `external` y crearse a mano en cada VM antes del primer deploy.
  - Para mover los servicios de un stack a otro hay que borrar el stack viejo: hay corte.
- **Que cada repo de servicio tenga su archivo de stack.** Infra no podría armar el stack sin traerse los archivos de cuatro repos, y la configuración del ambiente (dominio, red, secretos) quedaría repartida. ADR-018 ya deja a cada repo lo suyo: la imagen.
- **Separar por tipo** (`apps.yml`, `bases.yml`, `red.yml`). Un cambio de snippet-service tocaría dos archivos (el servicio y su base), y la cátedra pide "por servicio".
- **Evitar la repetición con `include` o `extends`.** `docker stack` no soporta ninguno de los dos (lo probamos: "Additional property include is not allowed" y "Configuration contains forbidden properties"). Los anchors no cruzan archivos ("unknown anchor"). Generar los archivos con un script (por ejemplo, `envsubst` sobre una plantilla) agrega un paso para ahorrar unas 15 líneas por archivo.
- **Un archivo por cada servicio, incluidas las bases** (`snippet-db.yml` aparte). La base solo existe para su servicio; separarlas no ayuda a leer ni a cambiar nada, y obliga a abrir dos archivos.

## Consecuencias

**Costos aceptados**

- **Los bloques `deploy` están repetidos.** Si se cambia, por ejemplo, el `monitor` de los servicios propios, hay que cambiarlo en tres archivos. El CI no lo detecta.
- **La lista de archivos vive en el CD.** El CI la controla contra `stack/`, pero no controla el orden más allá de que `base.yml` vaya primero.
- **El primer deploy reinicia una vez asset-service y azurite**, aunque la imagen sea la misma: el texto de la imagen pasa de `:latest@sha256:…` a `:main.18@sha256:…` y `:3.38.0@sha256:…`, y Swarm compara el texto (ADR-018). Son unos segundos de corte del bucket.
- **Subir la versión de asset-service o de azurite es a mano**: cambiar tag y digest en `asset-service.yml`.
- **Cada deploy de infra tarda unos 10 minutos, aunque no cambie nada** (también un merge de solo docs). Con `detach: false`, la CLI espera el `monitor` de cada servicio, uno detrás del otro, cambie o no: 150 s por cada servicio propio (snippet, permission y printscript), 30 s por el proxy y la UI, y unos segundos por el resto. Medido en dev el 2026-11-30: 9 min (07:50 → 07:59). Otro deploy tardó 11 min (13:03 → 13:14) porque coincidió con el CD de snippet-service: un task nuevo dentro de la ventana del `monitor` reinicia la espera. Es el precio de saber, antes de revisar, en qué quedó cada servicio. El `timeout-minutes: 20` del job deja margen, aunque cada reemplazo de task le suma hasta 150 s. **Resuelto en ADR-020** (falta verificar en dev): el deploy pasa a `detach: true` y el CD espera solo a los servicios que cambiaron.
- **Los ADR 004, 005, 007, 008, 010, 011 y 015 a 018 nombran `docker-stack.yml`**, y algunos con números de línea o anchors (`x-newrelic`, `x-app-deploy`, `x-db-deploy`). Describen el archivo que había cuando se escribieron y no se reescriben. Hoy esos bloques están en el `stack/<servicio>.yml` de cada servicio, y la config de New Relic en `newrelic/newrelic.yml` (ADR-008).
- **Un Vite local apuntando a la API de dev deja de pasar CORS** si manda el `Origin` `http://localhost:5173`. El uso local normal (todo contra el compose) no cambia: ahí el default de CORS sigue siendo `localhost:5173`.

**Qué cambió en el código**

- `docker-stack.yml` → `stack/*.yml`.
- `.github/workflows/cd.yml`: la lista de archivos en `file:`, `detach: false` y los pasos de ADR-008.
- `.github/workflows/ci.yml`: la comparación de la lista con `stack/`, `docker stack config` del stack combinado y el control de que ninguna variable tenga nombre de secreto.
- README ("El stack" y "Levantar una VM nueva") y `.env.example`.

## Verificación

**En un Swarm de prueba** (un contenedor `docker:dind`, 2026-11-30), con los archivos de este cambio y las imágenes reales de `:dev`:

| Prueba | Resultado |
|---|---|
| `docker stack config` con los 8 archivos, `base.yml` primero | Resuelve. Los `file: ../secrets/…` de cualquier archivo salen de la carpeta de `base.yml` |
| `docker stack deploy` con los 8 archivos | Crea los 10 servicios, la red y los 4 secrets |
| Otra vez, sin cambios | Ningún servicio crea tareas nuevas |
| `docker stack deploy -c stack/base.yml -c stack/redis.yml` (deploy parcial) | Sale bien y siguen estando los 10 servicios |
| `docker service update --image` de un servicio (lo que hace ADR-018) | El servicio conserva sus secrets |
| `include`, `extends` y anchors entre archivos | Los tres fallan en `docker stack config` |

**En dev, el 2026-11-30:** el CD deployó los 8 archivos y dejó los 10 servicios en `1/1` (infra#26 y #27; el detalle, con el rollback de nginx que destapó, está en ADR-008, "Verificación"). La UI carga, y `/snippets` y `/users` responden 401 sin token.

**CORS en dev**, después de infra#27: un preflight con `Origin: https://grupo3-snippet-dev.duckdns.org` da 200; con `http://localhost:5173` o con el dominio de prod, 403.

**`DOMAIN` sale de la rama** desde infra#27: `grupo3-snippet-<rama>.duckdns.org` (por qué, en "Por qué no las otras").

## Para la defensa

- **"¿Cómo está separado el stack?"** Una base con lo que es de todos (la red y la config de New Relic) y un archivo por servicio con lo que es solo suyo: snippet-service con su base, su volumen y su contraseña; permission-service igual; y así. Redis va aparte porque lo usan dos servicios.
- **"¿Y cómo se deploya, si son varios archivos?"** Con un solo `docker stack deploy` y un `-c` por archivo. Docker los combina en un stack. Se puede ver con `docker stack config -c … -c …`, que muestra el resultado.
- **"Si cambio solo snippet-service, ¿qué archivo toco?"** `stack/snippet-service.yml`. Y si lo que cambia es la imagen, ni eso: su CD hace `docker service update` (ADR-018).
- **"¿Por qué no un stack por servicio?"** Porque cambian los nombres de los servicios y de los volúmenes: habría que cambiar el CD de cuatro repos y las bases arrancarían vacías. Separando archivos se gana lo mismo en orden sin tocar nada de lo que corre.
- **"¿Por qué se repiten los bloques `deploy`?"** Porque `docker stack` no soporta `include` ni `extends`, y los anchors de YAML no cruzan archivos. Lo probamos.
- **"¿Qué versión de asset-service corren?"** `main.18`, fijada con su digest. Antes era `:latest`, y cualquier deploy podía traer una versión nueva sin que nadie la eligiera.
