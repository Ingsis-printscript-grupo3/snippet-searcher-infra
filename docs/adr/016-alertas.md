# ADR-016: Alertas: qué se avisa, cómo se detecta y dónde quedan definidas

- **Estado**: aceptada (2026-11-29).
- **Implementación**: parcial (falta solo la de la DLQ), documentada en [`../alertas.md`](../alertas.md). Están el monitor synthetic y cuatro condiciones: VM caída, servicio caído, sitio caído (sobre el synthetic) y tasa de errores. Las de VM y servicio se probaron en vivo. Falta solo la de la DLQ, que no tiene sentido hasta que snippet-service tenga DLQ. Lo armado difiere de la decisión de abajo en tres cosas: hay **una sola política** (`snippet-searcher`) para los dos ambientes y no una por ambiente; **sí se instaló el agente de infraestructura** en la VM, y de ahí sale la alerta de VM caída (se instaló como paquete del host, con `apt install newrelic-infra`, y no como el contenedor con acceso al socket de Docker que se descarta en la opción c: no suma un contenedor al stack, aunque sí usa algo de memoria de la VM); y el synthetic corre cada 5 minutos desde una sola ubicación (São Paulo).
- **Resuelve**: N14 de `auditoria/01-faltantes.md` (no hay alertas) y la prueba "apagar la VM: ¿llega una alerta? ¿dónde está definida?".
- **Depende de**:
  - ADR-004, para el chequeo profundo (`/api/actuator/health` público). Mientras no esté, se usa `/health` del proxy.
  - ADR-015, solo para que el error rate incluya a los workers (antes de 015 no tienen transacciones). La alerta de DLQ **no** depende de 015: el agente manda los logs aunque estén fuera de una transacción, así que se puede crear hoy.
- **Detalle de la auditoría**: `auditoria/03-decisiones-observabilidad.md`.

## Contexto

**Un ejemplo.** Un profesor apaga la VM de dev desde el portal de Azure y pregunta: "¿cuándo se enteran?".
- Hoy, nunca: no hay ninguna alerta definida, ni en el código ni (hasta donde sabemos) en New Relic.
- Y no alcanza con una alerta del tipo "error rate > 5%": con la VM apagada **no llega ningún dato**. Una condición sobre un umbral no ve nada raro en la ausencia de datos.

**Qué tenemos para detectar cosas:**

- Los agentes de APM de los cuatro servicios Java (`x-newrelic`, `infra/docker-stack.yml:11-18`). Viven **dentro** de la VM: si la VM se apaga, se apagan con ella.
- `/health` del proxy (`infra/nginx/templates/default.conf.template:52-55`). Responde `proxy ok` sin preguntarle a nadie: prueba que la VM, el DNS, el certificado y nginx están bien, pero no los servicios.
- `/api/actuator/health` de snippet-service, público cuando se implemente ADR-004. Con el health completo (ver ADR-017) incluye la base y Redis.
- Los logs con `error`, por ejemplo "Mensaje … movido a DLQ" (`RedisStreamRunner.kt:146`).
- No hay agente de infraestructura de New Relic en la VM: no vemos CPU, disco ni contenedores.

**Dos tipos de detección:**
- **Desde afuera** (un monitor sintético de New Relic que hace un pedido HTTP cada pocos minutos desde internet). Ve la VM apagada, el DNS caído o el certificado vencido.
- **Por ausencia de datos** ("pérdida de señal" en una condición NRQL): se abre un incidente si un servicio deja de reportar durante N minutos.

## Opciones

### Dónde se define la alerta

| | 1. En el panel de New Relic, documentadas en el repo de infra | 2. Terraform (provider `newrelic`) en el repo de infra | 3. Script con NerdGraph (la API de New Relic) |
|---|---|---|---|
| Qué es | Se crean a mano en Alerts. Un `docs/alertas.md` en infra lista cada condición con su consulta, su umbral y su canal | Las políticas, condiciones, monitores y canales son archivos `.tf`. Un workflow hace `terraform apply` | Un script que crea todo por API |
| "¿Dónde está definida?" | "En New Relic, en la política X. Acá está la copia en el repo" | "En este archivo" | "En este script" |
| ¿El repo garantiza lo que hay en New Relic? | No: si alguien la cambia en el panel, la doc queda vieja | Sí, cada `apply` lo vuelve a dejar como dice el archivo | Solo cuando se corre |
| Credencial nueva | Ninguna | Una **User API key**, que lee y escribe toda la cuenta. No es como la license key (solo de envío), así que la excepción de ADR-008 no la cubre: va como secret, y sin entrar a ningún contenedor | Ídem |
| Trabajo | Una hora en el panel, más la doc | Aprender Terraform, guardar el estado (`tfstate`) en algún lado, y el workflow | Escribir y mantener el script |

### Cómo se detecta "la VM no está"

| | a. Monitor ping (sintético) contra el dominio | b. Pérdida de señal de APM | c. Agente de infraestructura en la VM ("host not reporting") |
|---|---|---|---|
| Ve la VM apagada | Sí | Sí, si la consulta no depende del tráfico | Sí |
| Ve DNS, certificado o nginx caídos | Sí | No | No |
| Falsas alarmas | Si se cae la red de New Relic (raro). Con dos ubicaciones, casi nulas | Si la consulta cuenta transacciones y nadie usa el sistema (de noche), avisa por error | Pocas |
| Costo | La documentación de New Relic dice que los límites de chequeos sintéticos aplican a todos los monitores **menos el ping simple**. El plan gratis trae 500 chequeos por mes para el resto | Ninguno | Un contenedor más en cada VM, con acceso al socket de Docker y a `/proc` del host, en VMs ya justas de memoria |

## Decisión

**Dónde: opción 1**, en el panel, con un `docs/alertas.md` en el repo de infra que es la referencia. **Cómo: a + b**, sin agente de infraestructura.

**Las alertas** (una política por ambiente, `snippet-searcher-dev` y `snippet-searcher-prod`):

| # | Qué avisa | Cómo | Umbral propuesto |
|---|---|---|---|
| 1 | **El sitio no responde** (VM apagada, Swarm caído, DNS, certificado, nginx) | Monitor **ping** contra `https://grupo3-snippet-<amb>.duckdns.org/health`, desde 2 ubicaciones. Cuando esté ADR-004, un segundo monitor contra `/api/actuator/health` | Falla en las 2 ubicaciones. Frecuencia: 1 minuto en el ambiente de la demo, 5 en el otro (confirmar en el panel que el ping no consume chequeos) |
| 2 | **Un servicio dejó de reportar** (el contenedor no vuelve, o se cayó todo) | Condición NRQL con **pérdida de señal**, sobre una métrica que el agente manda **haya o no tráfico** (las de la JVM, una por minuto). Ejemplo a armar en el *query builder*: `SELECT count(*) FROM Metric WHERE appName = 'snippet-service-dev'`, facetado por `appName` para los 4 servicios | Sin datos durante 5 minutos → incidente. Probar en el panel que con el sistema quieto la consulta sigue dando datos |
| 3 | **Muchos errores** | `SELECT percentage(count(*), WHERE error IS true) FROM Transaction WHERE appName LIKE '%-<amb>' FACET appName` | > 10% durante 5 minutos. Con poco tráfico, 1 error en 2 pedidos ya es el 50%: si eso da falsas alarmas, cambiar a `SELECT count(*) FROM TransactionError …` con un umbral absoluto (por ejemplo, > 5 en 5 minutos) |
| 4 | **Mensajes en la DLQ** (un snippet que nunca se pudo procesar) | `SELECT count(*) FROM Log WHERE message LIKE '%movido a DLQ%'` | > 0 en 5 minutos |

**Canal:** un *destination* de email con los mails del grupo, en un *workflow* que toma las dos políticas. Si el grupo usa Discord o Slack, un webhook ahí además del mail.

**Tiempo hasta el aviso, con la VM apagada:** lo que quedó armado está en [`../alertas.md`](../alertas.md) y difiere de lo que se planeó acá. El monitor synthetic corre cada 5 minutos, no cada minuto. El aviso con la VM apagada lo da la condición de pérdida de señal (5 minutos sin datos): **unos 6 minutos**. La condición sobre el synthetic (`Sitio caido - el synthetic no responde`), con dos fallos y ventana de 10 minutos, tarda unos 12: está configurada, pero no figura entre las pruebas de `alertas.md`. Hay que medirlo en el ensayo, porque el profesor espera en vivo.

## Por qué

- **La VM apagada solo se ve desde afuera o por ausencia.** El ping es lo único que no depende de nada que corra en la VM. La pérdida de señal de APM lo confirma y además avisa cuando cae un solo servicio.
- **El ping prueba lo mismo que un usuario**: DNS, certificado, nginx y, con ADR-004, el backend.
- **Pocas alertas, todas accionables.** Cuatro condiciones que dicen qué mirar: el sitio, un servicio, errores, un mensaje perdido. No ponemos alertas de latencia ni de memoria porque no tenemos un número de referencia y serían ruido.
- **En el panel es lo más rápido de armar y de mostrar.** Con la copia en el repo, la respuesta a "¿dónde está definida?" tiene dos partes claras.

## Por qué no las otras

- **2. Terraform.** Es la opción "correcta" para equipos grandes, pero para cuatro condiciones suma una herramienta nueva para defender, un estado que guardar y una **User API key** con permiso de escritura sobre toda la cuenta. Si el equipo quiere "alertas como código", se puede migrar después sin cambiar qué se alerta.
- **3. Script con NerdGraph.** Tiene la misma credencial que Terraform, sin sus ventajas: no compara lo que hay con lo que debería haber.
- **c. Agente de infraestructura.** Daría CPU, disco y contenedores, y la alerta "host not reporting". Pero suma un contenedor con acceso al host en VMs ajustadas de memoria (768M × 3 servicios más bases), y el ping ya cubre la VM apagada. Queda como mejora si sobra memoria. Sería útil para ver el disco (ver "logs sin rotación" en `03-decisiones-observabilidad.md`).
- **b sola, contando transacciones.** Sin tráfico, avisa. Por eso la condición 2 usa métricas de la JVM, que llegan siempre.
- **Alerta por cada reinicio de contenedor.** Sin agente de infraestructura no se ve. Un reinicio que se resuelve solo no necesita a nadie. Si no se resuelve, lo agarra la condición 2.

## Consecuencias

**Costos aceptados**

- **La configuración del panel puede quedar distinta a la doc.** Regla: quien toca una alerta actualiza `docs/alertas.md` en el mismo día.
- **Si el ambiente de la demo es dev**, dev también necesita alertas. Prod de infra hoy ni siquiera tiene New Relic (`01-faltantes.md`, N13).
- **Los nombres exactos de métricas y la frecuencia mínima del ping** se confirman en el panel: la documentación consultada no los fija.

**Qué hay que hacer**

- **New Relic**: las dos políticas, los dos (después cuatro) monitores ping, las condiciones 2 a 4, el destination de email y el workflow.
- **snippet-searcher-infra**: `docs/alertas.md` con cada condición (consulta, umbral, ventana, canal) y cómo probarla. El README de infra (sección Observabilidad) lo enlaza.
- **Ensayo**: apagar la VM de dev y medir cuánto tarda el mail.

## Para la defensa

- **"Apagamos la VM. ¿Llega una alerta?"** Sí. Al apagarse la VM, el agente de infraestructura y los agentes de los servicios dejan de mandarle datos a New Relic; con 5 minutos sin señal se abre un incidente y llega un mail al grupo. Tarda unos 6 minutos (decir el número medido en el ensayo). Además, un monitor synthetic pide `https://<dominio>/health` cada 5 minutos desde internet (ver `alertas.md`).
- **"¿Dónde está definida?"** En New Relic → Alerts, política `snippet-searcher`. Con la VM apagada salta la condición `VM caida - el host dejo de reportar`. La definición está copiada en `snippet-searcher-infra/docs/alertas.md`.
- **"Si los agentes viven dentro de la VM, ¿cómo avisan cuando se apaga?"** No avisan ellos: lo que salta es la ausencia de sus datos. New Relic nota que la VM (agente de infraestructura) o un servicio (agente de APM) lleva 5 minutos sin reportar. Lo que no depende de nada adentro de la VM es el synthetic, que pregunta desde afuera.
- **"¿Por qué no un umbral de error rate para esto?"** Porque con la VM apagada no hay datos, y la falta de datos no supera ningún umbral. Para eso existe la pérdida de señal.
- **"¿Por qué no Terraform?"** Para cuatro condiciones es una herramienta más y una API key que puede modificar toda la cuenta. Preferimos el panel con la doc al lado.
