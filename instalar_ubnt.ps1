# instalar_ubnt.ps1 v2 - Configura la parte inalambrica en airOS 6.x (NanoStation loco M5)
# Uso: .\instalar_ubnt.ps1 [-Ip 192.168.1.20] [-Usuario ubnt]
# No cambia el modo AP/estacion, ni la IP, ni bridge/router: eso queda como este en la web.
param(
    [string]$Ip = "192.168.1.20",
    [string]$Usuario = "ubnt"
)
$ErrorActionPreference = "Stop"
$Pais = 840   # Estados Unidos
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
function Get-Valor([string]$Nombre) {
    $l = $cfg | Where-Object { $_.StartsWith("$Nombre=") } | Select-Object -First 1
    if ($null -eq $l) { return $null }
    return ($l -split '=', 2)[1]
}
function Read-Dato([string]$Pregunta, [string]$Patron, [string]$Ayuda) {
    while ($true) {
        $v = Read-Host "$Pregunta (Enter = no cambiar)"
        if ($v -eq "" -or $v -cmatch $Patron) { return $v }
        Write-Host "  Valor no valido: $Ayuda" -ForegroundColor Yellow
    }
}

# 1. Leer y respaldar en el PC
$cfg = @(Invoke-Equipo "cat /tmp/system.cfg")
if ($cfg.Count -lt 5 -or $null -eq (Get-Valor "radio.countrycode")) {
    Write-Host "No se pudo leer una configuracion valida. No se cambio nada." -ForegroundColor Red; exit 1
}
$rc = @(Invoke-Equipo "cat /etc/persistent/rc.poststart 2>/dev/null || true")
$dir = Join-Path $PSScriptRoot ("respaldo_" + (Get-Date -Format "yyyyMMdd_HHmmss"))
New-Item -ItemType Directory -Path $dir | Out-Null
[IO.File]::WriteAllText((Join-Path $dir "system.cfg"), (($cfg -join "`n") + "`n"))
[IO.File]::WriteAllText((Join-Path $dir "rc.poststart"), (($rc -join "`n") + "`n"))
Write-Host "Respaldo guardado en $dir (contiene claves: no lo comparta)." -ForegroundColor Green

# 2. No guardar encima de una configuracion con direcciones rotas
$rotas = @($cfg | Where-Object { $_ -match '=\d+(\.\d+){3}$' -and $_ -match '[=.]511(\.|$)' })
if ($rotas.Count -gt 0) {
    Write-Host "Direcciones IP danadas por el script anterior. Corrijalas en la web y repita:" -ForegroundColor Red
    $rotas | ForEach-Object { Write-Host "  $_" }; exit 1
}

# 3. Preguntar
$modo = Get-Valor "radio.1.mode"
if ($modo -eq "master") { $esAP = $true } elseif ($modo -eq "managed") { $esAP = $false }
else { Write-Host "Modo de radio no reconocido: '$modo'. No se cambio nada." -ForegroundColor Red; exit 1 }
Write-Host ("Modo detectado: " + $(if ($esAP) { "AP" } else { "Estacion" })) -ForegroundColor Cyan
$ssid  = Read-Dato "SSID" '^[A-Za-z0-9._-]{1,32}$' "1 a 32 letras, numeros, punto, guion o guion bajo"
$wpa   = Read-Dato "Clave WPA2" '^[A-Za-z0-9._-]{8,63}$' "8 a 63 letras, numeros, punto, guion o guion bajo"
$pot   = Read-Dato "Potencia en dBm, 1 a 23" '^([1-9]|1[0-9]|2[0-3])$' "numero de 1 a 23"
$canal = ""
if ($esAP) {
    # Con el pais en EE.UU. una frecuencia fuera de esta lista puede dejar el AP sin transmitir
    $actual = Get-Valor "radio.1.freq"
    Write-Host "Frecuencia actual: $actual"
    $canal = Read-Dato "Frecuencia: 5745, 5765, 5785, 5805 o 5825" '^(5745|5765|5785|5805|5825)$' "elija una de la lista"
}

# 4. Preparar cambios: solo ajustes exactos
$cambios = New-Object System.Collections.Generic.List[string]
$cambios.Add("setk radio.countrycode $Pais")
if ($null -ne (Get-Valor "radio.1.countrycode")) { $cambios.Add("setk radio.1.countrycode $Pais") }
$seg = if ($esAP) { "aaa.1" } else { "wpasupplicant.profile.1.network.1" }
if ($ssid) {
    $cambios.Add("setk wireless.1.ssid $ssid")
    if ($null -ne (Get-Valor "$seg.ssid")) { $cambios.Add("setk $seg.ssid $ssid") }
}
if ($wpa) {
    $k = if ($esAP) { "aaa.1.wpa.psk" } else { "$seg.psk" }
    if ($null -eq (Get-Valor $k)) { Write-Host "Active primero WPA2 en la web y repita. No se cambio nada." -ForegroundColor Red; exit 1 }
    $cambios.Add("setk $k $wpa")
}
if ($pot)   { $cambios.Add("setk radio.1.txpower $pot") }
if ($canal) { $cambios.Add("setk radio.1.freq $canal") }
if (-not $esAP -and $null -ne (Get-Valor "wireless.1.scan_list.status")) { $cambios.Add("setk wireless.1.scan_list.status disabled") }

# Quitar rc.poststart solo si es el script viejo; otros scripts propios se conservan
$viejo = ($rc -join "`n") -match 'setCountry|countrycode=511|ubnt_spectral'
$borrar = if ($viejo) { "rm -f /etc/persistent/rc.poststart" } else { ":" }

Write-Host "Cambios:" -ForegroundColor Cyan
foreach ($c in $cambios) { if ($c -match 'psk ') { Write-Host "  clave WPA2 nueva" } else { Write-Host ("  " + $c.Substring(5)) } }
if ($viejo) { Write-Host "  quitar el rc.poststart anterior" }
if ((Read-Host "Escriba SI para aplicar y reiniciar") -cne "SI") { Write-Host "Cancelado. No se cambio nada."; exit 0 }

# 5. Aplicar sobre una copia, validar, guardar y reiniciar
$remoto = @'
set -e
CFG=/tmp/system.cfg
NEW=/tmp/system.cfg.new
setk() {
  K=$(echo "$1" | sed 's/\./\\./g')
  grep -q "^$K=" $NEW || { echo "FALTA $1"; exit 1; }
  sed "s|^$K=.*|$1=$2|" $NEW > $NEW.2
  mv $NEW.2 $NEW
}
cp $CFG $NEW
__CAMBIOS__
[ $(wc -l < $CFG) -eq $(wc -l < $NEW) ]
cp $NEW $CFG
rm -f $NEW
__BORRAR__
cfgmtd -w -p /etc/
echo INSTALACION_OK
reboot
'@
$remoto = $remoto.Replace("__CAMBIOS__", ($cambios -join "`n")).Replace("__BORRAR__", $borrar)
$salida = @(Invoke-Equipo $remoto)
if ($salida -contains "INSTALACION_OK") {
    Write-Host "Listo. Espere unos 2 minutos y entre a https://$Ip" -ForegroundColor Green
} else {
    Write-Host "No se confirmo la instalacion. Salida del equipo:" -ForegroundColor Red
    $salida; exit 1
}
