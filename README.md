# snippet-searcher-infra

Infraestructura de Snippet Searcher: cómo se despliega el sistema entero en las VMs de dev y prod con
Docker Swarm. El código de cada servicio vive en su propio repo; acá solo está lo que los junta.

## Servicios

| Servicio | Repo | Imagen |
| --- | --- | --- |
| snippet-service | `snippet-service` | `ghcr.io/ingsis-printscript-grupo3/snippet-service` |
| permission-service | `permission-service` | `ghcr.io/ingsis-printscript-grupo3/permission-service` |
| printscript-service | `printscript-service` | `ghcr.io/ingsis-printscript-grupo3/printscript-service` |
| asset-service (bucket) | de la cátedra | `ghcr.io/austral-ingsis/snippet-asset-service` |

`snippet-service` y `permission-service` tienen cada uno su Postgres. El asset-service guarda en Azurite.
`snippet-service` y `printscript-service` comparten un Redis: es la cola de trabajos (Redis Streams).

Cada servicio publica su imagen en cada merge a `dev` o `prod` con dos tags: el nombre de la rama y el
sha del commit.

## El stack

El stack está separado en archivos, en `stack/` (ADR-019):

| Archivo | Qué tiene |
| --- | --- |
| `base.yml` | Lo que es de todos: la red `backend` y el secret con la config de New Relic. Va siempre primero |
| `proxy.yml` | nginx, la única puerta de entrada |
| `ui.yml` | la UI |
| `redis.yml` | la cola de trabajos, compartida por snippet-service y printscript-service |
| `snippet-service.yml` | snippet-service, su Postgres, su volumen y su contraseña |
| `permission-service.yml` | permission-service, su Postgres, su volumen, su contraseña y el secret M2M |
| `printscript-service.yml` | printscript-service |
| `asset-service.yml` | el asset-service de la cátedra y Azurite, con versión y digest fijos |

El CD los combina en un solo `docker stack deploy`, con un `-c` por archivo. El CI revisa que cada
archivo de `stack/` esté en esa lista y que el stack combinado resuelva.

Los nombres de los servicios no cambian (`snippet-searcher_<servicio>`), así que el CD de cada repo
sigue actualizando solo su servicio con `docker service update` (ADR-018).

### Secretos

Las contraseñas de las bases, el secret M2M de Auth0 y la license key de New Relic **no van en el
environment de ningún contenedor**: son Docker secrets (ADR-008). `docker service inspect` muestra
solo su nombre, y dentro del contenedor son un archivo en memoria.

1. El CD toma los valores de los secrets del environment de GitHub y `scripts/escribir-secrets.sh`
   los escribe en `secrets/` (ignorada por git), junto con un hash corto de cada uno.
2. Cada archivo de `stack/` declara los secrets que usa, con `file:` y el hash en el nombre:
   `docker stack deploy` los lee en el runner y los crea en el Swarm de la VM.
3. Los servicios Spring los leen de `/run/secrets` con `configtree`; Postgres, con
   `POSTGRES_PASSWORD_FILE`; el agente de New Relic, de su `newrelic.yml`, que el secret reemplaza.

**Cambiar un secreto** es cambiar el valor en GitHub y volver a correr el CD de infra: cambia el hash,
se crea un secret nuevo y Swarm reinicia solo a los servicios que lo usan. El viejo queda en el Swarm
sin uso; se borra con `docker secret rm <nombre>`. Ojo con las bases: Postgres usa la contraseña
solo al crear el volumen, así que para cambiarla además hay que hacer `ALTER USER` en la base.

El CD no espera a que converja todo el stack: `docker stack deploy` corre con `detach: true`, y
`scripts/esperar-updates.sh` espera solo a los servicios que ese deploy cambió, todos a la vez
(ADR-020). Al final mira 30 s que todo el stack siga entero: falla si un servicio está caído o
se reinicia. Un merge que no toca el stack termina en alrededor de un minuto, sin reiniciar nada (medido en
dev el 2026-11-30: 55 s, contra 9 min 28 s antes de ADR-020).

Después de cada deploy, el CD corre `scripts/revisar-stack.sh` en la VM: deja en el resumen del job
qué secrets y qué variables (solo los nombres) tiene cada servicio, y falla si alguna variable tiene
nombre de secreto o si algún servicio volvió a la versión anterior (rollback) en ese deploy:
`docker stack deploy` sale con 0 aunque haya habido rollback.

## Ambientes

| Ambiente | Rama | VM |
| --- | --- | --- |
| dev | `dev` | VM de dev (Azure) |
| prod | `prod` | VM de prod (Azure) |

## El reverse proxy

Todo el tráfico entra por `proxy` (nginx), el único servicio que publica puertos: el **80** y el
**443**. Los demás no publican ninguno y solo se alcanzan desde la red interna, por nombre.

El 80 sirve únicamente `/.well-known/acme-challenge/` (la validación de Let's Encrypt, también al
renovar) y redirige todo lo demás al 443 con un 301.

La configuración está en `nginx/templates/default.conf.template`. Es un **template** y no un `.conf`
porque la imagen oficial de nginx reemplaza `${DOMAIN}` al arrancar y escribe el resultado en
`/etc/nginx/conf.d/default.conf`. Solo toca las variables que existen en el entorno del contenedor,
así que `$host`, `$request_uri` y las nuestras quedan intactas. Gracias a eso el mismo archivo sirve
en dev y en prod, cada uno con su dominio y su certificado.

Se expone un `location` por servicio que el navegador tenga que poder tocar: hoy `/snippets` y
`/users`. `printscript-service`, `asset-service`, las bases y `/internal/permissions` no se exponen.

## Observabilidad

Los cuatro servicios Java reportan a **New Relic**. El agente va dentro de cada imagen (se engancha
a la JVM con `-javaagent` en el `ENTRYPOINT` de su Dockerfile). Su configuración está en
`newrelic/newrelic.yml`: el CD le pone la license key y la monta en cada servicio como Docker secret,
encima del `newrelic.yml` de la imagen. Lo único que va por variable es el app name.

La **license key es una sola** para los dos ambientes: viene del secret `NEW_RELIC_LICENSE_KEY` de la
organización. Lo que separa dev de prod es el `NEW_RELIC_APP_NAME` de cada servicio, que lleva el
`TAG` pegado (`snippet-service-dev`, `snippet-service-prod`, y así con los demás).

Están prendidas las **trazas distribuidas** (el agente propaga el id del pedido de un servicio al
siguiente, así se ve el recorrido completo) y el **envío de logs** con el id de la traza pegado.

## Levantar una VM nueva

Suponiendo Docker instalado, Swarm iniciado (`docker swarm init`), los puertos 22, 80 y 443 abiertos
en el NSG de Azure y el dominio de DuckDNS apuntando a la IP de la VM:

```bash
git clone https://github.com/Ingsis-printscript-grupo3/snippet-searcher-infra.git
cd snippet-searcher-infra
cp .env.example .env.prod   # completalo: TAG, DOMAIN, INFRA_DIR, las credenciales de las bases, el M2M y la key de New Relic
```

**El certificado va antes del primer deploy**, porque nginx no arranca si no existe. Como el stack
todavía no corre, el puerto 80 está libre y conviene `--standalone`:

```bash
sudo apt update && sudo apt install -y certbot
sudo certbot certonly --standalone -d <dominio> --agree-tos -m <mail> --no-eff-email
```

Ahora sí, el stack. Primero se escriben los archivos de secretos y se cargan sus hashes; después se
deploya la base y el resto de `stack/`, y al final se borran los archivos:

```bash
set -a && . ./.env.prod && eval "$(./scripts/escribir-secrets.sh)" && set +a
docker stack deploy -c stack/base.yml $(ls stack/*.yml | grep -v base.yml | sed "s/^/-c /") snippet-searcher
rm -rf secrets
```

El timer de certbot renueva los archivos, pero nginx los lee una sola vez al arrancar. El hook le
avisa que los vuelva a leer, sin cortar conexiones:

```bash
sudo cp scripts/reload-proxy.sh /etc/letsencrypt/renewal-hooks/deploy/reload-proxy.sh
sudo chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-proxy.sh
```

Por último, pasá la renovación de `standalone` a `webroot`, para no tener que bajar nginx cada
90 días. Pide confirmación y emite un certificado nuevo:

```bash
sudo certbot certonly --webroot -w $PWD/certbot/www -d <dominio> --cert-name <dominio>
```

Verificación:

```bash
docker stack services snippet-searcher          # todos en 1/1
curl -i http://<dominio>/health                 # 301 a https
curl https://<dominio>/health                   # proxy ok, sin warnings de certificado
```

## Branching Strategy

Seguimos una estrategia basada en ramas cortas y dos ambientes principales:

- **Rama default (`prod`)**: Refleja lo que está desplegado en el ambiente de producción.
- **Rama de integración (`dev`)**: Integra los cambios continuos y se despliega en el ambiente de desarrollo.
- **Ramas de trabajo cortas** (`feat/`, `fix/`, `refactor/`): Salen de `dev` y entran a `dev` exclusivamente mediante Pull Request.
- **Releases a producción**: Se realizan mediante PRs desde `dev` hacia `prod`.
- **Criterios de Merge**:
  - Al menos 1 aprobación requerida (`Require approvals`).
