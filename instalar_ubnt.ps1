# Configuración de ruta de plink.exe
$plink = ".\plink.exe"

# Solicitud interactiva de datos de conexión
$ipInput = Read-Host "IP del equipo Ubiquiti [192.168.1.20]"
$ip = if ([string]::IsNullOrWhiteSpace($ipInput)) { "192.168.1.20" } else { $ipInput.Trim() }

$usuarioInput = Read-Host "Usuario SSH [ubnt]"
$usuario = if ([string]::IsNullOrWhiteSpace($usuarioInput)) { "ubnt" } else { $usuarioInput.Trim() }

$securePassword = Read-Host "Contraseña SSH" -AsSecureString
$bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($securePassword)
try {
    $password = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
}
finally {
    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
}

if ([string]::IsNullOrEmpty($password)) {
    Write-Host "La contraseña no puede estar vacía." -ForegroundColor Red
    exit 1
}

# Contenido del script rc.poststart (con saltos de línea Unix \n)
$scriptContenido = @"
#!/bin/sh
insmod ubnt_spectral
iwpriv wifi0 setCountry UB
ifconfig wifi0 down
ifconfig ath0 down
sleep 5
rmmod ubnt_spectral
ap_freq=`$(cat /tmp/system.cfg | grep wireless.1.scan_list.channels | cut -d = -f 2)M
iwconfig ath0 freq `$ap_freq
ifconfig wifi0 up
ifconfig ath0 up
ap_gw=`$(cat /tmp/system.cfg | grep route.1.gateway | cut -d = -f 2)
route add default gw `$ap_gw ath0
echo "countrycode=511" > /var/etc/atheros.conf
sed -i 's/840/511/g' /tmp/system.cfg
sed -i 's/124/511/g' /tmp/system.cfg
echo '<option value="511">Compliance Test</option>' >> /var/etc/ccodes.inc
"@ -replace "`r`n", "`n"

# Comandos remotos: respaldar/eliminar rc.poststart viejo, escribir directo sin base64, guardar y reiniciar
$comandoRemoto = @"
set -e
rm -f /etc/persistent/rc.poststart.bak
if [ -f /etc/persistent/rc.poststart ]; then
    echo "Respaldando rc.poststart anterior en /tmp/rc.poststart.bak..."
    cp /etc/persistent/rc.poststart /tmp/rc.poststart.bak
    rm -f /etc/persistent/rc.poststart
fi
cat << 'EOF' > /etc/persistent/rc.poststart
$scriptContenido
EOF
chmod +x /etc/persistent/rc.poststart
cfgmtd -w -p /etc/
echo "=== LISTO, REINICIANDO EQUIPO ==="
reboot
"@ -replace "`r`n", "`n"

Write-Host "Conectando a $ip con usuario '$usuario'..." -ForegroundColor Cyan

# Aceptar la llave del host automáticamente ("echo y |") y ejecutar todo
echo y | & $plink -ssh "$usuario@$ip" -pw $password $comandoRemoto

# Limpiar variable en memoria al terminar
$password = $null

Write-Host "Proceso finalizado." -ForegroundColor Green