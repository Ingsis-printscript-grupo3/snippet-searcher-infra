# ADR-018: Cada repo deploya solo su servicio, en dev y en prod, con la imagen fijada por digest

- **Estado**: propuesta (2026-11-30). Pasa a aceptada si el equipo mergea este PR. **Da vuelta la decisión de ADR-005** (solo infra deploya), que se aceptó el 2026-11-29 y nunca se implementó. De ADR-005 sigue valiendo el análisis; lo que cambia es quién deploya.
- **Implementación**: en los PRs `ci/deploy-por-servicio` de snippet-service, permission-service, printscript-service y printscript-ui. Falta cargar los secrets de la VM de prod (ver "Qué tiene que hacer el equipo") y verificar en las VMs.
- **Resuelve**: la pregunta que la cátedra les hizo a otros grupos: "si se actualiza un solo servicio, ¿se deploya solo ese a la VM y no todos?".
- **No cambia**: ADR-006 (promover la misma imagen en vez de reconstruirla) sigue postergado. Un merge a `prod` todavía construye su propia imagen.

## Contexto

**Un ejemplo.** El 30/11, snippet-service se mergeó a `prod` a las 00:07. Su CD publicó `snippet-service:prod` y terminó: no deploya en prod. La VM de prod recién corrió esa imagen a las 00:18, cuando se mergeó infra a `prod` y su `docker stack deploy` le volvió a pedir a ghcr el tag `:prod`. Si ese día no se hubiera tocado infra, prod habría seguido con la versión vieja.

**Cómo estaba:**

| Repo | Merge a `dev` | Merge a `prod` |
|---|---|---|
| snippet-service, permission-service, printscript-service | Publica la imagen y corre `docker service update` de su servicio en la VM de dev | Publica la imagen. **No deploya** |
| printscript-ui | Publica la imagen. **No deploya** | Publica la imagen. **No deploya** |
| snippet-searcher-infra | `docker stack deploy` del stack entero en la VM de dev | Ídem, en la VM de prod |

**El problema escondido: el deploy de infra reiniciaba los servicios aunque no cambiaran.** Es lo que ADR-005 sospechaba ("muy probablemente") y ahora está comprobado:

1. El CD de un servicio deployaba `snippet-service:<sha>`. Swarm guarda la imagen como `snippet-service:<sha>@sha256:D`.
2. El siguiente deploy de infra pide `snippet-service:dev`. Con `--resolve-image always` (el default de la action), el daemon lo resuelve a `snippet-service:dev@sha256:D`: **el mismo digest, pero otro string**.
3. Swarm decide si recrea una tarea comparando la definición entera con `reflect.DeepEqual`, string de la imagen incluido (`IsTaskDirty` en `moby/swarmkit`, `manager/orchestrator/task.go`). Como el string cambió, **recrea la tarea**: rolling update de un servicio que no cambió.

Pasaba con los tres servicios en cada merge a infra. No se notaba porque `start-first` y el healthcheck hacen el reemplazo sin cortar el servicio.

**Cómo se comprobó.** Con un Swarm de prueba (un contenedor `docker:dind` con un registry propio) y contando las tareas con `docker service ps` después de cada paso:

| Paso | Imagen que queda en el servicio | Tareas | ¿Reinició? |
|---|---|---|---|
| `stack deploy` de `app:dev` | `app:dev@sha256:6aca…` | 1 | (inicial) |
| Otra vez `stack deploy`, sin cambios | `app:dev@sha256:6aca…` | 1 | No |
| `service update --image app:shaA` (misma imagen) | `app:shaA@sha256:6aca…` | 2 | Sí |
| `stack deploy` de `app:dev` (lo que hace infra) | `app:dev@sha256:6aca…` | 3 | **Sí, sin que cambie nada** |
| Imagen nueva: `service update --image app:dev@sha256:7270…` | `app:dev@sha256:7270…` | 4 | Sí (es lo buscado) |
| `stack deploy` de `app:dev` | `app:dev@sha256:7270…` | 4 | **No** |
| Otra vez `stack deploy` | `app:dev@sha256:7270…` | 4 | No |

Se repitió el último caso con una imagen construida como en el CD (buildx, con provenance, así que el tag apunta a un índice). Tampoco reinició. Todos los `stack deploy` se corrieron con `--with-registry-auth`, porque la action siempre lo pasa: su input `registry_auth` vale `"false"` por default, y el script solo pregunta si está vacío (se ve en el log del CD de infra).

## Decisión

**Cada repo de servicio y el de la UI deploya solo su servicio, en la VM del ambiente de su rama:**

- Merge a `dev` → VM de dev. Merge a `prod` → VM de prod.
- El job `deploy` corre `docker service update --image <imagen>:<rama>@<digest> snippet-searcher_<servicio>` por SSH. El `<digest>` es el de la build de ese mismo run (`outputs.digest` de `docker/build-push-action`).
- La VM sale de secrets (de la organización o del repo) según la rama: `VM_DEV_HOST`, `VM_USER` y `VM_SSH_KEY` para dev (los de siempre), y `VM_PROD_HOST`, `VM_PROD_USER` y `VM_PROD_SSH_KEY` para prod. Si falta uno, el job falla con el nombre del secret y no se conecta a la otra VM.
- `concurrency` por rama, igual que ya tenían los servicios. Ahora también la UI.

**Infra no cambia:** sigue haciendo `docker stack deploy` del stack entero cuando se mergea infra (cambió el stack, nginx o una variable). Ese deploy ya no reinicia los servicios que no cambiaron, porque el string que deja cada servicio es el mismo que arma infra.

**Por qué `:<rama>@<digest>`:**
- **El digest** fija la imagen exacta de este commit. Si mientras tanto alguien mueve el tag, Swarm igual corre esta.
- **El tag de la rama** hace que el string coincida con el que resuelve `docker stack deploy`. Con eso infra no ve diferencias.
- **El commit** queda en el resumen del job y en el tag `:<sha>` de ghcr, que apunta al mismo digest.

## Por qué

- **Se deploya solo lo que cambió, y se ve en el comando:** `docker service update` de un servicio. No depende de que Swarm compare bien el stack entero.
- **Prod se actualiza en el mismo merge**, sin esperar a que alguien toque infra.
- **Funciona hoy**, sin un token nuevo ni cambios en el CD de infra. El equipo solo tiene que cargar los secrets de prod.
- **Arregla el reinicio de todo** que causaba el `:<sha>`, sin cambiar el CD de infra.

## Por qué no las otras

- **B de ADR-005: los repos le avisan a infra, e infra corre `docker stack deploy`.**
  - Necesita un token personal o una GitHub App en cada repo, que vence y depende de quien lo creó.
  - Pide cambiar el CD de infra (trigger `workflow_dispatch`, `concurrency`) y llevar ese cambio a `prod` antes de que funcione allá.
  - Que se deploye "solo ese" queda en manos de la comparación de Swarm sobre todo el stack. Funciona, pero es más difícil de mostrar.
  - Lo que B tenía a favor sigue siendo cierto y es el costo de esta decisión: la llave SSH de las VMs queda en los secrets de la organización, compartida con 4 repos en vez de 1 (ver "Consecuencias").
- **Seguir deployando `:<sha>`.** Es lo que estaba. Cada deploy de infra reinicia los servicios aunque no cambien (tabla de arriba).
- **Deployar `:<rama>` sin digest** (`docker service update --image snippet-service:dev`). El daemon lo resuelve al mismo string, así que tampoco reinicia nada. Pero si otro push movió el tag en el medio, deploya esa otra imagen. Con el digest se deploya exactamente la que construyó este run.
- **Cambiar infra a `resolve_image: changed`.** Con eso infra deja la imagen que tenga cada servicio mientras el stack no cambie el string. Pero un deploy de infra deja de bajar imágenes nuevas, como la de asset-service (`:latest` de la cátedra). Y si el CD de un servicio falló, infra ya no lo arregla.
- **Secrets por environment de GitHub en cada repo** (como infra). Serían unos 24 secrets en 4 repos, y dev dejaría de deployar hasta cargarlos. Los de la organización se cargan una vez.

## Consecuencias

**Costos aceptados**

- **La llave SSH de las VMs queda al alcance de los repos de servicios y de la UI**, no solo de infra. Cualquier workflow de esos repos podría usarla, también uno que alguien del equipo agregue en una rama (los PRs desde forks no reciben secrets).
- **Dos formas de deployar:** cada repo su servicio, e infra el stack. No se pisan: los dos dejan el mismo string, `:<rama>@<digest del tag>`.
- **Si un deploy de servicio falla y hace rollback**, el tag `:<rama>` ya apunta a la imagen nueva. El próximo deploy de infra la vuelve a intentar.
- **Orden de merge.** Primero los PRs de los servicios y de la UI, y este de infra al final. Cada merge de servicio redeploya ese servicio con `:dev@<digest>`. Si infra se mergea antes, su deploy reinicia una vez los servicios que todavía tienen el `:<sha>` viejo.
- **Releases a prod.** Un merge de un servicio a `prod` ya corre en la VM de prod, aunque infra todavía no se haya mergeado a `prod`. Si un cambio de servicio necesita algo nuevo del stack (una variable, una ruta de nginx), primero va infra a `prod`. Hoy `docker-stack.yml` y `nginx/` son iguales en `dev` y en `prod`.
- **El deploy no manda credenciales de ghcr** (`docker service update` sin `--with-registry-auth`). No hacen falta: los paquetes de los 3 servicios y de la UI son públicos (verificado el 2026-11-30 con la API de GitHub). Si alguno pasa a privado, la VM necesita un `docker login ghcr.io` con un token de solo lectura.
- **El host key de la VM no se verifica** (`StrictHostKeyChecking=no`). Hay una propuesta aparte que pide un secret más por VM.

**Qué tiene que hacer el equipo**

Los valores son los mismos que `VM_HOST`, `VM_USER` y `VM_SSH_KEY` del environment `prod` de infra. Hay dos formas, y el workflow funciona igual con cualquiera:

- **Secrets de la organización** (lo necesita un admin de la organización, en *Organization settings → Secrets and variables → Actions*):
  1. Crear `VM_PROD_HOST`, `VM_PROD_USER` y `VM_PROD_SSH_KEY`, con acceso a snippet-service, permission-service, printscript-service y printscript-ui.
  2. Darle a printscript-ui acceso a `VM_DEV_HOST`, `VM_USER` y `VM_SSH_KEY`. Hoy no ve ningún secret de la organización.
- **Secrets de cada repo**, con los mismos nombres (alcanza con ser admin del repo, en *Settings → Secrets and variables → Actions*):
  1. En los 4 repos: `VM_PROD_HOST`, `VM_PROD_USER` y `VM_PROD_SSH_KEY`.
  2. En printscript-ui, además: `VM_DEV_HOST`, `VM_USER` y `VM_SSH_KEY`, con los valores del environment `dev` de infra.

Lo de printscript-ui va **antes** de mergear su PR, o su primer deploy falla. Los de prod, antes del próximo merge a `prod`.

**Qué hay que verificar en la VM** (no se puede ver desde GitHub)

- Después del primer deploy de un servicio con este cambio, la imagen tiene la forma `:<rama>@sha256:...`:
  `docker service inspect snippet-searcher_snippet-service --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}'`
- Correr el CD de infra (o re-correr el último) y comprobar que la cantidad de tareas no cambió:
  `docker service ps -q snippet-searcher_snippet-service | wc -l`, antes y después. Ídem con los otros servicios y `snippet-searcher_ui`.
- Que la VM de prod acepte `VM_PROD_USER` y `VM_PROD_SSH_KEY`. El primer merge a `prod` lo muestra.

## Para la defensa

- **"Si cambio solo snippet-service y lo mergeo a prod, ¿qué pasa?"**
  1. El CD de snippet-service construye la imagen y la publica en ghcr como `:prod` y `:<sha>`.
  2. Entra por SSH a la VM de prod y corre `docker service update --image snippet-service:prod@sha256:<digest> snippet-searcher_snippet-service`.
  3. Swarm levanta el contenedor nuevo, espera al healthcheck y baja el viejo. permission-service, printscript-service, la UI, las bases y nginx no se tocan.
  4. Se puede mostrar con `docker service ps`: solo snippet-service tiene una tarea nueva.
- **"¿Y cuando se deploya infra, no reinicia todo?"** No. Infra corre `docker stack deploy`, y Swarm reinicia un servicio solo si cambió su definición. Cada servicio quedó con `:prod@sha256:<digest>`, que es justo lo que infra resuelve para `:prod`, así que no ve cambios. Antes, con `:<sha>`, sí los reiniciaba. Lo probamos con un Swarm de prueba (tabla de arriba).
- **"¿Por qué el digest y no el sha?"** El digest identifica la imagen exacta. El sha está en el tag `:<sha>` de ghcr, que apunta al mismo digest, y en el resumen del job.
- **"¿Por qué no deploya todo infra, que es lo que decía ADR-005?"** Porque necesitaba un token nuevo en cada repo, que vence y es de una persona, y cambiar el CD de infra en los dos ambientes. Con este cambio el deploy por servicio anda hoy en los dos ambientes. El costo es que la llave SSH queda al alcance de 4 repos y no de uno solo.
