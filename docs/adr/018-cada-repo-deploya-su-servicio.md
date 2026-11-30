# ADR-018: Cada repo deploya solo su servicio, en dev y en prod, con la imagen fijada por digest

- **Estado**: aceptada (2026-11-30), al mergear este ADR. **Reemplaza la decisión de ADR-005** (solo infra deploya), que se aceptó el 2026-11-29 y nunca se implementó. De ADR-005 sigue valiendo casi todo el análisis; lo que cambia es quién deploya.
- **Implementación**: hecha en el job `deploy` del CD de snippet-service, permission-service, printscript-service y printscript-ui, y **verificada en dev** el 2026-11-30 (ver "Verificación"). Falta el primer deploy a prod y proteger la rama `prod` en dos repos.
- **Resuelve**: la pregunta que la cátedra les hizo a otros grupos: "si se actualiza un solo servicio, ¿se deploya solo ese a la VM y no todos?".
- **Afecta a ADR-006** (promover la misma imagen en vez de reconstruirla), que sigue postergado: un merge a `prod` todavía construye su propia imagen. Cuando se implemente, el último paso de la promoción ya no es "avisarle a infra" sino este mismo `docker service update`, con `:prod@<digest de la imagen promovida>`.

## Contexto

**Un ejemplo.** El 30/11 a las 00:07 UTC (21:07 del 29/11 en Argentina), snippet-service se mergeó a `prod`. Su CD publicó `snippet-service:prod` y terminó: no deployaba en prod. La VM de prod recién corrió esa imagen a las 00:18 UTC, cuando se mergeó infra a `prod` y su `docker stack deploy` le volvió a pedir a ghcr el tag `:prod`. Si ese día no se hubiera tocado infra, prod habría seguido con la versión vieja.

**Cómo estaba:**

| Repo | Merge a `dev` | Merge a `prod` |
|---|---|---|
| snippet-service, permission-service, printscript-service | Publica la imagen y corre `docker service update` de su servicio en la VM de dev | Publica la imagen. **No deploya** |
| printscript-ui | Publica la imagen. **No deploya** | Publica la imagen. **No deploya** |
| snippet-searcher-infra | `docker stack deploy` del stack entero en la VM de dev | Ídem, en la VM de prod |

**Dos palabras que se usan abajo:**
- El **digest** (`sha256:…`) es la huella del contenido de una imagen: si cambia un byte, cambia. Un tag como `:dev` es un nombre que se puede mover de una imagen a otra; el digest no.
- Cuando la imagen se construye con provenance (lo que hace el CD por default), el tag apunta a un **índice**: una lista con la imagen y sus metadatos. El digest es el del índice.

**El problema escondido: el deploy de infra reiniciaba los servicios aunque no cambiaran.** Es lo que ADR-005 sospechaba ("muy probablemente"), y quedó comprobado en un Swarm de prueba:

1. El CD de un servicio deployaba `snippet-service:<sha>`. Swarm guarda la imagen como `snippet-service:<sha>@sha256:D`.
2. El siguiente deploy de infra pide `snippet-service:dev`. Con `--resolve-image always` (el default de la action), el daemon lo resuelve a `snippet-service:dev@sha256:D`: **el mismo digest, pero otro texto**.
3. Swarm decide si recrea una tarea comparando la plantilla de la tarea (imagen, variables, recursos; sin las credenciales del registry) con `reflect.DeepEqual` (`IsTaskDirty` en `moby/swarmkit`, `manager/orchestrator/task.go`). Como el texto de la imagen cambió, **recrea la tarea**: rolling update de un servicio que no cambió.

Pasaba en el primer deploy de infra después de cada deploy de un servicio. No se notaba porque `start-first` y el healthcheck hacen el reemplazo sin cortar el servicio. (Las líneas "Updating service …" del log de infra no lo prueban: la CLI las imprime para todos los servicios, cambien o no.)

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

- Se repitió el último caso con una imagen construida como en el CD (buildx con provenance, así que el tag apunta a un índice). Tampoco reinició.
- Todos los `stack deploy` se corrieron con `--with-registry-auth`, porque la action siempre lo pasa: su input `registry_auth` vale `"false"` por default, y el script solo pregunta si está vacío (`src/main.sh`; se ve en el log del CD de infra). Ese flag no causa reinicios: `IsTaskDirty` ignora las credenciales en las tareas que ya corren.
- En ghcr, el `digest` que devuelve el build del CD es el mismo que resuelven `:dev` y `:<sha>` (comprobado en runs reales de los cuatro repos).

**Otro problema: un deploy fallido quedaba en verde.** Con `failure_action: rollback` en el stack, si la imagen nueva no pasa el healthcheck, Swarm vuelve a la anterior. Pero `docker service update` sale con 0 igual. Lo comprobamos en el Swarm de prueba: exit 0 y `UpdateStatus: rollback_completed`. El job del CD quedaba en verde con la versión vieja corriendo.

## Decisión

**Cada repo de servicio y el de la UI deploya solo su servicio, en la VM del ambiente de su rama:**

- Merge a `dev` → VM de dev. Merge a `prod` → VM de prod.
- El job `deploy` corre `docker service update --image <imagen>:<rama>@<digest> snippet-searcher_<servicio>` por SSH. El `<digest>` es el de la build de ese mismo run (`outputs.digest` de `docker/build-push-action`).
- **Después del update, el job mira qué imagen quedó.** Si no es la nueva (hubo rollback), falla con el estado del update y no escribe el resumen.
- **El job usa `environment: ${{ github.ref_name }}`**, para que los secrets de prod puedan vivir en un environment `prod` que solo acepte la rama `prod`. Dev sigue con los secrets de siempre (`VM_DEV_HOST`, `VM_USER`, `VM_SSH_KEY`, de la organización); prod usa `VM_PROD_HOST`, `VM_PROD_USER` y `VM_PROD_SSH_KEY`. Hoy los de prod están en la organización (ver "Cómo quedó configurado"). Si falta alguno, el job falla diciendo cuál, y no se conecta a la otra VM.
- El job `deploy` corre con `permissions: {}`: no necesita el token de GitHub.
- `concurrency` por rama, igual que ya tenían los servicios. Ahora también la UI.

**Infra no cambia:** sigue haciendo `docker stack deploy` del stack entero cuando se mergea infra (cambió el stack, nginx o una variable). Ese deploy ya no reinicia los servicios que no cambiaron, porque el texto que deja cada servicio es el mismo que arma infra. Y sigue siendo quien crea el stack: `docker service update` necesita que el servicio ya exista, así que en una VM nueva el primer deploy lo hace infra.

**Por qué `:<rama>@<digest>`:**
- **El digest** fija la imagen exacta de este commit. Si mientras tanto alguien mueve el tag, Swarm igual corre esta.
- **El tag de la rama** hace que el texto coincida con el que resuelve `docker stack deploy`. Con eso infra no ve diferencias.
- **El commit** queda en el resumen del job y en el tag `:<sha>` de ghcr, que apunta al mismo digest.

## Por qué

- **Se deploya solo lo que cambió, y se ve en el comando:** `docker service update` de un servicio.
- **Prod se actualiza en el mismo merge**, sin esperar a que alguien toque infra.
- **No hace falta crear ni cuidar un token o una GitHub App, ni cambiar el CD de infra.** El equipo solo tuvo que cargar tres secrets de prod y dar acceso a la UI.
- **Arregla dos problemas que había:** el reinicio de todo que causaba el `:<sha>`, y el deploy fallido que quedaba en verde.

## Por qué no las otras

- **B de ADR-005: los repos le avisan a infra, e infra corre `docker stack deploy`.**
  - Hay que crear y cuidar un token personal (vence y depende de quien lo creó) o una GitHub App (no vence, pero hay que crearla, instalarla y guardar su llave en cada repo).
  - Hay que cambiar el CD de infra (trigger `workflow_dispatch`, `concurrency`) y llevar ese cambio a `prod` antes de que funcione allá.
  - Lo que B tenía a favor sigue siendo cierto y es el costo de esta decisión: la llave SSH de las VMs vive en 5 repos en vez de en 1 (ver "Consecuencias").
- **Seguir deployando `:<sha>`.** Es lo que estaba: el primer deploy de infra después de cada deploy de un servicio lo reinicia (tabla de arriba).
- **Deployar `:<rama>` sin digest** (`docker service update --image snippet-service:dev`). El daemon lo resuelve al mismo texto, así que tampoco reinicia nada. Pero si otro push movió el tag en el medio, deploya esa otra imagen. Con el digest se deploya exactamente la que construyó este run.
- **Cambiar infra a `resolve_image: changed`.** Con eso infra deja la imagen que tenga cada servicio mientras el stack no cambie el texto. Pero un deploy de infra deja de bajar imágenes nuevas, como la de asset-service (`:latest` de la cátedra). Y si el CD de un servicio falló, infra ya no lo arregla.
- **Secrets de prod en la organización o en el repo, sin environment.** Es lo que quedó hoy, y funciona. Pero cualquier workflow de cualquier rama de esos repos puede leer la llave de prod; un environment con regla de rama la limita a la rama `prod`. Por eso el job ya usa `environment:`: pasar a esa protección es mover los secrets, sin tocar el workflow. Mientras la llave de prod sea la misma que la de dev, no cambia nada.
- **Un environment con secrets también para dev.** No agrega protección: la llave de dev ya está en secrets de la organización. Dev queda como estaba. (El job igual dice `environment: dev`, porque el nombre sale de la rama; el primer run crea ese environment vacío, y no cambia nada.)

## Consecuencias

**Costos aceptados**

- **La llave SSH de las VMs está al alcance de los 4 repos**, no solo de infra. Es la misma en dev y en prod, y los secrets de prod están en la organización, así que hoy cualquier workflow de esos repos puede entrar a las dos VMs. Separar la llave de prod y pasarla a un environment lo limitaría a la rama `prod` (ver "Pendiente").
- **Dos formas de deployar:** cada repo su servicio, e infra el stack. No se pisan mientras el digest deployado siga siendo el que tiene el tag: los dos dejan el mismo texto, `:<rama>@<digest>`.
- **Si un deploy falla y hace rollback**, el job queda en rojo, pero el tag `:<rama>` ya apunta a la imagen nueva. El próximo deploy de infra la vuelve a intentar.
- **Si faltan los secrets de un ambiente**, la imagen igual se publica (el job `publish` no ve los secrets del environment) y `deploy` falla. Es lo que pasaba antes en prod, ahora en rojo.
- **Los tests no frenan un deploy a prod en todos los repos.** snippet-service y permission-service exigen el check `check` para mergear a `dev` y a `prod`; printscript-service y printscript-ui no exigen ninguno (verificado el 2026-11-30). Con este cambio, un merge a `prod` de esos dos llega a la VM aunque el CI esté en rojo.
- **Lo que corre en prod no es la imagen que se probó en dev**: es otra build del mismo código (ADR-006, postergado). Ahora llega a prod sola, en el mismo merge.
- **Orden de merge.** Primero los PRs de los servicios y de la UI, y este de infra al final. Cada merge de servicio redeploya ese servicio con `:dev@<digest>`. Si infra se mergea antes, su deploy reinicia una vez los servicios que todavía tienen el `:<sha>` viejo.
- **Releases a prod.** Un merge de un servicio a `prod` ya corre en la VM de prod, aunque infra todavía no se haya mergeado a `prod`. Si un cambio de servicio necesita algo nuevo del stack (una variable, una ruta de nginx), primero va infra a `prod`. Hoy `docker-stack.yml` y `nginx/` son iguales en `dev` y en `prod`.
- **El deploy no manda credenciales de ghcr** (`docker service update` sin `--with-registry-auth`). No hacen falta: los paquetes de los 3 servicios y de la UI son públicos (verificado el 2026-11-30 con la API de GitHub). Si alguno pasa a privado, la VM necesita un `docker login ghcr.io` con un token de solo lectura.
- **El host key de la VM no se verifica** (`StrictHostKeyChecking=no`). Hay una propuesta aparte que pide un secret más por VM.

**Cómo quedó configurado** (2026-11-30)

- **Secrets de dev:** `VM_DEV_HOST`, `VM_USER` y `VM_SSH_KEY`, de la organización, ahora también con acceso para printscript-ui.
- **Secrets de prod:** `VM_PROD_HOST`, `VM_PROD_USER` y `VM_PROD_SSH_KEY` se cargaron **en la organización**, con acceso a los 4 repos, y no en un environment `prod`. El deploy a prod funciona igual: el job dice `environment: prod`, el primer run crea ese environment vacío y los secrets de la organización se siguen viendo desde ahí. Lo que no hay es la restricción de rama: cualquier workflow de esos 4 repos puede leerlos.
- **Hoy eso no expone nada nuevo**, porque la llave de prod es la misma que la de dev (lo confirmó el equipo), y la de dev ya la podía leer cualquier rama de los repos de servicios.

**Pendiente**

1. **Proteger la rama `prod` en printscript-service y printscript-ui.** El deploy a prod corre en cada push a `prod`, así que quien pueda pushear directo a `prod` deploya. Hoy:
   - snippet-service y permission-service exigen PR con 1 aprobación y el check `check` para mergear a `prod`.
   - printscript-service solo prohíbe borrar la rama y el force-push: se puede pushear directo.
   - printscript-ui no tiene ninguna regla.

   Hay que exigir PR y el check de CI en `prod` de esos dos (en *Settings → Rules → Rulesets*), con la *Bypass list* vacía para que tampoco los admins se lo salteen.
2. **Opcional: separar la llave de prod**, si se quiere que solo la rama `prod` pueda entrar a la VM de prod:
   1. Generar una llave nueva, agregar su parte pública en `~/.ssh/authorized_keys` de la VM de prod y sacar de ahí la de dev.
   2. Crear a mano el environment `prod` en cada repo, con *Deployment branches* = solo `prod` (si lo creó un run, agregarle esa regla).
   3. Cargar ahí `VM_PROD_HOST`, `VM_PROD_USER` y `VM_PROD_SSH_KEY` con la llave nueva, y **borrar** los de la organización. Actualizar también `VM_SSH_KEY` del environment `prod` de infra.
3. Recomendado también en `dev`: exigir el check de CI en printscript-service y printscript-ui.

**Verificación**

- **En dev, hecha el 2026-11-30.**
  - Se mergearon los tres servicios y la UI. En cada deploy, el job comprobó que el servicio quedó con `:dev@sha256:…` (si no, falla), y Swarm dio cada servicio por convergido.
  - Después se mergeó infra, y su `docker stack deploy` corrió a las 05:12:46 UTC. En la VM de dev, los contenedores que siguen corriendo son los que crearon los deploys de los servicios, a las 05:05:16 UTC:
    ```
    for s in snippet-service permission-service printscript-service; do echo "$s: $(docker inspect --format '{{.CreatedAt}}' $(docker service ps -q --filter desired-state=running snippet-searcher_$s))"; done
    snippet-service: 2026-11-30 05:05:16 UTC
    permission-service: 2026-11-30 05:05:16 UTC
    printscript-service: 2026-11-30 05:05:16 UTC
    ```
    O sea, el deploy de infra no reinició ninguno.
  - La página de dev sirve el bundle que sale del Dockerfile nuevo de la UI.
- **En prod, pendiente:** el primer merge a `prod` de cada repo muestra si la VM de prod acepta `VM_PROD_USER` y `VM_PROD_SSH_KEY`, y si el deploy queda en verde.

## Para la defensa

- **"Si cambio solo snippet-service y lo mergeo a prod, ¿qué pasa?"**
  1. El CD de snippet-service construye la imagen y la publica en ghcr como `:prod` y `:<sha>`.
  2. Entra por SSH a la VM de prod y corre `docker service update --image snippet-service:prod@sha256:<digest> snippet-searcher_snippet-service`.
  3. Swarm levanta el contenedor nuevo, espera al healthcheck y baja el viejo. permission-service, printscript-service, la UI, las bases y nginx no se tocan.
  4. El job confirma que quedó la imagen nueva. Se puede mostrar con `docker service ps`: solo snippet-service tiene una tarea nueva.
- **"¿Y cuando se deploya infra, no reinicia todo?"** No. Infra corre `docker stack deploy`, y Swarm reinicia un servicio solo si cambió su definición. Cada servicio quedó con `:prod@sha256:<digest>`, que es justo lo que infra resuelve para `:prod`, así que no ve cambios. Antes, con `:<sha>`, sí los reiniciaba. Lo probamos en un Swarm de prueba (tabla de arriba) y en la VM de dev: los servicios se deployaron a las 05:05 UTC, infra corrió a las 05:12, y los contenedores que corren siguen siendo los de las 05:05.
- **"¿Cómo se enteran si el deploy hizo rollback?"** `docker service update` no lo avisa: sale con 0. Por eso el job pregunta después qué imagen quedó, y si no es la nueva falla en rojo.
- **"¿Quién puede deployar a prod?"** El deploy automático corre solo en la rama `prod`, y a `prod` se llega por un PR aprobado con el CI en verde en los repos donde la rama está protegida (hoy snippet-service y permission-service). La llave, en cambio, hoy la puede leer cualquier workflow de los 4 repos: es la misma que la de dev. Separarla está en "Pendiente".
- **"¿Por qué el digest y no el sha?"** El digest identifica la imagen exacta. El sha está en el tag `:<sha>` de ghcr, que apunta al mismo digest, y en el resumen del job.
- **"¿Por qué no deploya todo infra, que es lo que decía ADR-005?"** Porque había que crear y cuidar un token o una App en cada repo, y cambiar el CD de infra en los dos ambientes. Así el deploy por servicio anda en los dos ambientes sin nada de eso. El costo es que la llave de la VM está en varios repos y no en uno solo. Hoy, además, la de prod es la misma que la de dev; separarla está en "Pendiente".
- **"¿Lo que corre en prod es lo que probaron en dev?"** Todavía no: es otra build del mismo código. Es ADR-006, postergado.
