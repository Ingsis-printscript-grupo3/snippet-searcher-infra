# Demo de New Relic: generar tráfico y errores, y leer los gráficos

Qué correr para que el dashboard muestre algo, qué gráfico mirar y qué significa cada uno. El
script es [`scripts/generar-trafico.ps1`](../scripts/generar-trafico.ps1). Las alertas y sus umbrales
están en [`alertas.md`](alertas.md).

## Qué hace el script, con un ejemplo

Corro `.\generar-trafico.ps1` contra dev. Pide el token del usuario de prueba y manda 200 pedidos,
uno cada ~0,5 segundos:

- **160 normales**, repartidos entre listar (`GET /snippets`), ver uno (`GET /snippets/{id}`, el
  primer snippet que ya tiene el usuario) y formatear código válido (`POST /snippets/format`).
- **40 con error**, repartidos entre:
  - sin token → **401**;
  - formatear en un lenguaje que no existe (`cobol`) → **400**;
  - formatear código que no parsea (`let a = error`) → **422**;
  - pedir un snippet con un id que no existe → **404**.
- **Una vez al arrancar**, guarda las reglas de formato **sin cambiarlas**
  (`PUT /rules/formatting`). No cambia nada, pero crea un job que reformatea los snippets del
  usuario **por Redis**: es la traza que cruza Redis de [ADR-015](adr/015-traza-a-traves-de-redis.md).

Al final imprime una tabla con cuántos pedidos de cada tipo salieron, qué status volvió y cuánto
tardaron, y el estado del job de reformateo (`DONE, 3 ok y 0 fallidos de 3`). Ese job terminado es
la prueba, fuera de New Relic, de que el mensaje fue y volvió por Redis.

**Qué deja:** no crea ni borra snippets. El 404 usa un id al azar, y los 400 y 422 van a
`/snippets/format`, que no guarda nada. El `PUT` de reglas sí deja rastro, con los mismos valores:
la fila del job (la API no deja borrarla) y las reglas guardadas como propias del usuario aunque
fueran las de por defecto.

**Opciones:**

| Parámetro | Default | Para qué |
| --- | --- | --- |
| `-Ambiente` | `dev` | `dev` o `prod`. En prod pide confirmación |
| `-Pedidos` | `200` | cuántos pedidos |
| `-Minutos` | `0` | si es mayor que 0, corre ese tiempo en vez de contar pedidos |
| `-PorcentajeErrores` | `20` | qué parte son errores. Sin azar: 20 es exactamente 1 de cada 5 |
| `-PausaMs` | `200` | pausa entre pedidos. Sin pausa todo pasa en un minuto y en los gráficos es un solo punto |
| `-Alerta` | apagado | 8 minutos con 50% de errores, sin 404: alcanza para la alerta "Tasa de errores alta" |

## El guion

1. **Sacar el token.** Entrar a `https://grupo3-snippet-dev.duckdns.org` con el usuario de prueba,
   F12 → Console → `localStorage.getItem('authAccessToken')`. Dura poco: sacarlo justo antes.
2. **Correr el script** desde `scripts/`:
   ```powershell
   .\generar-trafico.ps1
   ```
   Si PowerShell no deja correr scripts:
   `powershell -ExecutionPolicy Bypass -File .\generar-trafico.ps1`.
3. **Esperar uno o dos minutos** y abrir New Relic → **APM & Services** → `snippet-service-dev`.
   En **Summary** están los primeros cuatro gráficos de abajo (throughput, tiempo de respuesta,
   tasa de errores y Apdex); trazas y logs tienen pantallas propias. Elegir **Last 30 minutes**
   arriba a la derecha.
4. **Mostrar cada gráfico** con la tabla de la sección siguiente.
5. **Trazas distribuidas y logs:** seguir el guion de ADR-015
   ([Guion de demo en dev](adr/015-traza-a-traves-de-redis.md#guion-de-demo-en-dev-después-del-deploy)),
   buscando en Logs `"Reglas de FORMAT actualizadas"`.
6. **La alerta**, si se quiere mostrar: `.\generar-trafico.ps1 -Alerta` y esperar ~6 minutos desde
   que empieza. Se abre un issue en **Alerts → Issues** y **llega un mail a las tres direcciones
   del equipo**: avisarles antes.

## Qué es cada gráfico

Todos son de **APM** (el agente de Java adentro de cada servicio) y miden lo que pasa **adentro
del servicio**: no incluyen la red entre la máquina que corre el script y la VM. Por eso los
`Ms` que imprime el script son más altos que lo que muestra New Relic.

### Throughput

**Ejemplo:** en la prueba contra dev el script mandó unos 2 pedidos por segundo (pausa de 200 ms
más ~300 ms de respuesta). En el gráfico tendría que verse una meseta de **~120 pedidos por
minuto** mientras corre, que vuelve a casi 0 cuando termina. Con otra latencia, otro número.

**Qué es:** cuántos pedidos atendió el servicio por minuto (`rpm`, *requests per minute*). Cuenta
todos, con error o sin error. Sirve para saber si el sistema está siendo usado y cuánto.

**Detalle:** los pedidos sin token los corta Spring Security antes de llegar al controller. El
agente igual los ve entrar, pero pueden aparecer con un nombre de transacción genérico en vez
del endpoint (no verificado).

### Web transactions time (tiempo de respuesta)

**Ejemplo:** formatear pasa por más lugares que listar: snippet-service lee las reglas del usuario
en su base y le pide el formateo a printscript-service por HTTP. En el gráfico se ve en colores
qué parte del tiempo se fue en cada cosa: el código propio (Java), la base (Postgres) y las
llamadas a otros servicios (*External*).

**Qué es:** cuánto tarda en promedio el servicio en contestar, separado por en qué se fue el
tiempo. Si un día la base anda lenta, crece la franja de Postgres y se sabe dónde mirar sin
adivinar. Al lado, **Transactions** muestra los endpoints más lentos o más usados.

### Error rate (tasa de errores)

**Ejemplo:** con el default (`-PorcentajeErrores 20`) se esperaría **~15%**, no 20%: uno de cada
cuatro errores es un 404, que no suma (ver abajo). Con `-Alerta`, que no manda 404, ~50%, muy por
arriba de la línea del 10% de la alerta. Las dos cuentas suponen que los 400, 401 y 422 sí cuentan.

**Qué es:** qué porcentaje de los pedidos terminó en error. Es la señal de la alerta
"Tasa de errores alta" (más de 10% durante 5 minutos).

**No verificado:** qué status cuenta New Relic como error. No tenemos ninguna configuración propia
de `error_collector`, así que vale el default del agente de Java, que hasta donde sabemos ignora el
**404** (por eso `-Alerta` no los manda). Está por confirmar si cuenta los 400, 401 y 422.
Se mira así, en **Query your data**:

```sql
SELECT count(*) FROM Transaction
WHERE appName = 'snippet-service-dev' SINCE 30 minutes ago
FACET http.statusCode, error
```

Si los 4xx aparecen con `error = false`, no suman a la tasa y la alerta no salta con este script.

### Apdex

**Ejemplo:** el umbral por defecto de APM es 0,5 segundos. Un pedido que tarda 0,2 s es
*satisfecho*, uno de 1 s es *tolerable* (hasta 4 veces el umbral) y uno de 3 s o con error es
*frustrado*. Si de 100 pedidos 90 son satisfechos, 6 tolerables y 4 frustrados, el Apdex es
`(90 + 6/2) / 100 = 0,93`.

**Qué es:** un puntaje de 0 a 1 de "qué tan contentos estarían los usuarios" con los tiempos de
respuesta. 1 es todos rápidos. Junta tiempo y errores en un solo número, pero por eso mismo no
dice cuál de los dos es el problema: para eso están los otros gráficos.

**Con el script:** si los 4xx cuentan como error, cuentan también como frustrados, y con `-Alerta`
el Apdex baja aunque todos los pedidos sean rápidos. Si no baja, es la misma señal de que los 4xx
no cuentan.

### Trazas distribuidas

**Ejemplo:** el `PUT /rules/formatting` del script. Si ADR-015 anda como se espera, su traza
muestra el pedido HTTP en snippet-service y, colgando de él, el reparto del job por Redis, el
formateo en printscript-service y la vuelta del resultado: todo un solo árbol aunque pasó por dos
servicios y por Redis.

**Qué es:** el recorrido completo de un pedido por todos los servicios que tocó, con cuánto tardó
cada tramo. Se abre desde **Distributed tracing** o desde una transacción lenta. Cómo hacemos que
cruce Redis, que no tiene headers, está en ADR-015.

**No verificado** con este script: que la traza del `PUT` aparezca entera. Lo que sí imprime el
script es el job terminado.

### Logs

**Ejemplo:** en **Logs**, buscar `"Reglas de FORMAT actualizadas"`. Aparece el log del `PUT` del
script con su `jobId` y su `trace.id`. Con el `trace.id` se ven todos los logs del mismo pedido;
si ADR-015 anda, también los de printscript-service (no verificado, igual que la traza).

**Qué es:** los mensajes que escribe el código (`log.info`, `log.warn`), que el agente manda a New
Relic pegándoles el id de la traza. Así, desde una traza lenta o con error se llega al log de ese
pedido, y al revés.

## Qué no cubre el script

- **Errores 5xx.** Para un 502 haría falta tirar printscript-service; está fuera del alcance de un
  script que no toca la VM.
- **Las otras cuatro alertas** (VM caída, servicio caído, sitio caído, synthetic): detectan
  ausencias y se prueban apagando cosas, como dice [`alertas.md`](alertas.md).
- **Carga real.** Manda los pedidos de a uno; no es una prueba de carga.
