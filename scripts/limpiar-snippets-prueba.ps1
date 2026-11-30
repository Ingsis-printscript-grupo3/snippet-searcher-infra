# Deja al usuario de prueba con pocos snippets, para que "Renders the first snippets" (home.cy.ts) no falle:
# ese test pide entre 1 y 9 filas, y la tabla muestra 10 por pagina.
#
# Borra con DELETE /snippets/{id}, el mismo que usa la UI: asi se limpian tambien los permisos y el bucket.
# Solo toca los snippets que son DEL usuario (relation=OWNED), no los que le compartieron.
#
# Uso:
#   1. Entra a la app con el usuario de prueba. En las DevTools (F12) > Console:
#        localStorage.getItem('authAccessToken')
#      y copia el valor (sin comillas).
#   2. Primero mira que borraria (no borra nada):
#        .\limpiar-snippets-prueba.ps1 -BaseUrl https://TU-DOMINIO
#   3. Si esta bien, borra de verdad:
#        .\limpiar-snippets-prueba.ps1 -BaseUrl https://TU-DOMINIO -Apply
#
# En local, -BaseUrl http://localhost:8080 (snippet-service directo).
param(
    [Parameter(Mandatory = $true)] [string] $BaseUrl,
    [int] $Keep = 2,
    [switch] $Apply
)

$secure = Read-Host "Pega el access token del usuario de prueba" -AsSecureString
$token = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure))
$headers = @{ Authorization = "Bearer $token" }
$base = $BaseUrl.TrimEnd('/')

$snippets = @(Invoke-RestMethod -Uri "$base/snippets?relation=OWNED" -Headers $headers)
Write-Host "El usuario tiene $($snippets.Count) snippets propios. Se quedan $Keep."

if ($snippets.Count -le $Keep) {
    Write-Host "No hay nada para borrar."
    return
}

$toDelete = $snippets | Select-Object -Skip $Keep
Write-Host "Se quedan:"
$snippets | Select-Object -First $Keep | ForEach-Object { Write-Host "  $($_.name)" }
Write-Host "Se borran ($($toDelete.Count)):"
$toDelete | ForEach-Object { Write-Host "  $($_.name)" }

if (-not $Apply) {
    Write-Host "`nNo se borro nada. Para borrar, volve a correrlo con -Apply."
    return
}

foreach ($s in $toDelete) {
    Invoke-RestMethod -Method Delete -Uri "$base/snippets/$($s.id)" -Headers $headers | Out-Null
    Write-Host "Borrado: $($s.name)"
}

$left = @(Invoke-RestMethod -Uri "$base/snippets?relation=OWNED" -Headers $headers)
Write-Host "`nQuedaron $($left.Count) snippets propios."
