<#
.SYNOPSIS
    Instala /etc/persistent/rc.poststart en un equipo Ubiquiti airOS (serie M, airOS 5.x/6.x)
    de forma segura y repetible.

.DESCRIPTION
    Qué hace, en orden:
      1. Comprueba plink.exe, conectividad y que el equipo sea compatible (wifi0, ubnt_spectral,
         /etc/persistent, cfgmtd). Si algo falta, se detiene SIN tocar el equipo.
      2. Descarga respaldos locales (carpeta .\respaldos):
           - system.cfg  (se puede restaurar desde la web: System > Upload Configuration)
           - rc.poststart anterior (si existía)
      3. Envía el script con "plink -m" (archivo, no línea de comandos: evita que PowerShell 5.1
         rompa las comillas). Lo escribe primero como rc.poststart.new, valida la sintaxis (sh -n)
         y el MD5, y solo entonces lo activa. Si algo falla, el rc.poststart anterior queda intacto.
      4. Guarda en flash (cfgmtd -w -p /etc/) y reinicia (salvo -SinReiniciar).
      5. Espera a que el equipo vuelva y muestra el log de arranque (/tmp/rc.poststart.log).

    Con -Desinstalar restaura el rc.poststart original (o lo borra si no había) y reinicia.

.EXAMPLE
    .\instalar_ubnt.ps1
.EXAMPLE
    .\instalar_ubnt.ps1 -Ip 192.168.1.21 -Password "OtraClave"
.EXAMPLE
    .\instalar_ubnt.ps1 -Desinstalar
#>
[CmdletBinding()]
param(
    [string]$Ip          = "192.168.1.20",
    [string]$Usuario     = "ubnt",
    [string]$Password    = "Ubiquiti..00",
    [int]   $Puerto      = 22,
    # Huella de la llave SSH del equipo (opcional). Si se indica, plink la exige y no pregunta.
    [string]$HostKey     = "",
    [ValidatePattern('^\d{1,4}$')]
    [string]$CountryCode = "511",
    [int]   $TimeoutSeg  = 120,
    [switch]$Desinstalar,
    [switch]$SinReiniciar,
    [switch]$SinVerificar
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

$Plink        = Join-Path $PSScriptRoot 'plink.exe'
$DirRespaldos = Join-Path $PSScriptRoot 'respaldos'
$Utf8SinBom   = New-Object System.Text.UTF8Encoding($false)
$Marca        = Get-Date -Format 'yyyyMMdd_HHmmss'

function Info($m)  { Write-Host $m -ForegroundColor Cyan }
function Ok($m)    { Write-Host $m -ForegroundColor Green }
function Aviso($m) { Write-Host $m -ForegroundColor Yellow }
function Fallo($m) { Write-Host $m -ForegroundColor Red; exit 1 }

# ---------------------------------------------------------------------------
# Utilidades
# ---------------------------------------------------------------------------

# Comillas correctas para la línea de comandos de Windows (reglas de CommandLineToArgvW)
function ConvertTo-ArgWin([string]$a) {
    if ($a -eq '') { return '""' }
    if ($a -notmatch '[\s"]') { return $a }
    $r = '"'; $bs = 0
    foreach ($ch in $a.ToCharArray()) {
        if ($ch -eq '\') { $bs++; continue }
        if ($ch -eq '"') { $r += ('\' * ($bs * 2 + 1)) + '"'; $bs = 0; continue }
        $r += ('\' * $bs) + $ch; $bs = 0
    }
    return $r + ('\' * ($bs * 2)) + '"'
}

# Ejecuta plink capturando stdout y stderr por separado (así los avisos de plink
# no ensucian los respaldos). Responde "y" a la llave del host y al aviso de
# cifrado antiguo que muestran los dropbear viejos de airOS.
function Invoke-Plink {
    param([string[]]$Opciones = @(), [string]$Comando = '')

    $lista = @('-ssh', '-P', "$Puerto", '-l', $Usuario, '-pw', $Password)
    if ($HostKey) { $lista += @('-hostkey', $HostKey) }
    $lista += $Opciones
    $lista += $Ip
    if ($Comando) { $lista += $Comando }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = $Plink
    $psi.Arguments              = ($lista | ForEach-Object { ConvertTo-ArgWin $_ }) -join ' '
    $psi.UseShellExecute        = $false
    $psi.RedirectStandardInput  = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding  = [System.Text.Encoding]::UTF8
    $psi.CreateNoWindow         = $true

    $p = [System.Diagnostics.Process]::Start($psi)
    $tOut = $p.StandardOutput.ReadToEndAsync()
    $tErr = $p.StandardError.ReadToEndAsync()
    $p.StandardInput.Write("y`ny`n")
    $p.StandardInput.Close()

    if (-not $p.WaitForExit($TimeoutSeg * 1000)) {
        try { $p.Kill() } catch {}
        return [pscustomobject]@{ Codigo = -1; Salida = ''; Error = "Tiempo de espera agotado ($TimeoutSeg s)" }
    }
    $p.WaitForExit()
    [pscustomobject]@{ Codigo = $p.ExitCode; Salida = $tOut.Result; Error = $tErr.Result }
}

# Ejecuta un script sh multilínea en el equipo usando "plink -m archivo".
function Invoke-Remoto([string]$ScriptSh) {
    $tmp = [System.IO.Path]::GetTempFileName()
    try {
        # LF y UTF-8 SIN BOM: un BOM o un \r rompen la primera línea en busybox
        [System.IO.File]::WriteAllText($tmp, $ScriptSh.Replace("`r", ''), $Utf8SinBom)
        Invoke-Plink -Opciones @('-m', $tmp)
    } finally {
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
}

function Test-Ping([string]$h) {
    try { return [bool](Test-Connection -ComputerName $h -Count 1 -Quiet -ErrorAction Stop) } catch { return $false }
}

function Wait-Equipo {
    Info "Esperando a que $Ip se reinicie..."
    $t = 0
    while ($t -lt 40 -and (Test-Ping $Ip)) { Start-Sleep 2; $t += 2 }
    $t = 0
    while ($t -lt 300 -and -not (Test-Ping $Ip)) { Start-Sleep 3; $t += 3 }
    if (-not (Test-Ping $Ip)) { Aviso "El equipo no respondió al ping en 5 minutos."; return $false }
    Info "Responde al ping; esperando a que termine el arranque..."
    Start-Sleep 25
    return $true
}

# ---------------------------------------------------------------------------
# Contenido de /etc/persistent/rc.poststart (literal: comillas simples, sin escapes)
# Idempotente: si se ejecuta más de una vez no duplica ni corrompe nada.
# ---------------------------------------------------------------------------
$rcPoststart = @'
#!/bin/sh
# rc.poststart - instalado por instalar_ubnt.ps1
# Idempotente: se puede ejecutar varias veces sin duplicar ni romper nada.
CC=__CC__
CFG=/tmp/system.cfg
LOG=/tmp/rc.poststart.log

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"
    logger -t rc.poststart "$*" 2>/dev/null
}

# Lee una clave exacta de system.cfg (la clave se pasa con los puntos escapados)
getcfg() {
    grep "^$1=" "$CFG" 2>/dev/null | head -n 1 | cut -d= -f2-
}

log "inicio (CC=$CC)"

# 1) Esperar a que el driver cree las interfaces (max 30 s)
n=0
while [ $n -lt 30 ]; do
    ifconfig wifi0 >/dev/null 2>&1 && ifconfig ath0 >/dev/null 2>&1 && break
    n=$((n + 1))
    sleep 1
done
if ! ifconfig wifi0 >/dev/null 2>&1 || ! ifconfig ath0 >/dev/null 2>&1; then
    log "ERROR: wifi0/ath0 no existen; no se modifica nada"
    exit 0
fi

# 2) Cambio de dominio con ubnt_spectral
lsmod 2>/dev/null | grep -q '^ubnt_spectral' && rmmod ubnt_spectral 2>/dev/null
if ! insmod ubnt_spectral >>"$LOG" 2>&1; then
    log "ERROR: no se pudo cargar ubnt_spectral; no se modifica nada"
    exit 0
fi
iwpriv wifi0 setCountry UB >>"$LOG" 2>&1 || log "AVISO: setCountry devolvio error"
ifconfig ath0 down
ifconfig wifi0 down
sleep 5
rmmod ubnt_spectral >>"$LOG" 2>&1

# 3) Frecuencia: primer canal de scan_list; si no hay, radio.1.freq
FREQ=$(getcfg 'wireless\.1\.scan_list\.channels' | cut -d, -f1 | tr -cd '0-9')
[ -n "$FREQ" ] || FREQ=$(getcfg 'radio\.1\.freq' | tr -cd '0-9')
if [ -n "$FREQ" ] && [ "$FREQ" -gt 0 ]; then
    iwconfig ath0 freq "${FREQ}M" >>"$LOG" 2>&1 || log "AVISO: no se pudo fijar ${FREQ}M"
else
    log "AVISO: sin frecuencia en system.cfg; se deja la del driver"
fi
ifconfig wifi0 up
ifconfig ath0 up
sleep 3

# 4) Ruta por defecto solo si se perdio (no se duplica ni se fuerza ath0)
GW=$(getcfg 'route\.1\.gateway' | tr -cd '0-9.')
if [ -n "$GW" ] && [ "$GW" != "0.0.0.0" ]; then
    if route -n 2>/dev/null | grep -q '^0\.0\.0\.0'; then
        log "ruta por defecto ya existe; no se toca"
    elif route add default gw "$GW" >>"$LOG" 2>&1; then
        log "ruta por defecto via $GW"
    else
        log "AVISO: no se pudo agregar ruta via $GW"
    fi
fi

# 5) atheros.conf: cambiar SOLO la linea countrycode, conservando el resto
AC=/var/etc/atheros.conf
if [ -f "$AC" ] && grep -q '^countrycode=' "$AC"; then
    sed -i "s/^countrycode=.*/countrycode=$CC/" "$AC"
else
    echo "countrycode=$CC" >> "$AC"
fi

# 6) system.cfg en RAM: cambiar SOLO las claves de pais (no cualquier "840"/"124")
if [ -f "$CFG" ]; then
    [ -f /tmp/system.cfg.antes ] || cp "$CFG" /tmp/system.cfg.antes
    sed -i -e "s/^radio\.countrycode=.*/radio.countrycode=$CC/" \
           -e "s/^radio\.1\.countrycode=.*/radio.1.countrycode=$CC/" "$CFG"
fi

# 7) Opcion en el desplegable de la web, una sola vez y solo si el archivo existe
CI=/var/etc/ccodes.inc
if [ -f "$CI" ] && ! grep -q "value=\"$CC\"" "$CI"; then
    echo "<option value=\"$CC\">Compliance Test</option>" >> "$CI"
fi

log "fin"
exit 0
'@

$rcPoststart = $rcPoststart.Replace("`r", '').Replace('__CC__', $CountryCode).TrimEnd("`n") + "`n"

# Solo ASCII dentro del equipo (evita problemas de codificación y de MD5)
if ($rcPoststart -match '[^\x00-\x7F]') { Fallo "El contenido de rc.poststart tiene caracteres no ASCII." }

$md5 = [System.Security.Cryptography.MD5]::Create()
$md5Local = -join ($md5.ComputeHash([System.Text.Encoding]::ASCII.GetBytes($rcPoststart)) |
                   ForEach-Object { $_.ToString('x2') })

$lineaReinicio = if ($SinReiniciar) { 'echo SIN_REINICIO' } else { 'reboot' }

# ---------------------------------------------------------------------------
# Scripts remotos
# ---------------------------------------------------------------------------
$scriptDiagnostico = @'
[ -d /etc/persistent ] && echo PERSIST=si || echo PERSIST=no
which cfgmtd >/dev/null 2>&1 && echo CFGMTD=si || echo CFGMTD=no
ifconfig wifi0 >/dev/null 2>&1 && echo WIFI0=si || echo WIFI0=no
M=$(find /lib/modules -name 'ubnt_spectral*' 2>/dev/null | head -n 1)
[ -n "$M" ] && echo SPECTRAL=si || echo SPECTRAL=no
[ -f /etc/persistent/rc.poststart ] && echo RCPREVIO=si || echo RCPREVIO=no
echo VERSION=$(cat /etc/version 2>/dev/null)
'@

$scriptInstalar = @'
P=/etc/persistent
F=$P/rc.poststart
T=$P/rc.poststart.new
[ -d "$P" ] || { echo ERROR_NO_PERSISTENT; exit 10; }
# Respaldo en el equipo SOLO la primera vez (conserva el original verdadero)
if [ -f "$F" ] && [ ! -f "$P/rc.poststart.orig" ]; then
    cp "$F" "$P/rc.poststart.orig" || { echo ERROR_RESPALDO; exit 11; }
fi
rm -f "$T"
cat > "$T" << '__RCPS_EOF__'
'@ + "`n" + $rcPoststart + @'
__RCPS_EOF__
if ! sh -n "$T"; then echo ERROR_SINTAXIS; rm -f "$T"; exit 12; fi
SUM=$(md5sum "$T" | cut -d' ' -f1)
if [ "$SUM" != "__MD5__" ]; then echo "ERROR_MD5 $SUM"; rm -f "$T"; exit 13; fi
mv -f "$T" "$F" && chmod 755 "$F" || { echo ERROR_MV; exit 14; }
cfgmtd -w -p /etc/ >/dev/null 2>&1 || { echo ERROR_CFGMTD; exit 15; }
sync
echo OK_INSTALADO
__REBOOT__
'@
$scriptInstalar = $scriptInstalar.Replace('__MD5__', $md5Local).Replace('__REBOOT__', $lineaReinicio)

$scriptDesinstalar = @'
P=/etc/persistent
if [ -f "$P/rc.poststart.orig" ]; then
    mv -f "$P/rc.poststart.orig" "$P/rc.poststart" && echo RESTAURADO_ORIGINAL
else
    rm -f "$P/rc.poststart" && echo ELIMINADO
fi
rm -f "$P/rc.poststart.new" "$P/rc.poststart.bak"
cfgmtd -w -p /etc/ >/dev/null 2>&1 || { echo ERROR_CFGMTD; exit 15; }
sync
echo OK_DESINSTALADO
__REBOOT__
'@
$scriptDesinstalar = $scriptDesinstalar.Replace('__REBOOT__', $lineaReinicio)

# ---------------------------------------------------------------------------
# 1) Comprobaciones previas (no modifican nada)
# ---------------------------------------------------------------------------
if (-not (Test-Path $Plink)) { Fallo "No se encontró plink.exe en $PSScriptRoot" }
if (-not (Test-Ping $Ip)) { Aviso "$Ip no responde al ping (puede estar filtrado); se intenta SSH igual." }

Info "Conectando a $Ip y revisando compatibilidad..."
$diag = Invoke-Remoto $scriptDiagnostico
if ($diag.Codigo -ne 0 -or $diag.Salida -notmatch 'PERSIST=') {
    Write-Host $diag.Error
    Fallo "No se pudo conectar por SSH (usuario, clave, puerto o llave del host)."
}
$d = @{}
foreach ($l in ($diag.Salida -split "`n")) { if ($l -match '^(\w+)=(.*)$') { $d[$matches[1]] = $matches[2].Trim() } }
Info ("Firmware: " + $d['VERSION'])

if (-not $Desinstalar) {
    if ($d['PERSIST']  -ne 'si') { Fallo "El equipo no tiene /etc/persistent (¿no es airOS?). No se tocó nada." }
    if ($d['CFGMTD']   -ne 'si') { Fallo "El equipo no tiene cfgmtd. No se tocó nada." }
    if ($d['WIFI0']    -ne 'si') { Fallo "No existe wifi0 (¿airOS 8 / AC?). Este método no aplica. No se tocó nada." }
    if ($d['SPECTRAL'] -ne 'si') { Fallo "No existe el módulo ubnt_spectral en este firmware. No se tocó nada." }
}

# ---------------------------------------------------------------------------
# 2) Respaldos locales
# ---------------------------------------------------------------------------
New-Item -ItemType Directory -Path $DirRespaldos -Force | Out-Null
$base = Join-Path $DirRespaldos ("{0}_{1}" -f ($Ip -replace '[^0-9A-Za-z]', '-'), $Marca)

$cfg = Invoke-Plink -Comando 'cat /tmp/system.cfg'
if ($cfg.Codigo -ne 0 -or $cfg.Salida -notmatch 'radio\.') { Fallo "No se pudo respaldar system.cfg. No se tocó nada." }
[System.IO.File]::WriteAllText("${base}_system.cfg", $cfg.Salida, $Utf8SinBom)
Ok "Respaldo: ${base}_system.cfg"

if ($d['RCPREVIO'] -eq 'si') {
    $rcv = Invoke-Plink -Comando 'cat /etc/persistent/rc.poststart'
    [System.IO.File]::WriteAllText("${base}_rc.poststart", $rcv.Salida, $Utf8SinBom)
    Ok "Respaldo: ${base}_rc.poststart"
}

# ---------------------------------------------------------------------------
# 3) Instalar o desinstalar
# ---------------------------------------------------------------------------
if ($Desinstalar) {
    Info "Desinstalando rc.poststart..."
    $r = Invoke-Remoto $scriptDesinstalar
    $marcaOk = 'OK_DESINSTALADO'
} else {
    Info "Instalando rc.poststart (MD5 $md5Local)..."
    $r = Invoke-Remoto $scriptInstalar
    $marcaOk = 'OK_INSTALADO'
}

$r.Salida -split "`n" | Where-Object { $_.Trim() } | ForEach-Object { Write-Host "  equipo> $_" }

# El reinicio corta la sesión, así que el éxito se decide por la marca, no por el código de salida
if ($r.Salida -notmatch $marcaOk) {
    if ($r.Error) { Write-Host $r.Error }
    Fallo "La operación no se completó. El rc.poststart anterior sigue intacto en el equipo."
}
Ok "Guardado en flash correctamente."

if ($SinReiniciar) { Aviso "No se reinició (-SinReiniciar). Los cambios aplican en el próximo arranque."; exit 0 }
if ($Desinstalar -or $SinVerificar) { Ok "Equipo reiniciando. Proceso finalizado."; exit 0 }

# ---------------------------------------------------------------------------
# 4) Verificación tras el reinicio
# ---------------------------------------------------------------------------
if (Wait-Equipo) {
    $v = Invoke-Plink -Comando 'cat /tmp/rc.poststart.log 2>/dev/null; grep countrycode /tmp/system.cfg; iwconfig ath0 2>/dev/null | grep -i freq'
    Info "Estado tras el arranque:"
    $v.Salida -split "`n" | Where-Object { $_.Trim() } | ForEach-Object { Write-Host "  equipo> $_" }
    if ($v.Salida -match 'ERROR') { Aviso "El log muestra errores; revisa arriba." } else { Ok "Proceso finalizado." }
}
