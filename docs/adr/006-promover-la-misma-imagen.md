# ADR-006: De dev a prod se promueve la misma imagen, no se reconstruye

- **Estado**: aceptada (2026-11-29)
- **Implementación**: postergada. Un merge a `prod` reconstruye la imagen en vez de promover la que ya se probó en dev.
- **Resuelve**: la parte "promoción de dev a prod" de E2 en `auditoria/01-faltantes.md` (N05 b y c).
- **Depende de**: ADR-005, que establece que solo infra deploya y que el `TAG` del stack es el nombre de la rama. **ADR-018 reemplazó esa parte de ADR-005**: cada repo deploya su servicio. Donde abajo dice "le avisa a infra", con ADR-018 el último paso es `docker service update --image <imagen>:prod@<digest de la imagen promovida>` desde el CD del propio repo.
- **Sigue**: ADR-007, cómo la imagen de la UI sirve para los dos ambientes.

## Contexto

- **Hoy cada rama construye su propia imagen.** El CD de los servicios y de la UI, en push a `dev` o `prod`, construye y publica `:<rama>` y `:<sha>` (`*/.github/workflows/cd.yml`). Lo que llega a prod es una imagen nueva, que nunca corrió en dev.
- **Qué dice la cátedra:**
  - `theory/06-automatizacion-y-entrega.pdf`, diapositiva 9: *"Build once, deploy many"*. La imagen se construye una sola vez y esa misma se promueve. Entre ambientes solo cambia la configuración que se le inyecta, y el hash es el mismo.
  - Misma clase, diapositiva 22 (Build, release, run): un release es inmutable, y volver atrás es correr el release anterior, no recompilar.
  - Misma clase, diapositiva 24 (Config): si la misma imagen no puede correr en dev y en prod cambiando solo variables de ambiente, algo quedó adentro.
  - `theory/05-scm-vcs.pdf`, diapositiva 73: "un branch por ambiente", contra "un artefacto, muchas configuraciones". Cita a Fowler: *"The classic example of an Anti Pattern"*.
  - La tarea de `theory/05-ssh-docker-swarm.pdf` pide igual una branching strategy con `dev` y `prod`.
- **Cómo se reconcilian las dos cosas:** las ramas se mantienen, pero no construyen nada propio. `prod` pasa a indicar qué versión está en prod. El artefacto es uno solo.

## Opciones

| | 1. Promover la misma imagen | 2. Reconstruir en cada rama (lo de hoy) |
|---|---|---|
| Qué es | Al mergear `dev` → `prod` no se construye: el tag `:prod` pasa a apuntar a la imagen del commit que se probó en dev | Cada push a `prod` construye una imagen nueva con el mismo código |
| ¿Lo que corre en prod se probó? | Sí: es la misma imagen, con el mismo digest | No: es otra imagen. Casi siempre igual, pero no la misma |
| Volver atrás | Mover `:prod` a la imagen anterior y redeployar. Segundos, sin compilar | Revertir el commit y esperar otra build |
| Reglas que impone | A `prod` solo llegan merges desde `dev`. La imagen no puede traer adentro nada propio de un ambiente | Ninguna. Se puede arreglar prod directo |

## Decisión

**Opción 1.**

- **Tags de cada imagen** (servicios y UI):
  - `:<sha>` es fijo: una imagen por commit construido en `dev`, que nunca se pisa.
  - `:dev` y `:prod` se mueven: apuntan a la imagen que corre en cada ambiente.
- **Push a `dev`** (CD del servicio o de la UI):
  1. Construye la imagen una sola vez.
  2. La publica como `:<sha>` y `:dev`.
  3. Le avisa a infra sobre la rama `dev` (ADR-005).
- **Merge a `prod`**:
  1. **No construye.** Busca la imagen del commit de `dev` que se mergeó.
  2. Le agrega el tag `:prod` con `docker buildx imagetools create -t <imagen>:prod <imagen>:<sha-de-dev>`. Esto copia el tag dentro del registry, sin bajar la imagen ni compilar.
  3. Le avisa a infra sobre la rama `prod`.
- **Qué commit se promueve:**
  - Un merge a `prod` crea un commit nuevo, con otro sha. El que se probó es el segundo padre del merge (`git rev-parse HEAD^2`).
  - Si `prod` avanzó por fast-forward, es el mismo `HEAD`.
  - Si no existe la imagen `:<sha>` de ese commit (por ejemplo, porque el CD de dev falló), la promoción falla y no se deploya nada.
- **Reglas en GitHub** (rama `prod` de los 4 repos de código):
  - Solo se actualiza por PR desde `dev`, y con *merge commit*. Squash y rebase crean commits nuevos que no tienen imagen.
  - Un arreglo urgente pasa primero por `dev`.
- **Volver atrás:**
  - Un workflow manual en cada repo, con el sha como input, mueve `:prod` a esa imagen y le avisa a infra.
  - El sha anterior se ve en la lista de imágenes de ghcr o en el historial de deploys de infra.
- **La imagen que se promueve tiene que haber pasado los tests.**
  - El CD de `dev` corre `check` antes de construir (ADR-005, tomado de Age-Of-PrintScript). Si falla, no publica: no existe un `:<sha>` que se pueda promover. Hoy no lo hace (N01).
  - Además, `dev` exige CI en verde para mergear (branch protection).
- **Qué cambia entre ambientes:** solo lo que entra desde afuera, que son las variables del stack cargadas desde los environments de GitHub de infra.
  - Los servicios ya cumplen.
  - La UI no: mete la configuración de Auth0 en la imagen al construirla. Se resuelve en ADR-007.

## Por qué

- **Lo que corre en prod es exactamente lo que se probó en dev**, con el mismo digest. Es el *"Build once, deploy many"* de la clase de entrega.
- **Volver atrás no depende de compilar:** se mueve un tag y se redeploya. Coincide con "volver atrás es correr el release anterior".
- **Se cumple la tarea sin caer en el anti-patrón.** Las ramas `dev` y `prod` siguen existiendo, pero no hay un artefacto por rama.
- **Promover es barato y rápido:** copiar un tag en el registry tarda segundos.

## Por qué no las otras

- **2. Reconstruir en cada rama.**
  - En prod correría una imagen que nunca se probó. Una dependencia que se resuelve distinto, una imagen base que se actualizó o una build que no es reproducible pueden hacer que no sea igual.
  - Volver atrás exige otra build.
  - Es el "branch por ambiente" que la clase muestra como contraejemplo.
- **Copiar lo que tenga `:dev` en ese momento a `:prod`, en vez de buscar el commit mergeado.** Es más simple, pero si alguien mergeó otra cosa a `dev` después de abrir el PR, a prod llegaría código que no estaba en ese merge.
- **Deployar prod por sha exacto, anotado en un archivo de infra (GitOps).** Es más trazable, pero cada promoción sería un commit en otro repo. Ya se descartó en ADR-005.
- **Versiones semánticas (`v1.2.0`) para cada release de un servicio.** La clase de 12-factor pide que un release sea inmutable y tenga número propio, y el sha ya lo es. SemVer sigue usándose donde importa: en la librería `printscript` y en los contratos entre servicios (ADR-002).

## Consecuencias

**Costos aceptados**

- **No se puede arreglar prod directo:** todo pasa por `dev`. Es la idea, pero en una urgencia tarda un poco más.
- **El CD de cada repo tiene dos caminos**: construir en `dev` y promover en `prod`. Hay un poco más de lógica: encontrar el commit mergeado y mover el tag.
- **Las imágenes `:<sha>` se acumulan en ghcr.** Si molesta, se limpian las viejas cada tanto.

**Qué cambia en el código** (el paso a paso está en `02-arquitectura-objetivo.md`)

- **snippet-service, permission-service, printscript-service y printscript-ui**, en `.github/workflows/cd.yml`:
  - En `dev`: `check`, después build y push de `:<sha>` y `:dev`, y aviso a infra (ADR-005).
  - En `prod`: `imagetools create` de `:prod` a partir del sha mergeado, y aviso a infra. **Sin build.**
  - Un workflow manual de rollback, con el sha como input.
  - Opcional: la etiqueta OCI `org.opencontainers.image.revision` con el sha, para que `docker inspect` muestre de qué commit salió la imagen.
- **GitHub**:
  - Protección de `prod`: solo PR desde `dev` y solo merge commit.
  - Protección de `dev`: CI requerido.
- **snippet-searcher-infra**: nada nuevo. El stack ya usa `:${TAG}`, y `TAG` es la rama. Infra no construye imágenes: lo suyo (stack y nginx) se promueve mergeando `dev` → `prod`.
- **printscript-ui**: que la imagen no traiga adentro valores propios de un ambiente (ADR-007).

## Para la defensa

- **"¿Lo que corre en prod es lo mismo que probaron en dev?"** Sí, la misma imagen, con el mismo digest. Se ve comparando `docker buildx imagetools inspect <imagen>:prod` con el `:<sha>` que corrió en dev.
- **"¿Cómo vuelven atrás?"** Movemos `:prod` a la imagen del commit anterior y le pedimos a infra que redeploye. No se recompila nada.
- **"Si la imagen es la misma, ¿qué cambia entre dev y prod?"** Solo la configuración que entra por el ambiente: dominio, contraseñas de las bases y licencias, cargadas desde los environments de GitHub de infra.
- **"¿Tener una rama por ambiente no es un anti-patrón?"** Lo es cuando cada rama construye su propio artefacto. Acá las ramas no construyen nada propio: `prod` solo marca qué versión está en prod, y el artefacto es uno.
