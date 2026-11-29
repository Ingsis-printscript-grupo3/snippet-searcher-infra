# Alertas y monitoreo

Qué vigila New Relic, con qué umbral, a quién avisa y cómo se prueba cada cosa.

Toda la observabilidad usa **una sola license key** para los dos ambientes. Lo que los separa es
el nombre: cada servicio reporta como `<servicio>-${TAG}` (`snippet-service-dev`,
`snippet-service-prod`) y cada VM tiene su `display_name` (`snippet-searcher-dev`,
`snippet-searcher-prod`).

## De dónde salen los datos

| Fuente | Qué manda | Dónde se configura |
| --- | --- | --- |
| Agente de Java (APM) | pedidos, errores, trazas distribuidas y logs de los 4 servicios | `-javaagent` en el `Dockerfile` de cada servicio; las variables `NEW_RELIC_*` en `docker-stack.yml` |
| Agente de infraestructura | CPU, memoria y disco de la VM, y sus contenedores | `apt install newrelic-infra` en cada VM, config en `/etc/newrelic-infra.yml` |
| Synthetic | disponibilidad vista desde afuera de la infraestructura | panel de New Relic |

## La cadena de una alerta

```
Condition  →  Policy  →  Workflow  →  Destination
qué mirar     agrupa     a quién      el canal
y cuándo      las        avisarle     concreto
saltar        conditions
```

Sin **workflow**, la condición abre un issue dentro de New Relic y nadie se entera. Las
direcciones de mail tienen que **verificarse** (New Relic manda un correo con un link) antes de
empezar a recibir.

- **Policy:** `snippet-searcher`, agrupando como **un issue por condición**. Si se cae la VM y
  además un servicio, son dos issues distintos y se ve qué pasó; con la opción por defecto
  (un issue por policy) se mezclarían en uno solo.
- **Workflow:** `avisos de snippet-searcher`, filtrado por esa policy.
- **Destination:** `mails del equipo`, con las tres direcciones del grupo.

## Lo que está configurado

### 1. Synthetic: el sitio responde desde afuera

| | |
| --- | --- |
| Tipo | Availability (ping) |
| Nombre | `snippet-searcher-dev-health` |
| URL | `https://grupo3-snippet-dev.duckdns.org/health` |
| Frecuencia | cada 5 minutos |
| Ubicación | São Paulo |
| Validación de texto | `proxy ok` |
| Verify SSL | sí |
| Bypass HEAD request | sí |

**Por qué cada cosa.** La ubicación se elige por cercanía a los usuarios, no al servidor. La
validación de texto hace que no alcance con un 200: tiene que contestar exactamente lo que
devuelve el `location /health` de nginx, así se detecta también el caso de un proxy vivo pero mal
configurado. `Verify SSL` valida además el certificado, así que un certificado vencido también
dispara. `Bypass HEAD` es necesario porque el ping hace un `HEAD` por defecto, y un `HEAD` no trae
cuerpo: sin esto la validación de texto no tendría qué leer.

**Lo que cubre y las otras no:** vive fuera de la infraestructura. Si se muere la VM entera, los
dos agentes se mueren con ella; el synthetic no.

**Cómo probarlo:** apagar la VM, o parar el proxy con
`docker stop $(docker ps -q -f name=snippet-searcher_proxy)`.

### 2. Alerta: la VM dejó de reportar

| | |
| --- | --- |
| Nombre | `VM caida - el host dejo de reportar` |
| Señal | `SELECT count(cpuPercent) FROM SystemSample FACET entityName` |
| Tipo de umbral | pérdida de señal, **5 minutos** sin datos |
| Gap filling | `None` |
| Alcance | todos los hosts de la cuenta |

**Por qué.** No es un umbral de CPU ni de memoria: la señal **es el silencio**. El agente reporta
cada 15-30 segundos, así que 5 minutos sin un solo dato es inequívoco; con 1 minuto saltaría por
cualquier hipo de red.

`Gap filling: None` es imprescindible: si los huecos se rellenaran con el último valor, nunca
habría silencio y la alerta no saltaría jamás.

No está filtrada por host a propósito, así cubre también la VM de prod sin crear otra condición.

**Cómo probarla:** apagar la VM y esperar ~6 minutos.

### 3. Alerta: un servicio dejó de reportar

| | |
| --- | --- |
| Nombre | `Servicio caido - dejo de reportar` |
| Señal | `apm.service.instance.count`, faceteada por entidad |
| Entidades | `snippet-service-*`, `permission-service-*`, `printscript-service-*`, `asset-service-*` |
| Tipo de umbral | pérdida de señal, **5 minutos** sin datos |
| Umbral estático | ninguno |

**Por qué esa métrica y no throughput.** El throughput es cero cuando nadie usa el sistema, así
que una alerta sobre throughput saltaría todas las noches con todo funcionando. El agente manda
`instance.count` en cada ciclo de reporte, haya tráfico o no.

El `FACET` hace que el issue diga **cuál** servicio se cayó, no solo que algo falló.

**Cómo probarla:** en la VM, `docker service scale snippet-searcher_<servicio>=0`, esperar ~6
minutos, y después volver a `=1`.

**Importante, y es la trampa de la demo:** matar un contenedor con `docker stop` **no** dispara
esta alerta. El stack tiene `restart_policy: condition: any`, así que Swarm lo levanta de nuevo
en segundos y la señal nunca llega a cortarse 5 minutos. Para que salte hace falta que el
servicio quede realmente abajo: escalar a 0, apagar la VM, o un contenedor que no logre arrancar.

## Lo que se probó, y cuánto tardó

| Prueba | Resultado |
| --- | --- |
| `docker service scale snippet-searcher_snippet-service=0` | se abrió el issue *"Signal lost for 5 minutes on 'Servicio caido - dejo de reportar'"* con la entidad `snippet-service-dev`, y llegó el mail a las tres direcciones |
| Apagar la VM de dev | se abrió el issue *"Signal lost for 5 minutes on 'VM caida - el host dejo de reportar'"* con la entidad `snippet-searcher-dev` |
| `docker stop` del proxy | **no** dispara alerta: el contenedor vuelve solo en ~25 segundos |

Tiempo desde la caída hasta el mail, medido en la prueba del servicio: **unos 6 minutos**, que
es el umbral de 5 minutos más el retardo de evaluación.

Un detalle que conviene saber: la condición de host **no está filtrada**, así que también vigila
la VM de prod. Mientras prod esté apagada, ese issue va a figurar abierto. No es un error: es la
alerta haciendo lo que tiene que hacer.

Y la primera vez que se probó no disparó, porque la condición se había creado cuando el host ya
estaba callado: la pérdida de señal necesita **haber visto señal antes** para notar que se corta.

## Lo que falta, y por qué

| Alerta | Por qué no está |
| --- | --- |
| Condición sobre el synthetic | el monitor existe y corre, pero no tiene una condición de alerta enganchada. Cubriría un caso que las otras dos no: proxy caído con la VM viva |
| Tasa de errores por servicio | priorización: no llegamos |
| Mensajes en la DLQ | `snippet-service` todavía no tiene DLQ para sus consumidores, así que no habría nada que contar |

## Levantar esto en un ambiente nuevo

1. Instalar el agente de infraestructura en la VM y poner su `display_name`.
2. Desplegar el stack con `NEW_RELIC_LICENSE_KEY` en el entorno: los agentes de Java ya viajan
   dentro de cada imagen.
3. Duplicar el synthetic cambiando el dominio.

Las dos condiciones de alerta y el workflow **no hay que duplicarlos**: la de host no está
filtrada, y la de servicios se amplía agregando las entidades `-prod` a la misma condición.
