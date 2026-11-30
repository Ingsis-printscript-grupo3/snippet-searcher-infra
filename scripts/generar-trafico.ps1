# Genera trafico y errores contra Snippet Searcher, para mostrar en New Relic que pasa.
# El guion de la demo (que correr y que grafico mirar) esta en docs/demo-new-relic.md.
#
# Que manda, mezclado:
#   - normal: GET /snippets, GET /snippets/{id} y POST /snippets/format con codigo valido
#   - errores: sin token (401), lenguaje inexistente (400), codigo que no parsea (422) y un id
#     que no existe (404)
#   - una vez al arrancar, PUT /rules/formatting con las mismas reglas que ya tiene el usuario: no
#     cambia nada, pero dispara el reformateo masivo por Redis y deja la traza de ADR-015
#
# Que deja: nada. Crea UN snippet "trafico-demo-<fecha>" para el GET por id y lo borra al final,
# aunque el script se corte. Los 400 y 422 van a /snippets/format, que no guarda. Lo unico que
# queda es la fila del job de reformateo, que la API no deja borrar.
#
# Uso:
#   1. Entra a la app con el usuario de prueba. En las DevTools (F12) > Console:
#        localStorage.getItem('authAccessToken')
#      y copia el valor (sin comillas). Dura poco: sacalo justo antes de correr.
#   2. Una corrida corta (200 pedidos, 20% de errores, contra dev):
#        .\generar-trafico.ps1
#   3. Para que salte la alerta "Tasa de errores alta" (mas de 10% durante 5 minutos):
#        .\generar-trafico.ps1 -Alerta
#      Son 8 minutos con 50% de errores. Ojo: le llega el mail a todo el equipo.
#   Otros ejemplos:
#        .\generar-trafico.ps1 -Pedidos 500 -PorcentajeErrores 5
#        .\generar-trafico.ps1 -Minutos 3 -PausaMs 0
param(
    [ValidateSet('dev', 'prod')] [string] $Ambiente = 'dev',
    [int] $Pedidos = 200,
    # si es mayor que 0, corre esa cantidad de minutos e ignora -Pedidos
    [int] $Minutos = 0,
    [ValidateRange(0, 100)] [int] $PorcentajeErrores = 20,
    # pausa entre pedidos: sin pausa, 200 pedidos pasan en un minuto y en los graficos es un solo punto
    [int] $PausaMs = 200,
    [switch] $Alerta
)

# -Alerta solo cambia lo que no se paso a mano
if ($Alerta) {
    if (-not $PSBoundParameters.ContainsKey('Minutos')) { $Minutos = 8 }
    if (-not $PSBoundParameters.ContainsKey('PorcentajeErrores')) { $PorcentajeErrores = 50 }
}

$base = "https://grupo3-snippet-$Ambiente.duckdns.org"

if ($Ambiente -eq 'prod') {
    $ok = Read-Host "Vas a generar errores en PROD y puede saltar la alerta. Escribi prod para seguir"
    if ($ok -ne 'prod') { Write-Host "Cancelado."; return }
}

$secure = Read-Host "Pega el access token del usuario de prueba" -AsSecureString
$token = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure))
# la consola de las DevTools lo muestra entre comillas, y es facil copiarlas
$token = $token.Trim().Trim("'", '"')

# HttpClient y no Invoke-RestMethod: en PowerShell 5.1 Invoke-RestMethod tira excepcion con
# cualquier 4xx, y aca los 4xx son justamente lo que buscamos. Ademas reusa la conexion
Add-Type -AssemblyName System.Net.Http
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$client = New-Object System.Net.Http.HttpClient
$client.Timeout = [TimeSpan]::FromSeconds(30)
$resultados = New-Object System.Collections.Generic.List[object]

# Manda un pedido, anota status y tiempo, y devuelve status, body y el header X-Job-Id si vino
function Send-Pedido {
    param(
        [string] $Tipo,
        [int[]] $Esperado,
        [string] $Metodo,
        [string] $Ruta,
        $Body = $null,
        [switch] $SinToken
    )
    $req = New-Object System.Net.Http.HttpRequestMessage -ArgumentList (New-Object System.Net.Http.HttpMethod $Metodo), "$base$Ruta"
    if (-not $SinToken) {
        $req.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue -ArgumentList 'Bearer', $token
    }
    if ($null -ne $Body) {
        $json = ConvertTo-Json -InputObject $Body -Depth 5 -Compress
        $req.Content = New-Object System.Net.Http.StringContent -ArgumentList $json, ([Text.Encoding]::UTF8), 'application/json'
    }
    $jobId = $null
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $resp = $client.SendAsync($req).GetAwaiter().GetResult()
        $status = [int]$resp.StatusCode
        $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        if ($resp.Headers.Contains('X-Job-Id')) { $jobId = @($resp.Headers.GetValues('X-Job-Id'))[0] }
    } catch {
        # timeout o sin conexion: status 0, para que se vea en el resumen
        $status = 0
        $text = $_.Exception.Message
    }
    $sw.Stop()
    $resultados.Add([pscustomobject]@{
        Tipo     = $Tipo
        Esperado = $Esperado -join '/'
        Status   = $status
        Ms       = $sw.ElapsedMilliseconds
        Ok       = $Esperado -contains $status
    })
    [pscustomobject]@{ Status = $status; Body = $text; JobId = $jobId }
}

$codigoValido = "let a: number = 1;`nprintln(a);"
$demoId = $null
$jobs = @()

try {
    # si el token ya vencio, mejor enterarse ahora que despues de 8 minutos de 401
    $r = Send-Pedido -Tipo 'listar' -Esperado 200 -Metodo GET -Ruta '/snippets'
    if ($r.Status -ne 200) {
        Write-Host "GET /snippets con el token devolvio $($r.Status). El token vencio o esta mal copiado."
        return
    }

    $nombre = "trafico-demo-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    $r = Send-Pedido -Tipo 'crear (setup)' -Esperado 200 -Metodo POST -Ruta '/snippets' -Body @{
        name = $nombre; description = 'lo crea generar-trafico.ps1 y lo borra al terminar'
        language = 'printscript'; content = $codigoValido
    }
    if ($r.Status -ne 200) {
        Write-Host "No se pudo crear el snippet de prueba ($($r.Status)): $($r.Body)"
        return
    }
    $demoId = (ConvertFrom-Json $r.Body).id
    Write-Host "Creado el snippet $nombre ($demoId)."

    # Redis: las mismas reglas de vuelta. Cada PUT crea un job y reformatea TODOS los snippets del
    # usuario, por eso va una sola vez y no en cada vuelta
    $r = Send-Pedido -Tipo 'reglas: leer' -Esperado 200 -Metodo GET -Ruta '/rules/formatting?language=printscript'
    if ($r.Status -eq 200) {
        $reglas = ConvertFrom-Json $r.Body
        $mismas = @(foreach ($x in $reglas) { [ordered]@{ id = $x.id; name = $x.name; isActive = $x.isActive; value = $x.value } })
        $r = Send-Pedido -Tipo 'reglas: guardar (Redis)' -Esperado 200 -Metodo PUT -Ruta '/rules/formatting?language=printscript' -Body $mismas
        if ($r.JobId) {
            $jobs += $r.JobId
            Write-Host "Reglas guardadas sin cambios: job $($r.JobId) encolado en Redis."
        } else {
            Write-Host "PUT /rules/formatting devolvio $($r.Status): $($r.Body)"
        }
    }

    # Los tipos de pedido. El 404 queda afuera de -Alerta: el agente de Java por defecto no cuenta
    # el 404 como error, asi que no sumaria a la tasa (ver docs/demo-new-relic.md)
    $normales = @(
        @{ Tipo = 'listar'; Esperado = 200; Metodo = 'GET'; Ruta = '/snippets' },
        @{ Tipo = 'ver uno'; Esperado = 200; Metodo = 'GET'; Ruta = "/snippets/$demoId" },
        @{ Tipo = 'formatear'; Esperado = 200; Metodo = 'POST'; Ruta = '/snippets/format'; Body = @{ language = 'printscript'; content = $codigoValido } }
    )
    $errores = @(
        @{ Tipo = 'error: sin token'; Esperado = 401; Metodo = 'GET'; Ruta = '/snippets'; SinToken = $true },
        @{ Tipo = 'error: lenguaje inexistente'; Esperado = 400; Metodo = 'POST'; Ruta = '/snippets/format'; Body = @{ language = 'cobol'; content = $codigoValido } },
        @{ Tipo = 'error: codigo invalido'; Esperado = 422; Metodo = 'POST'; Ruta = '/snippets/format'; Body = @{ language = 'printscript'; content = 'let a = error' } }
    )
    if (-not $Alerta) {
        $errores += @{ Tipo = 'error: no existe'; Esperado = 404; Metodo = 'GET'; Ruta = '/snippets/{random}' }
    }

    if ($Minutos -gt 0) { $plan = "$Minutos minutos" } else { $plan = "$Pedidos pedidos" }
    Write-Host "`nMandando $plan contra $Ambiente, $PorcentajeErrores% de errores. Ctrl+C corta (y limpia igual).`n"

    $reloj = [Diagnostics.Stopwatch]::StartNew()
    $i = 0
    $nNormal = 0
    $nError = 0
    while ($true) {
        if ($Minutos -gt 0) { if ($reloj.Elapsed.TotalMinutes -ge $Minutos) { break } }
        elseif ($i -ge $Pedidos) { break }

        # sin azar: el pedido i es error si con el se llega a la proporcion pedida. Asi el 20% es 20%
        $esError = [math]::Floor(($i + 1) * $PorcentajeErrores / 100) -gt [math]::Floor($i * $PorcentajeErrores / 100)
        if ($esError) { $p = $errores[$nError % $errores.Count]; $nError++ }
        else { $p = $normales[$nNormal % $normales.Count]; $nNormal++ }

        $ruta = $p.Ruta.Replace('{random}', [guid]::NewGuid().ToString())
        $r = Send-Pedido -Tipo $p.Tipo -Esperado $p.Esperado -Metodo $p.Metodo -Ruta $ruta -Body $p.Body -SinToken:([bool]$p.SinToken)

        if (-not $p.SinToken -and $r.Status -eq 401) {
            Write-Host "`nUn pedido con token devolvio 401: el token vencio. Corto aca."
            break
        }
        $i++
        if ($i % 25 -eq 0) {
            Write-Host ("  {0} pedidos, {1:N0} s" -f $i, $reloj.Elapsed.TotalSeconds)
        }
        if ($PausaMs -gt 0) { Start-Sleep -Milliseconds $PausaMs }
    }

    # el job de reformateo ya deberia haber terminado: es la prueba, fuera de New Relic, de que el
    # mensaje paso por Redis, lo proceso printscript-service y volvio
    foreach ($jobId in $jobs) {
        $r = Send-Pedido -Tipo 'job (setup)' -Esperado 200 -Metodo GET -Ruta "/jobs/$jobId"
        if ($r.Status -eq 200) {
            $job = ConvertFrom-Json $r.Body
            Write-Host "`nJob de reformateo ${jobId}: $($job.status), $($job.done) ok y $($job.failed) fallidos de $($job.total)."
        }
    }
}
finally {
    if ($demoId) {
        $r = Send-Pedido -Tipo 'borrar (setup)' -Esperado 204 -Metodo DELETE -Ruta "/snippets/$demoId"
        if ($r.Status -eq 204) { Write-Host "Borrado el snippet de prueba." }
        else { Write-Host "No se pudo borrar el snippet de prueba ($($r.Status)): borralo a mano desde la UI." }
    }
    $client.Dispose()

    if ($resultados.Count -gt 0) {
        Write-Host "`nResumen (Ms = tiempo de respuesta visto desde esta maquina):"
        $resultados | Group-Object Tipo | ForEach-Object {
            $ms = $_.Group | Measure-Object Ms -Average -Maximum
            [pscustomobject]@{
                Tipo       = $_.Name
                Pedidos    = $_.Count
                Esperado   = $_.Group[0].Esperado
                Recibido   = (($_.Group | Group-Object Status | ForEach-Object { "$($_.Name) x$($_.Count)" }) -join ', ')
                'Ms prom'  = [math]::Round($ms.Average)
                'Ms max'   = $ms.Maximum
            }
        } | Format-Table -AutoSize | Out-String -Width 200 | Write-Host

        $total = $resultados.Count
        $con4xx = @($resultados | Where-Object { $_.Status -ge 400 -or $_.Status -eq 0 }).Count
        $raros = @($resultados | Where-Object { -not $_.Ok })
        Write-Host ("Total: {0} pedidos, {1} con 4xx/5xx ({2:N0}%)." -f $total, $con4xx, (100 * $con4xx / $total))
        if ($raros.Count -gt 0) { Write-Host "OJO: $($raros.Count) pedidos no devolvieron el status esperado (columna Recibido)." }
        Write-Host "En New Relic: APM > snippet-service-$Ambiente. Los datos tardan uno o dos minutos en aparecer."
    }
}
