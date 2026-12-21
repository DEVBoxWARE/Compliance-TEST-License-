# restaurar_ubnt.ps1 - Quita rc.poststart y restaura el pais en airOS (NanoStation loco M5)
# Uso: .\restaurar_ubnt.ps1 [-Ip 192.168.1.20] [-Usuario ubnt] [-Pais 840]
param(
    [string]$Ip = "192.168.1.20",
    [string]$Usuario = "ubnt",
    [ValidateRange(1,510)][int]$Pais = 840   # 840 = Estados Unidos
)
$ErrorActionPreference = "Stop"
$plink = Join-Path $PSScriptRoot "plink.exe"
if (-not (Test-Path $plink)) { Write-Host "Falta plink.exe junto a este script." -ForegroundColor Red; exit 1 }

$segura = Read-Host "Clave de $Usuario@$Ip" -AsSecureString
$clave = (New-Object System.Net.NetworkCredential("", $segura)).Password

function Invoke-Equipo([string]$Texto) {
    # Los comandos van en un archivo: asi PowerShell no altera las comillas.
    $tmp = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($tmp, ($Texto -replace "`r`n", "`n"), [Text.Encoding]::ASCII)
        # La primera vez plink pregunta por la huella del equipo: revisela antes de aceptar.
        & $plink -ssh -pw $clave -m $tmp "$Usuario@$Ip"
    } finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
}

# 1. Respaldo en el PC (sobrevive al reinicio)
$dir = Join-Path $PSScriptRoot ("respaldo_" + (Get-Date -Format "yyyyMMdd_HHmmss"))
New-Item -ItemType Directory -Path $dir | Out-Null
$cfg = @(Invoke-Equipo "cat /tmp/system.cfg")
if ($cfg.Count -lt 20 -or -not ($cfg -match '^radio\.')) {
    Write-Host "No se pudo leer una configuracion valida. No se cambio nada." -ForegroundColor Red; exit 1
}
[IO.File]::WriteAllText((Join-Path $dir "system.cfg"), (($cfg -join "`n") + "`n"))
$rc = @(Invoke-Equipo "cat /etc/persistent/rc.poststart 2>/dev/null || true")
[IO.File]::WriteAllText((Join-Path $dir "rc.poststart"), (($rc -join "`n") + "`n"))
Write-Host "Respaldo guardado en $dir (contiene claves: no lo comparta)." -ForegroundColor Green

# 2. Mostrar posibles danos del reemplazo global 840/124 -> 511
$sospechosas = @($cfg | Where-Object { $_ -match '511' -and $_ -notmatch '^radio(\.\d+)?\.countrycode=' })
if ($sospechosas.Count -gt 0) {
    Write-Host "Estos ajustes contienen 511 y pueden estar danados. Reviselos en la web:" -ForegroundColor Yellow
    $sospechosas | ForEach-Object { Write-Host ("  " + ($_ -split '=', 2)[0]) }
}
if ((Read-Host "Escriba SI para restaurar y reiniciar") -cne "SI") { Write-Host "Cancelado. No se cambio nada."; exit 0 }

# 3. Cambiar solo la clave de pais, validar, guardar y reiniciar
$remoto = @'
set -e
CFG=/tmp/system.cfg
NEW=/tmp/system.cfg.new
grep -q '^radio\.countrycode=' $CFG
sed -e 's/^radio\.countrycode=.*/radio.countrycode=__PAIS__/' -e 's/^\(radio\.[0-9][0-9]*\.countrycode\)=.*/\1=__PAIS__/' $CFG > $NEW
[ $(wc -l < $CFG) -eq $(wc -l < $NEW) ]
grep -q '^radio\.countrycode=__PAIS__$' $NEW
cp $NEW $CFG
rm -f $NEW /etc/persistent/rc.poststart
cfgmtd -w -p /etc/
echo RESTAURACION_OK
reboot
'@ -replace '__PAIS__', "$Pais"
$salida = @(Invoke-Equipo $remoto)
if ($salida -contains "RESTAURACION_OK") {
    Write-Host "Listo. Espere unos 2 minutos y entre a https://$Ip" -ForegroundColor Green
} else {
    Write-Host "No se confirmo la restauracion. Salida del equipo:" -ForegroundColor Red
    $salida; exit 1
}
