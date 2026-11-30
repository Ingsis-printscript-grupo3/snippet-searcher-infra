# ADR-008: Los secretos del stack van como Docker secrets

- **Estado**: aceptada (2026-11-29). **Enmendada el 2026-11-30** al implementarla: la license key de New Relic también pasa a ser un secret (antes era la excepción), y el nombre de cada secret lleva un hash del valor en vez de una versión a mano (`_v1`). Las dos enmiendas están explicadas en "Decisión" y en "Por qué no las otras".
- **Implementación**: **hecha** (2026-11-30) en infra (`stack/`, `scripts/escribir-secrets.sh`, `scripts/revisar-stack.sh`, `newrelic/newrelic.yml`, CD y CI), y en `application.properties` de snippet-service (#33) y permission-service (#18). **Verificada en dev** el 2026-11-30, salvo el secret M2M y New Relic, que necesitan login (ver "Verificación"). **En prod desde el 2026-11-30** (infra#30, 13:50 UTC): el CD salió en verde, y la tabla de `revisar-stack.sh` muestra los 10 servicios en `1/1`, cada secreto como archivo y ninguno en el environment. En prod tampoco se probó todavía el secret M2M (compartir un snippet) ni New Relic.
- **Resuelve**: el manejo de secretos dentro de E2 en `auditoria/01-faltantes.md`, que había dejado pendiente ADR-003. Y la corrección que la cátedra les hizo a otros grupos: "no inyectar en el CI/CD las variables con `env:`; los secrets cargarlos en Docker".
- **Depende de**:
  - ADR-007: un tenant de Auth0 por ambiente, con sus propias credenciales M2M.
  - ADR-018: cada repo actualiza la imagen de su servicio con `docker service update`. Eso no toca los secrets: los crea y los asigna solo el deploy de infra.
- **Va junto con**: ADR-019 (el stack separado por servicio). Cada archivo de `stack/` declara los secretos de su servicio.

## Contexto

**Un ejemplo.** Hasta este cambio, cualquiera con acceso a Docker en la VM de dev podía correr:

```
$ docker service inspect snippet-searcher_permission-service --format '{{json .Spec.TaskTemplate.ContainerSpec.Env}}'
["DB_PASSWORD=<la contraseña de la base>", "AUTH0_M2M_CLIENT_SECRET=<el secret de Auth0>", "NEW_RELIC_LICENSE_KEY=<la key>", ...]
```

y ver las contraseñas en texto plano. Lo mismo con `docker inspect` de un contenedor, o con `env` dentro de él.

**Cómo estaba:**
- El CD de infra pasaba en el `env:` del paso de deploy `SNIPPET_DB_PASSWORD`, `PERMISSION_DB_PASSWORD`, `AUTH0_M2M_CLIENT_SECRET` y `NEW_RELIC_LICENSE_KEY`, tomados de los environments `dev` y `prod` de GitHub.
- `docker-stack.yml` los interpolaba en el `environment:` de los contenedores.
- **Cómo quedaban expuestos:**
  - En texto plano en la definición de cada servicio: `docker service inspect` y `docker inspect` los mostraban.
  - En el entorno de cada proceso del contenedor (`env`, `/proc/<pid>/environ`), y los procesos hijos los heredaban.
  - La license key de New Relic estaba en los cuatro servicios Java, incluido printscript-service, que corre código de los usuarios.

**Qué dice la cátedra:**
- `theory/05-ssh-docker-swarm.pdf`, diapositiva 8, deja para investigar "Docker Secrets — gestionar datos sensibles en Swarm".
- `06-automatizacion-y-entrega.pdf`, diapositiva 15: los secretos nunca van al repositorio, y si se filtran se rotan.
- Preguntas de los profesores a otros grupos: "explicar Docker Swarm, secrets y context", y "si alguien intenta leer las variables de entorno reales del stack con una función tipo `readEnv()`, ¿puede sacar secretos?".
- Corrección a otros grupos: "no inyectar en el CI/CD las variables con `env:`; los secrets cargarlos en Docker".

**Cómo funcionan los Docker secrets** ([docs de Docker](https://docs.docker.com/engine/swarm/secrets/)):
- Se guardan cifrados en el log Raft de los managers.
- Solo los reciben los managers y los nodos que corren un servicio al que se le dio acceso.
- Dentro del contenedor aparecen como un archivo en un filesystem en memoria, por default en `/run/secrets/<nombre>`. **No** se cargan como variables de entorno.
- Un secret no se puede editar. Para cambiarlo se crea otro, con otro nombre, y se le asigna al servicio.
- En un stack, un secret se puede definir con `file:`, que lee el archivo en la máquina donde corre el CLI. `environment:` como origen **no** funciona con `docker stack deploy`, solo con Docker Compose ([referencia de Compose](https://docs.docker.com/reference/compose-file/secrets/)).

## Opciones

| | 1. Variables de entorno (lo de antes) | 2. Docker secrets |
|---|---|---|
| Dónde queda el secreto | En la definición del servicio, en texto plano, y en el entorno de todos los procesos del contenedor | Cifrado en Swarm. Llega solo a los contenedores que lo declaran, como un archivo en memoria |
| ¿Aparece en `docker service inspect` o con `env`? | Sí | No. `inspect` muestra solo el nombre del secret |
| Cambiar un secreto | Se cambia la variable y se redeploya | Se cambia el valor en GitHub y se redeploya: cambia el hash, y con él el nombre |
| Trabajo | Ninguno | El CD escribe los archivos, el stack declara los secretos, Spring los lee con `configtree`, Postgres con `_FILE` y el agente de New Relic de su `newrelic.yml` |

## Decisión

**Opción 2**, para todo lo que de verdad es secreto.

**Qué es secreto y qué no:**

| Valor | Cómo va |
|---|---|
| Contraseñas de `snippet-db` y `permission-db` | **Docker secret** |
| Secreto M2M de permission-service (Management API) | **Docker secret** |
| License key de New Relic | **Docker secret**, dentro del `newrelic.yml` del agente (enmienda del 2026-11-30) |
| Usuarios de las bases, URLs, `DOMAIN`, `TAG`, `AUTH0_DOMAIN`, `AUTH0_AUDIENCE`, client id M2M, app name de New Relic | Variable de entorno: no son secretos |

(snippet-service todavía no tiene secreto M2M; cuando ADR-003 lo sume, entra igual que el de permission-service.)

**Cómo se crean, en cada deploy de infra:**
1. **Un paso del CD que solo escribe archivos.** Recibe los cuatro secretos de GitHub en su `env:` y corre `scripts/escribir-secrets.sh`, que los escribe en `secrets/` (en `.gitignore`, con permisos solo para el usuario) y arma `secrets/newrelic.yml` a partir de `newrelic/newrelic.yml` del repo con `envsubst`. Lo único que sale de ese paso es un hash de cada archivo.
2. **El paso de deploy no recibe ningún secreto de la aplicación.** Su `env:` tiene solo configuración (`TAG`, `DOMAIN`, usuarios, hashes); lo único sensible que recibe es la llave SSH para entrar a la VM, como input de la action. `docker stack deploy` lee los archivos de `secrets/` en el runner (la action deploya contra un Docker Context remoto por SSH) y crea los secrets en el Swarm de la VM. Es el `docker secret create`, pero desde el CD y no a mano.
3. **Un paso final** borra `secrets/` del runner, aunque el deploy falle.

**El nombre lleva un hash del valor** (enmienda: antes decía `_v1`, `_v2` a mano):
- Por ejemplo, `snippet_db_password_1b158839f8aa`: los primeros 12 caracteres del SHA-256 del archivo.
- Si el valor no cambió, el nombre es el mismo, el secret ya existe y el deploy no reinicia nada.
- Si cambió, el nombre es otro: Swarm crea el secret nuevo y reinicia **solo** los servicios que lo usan.
- Cada servicio lo monta con un nombre fijo adentro (`target: DB_PASSWORD`), así que el código no se entera del hash.
- El secret viejo queda en el Swarm, sin uso, hasta que alguien lo borre con `docker secret rm`.

**Cómo los leen los servicios:**
- **Spring** (snippet-service y permission-service): `spring.config.import=optional:configtree:/run/secrets/` en `application.properties`.
  - Cada archivo pasa a ser una propiedad con su nombre: `/run/secrets/DB_PASSWORD` llena `${DB_PASSWORD}`, y `/run/secrets/AUTH0_M2M_CLIENT_SECRET` llena `${AUTH0_M2M_CLIENT_SECRET}`. No cambia nada más del código.
  - `optional:` hace que en local, donde no hay `/run/secrets`, se sigan usando las variables o los defaults.
  - En el stack no se deja **además** la variable de entorno: Spring le da más prioridad a la variable que a lo importado, y el secreto quedaría ignorado (lo comprobó el test de permission-service).
- **Postgres**: `POSTGRES_PASSWORD_FILE=/run/secrets/db_password`, que la imagen oficial soporta.
- **El agente de New Relic** (enmienda): no tiene una opción para leer solo la key de un archivo, pero sí lee toda su configuración de `newrelic.yml`. Ese archivo, con la key adentro, es el secret, y cada servicio lo monta **encima** del `newrelic.yml` de su imagen: `/app/newrelic/newrelic.yml` en los nuestros y `/app/newrelic.yml` en el asset-service de la cátedra. No hace falta tocar ningún Dockerfile. La configuración del agente (trazas distribuidas, logs) pasó de variables a ese archivo, versionado en `newrelic/newrelic.yml`; por variable queda solo `NEW_RELIC_APP_NAME`. Va fuera de `/run/secrets` para que `configtree` no lo cargue como propiedad de Spring.

**Cada servicio declara solo los secretos que usa:**

| Servicio | Secretos |
|---|---|
| snippet-service | Contraseña de su base y config de New Relic |
| snippet-db | Su contraseña |
| permission-service | Contraseña de su base, secreto M2M y config de New Relic |
| permission-db | Su contraseña |
| printscript-service, asset-service | Solo la config de New Relic |
| ui, proxy, redis, azurite | **Ninguno** |

**Después de cada deploy**, el CD corre `scripts/revisar-stack.sh` en la VM. Deja en el resumen del job una tabla con los secrets (nombres) y las variables (solo los nombres) de cada servicio, y **falla si alguna variable termina en `PASSWORD`, `SECRET` o `LICENSE_KEY`**. El CI hace el mismo control sobre el stack combinado, antes de mergear.

**Las bases ya existen**: este cambio no toca sus contraseñas, solo cómo llegan. El valor de los secrets de GitHub es el mismo de siempre; Postgres lee el archivo solo al crear un volumen vacío, y los servicios lo usan para conectarse.

## Por qué

- **El secreto no queda escrito en la definición de los servicios.** `docker service inspect`, una captura de pantalla o un log de deploy no lo muestran.
- **No vive en el entorno de los procesos.** No sale con `env` y no lo heredan los procesos hijos.
- **Queda cifrado en Swarm**, y solo lo recibe el contenedor que lo necesita. printscript-service, que corre código de los usuarios, no recibe ninguna contraseña.
- **El CD no le pasa secretos al deploy.** Entran al runner en un solo paso, que los escribe a archivos y no hace nada más.
- **Es lo que la cátedra deja para investigar**, lo que los profesores piden explicar y lo que les corrigieron a otros grupos.
- **El código casi no cambia.** Una línea en cada `application.properties`, `_FILE` en Postgres, y ningún Dockerfile.

## Por qué no las otras

- **1. Seguir con variables de entorno.**
  - Las contraseñas quedan en texto plano en `docker service inspect` y en el entorno de todo proceso del contenedor.
  - Es justo lo que preguntan los profesores, y la cátedra apunta a Docker secrets.
- **Crear los secretos a mano en la VM (`docker secret create` + `external: true`).**
  - Es más simple de escribir, pero queda un paso manual fuera del CD.
  - Una VM nueva, o un secreto rotado, depende de que alguien se acuerde de los comandos.
- **Versión a mano en el nombre (`_v1`, `_v2`)**, que era lo que decía este ADR antes de implementarlo.
  - Rotar pedía dos cambios en lugares distintos: el valor en GitHub y la versión en el stack. Si alguien cambiaba solo el valor, el deploy fallaba ("only updates to Labels are allowed").
  - Con el hash, rotar es cambiar el valor en GitHub y correr el CD.
  - Lo que cuesta el hash está en "Consecuencias".
- **Un gestor de secretos externo (Azure Key Vault, HashiCorp Vault).** Es otro servicio para operar y autenticar. Para dos VMs y cuatro secretos, es demasiado.
- **Dejar la license key de New Relic como variable** (la excepción que tenía este ADR antes de implementarlo).
  - El argumento era que el agente la lee del entorno y que, para pasarla por archivo, había que volver a ponerla como variable en un script de arranque. Al implementarlo encontramos el camino sin variable: reemplazar el `newrelic.yml` del agente. Lo probamos con una key falsa: con el archivo montado el agente la usa (el colector responde "Invalid license key"); sin él dice "license_key is empty".
  - La key solo sirve para **enviar** datos a la cuenta, pero con ella cualquiera puede llenarla de datos falsos o gastarle la cuota. Y la cátedra pide los secretos en Docker, sin excepciones.
- **Para New Relic, un `entrypoint` que lea el archivo y exporte la variable antes de arrancar Java.** Vuelve a dejar la key en el entorno del proceso, que es lo que se quería evitar, y obliga a tocar las imágenes.
- **Los usuarios de las bases como secretos.** Sin la contraseña no sirven de nada, y separarlos suma trabajo (el healthcheck de Postgres usa el usuario) sin ganancia.
- **Pasarle los secretos al paso de deploy en `env:` y escribir los archivos ahí** (o pasarlos a la action con `env_file`). Funciona igual, pero los secretos quedarían en el entorno del contenedor de la action, que es justamente lo que marcó la cátedra.

## Consecuencias

**Costos aceptados**

- **No protege contra alguien que ya controla la VM.** Con acceso a Docker en el manager, puede entrar al contenedor y leer `/run/secrets`. Lo que se gana es no exponer los secretos por accidente, mantenerlos fuera del entorno de los procesos y dar a cada uno solo lo que necesita.
- **El hash de cada secreto es público.** Está en el nombre del secret, así que aparece en `docker service inspect` y en el log del CD, y los repos son públicos. Son 12 caracteres del SHA-256: no sirven para recuperar un valor largo y aleatorio (la license key, el secret M2M), pero sí para confirmar un intento de adivinar una contraseña débil. Las bases no están expuestas fuera de la red interna del Swarm.
- **Quedan secretos viejos en el Swarm** después de cada rotación, hasta que alguien los borra con `docker secret rm`. No molestan: no se usan.
- **Postgres aplica la contraseña solo cuando inicializa un volumen vacío.** Para cambiarla en una base que ya existe, además hay que hacer `ALTER USER ... PASSWORD`. Esto pasa también con variables de entorno.
- **Al cambiar la config de New Relic** (`newrelic/newrelic.yml`) cambia el hash y se reinician los cuatro servicios que la usan. Es lo esperable: el agente la lee al arrancar.
- **printscript-service recibe un secret**, el `newrelic.yml` con la license key. Antes la tenía en el entorno; ahora es un archivo fuera de `/run/secrets`. Sigue sin recibir contraseñas.
- **El primer deploy reinicia casi todo, una vez.** Los cuatro servicios Java (secret nuevo y environment distinto) y las dos bases (`POSTGRES_PASSWORD_FILE` en vez de `POSTGRES_PASSWORD`). Las bases usan `stop-first`, así que quedan unos segundos caídas. Conviene deployarlo, y el release a prod, en un momento tranquilo.
- **Orden del primer deploy:** primero los PRs de snippet-service y permission-service (`configtree`), después infra. Si infra fuera primero, los servicios viejos no leerían `/run/secrets`, usarían la contraseña por default, no conectarían, y Swarm volvería a la versión anterior. Al revés no pasa nada: con la variable todavía puesta, la variable gana.

**Qué hay que verificar en la VM** (lo hace el CD con `scripts/revisar-stack.sh`; también se puede a mano)

- `docker service inspect snippet-searcher_permission-service --format '{{json .Spec.TaskTemplate.ContainerSpec.Env}}'` no muestra ninguna contraseña.
- `docker exec <contenedor> env` no muestra las contraseñas ni la key. `ls /run/secrets` muestra solo los secretos de ese servicio.
- En printscript-service, `/run/secrets` no existe.

## Verificación

**En un Swarm de prueba** (`docker:dind`, 2026-11-30), con el stack de este cambio y secretos de mentira:

| Prueba | Resultado |
|---|---|
| Deploy | Crea los 4 secrets con el hash en el nombre |
| `docker service inspect` de permission-service | Variables: `AUTH0_AUDIENCE AUTH0_DOMAIN AUTH0_M2M_CLIENT_ID DB_URL DB_USER NEW_RELIC_APP_NAME`. Ninguna contraseña. Los secrets aparecen solo por nombre |
| printscript-service | Sin `/run/secrets`, y `env` sin la license key |
| Postgres con `POSTGRES_PASSWORD_FILE` | Crea la base con la contraseña del archivo (un cliente con la contraseña vieja recibe "password authentication failed") |
| Agente de New Relic con el `newrelic.yml` montado encima del de la imagen, como usuario no root (nuestras imágenes) y como root (asset-service) | Lee el archivo y usa la key: el colector la rechaza por falsa ("Invalid license key") |
| snippet-service y permission-service construidos desde las ramas de este cambio (`configtree`), contra bases que ya existían con su contraseña | Arrancan: Flyway valida las migraciones, o sea que conectaron con la contraseña del archivo. `env` no tiene ninguna variable con `password`, `secret` ni `license`, y `/run/secrets` tiene solo lo de cada uno (`DB_PASSWORD`; `AUTH0_M2M_CLIENT_SECRET DB_PASSWORD`) |
| Redeploy sin cambios | Ningún servicio crea tareas nuevas |
| Cambiar la contraseña de permission | Se crea un secret nuevo y solo se actualizan permission-db y permission-service |
| `docker service update --image` de un servicio (ADR-018) | Conserva sus secrets |
| `docker stack deploy --detach=false` con un update que termina en rollback | **Sale con 0**. Por eso `revisar-stack.sh` falla si algún servicio quedó en `rollback_*` en este deploy. Probado: después de un update que terminó en `rollback_completed`, el script sale con 1; mirando solo desde después de ese update, sale con 0 |

**En los servicios:** el test nuevo de cada uno arma un directorio con los archivos (`DB_PASSWORD`, `AUTH0_M2M_CLIENT_SECRET`, con y sin salto de línea al final) y comprueba que los placeholders del `application.properties` real los toman, sin el salto de línea. La ruta `/run/secrets/` en sí la cubre la prueba de punta a punta de arriba, no esos tests.

**Ensayo de la migración** (mismo Swarm de prueba): primero el `docker-stack.yml` viejo con contraseñas en variables y una fila de prueba en la base; después las imágenes con `configtree` (como sus CD); al final los archivos nuevos con `--detach=false` y `revisar-stack.sh`. El deploy tardó 264 s, salió sin rollbacks, la fila seguía en la base y Redis y nginx no se reiniciaron.

**En dev, el 2026-11-30:**
1. Se mergearon snippet-service#33 y permission-service#18. Sus CD deployaron las imágenes con `configtree` (todavía con las variables puestas, que ganan).
2. Se mergeó infra#26. Su CD terminó **en rojo, y estuvo bien**: `revisar-stack.sh` encontró a `snippet-searcher_proxy` en `rollback_completed`. Los otros siete, incluidos los que pasaban a Docker secrets, quedaron en `completed`; Redis y la UI no cambiaron.
   - La causa no era de este cambio, pero este cambio la hizo visible. El CD tomaba `DOMAIN` del secret `VM_HOST`, y en dev `VM_HOST` es la IP: nginx buscaba el certificado en `/etc/letsencrypt/live/<IP>/` y no arrancaba. Venía pasando desde el 27/11 (`df87be4`, cuando `DOMAIN` empezó a salir de `VM_HOST`), sin que nadie lo viera, porque el CD no miraba los rollbacks.
   - El CORS nuevo (`https://${DOMAIN}`) también tomó la IP, así que snippet-service rechazaba al propio dominio de dev: un preflight con el origen de dev daba 403, y la UI no podía escribir. Con `Origin: https://<IP>` daba 200, lo que confirmó que `VM_HOST` es la IP.
3. infra#27 arma `DOMAIN` desde la rama (`grupo3-snippet-<rama>.duckdns.org`). Su CD quedó en verde.

Lo que muestra el resumen del último CD, para todos los servicios: `1/1`, ninguna variable con nombre de secreto (`POSTGRES_PASSWORD_FILE` es la ruta del archivo, no la contraseña), y por ejemplo:

| Servicio | Docker secrets | Variables (solo nombres) |
|---|---|---|
| permission-service | `auth0_m2m_client_secret_<hash>` → `AUTH0_M2M_CLIENT_SECRET`, `newrelic_config_<hash>` → `/app/newrelic/newrelic.yml`, `permission_db_password_<hash>` → `DB_PASSWORD` | `AUTH0_AUDIENCE AUTH0_DOMAIN AUTH0_M2M_CLIENT_ID DB_URL DB_USER NEW_RELIC_APP_NAME` |
| printscript-service | `newrelic_config_<hash>` → `/app/newrelic/newrelic.yml` | `NEW_RELIC_APP_NAME REDIS_HOST REDIS_PORT` |
| snippet-db | `snippet_db_password_<hash>` → `db_password` | `POSTGRES_DB POSTGRES_PASSWORD_FILE POSTGRES_USER` |

Desde afuera: `/health` 200, la UI 200, `/snippets` y `/users` 401 sin token (los dos servicios arrancaron, así que conectaron a su base con la contraseña del archivo).

**Falta verificar** (necesita login o la VM): compartir un snippet (usa el secret M2M; si estuviera mal, daría 503 con todo sano) y que New Relic reciba datos de las cuatro apps `*-dev` después del deploy.

## Para la defensa

- **"¿Qué ve alguien que hace `docker inspect` en la VM?"** Las variables de configuración (URLs, usuario de la base, dominio) y el nombre de cada secret, por ejemplo `permission_db_password_1b158839f8aa → DB_PASSWORD`. La contraseña no. El resumen de cada deploy de infra muestra esa misma tabla.
- **"Explicá Docker secrets."**
  - Swarm guarda el secreto cifrado y se lo entrega solo a los contenedores que lo declaran, como un archivo en memoria en `/run/secrets`. No aparece como variable ni en `docker service inspect`.
  - El valor lo cargamos en los environments de GitHub. Un paso del CD lo escribe a un archivo del runner, y `docker stack deploy` crea el secret en la VM.
- **"¿Por qué en el CD todavía hay secretos en un `env:`?"** Porque de algún lado tienen que salir: GitHub los da como variables del paso. Pero es un solo paso, que los escribe a archivos y no hace otra cosa. El paso de deploy, y los contenedores, ya no los reciben.
- **"¿Cómo lo lee Spring?"** Con `spring.config.import=optional:configtree:/run/secrets/`. Cada archivo pasa a ser una propiedad con su nombre, así que `${DB_PASSWORD}` sigue funcionando igual. Postgres lo lee con `POSTGRES_PASSWORD_FILE`.
- **"¿Y New Relic, que pide la key por variable?"** El agente también lee toda su configuración de un `newrelic.yml`. Ese archivo, con la key adentro, es el secret, y se monta encima del que trae la imagen.
- **"Si alguien usa `readEnv()`, ¿puede sacar secretos?"**
  - No, por dos lados.
  - PrintScript corre con un entorno vacío (`MapEnvProvider()`, en `ps/execute/ExecutionService.kt:19`), así que `readEnv` nunca ve las variables reales del contenedor.
  - Además, en el entorno de printscript-service ya no hay ningún secreto: ni contraseñas ni la key de New Relic.
- **"¿Esto protege contra alguien que entra a la VM?"** No del todo: si ya tiene Docker en la VM, puede leer el archivo dentro del contenedor. Protege contra exponer los secretos por accidente, y hace que cada contenedor tenga solo lo que necesita.
- **"¿Cómo cambian una contraseña?"**
  1. Cambiamos el valor en GitHub y corremos el CD de infra.
  2. Cambia el hash, así que se crea un secret nuevo y Swarm reinicia solo los servicios que lo usan.
  3. Borramos el viejo con `docker secret rm`.
  - En Postgres, además, hay que hacer `ALTER USER`.
