# Decisiones de arquitectura (ADR)

Cada ADR registra una decisión: el contexto, las opciones, cuál se eligió y por qué no las otras. El
estado de cada una está al principio de su archivo.

| ADR | Decisión | Implementación |
| --- | --- | --- |
| 001 | Cantidad de servicios. Está en [01-arquitectura.md](../01-arquitectura.md), sección 3 | hecha |
| 002 | Un repositorio por servicio. Está en [01-arquitectura.md](../01-arquitectura.md), sección 4 | hecha |
| [003](003-identidad-y-autenticacion-entre-servicios.md) | Identidad de punta a punta y autenticación entre servicios | parcial |
| [004](004-rutas-publicas-mismo-dominio-api.md) | Rutas públicas: la UI y la API en el mismo dominio, con la API bajo `/api`, y validando el origen | parcial (validación de origen: en dev la hace permission-service y nginx espera un paso en la VM; en prod, solo snippet-service; falta el prefijo `/api`) |
| [005](005-deploy-solo-desde-infra.md) | Un solo camino de deploy: solo el repo de infra toca las VMs | reemplazada por 018 |
| [006](006-promover-la-misma-imagen.md) | De dev a prod se promueve la misma imagen, no se reconstruye | postergada |
| [007](007-auth0-un-tenant-por-ambiente.md) | Auth0: un tenant por ambiente, y la UI lee su configuración al arrancar | postergada |
| [008](008-docker-secrets.md) | Los secretos del stack van como Docker secrets | **hecha**, en dev y en prod (falta probar el secret M2M y New Relic) |
| [009](009-id-de-regla-de-lint-en-la-libreria.md) | Las violaciones de lint traen el id de la regla desde la librería, en una versión nueva | postergada |
| [010](010-reevaluacion-aviso-al-arrancar.md) | Re-evaluación con cada versión nueva del parser: printscript-service avisa al arrancar | postergada |
| [011](011-reevaluacion-invalidos-y-tests.md) | Re-evaluación: los snippets que dejan de ser válidos quedan marcados, y se vuelven a correr los tests | postergada |
| [012](012-ejecucion-interactiva-reejecutar-con-streaming.md) | Ejecución interactiva y output en vivo: re-ejecutar con los inputs acumulados, transmitiendo la salida línea por línea | parcial: opción B (sin streaming) |
| [013](013-divergencias-doc-codigo.md) | Qué se corrige en cada diferencia entre `docs/01-arquitectura.md` y el código | parcial |
| [014](014-token-en-localstorage.md) | La UI guarda la sesión de Auth0 en `localStorage` | hecha (falta bajar el vencimiento del token en Auth0) |
| [015](015-traza-a-traves-de-redis.md) | La traza de New Relic cruza Redis, y el camino feliz deja logs | hecha en el código (falta verificar en New Relic tras el deploy) |
| [016](016-alertas.md) | Alertas: qué se avisa, cómo se detecta y dónde quedan definidas | parcial (falta solo la de la DLQ) |
| [017](017-recuperacion-automatica-restart-y-healthcheck.md) | Recuperación automática: política de restart y qué mide el healthcheck | **hecha** (salvo el punto 3, que depende de 004) |
| [018](018-cada-repo-deploya-su-servicio.md) | Cada repo deploya solo su servicio, en dev y en prod, con la imagen fijada por digest | **hecha y verificada en dev y en prod** (falta que permission-service no deje saltear la protección de `prod`) |
| [019](019-stack-separado-por-servicio.md) | El stack está separado en una base y un archivo por servicio | **hecha**, en dev y en prod |
| [020](020-cd-espera-solo-lo-que-cambio.md) | El CD de infra espera solo a los servicios que cambiaron | **hecha y verificada en dev** (falta un deploy que cambie un servicio, y el release a prod) |

Los ADR citan documentos de una auditoría que no está en este repo (`auditoria/01-faltantes.md`,
`auditoria/02-arquitectura-objetivo.md` y otros). Esas referencias son al material de trabajo del
equipo; la decisión de cada ADR se entiende sin ellos.
