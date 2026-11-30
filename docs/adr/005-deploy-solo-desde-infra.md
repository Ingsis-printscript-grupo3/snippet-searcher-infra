# ADR-005: Un solo camino de deploy: solo el repo de infra toca las VMs

- **Estado**: aceptada (2026-11-29), **reemplazada por ADR-018** (2026-11-30): se eligió la opción A, cada repo deploya su servicio, en dev y en prod. El análisis de abajo sigue valiendo, salvo dos puntos que ADR-018 corrige: el reinicio que A "muy probablemente" causaba quedó comprobado y resuelto, y `--with-registry-auth` no causa reinicios (ver las notas en "Cómo decide Swarm qué actualizar" y en "Login en el registry").
- **Implementación**: no se implementa. Lo que se hizo está en ADR-018.
- **Resuelve**: la parte "quién deploya" de E2 en `auditoria/01-faltantes.md` (N05 a, b y d; también N01 para la UI).
- **Siguen**:
  - Cómo pasa una imagen de dev a prod: ADR-006.
  - Auth0 por ambiente y configuración de la UI: ADR-007.
  - Manejo de secretos: ADR-008.

## Contexto

**Cómo se deploya hoy:**

| Repo | Qué hace su CD |
|---|---|
| snippet-service, permission-service, printscript-service | En push a `dev` o `prod`, construye la imagen y la publica con dos tags, `:<rama>` y `:<sha>`. Solo en `dev`, entra por SSH a la VM y corre `docker service update --image :<sha>` sobre su servicio (`snippet-service/.github/workflows/cd.yml:55,70`; ídem en los otros dos). En `prod` solo publica: nadie deploya |
| printscript-ui | Solo publica la imagen (`ui/.github/workflows/cd.yml`). No está en el stack, y su rama principal es `master`, no `prod` |
| snippet-searcher-infra | En push a `dev` o `prod`, corre `docker stack deploy` del stack completo por SSH, con `cssnr/stack-deploy-action`, `TAG=<rama>` y los secrets del environment de GitHub de esa rama (`infra/.github/workflows/cd.yml`). En `origin/prod` de infra solo están `docker-stack.yml` y el README: no hay CD ni nginx. **Corrección (2026-11-30):** eso valió hasta el merge de `dev` a `prod` del 2026-11-29 (PR #2). Desde entonces `origin/prod` tiene `cd.yml` y la config de nginx, con HTTPS |

Consecuencias de ese estado:
- Conviven dos mecanismos.
- Prod nunca recibe los cambios de los servicios.
- La UI no se deploya.
- La llave SSH de la VM está en 4 repos.
- **La configuración de nginx no viaja con el deploy.**
  - El proxy monta `default.conf.template` desde un clon del repo hecho a mano en la VM (`INFRA_DIR`, bind mount en `docker-stack.yml`; README de infra, "git clone" en la VM).
  - El CD deploya desde el runner y no actualiza ese clon.
  - Un cambio en el template no llega a la VM hasta que alguien hace `git pull` allá y reinicia el proxy. La imagen oficial de nginx procesa el template recién al arrancar.

**Qué dice la cátedra:**
- **Tarea** de `theory/05-ssh-docker-swarm.pdf` (diapositiva 9):
  - publicar las imágenes;
  - crear el repo `snippet-searcher-infra`;
  - tener CI/CD funcionando;
  - definir una branching strategy con `dev` y `prod`;
  - tener Swarm en las VMs.
- En la misma clase (diapositiva 8):
  - Como idea: "Docker Stack Deploy -- GitHub Action para deployar por SSH".
  - Para investigar: "Docker Context" y "Docker Secrets".
- **Preguntas que los profesores les hicieron a otros grupos**: "¿cómo funciona el deploy entre repos?" y "si se actualiza un solo servicio, ¿se deploya solo ese a la VM y no todos?".

**Cómo decide Swarm qué actualizar:**
- Al correr `docker stack deploy` sobre un stack que ya existe, Swarm actualiza un servicio solo si cambió su definición. Lo explica un mantenedor de Docker en [moby#29676](https://github.com/moby/moby/issues/29676).
- Con `--resolve-image always`, que es el default, le pregunta al registry qué imagen hay detrás de cada tag. Si `:dev` ahora apunta a una imagen nueva, cambia la definición de ese servicio y solo ese se reinicia.
- **Reinicios inesperados reportados.** El de nuestro caso es `--with-registry-auth` con una credencial que cambia en cada corrida: según un mantenedor, la credencial queda guardada en la definición del servicio, así que cada deploy la "cambia".
  - **Corrección (ADR-018):** en las tareas que ya corren, Swarm ignora las credenciales al comparar (`IsTaskDirty` en swarmkit), y la prueba de ADR-018 corrió con ese flag sin reinicios.

## Antecedentes en otros grupos

Dos grupos de la materia resolvieron el deploy con la opción B. Lo relevamos el 2026-11-29.

- **TEF-Austral/PNG-Provisioner.**
  - Los repos de servicios le avisan a infra con `repository_dispatch`, e infra deploya con `docker compose` servicio por servicio.
  - Qué **no** tomamos:
    - Pasan secretos como build-args. Quedan grabados en la imagen y en su historial, que es lo que evitan ADR-007 y ADR-008.
    - Su `update-on-push.yml` está roto.
- **Age-Of-PrintScript/snippet-service** (`publish-docker.yml`):
  1. Corre los checks.
  2. Publica la imagen con los tags `dev` y `dev-<sha>`.
  3. Llama a `gh workflow run infra-deploy.yml` con un token `INFRA_DEPLOY_TOKEN`, pasándole el ambiente y el tag con sha.

**Qué tomamos de ellos**, y se incorpora abajo:
- **Correr los checks antes de publicar.** Una imagen que no pasó los tests no se publica ni se deploya.
- **Avisar con `workflow_dispatch` y un token que solo pueda disparar workflows**, en vez de `repository_dispatch`.
- **Pasar el sha en el aviso.** Cómo se usa queda en "Pendiente: deployar por sha".

## Opciones

| | A. Cada repo deploya lo suyo | B. Solo infra deploya |
|---|---|---|
| Qué es | Cada servicio y la UI entran por SSH y corren `docker service update` sobre su servicio, en dev y en prod. Infra deploya el stack cuando cambia la configuración | Los repos de servicios y de UI publican la imagen y le avisan a infra. Infra corre `docker stack deploy`, y Swarm reinicia solo lo que cambió |
| Llave SSH de las VMs | En 5 repos | Solo en infra |
| Formas de deployar | Dos | Una |
| ¿Lo que corre coincide con el stack? | No siempre: un servicio puede quedar en `:<sha>` mientras el archivo dice `:dev` | Sí |
| Costo extra | Ninguno: ya está casi hecho | Un token para avisarle a infra en cada repo, y verificar en la VM que Swarm no reinicie servicios sin cambios |

## Decisión

**Opción B.** Solo el CD de `snippet-searcher-infra` corre comandos contra las VMs, siempre con `docker stack deploy` (`cssnr/stack-deploy-action`).

**Cuándo deploya infra:**
1. **Push a `dev` o `prod` de infra.** Cambió el stack, nginx o una variable. Esto ya existe.
2. **Aviso de otro repo (`workflow_dispatch`).** Un servicio o la UI publicó una imagen nueva para un ambiente.
   - El aviso dispara el workflow de infra **sobre la rama del mismo nombre**: imagen nueva de `dev`, CD de infra en `dev`.
   - Así, `github.ref_name` ya dice el ambiente. El CD de infra elige el environment de GitHub, el `TAG` y la VM igual que hoy, y solo hay que agregarle `workflow_dispatch:` a los triggers.
3. **A mano, desde la pestaña Actions de infra.** Sirve para redeployar o para volver atrás (ADR-006).

**Repos de servicios y de UI:**
- **Su CD corre primero los checks**: `./gradlew check` en los servicios; lint, tipos, tests y build en la UI. Si fallan, no publica ni avisa: una imagen que no pasó los tests nunca llega a una VM.
- Si pasan, construye, publica y le avisa a infra: `gh workflow run cd.yml -R <org>/snippet-searcher-infra --ref <rama> -f service=<servicio> -f sha=<sha>`.
- `service` y `sha` no cambian qué se deploya: eso lo decide el `TAG` de la rama.
  - Infra los muestra en el resumen del job, así se sabe qué commit disparó cada deploy.
  - Si para cuando corre infra el tag del ambiente ya apunta a otra imagen (hubo otro push en el medio), se deploya la más nueva, y el resumen lo aclara comparando digests.
- Se borran los jobs `deploy` con SSH y los secrets `VM_SSH_KEY`, `VM_USER` y `VM_DEV_HOST`.
- Qué tag se publica en cada rama lo define ADR-006.

**El token para avisarle a infra:**
- El `GITHUB_TOKEN` de un repo no puede disparar workflows de otro repo, así que hace falta un token aparte.
- Puede ser un fine-grained token con permiso **solo sobre infra** y solo para disparar workflows (Actions de escritura; confirmarlo al crearlo), o una GitHub App.
- **Se usa `workflow_dispatch` y no `repository_dispatch`**, como hace TEF-Austral. `repository_dispatch` pide permiso de escritura sobre el contenido del repo (confirmarlo al crearlo), así que ese token también podría pushear código a infra.
- Va como secret `INFRA_DEPLOY_TOKEN` en cada repo.
- Si es personal, vence y depende de la cuenta de quien lo creó: ponerle vencimiento después del final de la materia y anotar quién lo tiene.

**Deploys de a uno:**
- `concurrency: deploy-<rama>` en el CD de infra, sin cancelar el que está corriendo, para que dos avisos seguidos no deployen a la vez sobre la misma VM.
- Si se juntan varios avisos, GitHub deja uno solo en espera. No se pierde nada: cada deploy toma el último tag de **todos** los servicios.

**Login en el registry:** no se usa `registry_auth` / `--with-registry-auth` con un token que cambia en cada corrida. (Nota de ADR-018: la action pasa `--with-registry-auth` siempre, aunque `registry_auth` valga `"false"`, y no causa reinicios. Los paquetes son públicos.) Hay dos caminos:
- las imágenes de ghcr son públicas, o
- la VM hace `docker login ghcr.io` una sola vez, con un token de solo lectura de paquetes.

**La UI entra al stack** como un servicio más, `printscript-ui:${TAG}` (ADR-004), y se deploya igual que los demás.

**La configuración de nginx viaja con el deploy, como Swarm config:**
- `docker-stack.yml` la declara en `configs:` con `file: ./nginx/templates/default.conf.template`, que se lee en el runner igual que los secretos (ADR-008), y la monta en `/etc/nginx/templates/`.
- El nombre lleva un hash del archivo que calcula el CD: `name: nginx_conf_${NGINX_CONF_HASH}`. Verificar que `docker stack deploy` respete `name:`.
- Si el template cambia, cambia el nombre, cambia la definición del servicio `proxy` y Swarm lo reinicia con `start-first`. Así, lo que corre en la VM vuelve a ser lo que dice el repo.
- El clon en la VM queda solo para lo que no es configuración: el directorio de certbot, que conviene pasar a una ruta fija del host.
- **Plan de respaldo**, si `name:` no funcionara: el CD hace `git pull` en el clon y `docker service update --force snippet-searcher_proxy` después del deploy.

## Por qué

- **Una sola forma de deployar.** Lo que corre en la VM es siempre lo que dice `docker-stack.yml` con el `TAG` del ambiente. Para saber qué hay en prod, alcanza con mirar un archivo y un tag.
- **La llave de la VM vive en un solo repo.** Quien tiene esa llave controla la VM entera. Con B no queda copiada en cada repo de servicio: esos repos solo pueden pedirle a infra que deploye.
- **Igual se deploya solo lo que cambió.** Swarm compara la definición de cada servicio y reinicia solo el que cambió. Responde la pregunta de los profes sin un mecanismo aparte.
- **Es lo que sugiere la cátedra.** Coincide con el repo de infra que pide la tarea, con la action de Stack Deploy que sugiere la clase y con la pregunta del "deploy entre repos".
- **Infra ya funciona así.** Solo hay que sumarle un trigger.
- **Docker Context para la defensa.** La action deploya contra un Docker Context remoto por SSH, sin copiar archivos a la VM: el `docker stack deploy` corre en el runner de GitHub, pero contra el Docker de la VM.

## Por qué no las otras

- **A. Cada repo deploya lo suyo.**
  - La llave SSH de las dos VMs quedaría copiada en 5 repos: cualquier workflow de cualquiera de ellos podría hacer lo que quisiera en la VM.
  - Seguirían conviviendo dos mecanismos. Además, muy probablemente, cada cambio de configuración en infra reiniciaría todos los servicios: el stack dice `:dev` y el servicio corre `:<sha>`, y Swarm ve una definición distinta aunque la imagen sea la misma.
  - Lo que corre podría no coincidir con el archivo del stack, y para saber qué hay en prod habría que mirar la VM.
- **B, pero con infra corriendo `docker service update` solo del servicio que avisó.** Queda como plan de respaldo, si en la VM se comprueba que `stack deploy` reinicia servicios sin cambios. Sigue cumpliendo que la llave viva en un solo lugar.
- **GitOps: infra guarda en un archivo el sha exacto de cada servicio por ambiente, y deployar es un PR a infra.** Es el modelo más trazable, pero cada deploy pasa a ser un commit en otro repo. Para el tamaño del proyecto, alcanza con tags por ambiente (ADR-006).
- **El evento `registry_package` de GitHub, para que infra se entere solo cuando se publica una imagen.** Ese evento se dispara en el repo dueño del paquete, no en infra, así que igual haría falta un aviso.

## Pendiente: deployar por sha

Age-Of-PrintScript deploya exactamente la imagen del sha. Acá el stack usa el tag del ambiente (`:dev`, `:prod`), y Swarm lo resuelve al digest de la imagen. Hay dos formas de aprovechar el sha:

| | 1. El sha como dato del deploy (incluido arriba) | 2. Deployar por sha |
|---|---|---|
| Qué es | El aviso pasa `service` y `sha`, e infra los muestra en el resumen. Lo que se deploya sigue siendo `:dev` o `:prod` | El stack usa una variable por servicio (`SNIPPET_SERVICE_TAG=<sha>`, etc.) y se deploya esa imagen exacta |
| Trazabilidad | El historial de Actions de infra dice qué commit disparó cada deploy. Con la etiqueta OCI `revision` (ADR-006), `docker image inspect` en la VM también muestra el commit | Además, `docker service inspect` muestra el sha directamente |
| Qué cambia | Nada de ADR-005 ni de ADR-006 | Infra tiene que saber el sha actual de **cada** servicio en cada ambiente. Si no lo sabe, cuando deploya por otro servicio vuelve al tag del ambiente, y Swarm reinicia ese servicio. Termina en guardar los shas en infra (el GitOps descartado arriba) o en `docker service update` de un solo servicio. La promoción de ADR-006 pasaría a ser por sha |

**Por ahora queda la 1**, que no cambia la decisión. La 2 queda para decidir con el equipo.

## Consecuencias

**Costos aceptados**

- Un paso más en el camino: servicio → aviso → infra → VM. Si el aviso falla, la imagen queda publicada pero no deployada. El job del servicio falla y se ve en Actions.
- **Un token que hay que cuidar:** vencimiento, y a quién pertenece.
- **Un deploy de infra también toma imágenes de otros servicios** que se hayan publicado y todavía no deployado. Es lo deseado: el ambiente converge a lo último de cada uno.
- asset-service usa `:latest` de la cátedra (`docker-stack.yml:182`). Si la cátedra publica una versión nueva, el próximo deploy la toma.

**Qué hay que verificar en la VM** (checklist manual)

- Correr el deploy de infra dos veces seguidas sin cambios. `docker service ps <servicio>` no muestra tareas nuevas.
- Publicar una imagen nueva de un solo servicio y deployar. Solo ese servicio tiene una tarea nueva.
- Saber si los paquetes de ghcr son públicos o si la VM tiene `docker login` hecho.

**Qué cambia en el código** (el paso a paso está en `02-arquitectura-objetivo.md`)

- **snippet-service, permission-service y printscript-service**, en `.github/workflows/cd.yml`:
  - Se borra el job `deploy` (SSH + `docker service update`).
  - Se agrega `check` antes del build, y el paso que avisa a infra (con `service` y `sha`), con `needs: publish`.
  - Se borran los secrets de la VM y se agrega `INFRA_DEPLOY_TOKEN`.
- **printscript-ui**:
  - El mismo aviso en su `cd.yml`.
  - Se renombra `master` a `prod`, porque la tarea pide ramas `dev` y `prod`.
- **snippet-searcher-infra**:
  - **Primero, llevar `dev` a `prod`.**
    - `prod` es la rama default de infra y hoy solo tiene `docker-stack.yml`, el README y `.gitignore`: no tiene CD ni nginx (N08, N09). **Corrección (2026-11-30):** ya no vale. Desde el PR #2 (2026-11-29), `prod` tiene `cd.yml` y nginx (ver la nota en la tabla de "Contexto").
    - Según GitHub, `workflow_dispatch` solo funciona si el workflow existe en la rama default. Verificarlo: si es así, mientras `cd.yml` no esté en `prod`, todos los avisos fallan.
  - `cd.yml`:
    - `workflow_dispatch:` en los triggers, con los inputs opcionales `service` y `sha`, que se muestran en el resumen.
    - `concurrency` por rama.
    - Calcular `NGINX_CONF_HASH`.
  - `docker-stack.yml`:
    - El servicio `ui`.
    - La config de nginx en `configs:`, en lugar del bind mount al clon de la VM.
- **GitHub**: crear el token y cargarlo en los 4 repos. Proteger la rama `prod` de infra.
- **Docs**: `docs/01-arquitectura.md` no tiene una sección de deploy; agregarla. Actualizar también los README de cada repo.

## Para la defensa

- **"¿Cómo funciona el deploy entre repos?"**
  1. Mergeo en `dev` de snippet-service.
  2. Su CD corre los tests. Si pasan, construye la imagen, la publica en ghcr y le avisa a infra con un token que solo sirve para eso.
  3. Infra corre `docker stack deploy` en la VM de dev.
- **"Si se actualiza un solo servicio, ¿se deploya solo ese?"**
  - Sí. Swarm compara la definición de cada servicio con la que está corriendo. Solo cambió el tag de snippet-service, que ahora apunta a otra imagen, así que solo ese se reinicia.
  - Se puede mostrar con `docker service ps`.
- **"¿Por qué no deploya cada repo directo?"** Porque la llave de la VM tendría que estar en cada repo, y habría dos formas de deployar que se pisan entre sí.
- **"¿Qué es un Docker Context?"** Es apuntar el cliente `docker` a otro daemon, en este caso el de la VM por SSH. La action lo usa para correr el `stack deploy` desde GitHub sin copiar archivos a la VM.
