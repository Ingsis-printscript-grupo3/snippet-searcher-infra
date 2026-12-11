# Existe por un solo motivo: el test de Cypress "Renders the first snippets" (home.cy.ts) pide que
# el usuario de prueba tenga entre 1 y 9 snippets, y la tabla muestra 10 por pagina.
# Borra con DELETE /snippets/{id}, el mismo que usa la UI, y solo los del usuario (relation=OWNED).
#
# El token sale de la consola del navegador: localStorage.getItem('authAccessToken')
# Para ver que borraria, sin borrar:
#   .\limpiar-snippets-prueba.ps1 -BaseUrl https://TU-DOMINIO
# Para borrar de verdad, agregarle -Apply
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
