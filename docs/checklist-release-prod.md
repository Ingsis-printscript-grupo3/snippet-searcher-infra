# Checklist del release a prod

Para Trini, que hace el release. Revisado el 2026-11-29 solo con `gh`, `git` y `curl`: no se mergeó, no se corrió ni se cambió nada.

**En una línea:** el código está listo y sin conflictos. Lo que bloquea es la **VM de prod**: hoy no responde. Los releases de los tres servicios (paso 3) se pueden hacer **ya**, en paralelo con la VM. Infra #2 va al final, cuando la VM esté lista. La UI va después, en otro release.

**"Quien tenga la VM"** = quien tenga acceso a Azure y SSH a la VM de prod. Trini ya hizo este mismo procedimiento en dev (nginx, HTTPS y la sección "Levantar una VM nueva" del README son suyos).

---

## 1. Lo que ya está

- **infra #2 (`dev` → `prod`) está abierta y se puede mergear**: GitHub la marca `MERGEABLE` / `CLEAN`. Trae 30 commits:
  - nginx como única puerta de entrada (80 y 443), con HTTPS de Let's Encrypt. El 80 solo redirige al 443.
  - Redis para la cola de trabajos.
  - New Relic en los 4 servicios Java.
  - Variables de Auth0 en snippet-service y permission-service.
  - Restart `any` y rolling update con rollback.
  - El CD que deploya el stack entero por SSH.
  - Los ADR y los diagramas.
- **Todas las variables que exige el stack tienen de dónde salir.** El `docker-stack.yml` tiene 12 variables con `${VAR:?...}`, y si falta una el deploy se corta:

  | Variable | De dónde sale en prod |
  |---|---|
  | `SNIPPET_DB_USER`, `SNIPPET_DB_PASSWORD`, `PERMISSION_DB_USER`, `PERMISSION_DB_PASSWORD` | Secrets del environment `prod` de infra ✅ |
  | `AUTH0_M2M_CLIENT_ID`, `AUTH0_M2M_CLIENT_SECRET` | Secrets del environment `prod` ✅ |
  | `DOMAIN` | Fijo en `cd.yml` desde el 2026-11-30: `grupo3-snippet-<rama>.duckdns.org`. Antes salía de `VM_HOST` |
  | `NEW_RELIC_LICENSE_KEY` | **Secret de la organización**, no del environment. infra lo ve ✅ (en dev sale del mismo lado) |
  | `AUTH0_DOMAIN`, `AUTH0_AUDIENCE` | Fijos en `cd.yml`, los mismos que en dev. Prod usa el tenant de dev ✅ |
  | `INFRA_DIR` | Fijo en `cd.yml`: `/home/azureuser/snippet-searcher-infra` |
  | `TAG` | El nombre de la rama: `prod` |

  Para entrar a la VM, el CD usa además `VM_HOST`, `VM_USER` y `VM_SSH_KEY`. Los tres están en el environment `prod`.
- **Ningún repo tiene conflictos de `dev` a `prod`.** Lo probé con `git merge-tree` en snippet-service, permission-service, printscript-service e infra. Los commits que `prod` tiene y `dev` no son solo los merges de los releases viejos.
- **Las imágenes de ghcr son públicas**, así que la VM de prod las baja sin `docker login`.
- **Las PRs de Auth0 ya están en `dev`**: snippet-service #21 y printscript-ui #6 se mergearon hoy. En dev, `/snippets` sin token devuelve 401, como corresponde.

## 2. Cómo está prod hoy

| Repo | Último release a `prod` | Cuánto va atrás de `dev` | Qué hace su CD al pushear a `prod` |
|---|---|---|---|
| snippet-service | 2026-10-26 | 57 commits | Construye y publica `:prod`. **No deploya** |
| permission-service | 2026-10-25 | 14 commits | Ídem |
| printscript-service | 2026-10-13 | 24 commits | Ídem |
| printscript-ui | Nunca: **no tiene rama `prod`** (la principal es `master`) | — | Publicaría `:prod`, pero sin la rama nunca corre |
| snippet-searcher-infra | En `prod` solo hay `docker-stack.yml` y el README | 30 commits (infra #2) | Hoy no hay CD en `prod`. Con #2, cada push a `prod` hace `docker stack deploy` en la VM |

Ejemplo concreto: el `:prod` de snippet-service es de octubre. No tiene Auth0, no usa Redis y todavía confía en el header `X-User-Id`.

**La VM de prod no responde.** `grupo3-snippet-prod.duckdns.org` resuelve a una IP, pero esa IP no contesta en ningún puerto: ni 22 (SSH), ni 80, ni 443, ni los viejos 8080 y 8081. La VM de dev sí contesta en el 22 y en el 443. Puede ser una de tres cosas:
- la VM está apagada,
- el NSG de Azure tiene los puertos cerrados,
- DuckDNS apunta a una IP vieja.

## 3. Lo que falta, en orden

> **Importante:** mergear infra #2 **deploya en el acto**, porque el CD corre en cada push a `prod` y no tiene botón manual. Por eso todo lo de la VM y las imágenes va **antes** del merge.

### Paso 1. Que la VM de prod responda
**Quién:** quien tenga la VM.
- Prenderla. Abrir 22, 80 y 443 en el NSG. Si la IP cambió, actualizar DuckDNS.
- Confirmar el valor de tres secrets del environment `prod` de infra. Desde GitHub no se puede ver el valor, solo el nombre:
  - `VM_HOST` puede ser la IP o el dominio: desde el 2026-11-30 solo se usa para entrar por SSH. (Antes el CD lo usaba también como `DOMAIN`; en dev era la IP, y nginx volvía atrás en cada deploy de infra sin que se notara.)
  - `VM_USER` tiene que ser `azureuser`, porque `INFRA_DIR` apunta a `/home/azureuser/...`.
  - `VM_SSH_KEY` tiene que estar autorizada en esa VM.

**Cómo se verifica:** desde cualquier máquina, `ssh azureuser@grupo3-snippet-prod.duckdns.org` entra.

### Paso 2. Preparar la VM, antes de cualquier merge
**Quién:** quien tenga la VM. Sigue la sección "Levantar una VM nueva" del README de infra (rama `dev`).
1. Docker instalado y `docker swarm init` hecho.
2. Clonar infra en `/home/azureuser/snippet-searcher-infra`, con la rama **`dev`**. Ahí está el template de nginx. En `prod` todavía no existe.
   - El proxy monta el template **desde ese clon**, no desde lo que trae el CD. Sin el clon, el proxy no arranca.
3. Sacar el certificado **antes** del primer deploy, porque nginx no arranca sin él. Con el 80 libre:
   `sudo certbot certonly --standalone -d grupo3-snippet-prod.duckdns.org ...`
4. Revisar si quedó un stack viejo de octubre (`docker stack ls`) y qué volúmenes hay (`docker volume ls`).
   - Postgres crea el usuario y la contraseña **una sola vez**, la primera vez que arranca sobre un volumen vacío.
   - Los secrets de las bases en `prod` se cargaron el 2026-11-28. Si los volúmenes son de antes y se crearon con otras credenciales, los servicios no van a conectar.
   - Hay dos salidas: usar las mismas credenciales de antes, o borrar los volúmenes de prod. Lo segundo pierde los datos de prod, que deberían ser de prueba: **decidilo con el grupo**.

**Cómo se verifica:** `ls /etc/letsencrypt/live/grupo3-snippet-prod.duckdns.org/` muestra `fullchain.pem` y `privkey.pem`, y `ls /home/azureuser/snippet-searcher-infra/nginx/templates/` muestra el template.

### Paso 3. Releases de los tres servicios (`dev` → `prod`)
**Quién:** Trini.
- Abrir y mergear una PR `dev` → `prod` en snippet-service, permission-service y printscript-service. Hoy no hay ninguna abierta.
  - permission-service pide 1 aprobación y el check `check` en verde.
  - snippet-service pide PR y checks.
  - Mergear con **"Create a merge commit"**, no squash ni rebase. Con squash, `prod` queda con un commit que `dev` no tiene, y en el próximo release aparecen conflictos.
- Esto es seguro de hacer primero y **no depende de la VM**: en `prod`, el CD de los servicios **solo publica** la imagen, no toca la VM (así era en este release; desde ADR-018, un merge a `prod` deploya ese servicio). Se puede hacer hoy, mientras se arreglan los pasos 1 y 2.

**Cómo se verifica:** en cada repo, el CD de `prod` termina en verde y el tag `:prod` de ghcr cambia de fecha. Por ejemplo, para snippet-service:
```
gh api "orgs/Ingsis-printscript-grupo3/packages/container/snippet-service/versions?per_page=100" --jq '.[] | select(.metadata.container.tags|index("prod")) | .metadata.container.tags, .updated_at'
```
Tiene que mostrar la fecha de hoy y el sha del merge, no `2026-10-26`.

### Paso 4. Mergear infra #2
**Quién:** Trini, con el OK de Feli (la PR es de Feli).
- Va **después** del paso 3. Si se mergea antes, el CD deploya las imágenes de octubre contra el stack nuevo. Ejemplo: el snippet-service viejo no valida tokens de Auth0 (le cree a cualquiera que mande `X-User-Id`) y no tiene los jobs por Redis. Prod quedaría "andando", pero con el código de octubre.
- Mergear con merge commit, por lo mismo que en el paso 3.

**Cómo se verifica.** El CD en verde **no alcanza**: puede terminar bien aunque un servicio no levante. Hay que mirar:
```
curl -i http://grupo3-snippet-prod.duckdns.org/health      # 301 a https
curl https://grupo3-snippet-prod.duckdns.org/health        # "proxy ok", sin warning de certificado
curl -i https://grupo3-snippet-prod.duckdns.org/snippets   # 401: snippet-service vivo y pidiendo token
curl -i https://grupo3-snippet-prod.duckdns.org/users      # 401: permission-service vivo y pidiendo token
```
Los dos 401 son lo mismo que devuelve dev hoy. Un 502 o 504 en cambio quiere decir que nginx anda pero el servicio de atrás no levantó.

printscript-service, Redis, las bases y asset-service no tienen ruta pública: a esos solo se los ve en la VM o en New Relic. En la VM, `docker stack services snippet-searcher` tiene que mostrar todo en `1/1`. Los servicios Java tardan hasta unos 2 minutos en arrancar.

En New Relic tienen que aparecer `snippet-service-prod`, `permission-service-prod`, `printscript-service-prod` y `asset-service-prod`.

### Paso 5. Después del merge, en la VM
**Quién:** quien tenga la VM.
1. Pasar el clon a la rama `prod` (`git checkout prod && git pull`), para que el template de nginx siga a `prod` y no a `dev`.
2. Instalar el hook que recarga nginx cuando se renueva el certificado (`scripts/reload-proxy.sh`, ver el README).
3. Pasar la renovación de certbot de `standalone` a `webroot`, para no tener que bajar nginx cada 90 días.

**Cómo se verifica:** `sudo certbot renew --dry-run` termina bien con el stack corriendo.

### Paso 6. La UI en prod (release aparte, no bloquea los pasos 1 a 5)
**Quién:** a repartir. Lo de Auth0 lo hace quien tenga acceso al panel.

Hoy la UI no puede ir a prod. Faltan cuatro cosas:
1. **Servicio `ui` en `docker-stack.yml`** y `location /` en `nginx/templates/default.conf.template`. El template lo dice: *"La UI (location /) se agrega cuando este la imagen del fork."* Va a infra `dev` y después en un nuevo release de infra.
2. **Rama `prod` en printscript-ui.** No existe: su CD escucha `dev` y `prod`, así que nunca publicó `:prod`.
3. **Auth0, en la app SPA del tenant de dev** (prod usa ese tenant; el tenant propio de prod quedó postergado, ver ADR-007). La UI usa `window.location.origin` para volver del login y del logout, así que hay que agregar `https://grupo3-snippet-prod.duckdns.org` en:
   - Allowed Callback URLs
   - Allowed Logout URLs
   - Allowed Web Origins

   Sin eso, Auth0 rechaza el login en prod con "Callback URL mismatch". No hace falta cargarlo para los pasos 1 a 5: el backend no lo usa.
Y dos trampas de orden, como las de los pasos 3 y 4:
- **El `:prod` de la UI tiene que existir antes** del release de infra que agrega el servicio `ui`. Primero se crea la rama `prod` en printscript-ui y se espera a que su CD publique la imagen; después va infra.
- **El template de nginx no viaja con el deploy**: se monta desde el clon de la VM. Después del release de infra que agrega `location /`, en la VM hay que correr `git pull` en el clon y después `docker service update --force snippet-searcher_proxy`. Si no, nginx sigue con el template viejo y `/` no muestra la UI.

Además:

4. **Saber que la imagen de la UI trae la config de Auth0 metida al compilar** (build-args en `cd.yml`). Mientras prod use el mismo tenant que dev, funciona. Si algún día se arma el tenant de prod, la UI tiene que pasar a leer `config.js` al arrancar (ADR-007).

**Cómo se verifica:** `https://grupo3-snippet-prod.duckdns.org/` abre la UI, el login de Auth0 vuelve a la app y se listan snippets.

## 4. Riesgos

- **El `:?` del stack corta el deploy entero.** Si una variable llega vacía (por ejemplo, un secret mal escrito o borrado), `docker stack deploy` falla con `falta <VAR>` y **no se actualiza ningún servicio**. Si el CD de infra falla, el log dice cuál falta.
- **Promover imágenes viejas.** Si infra #2 entra antes del paso 3, prod corre el código de octubre con la infra de noviembre. Se arregla haciendo el paso 3 y volviendo a correr el CD de infra (ver el siguiente punto).
- **Con ADR-018, los releases de servicios se deployan solos en prod**, en el mismo merge, si el repo ve `VM_PROD_HOST`, `VM_PROD_USER` y `VM_PROD_SSH_KEY` (hoy son secrets de la organización; ver ADR-018). Si falta alguno, el job `deploy` falla diciendo cuál: hay que cargarlo y re-correr ese job, o re-correr el último CD de infra en `prod` ("Re-run all jobs" o `gh run rerun <id>`), que vuelve a pedirle a ghcr el `:prod`. Si el release necesita algo nuevo del stack (una variable, una ruta de nginx), infra va primero a `prod`.
- **Imágenes reconstruidas, no promovidas.** El merge a `prod` vuelve a construir la imagen en vez de reusar la probada en dev (ADR-006, postergado). Es el mismo código, pero no son exactamente los mismos bytes.
- **Volúmenes viejos con otras credenciales** (paso 2.4): Postgres no cambia la contraseña de un volumen existente.
- **Memoria de la VM.** Los límites suman unos 4 GB: 3 servicios × 768M + asset-service 512M + 2 Postgres, Redis y Azurite a 256M cada uno + nginx 128M. Durante un rolling update `start-first` hay dos copias de un servicio a la vez (+768M). Si la VM de prod es más chica que la de dev, algo va a quedar reiniciándose.
- **Prod usa el tenant de dev.** El buscador de "compartir" en prod muestra los usuarios de prueba de dev. Es una decisión postergada, no un error, pero puede salir en la defensa.
- **Secret M2M.** Según ADR-008, el secret M2M circuló por el chat del grupo. Como prod usa el tenant de dev, si los secrets `AUTH0_M2M_*` de prod son de la misma app M2M que dev (desde GitHub no se ve el valor), el riesgo es el mismo en los dos ambientes.

## 5. Resumen para el grupo

1. ⛔ La VM de prod no responde (ni SSH ni web). Hay que prenderla o abrir el NSG.
2. En la VM, antes de mergear nada: Swarm, clon de infra en `dev` y certificado de Let's Encrypt. Revisar los volúmenes viejos.
3. Trini, ya mismo y sin esperar a la VM: PRs `dev` → `prod` en los tres servicios, con merge commit. Verificar que el `:prod` de ghcr tenga la fecha de hoy.
4. Recién ahí mergear infra #2, que deploya sola. Verificar con `curl .../health`, `curl .../snippets` → 401, y `docker stack services` en 1/1.
5. La UI va aparte: falta el servicio `ui` y `location /` en infra, la rama `prod` en printscript-ui y la URL de prod en la SPA de Auth0.
