# ADR-008: Los secretos del stack van como Docker secrets

- **Estado**: aceptada (2026-11-29)
- **Implementación**: postergada. Las contraseñas de las bases y el secreto M2M viajan como **variables de entorno**, desde los secrets del environment de GitHub. Se dejó afuera a propósito: Postgres aplica la contraseña solo al crear el volumen, así que es el cambio más fácil de romper a dos días de la entrega.
- **Resuelve**: el manejo de secretos dentro de E2 en `auditoria/01-faltantes.md`. Lo había dejado pendiente ADR-003.
- **Depende de**:
  - ADR-005: solo infra deploya.
  - ADR-007: un tenant de Auth0 por ambiente, con sus propias credenciales M2M.

## Contexto

- **Hoy los secretos son variables de entorno del stack.** El CD de infra las toma de los environments `dev` y `prod` de GitHub y las interpola en `docker-stack.yml`:
  - `SNIPPET_DB_PASSWORD` y `PERMISSION_DB_PASSWORD` (con sus usuarios).
  - `NEW_RELIC_LICENSE_KEY` (`x-newrelic`).
- **Se suman los secretos M2M de Auth0 (ADR-003).**
  - permission-service ya lee `AUTH0_M2M_CLIENT_SECRET` (`perm/application.properties:19`), pero el stack todavía no se lo pasa.
  - snippet-service va a tener el suyo.
- **Cómo quedan expuestas hoy esas variables:**
  - Están en texto plano en la definición de cada servicio, así que `docker service inspect` y `docker inspect` las muestran.
  - Están en el entorno de cada proceso del contenedor (`env`, `/proc/<pid>/environ`), y los procesos hijos las heredan.
- **Qué dice la cátedra:**
  - `theory/05-ssh-docker-swarm.pdf`, diapositiva 8, deja para investigar "Docker Secrets — gestionar datos sensibles en Swarm".
  - `06-automatizacion-y-entrega.pdf`, diapositiva 15: los secretos nunca van al repositorio, y si se filtran se rotan.
  - Preguntas de los profesores a otros grupos: "explicar Docker Swarm, secrets y context", y "si alguien intenta leer las variables de entorno reales del stack con una función tipo `readEnv()`, ¿puede sacar secretos?".
- **Cómo funcionan los Docker secrets** ([docs de Docker](https://docs.docker.com/engine/swarm/secrets/)):
  - Se guardan cifrados en el log Raft de los managers.
  - Solo los reciben los managers y los nodos que corren un servicio al que se le dio acceso.
  - Dentro del contenedor aparecen como un archivo en un filesystem en memoria, `/run/secrets/<nombre>`. **No** se cargan como variables de entorno.
  - Un secreto no se puede editar. Para rotarlo se crea otro con otro nombre (`_v2`), se le asigna al servicio y después se borra el viejo.
  - En un stack, un secreto se puede definir con `file:`, que lee el archivo en la máquina donde corre el CLI. `environment:` como origen **no** funciona con `docker stack deploy`, solo con Docker Compose ([referencia de Compose](https://docs.docker.com/reference/compose-file/secrets/)).

## Opciones

| | 1. Variables de entorno (lo de hoy) | 2. Docker secrets |
|---|---|---|
| Dónde queda el secreto | En la definición del servicio, en texto plano, y en el entorno de todos los procesos del contenedor | Cifrado en Swarm. Llega solo a los contenedores que lo declaran, como un archivo en memoria |
| ¿Aparece en `docker service inspect` o con `env`? | Sí | No |
| Cambiar un secreto | Se cambia la variable y se redeploya | Se crea uno nuevo con otro nombre y se redeploya |
| Trabajo | Ninguno | El CD escribe los archivos, el stack declara los secretos, Spring los lee con `configtree` y Postgres con `_FILE` |

## Decisión

**Opción 2**, para lo que de verdad es secreto.

**Qué es secreto y qué no:**

| Valor | Cómo va |
|---|---|
| Contraseñas de `snippet-db` y `permission-db` | **Docker secret** |
| Secreto M2M de snippet-service (ADR-003) | **Docker secret** |
| Secreto M2M de permission-service (Management API) | **Docker secret** |
| Usuarios de las bases, URLs, `DOMAIN`, `TAG`, `AUTH0_DOMAIN`, `AUTH0_AUDIENCE`, client ids | Variable de entorno: no son secretos |
| `NEW_RELIC_LICENSE_KEY` | Variable de entorno. Es la excepción, explicada en "Por qué no las otras" |

**Cómo se crean:**
1. En el CD de infra, antes del deploy, se escribe cada secreto a un archivo del runner, a partir de los secrets del environment de GitHub. Van en una carpeta `secrets/`, que está en `.gitignore`.
2. `docker-stack.yml` los declara arriba con `file:`. La action deploya a través de un Docker Context remoto desde el runner, así que el CLI lee el archivo ahí y Swarm crea el secreto.
3. Los environments de GitHub siguen siendo el lugar donde se cargan los valores de cada ambiente.

**El nombre lleva una versión:**
- Por ejemplo, `snippet_db_password_v1`.
- Cada servicio lo monta con la sintaxis larga, con un nombre fijo dentro del contenedor: `source: snippet_db_password_v1`, `target: DB_PASSWORD`. Así el código no se entera de la versión.
- **Rotar** es cambiar el valor en GitHub, pasar a `_v2` en el stack y deployar. El viejo se borra a mano con `docker secret rm` cuando ya no lo usa nadie.
- Si alguien cambia el valor en GitHub y no sube la versión, el deploy falla, porque Swarm no deja modificar un secreto existente. Falla con un error visible, en lugar de quedar con un valor viejo sin que nadie lo note.

**Cómo los leen los servicios:**
- **Spring** (snippet-service y permission-service): `spring.config.import=optional:configtree:/run/secrets/`.
  - Cada archivo pasa a ser una propiedad con su nombre, así que `${DB_PASSWORD}` y `${AUTH0_M2M_CLIENT_SECRET}` siguen funcionando sin otros cambios.
  - `optional:` hace que en local, donde no hay `/run/secrets`, se sigan usando las variables o los defaults.
  - En el stack no se deja **además** la variable de entorno: Spring le da más prioridad a la variable que a lo importado, y el secreto quedaría ignorado.
- **Postgres**: `POSTGRES_PASSWORD_FILE=/run/secrets/<nombre>`, que la imagen oficial soporta.

**Cada servicio declara solo los secretos que usa:**

| Servicio | Secretos |
|---|---|
| snippet-service | Contraseña de su base y su secreto M2M |
| snippet-db | Su contraseña |
| permission-service | Contraseña de su base y su secreto M2M |
| permission-db | Su contraseña |
| printscript-service, ui, proxy, redis, asset-service, azurite | **Ninguno** |

## Por qué

- **El secreto no queda escrito en la definición de los servicios.** `docker service inspect`, una captura de pantalla o un log de deploy no lo muestran.
- **No vive en el entorno de los procesos.** No sale con `env` y no lo heredan los procesos hijos.
- **Queda cifrado en Swarm**, y solo lo recibe el contenedor que lo necesita. printscript-service, que corre código de los usuarios, no recibe ninguno.
- **Es lo que la cátedra deja para investigar**, y lo que los profesores piden explicar.
- **El código casi no cambia.** Una línea en cada `application.properties` y `_FILE` en Postgres.

## Por qué no las otras

- **1. Seguir con variables de entorno.**
  - Las contraseñas quedan en texto plano en `docker service inspect` y en el entorno de todo proceso del contenedor.
  - Es justo lo que preguntan los profesores, y la cátedra apunta a Docker secrets.
- **Crear los secretos a mano en la VM (`docker secret create` + `external: true`).**
  - Es más simple de escribir, pero queda un paso manual fuera del CD.
  - Una VM nueva, o un secreto rotado, depende de que alguien se acuerde de los comandos.
  - Queda como respaldo si `file:` no funcionara con la action.
- **Un gestor de secretos externo (Azure Key Vault, HashiCorp Vault).** Es otro servicio para operar y autenticar. Para dos VMs y cuatro secretos, es demasiado.
- **Pasar también la license key de New Relic a un secreto.**
  - El agente de New Relic la lee del entorno. Para usar un archivo, haría falta un script de arranque que la vuelva a poner como variable, y volveríamos al punto de partida.
  - Además, esa clave solo sirve para **enviar** datos a la cuenta, no para leerlos ([New Relic](https://docs.newrelic.com/docs/apis/intro-apis/new-relic-api-keys/)).
  - Queda como variable, y esta excepción está documentada.
- **Los usuarios de las bases como secretos.** Sin la contraseña no sirven de nada, y separarlos suma trabajo sin ganancia.

## Consecuencias

**Costos aceptados**

- **No protege contra alguien que ya controla la VM.** Con acceso a Docker en el manager, puede entrar al contenedor y leer `/run/secrets`. Lo que se gana es no exponer los secretos por accidente, mantenerlos fuera del entorno de los procesos y dar a cada uno solo lo que necesita.
- **Rotar es más trabajo**: subir la versión en el stack y borrar el secreto viejo.
- **Postgres aplica la contraseña solo cuando inicializa un volumen vacío.** Para cambiarla en una base que ya existe, además hay que hacer `ALTER USER ... PASSWORD`. Esto pasa también con variables de entorno.
- Quedan secretos viejos en Swarm hasta que alguien los borra.

**Qué hay que verificar** (checklist manual)

- `docker service inspect snippet-searcher_snippet-service` no muestra ninguna contraseña.
- `docker exec <contenedor> env` no muestra las contraseñas. `ls /run/secrets` muestra solo los secretos de ese servicio.
- En printscript-service, `/run/secrets` no existe o está vacío.

**Qué cambia en el código** (el paso a paso está en `02-arquitectura-objetivo.md`)

- **snippet-searcher-infra**:
  - `cd.yml`: un paso antes del deploy que escribe `secrets/*` desde los secrets del environment. `secrets/` va en `.gitignore`.
  - `docker-stack.yml`:
    - Arriba, los `secrets:` con `file:` y la versión en el nombre.
    - En cada servicio, `secrets:` con `source` y `target`.
    - Se sacan `DB_PASSWORD` y `POSTGRES_PASSWORD` del `environment`, y se agrega `POSTGRES_PASSWORD_FILE`.
    - Los secretos M2M de ADR-003 entran directamente como secretos.
  - Environments `dev` y `prod` de GitHub: los secretos M2M de cada tenant (ADR-007).
- **snippet-service y permission-service**: `spring.config.import=optional:configtree:/run/secrets/` en `application.properties`.
- **Docs**: §9.4 de `docs/01-arquitectura.md` (variables de entorno, 12-factor III) y el README de infra.

## Para la defensa

- **"Explicá Docker secrets."**
  - Swarm guarda el secreto cifrado y se lo entrega solo a los contenedores que lo declaran, como un archivo en memoria en `/run/secrets`. No aparece como variable ni en `docker service inspect`.
  - El valor lo cargamos en los environments de GitHub. El CD de infra lo escribe a un archivo del runner, y `docker stack deploy` crea el secreto.
- **"Si alguien usa `readEnv()`, ¿puede sacar secretos?"**
  - No, por dos lados.
  - PrintScript corre con un entorno vacío (`MapEnvProvider()`, en `ps/execute/ExecutionService.kt:19`), así que `readEnv` nunca ve las variables reales del contenedor.
  - Además, printscript-service no recibe ningún secreto. En su entorno solo está la clave de New Relic, que sirve para enviar datos, no para leerlos.
- **"¿Esto protege contra alguien que entra a la VM?"** No del todo: si ya tiene Docker en la VM, puede leer el archivo dentro del contenedor. Protege contra exponer los secretos por accidente, y hace que cada contenedor tenga solo lo que necesita.
- **"¿Cómo cambian una contraseña?"**
  1. Cambiamos el valor en GitHub.
  2. Creamos la versión nueva del secreto en el stack (`_v2`) y deployamos.
  3. Borramos la vieja.
  - En Postgres, además, hay que hacer `ALTER USER`.
