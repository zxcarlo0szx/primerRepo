<#
.SYNOPSIS
    Deja listo el servidor para la instalación automática de software base.

.DESCRIPTION
    Ejecutar UNA VEZ, como administrador del dominio, en el servidor que tiene el recurso
    compartido de instaladores (pe-srv-dom4). Cada paso revisa si ya está hecho, así que se
    puede volver a ejecutar sin problema.

      1. Crea las subcarpetas _Script, _Logs, Office y Teams en el recurso compartido.
      2. Copia el script, apps.json y la configuración de Office.
      3. Da permisos al grupo "Equipos del dominio" (instaladores, logs y SAP).
      4. Descarga el instalador de Teams (si hay internet).
      5. Crea la OU Equipos-Nuevos.
      6. Crea la GPO con el script de inicio y sus ajustes, y la vincula a la OU.
      7. Opcional, con confirmación: redirige los equipos nuevos a la OU (redircmp).

    Con -Simular solo muestra lo que haría.

.EXAMPLE
    # Copiar la carpeta SoftwareBase al servidor (por ejemplo C:\Temp\SoftwareBase) y ejecutar:
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\Temp\SoftwareBase\Configurar-Servidor.ps1 -Simular
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\Temp\SoftwareBase\Configurar-Servidor.ps1
#>
[CmdletBinding()]
param(
    [string]$Recurso       = 'INSTALADORES DE INICIO DE SESION',
    [string]$ServidorSAP   = 'pe-sap-prd',
    [string]$RecursoSAP    = 'B1_SHR',
    [string]$NombreOU      = 'Equipos-Nuevos',
    [string]$NombreGPO     = 'Instalacion-Software-Base',
    [switch]$SobrescribirLista,
    [switch]$Simular
)

$ErrorActionPreference = 'Stop'
$Origen = $PSScriptRoot

function Paso  { param($t) Write-Host "`n=== $t ===" -ForegroundColor Cyan }
function Ok    { param($t) Write-Host "  [OK]    $t" -ForegroundColor Green }
function Info  { param($t) Write-Host "  [INFO]  $t" }
function Aviso { param($t) Write-Host "  [AVISO] $t" -ForegroundColor Yellow }
function Hacer {
    # Ejecuta la acción, o solo la describe en modo -Simular.
    param([string]$Descripcion, [scriptblock]$Accion)
    if ($Simular) { Write-Host "  [SIMULAR] $Descripcion" -ForegroundColor Magenta; return }
    & $Accion
    Ok $Descripcion
}

# ------------------------------------------------------------------ 0. comprobaciones
Paso '0. Comprobaciones'

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) { throw 'Abra PowerShell con "Ejecutar como administrador".' }

foreach ($m in 'ActiveDirectory', 'GroupPolicy', 'SmbShare') {
    if (-not (Get-Module -ListAvailable -Name $m)) { throw "Falta el módulo $m. Ejecute en el controlador de dominio o instale RSAT." }
    Import-Module $m
}

foreach ($f in 'Instalar-SoftwareBase.ps1', 'apps.json', 'Office\configuracion-office.xml') {
    if (-not (Test-Path (Join-Path $Origen $f))) { throw "No se encuentra $f junto a este script ($Origen)." }
}

$share = Get-SmbShare -Name $Recurso -ErrorAction SilentlyContinue
if (-not $share) { throw "El recurso '$Recurso' no existe en este servidor ($env:COMPUTERNAME). Ejecute el script en el servidor que lo comparte." }
$Base = $share.Path
$UNC  = "\\$env:COMPUTERNAME\$Recurso"

$dom       = Get-ADDomain
$sidEquipos = New-Object Security.Principal.SecurityIdentifier ("$($dom.DomainSID.Value)-515")
$grupo     = $sidEquipos.Translate([Security.Principal.NTAccount]).Value   # "Equipos del dominio" o "Domain Computers"

Info "Dominio:            $($dom.DNSRoot)"
Info "Recurso:            $UNC  ->  $Base"
Info "Grupo de equipos:   $grupo"
if ($Simular) { Aviso 'Modo SIMULAR: no se cambiará nada.' }

# ------------------------------------------------------------------ 1. carpetas
Paso '1. Carpetas'
foreach ($c in '_Script', '_Logs', 'Office', 'Teams') {
    $ruta = Join-Path $Base $c
    if (Test-Path $ruta) { Info "Ya existe $ruta" }
    else { Hacer "Creada $ruta" { New-Item -ItemType Directory -Path $ruta | Out-Null } }
}

# ------------------------------------------------------------------ 2. archivos
Paso '2. Archivos'
Hacer 'Copiado Instalar-SoftwareBase.ps1' { Copy-Item (Join-Path $Origen 'Instalar-SoftwareBase.ps1') (Join-Path $Base '_Script') -Force }
Hacer 'Copiado configuracion-office.xml'  { Copy-Item (Join-Path $Origen 'Office\configuracion-office.xml') (Join-Path $Base 'Office') -Force }

$destLista = Join-Path $Base '_Script\apps.json'
if ((Test-Path $destLista) -and -not $SobrescribirLista) {
    Info 'apps.json ya existe en el servidor; no se reemplaza (use -SobrescribirLista para reemplazarlo).'
} else {
    if (Test-Path $destLista) {
        Hacer 'Copia de seguridad del apps.json anterior' { Copy-Item $destLista ("$destLista.{0:yyyyMMdd-HHmmss}.bak" -f (Get-Date)) }
    }
    Hacer 'Copiado apps.json' { Copy-Item (Join-Path $Origen 'apps.json') $destLista -Force }
}

# ------------------------------------------------------------------ 3. permisos
Paso '3. Permisos para el grupo de equipos'
$acc = Get-SmbShareAccess -Name $Recurso | Where-Object { $_.AccountName -eq $grupo -and $_.AccessControlType -eq 'Allow' }
if ($acc -and $acc.AccessRight -in 'Change', 'Full') { Info "El recurso ya da '$($acc.AccessRight)' a $grupo" }
else { Hacer "Recurso compartido: Cambiar para $grupo" { Grant-SmbShareAccess -Name $Recurso -AccountName $grupo -AccessRight Change -Force | Out-Null } }

$sid = "*$($sidEquipos.Value)"
Hacer "NTFS: Lectura y ejecución en $Base" { icacls "$Base" /grant "${sid}:(OI)(CI)RX" | Out-Null }
Hacer "NTFS: Modificar en $Base\_Logs"     { icacls (Join-Path $Base '_Logs') /grant "${sid}:(OI)(CI)M" | Out-Null }

$uncSAP = "\\$ServidorSAP\$RecursoSAP"
try {
    $cim = New-CimSession -ComputerName $ServidorSAP
    $accSAP = Get-SmbShareAccess -CimSession $cim -Name $RecursoSAP | Where-Object { $_.AccountName -eq $grupo -and $_.AccessControlType -eq 'Allow' }
    if ($accSAP) { Info "$uncSAP ya da '$($accSAP.AccessRight)' a $grupo" }
    else { Hacer "Recurso $uncSAP : Lectura para $grupo" { Grant-SmbShareAccess -CimSession $cim -Name $RecursoSAP -AccountName $grupo -AccessRight Read -Force | Out-Null } }
    $rutaSAP = (Get-SmbShare -CimSession $cim -Name $RecursoSAP).Path
    Hacer "NTFS en ${ServidorSAP}: Lectura y ejecución en $rutaSAP" {
        Invoke-Command -ComputerName $ServidorSAP -ScriptBlock { param($p, $s) icacls "$p" /grant "${s}:(OI)(CI)RX" | Out-Null } -ArgumentList $rutaSAP, $sid
    }
    Remove-CimSession $cim
} catch {
    Aviso "No se pudieron revisar los permisos de $uncSAP desde aquí: $($_.Exception.Message)"
    Aviso "Hágalo a mano en $ServidorSAP : Lectura para '$grupo' en Compartir y en Seguridad."
}

# ------------------------------------------------------------------ 4. Teams
Paso '4. Instalador de Teams'
$teams = Join-Path $Base 'Teams\teamsbootstrapper.exe'
if (Test-Path $teams) { Info 'teamsbootstrapper.exe ya está.' }
else {
    try {
        Hacer 'Descargado teamsbootstrapper.exe' {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $tmp = Join-Path $env:TEMP 'teamsbootstrapper.exe'
            Invoke-WebRequest -Uri 'https://go.microsoft.com/fwlink/?linkid=2243204' -OutFile $tmp -UseBasicParsing
            $firma = Get-AuthenticodeSignature $tmp
            if ($firma.Status -ne 'Valid' -or $firma.SignerCertificate.Subject -notmatch 'Microsoft') {
                Remove-Item $tmp -Force
                throw 'El archivo descargado no tiene una firma válida de Microsoft.'
            }
            Move-Item $tmp $teams -Force
        }
    } catch {
        Aviso "No se pudo descargar Teams: $($_.Exception.Message)"
        Aviso "Descárguelo a mano (página de Microsoft 'Bulk deploy the new Microsoft Teams') y déjelo en $(Split-Path $teams)."
    }
}
if (-not (Test-Path (Join-Path $Base 'Office\setup.exe'))) {
    Aviso "Falta Office\setup.exe. Descargue la Office Deployment Tool, extraiga setup.exe y déjelo en $(Join-Path $Base 'Office')."
}

# ------------------------------------------------------------------ 5. OU
Paso '5. OU de equipos nuevos'
$ou = Get-ADOrganizationalUnit -SearchBase $dom.DistinguishedName -SearchScope OneLevel -Filter "Name -eq '$NombreOU'"
$dnOU = "OU=$NombreOU,$($dom.DistinguishedName)"
if ($ou) { Info "Ya existe $dnOU" }
else { Hacer "Creada la OU $dnOU" { New-ADOrganizationalUnit -Name $NombreOU -Path $dom.DistinguishedName -ProtectedFromAccidentalDeletion $true } }

# ------------------------------------------------------------------ 6. GPO
Paso '6. GPO'
$gpo = Get-GPO -Name $NombreGPO -ErrorAction SilentlyContinue
if ($gpo) { Info "Ya existe la GPO $NombreGPO" }
else { Hacer "Creada la GPO $NombreGPO" { $script:gpo = New-GPO -Name $NombreGPO -Comment 'Instala el software base al arrancar. Lista de programas: apps.json' } }

if (-not $Simular) {
    $gpo = Get-GPO -Name $NombreGPO
    # Esperar siempre a la red en el inicio del equipo y el inicio de sesión
    Set-GPRegistryValue -Guid $gpo.Id -Key 'HKLM\Software\Policies\Microsoft\Windows NT\CurrentVersion\Winlogon' -ValueName 'SyncForegroundPolicy' -Type DWord -Value 1 | Out-Null
    Ok 'Ajuste: esperar siempre a la red al iniciar'
    # Tiempo de espera máximo para scripts de directiva de grupo = 0 (sin límite)
    Set-GPRegistryValue -Guid $gpo.Id -Key 'HKLM\Software\Microsoft\Windows\CurrentVersion\Policies\System' -ValueName 'MaxGPOScriptWait' -Type DWord -Value 0 | Out-Null
    Ok 'Ajuste: sin límite de tiempo para scripts'

    # Script de inicio: se escribe scripts.ini en SYSVOL y se registra la extensión de scripts.
    $id      = "{$($gpo.Id.ToString().ToUpper())}"
    $rutaGPO = "\\$($dom.DNSRoot)\SYSVOL\$($dom.DNSRoot)\Policies\$id"
    $dirScr  = Join-Path $rutaGPO 'Machine\Scripts'
    New-Item -ItemType Directory -Path (Join-Path $dirScr 'Startup') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $dirScr 'Shutdown') -Force | Out-Null
    $param = "-NoProfile -ExecutionPolicy Bypass -File `"$UNC\_Script\Instalar-SoftwareBase.ps1`""
    $ini = "`r`n[Startup]`r`n0CmdLine=C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe`r`n0Parameters=$param`r`n"
    Set-Content -Path (Join-Path $dirScr 'scripts.ini') -Value $ini -Encoding Unicode -Force
    try { (Get-Item (Join-Path $dirScr 'scripts.ini') -Force).Attributes = 'Hidden' } catch { }

    $dnGPO = "CN=$id,CN=Policies,CN=System,$($dom.DistinguishedName)"
    $obj   = Get-ADObject -Identity $dnGPO -Properties gPCMachineExtensionNames, versionNumber
    $cse   = '[{42B5FAAE-6536-11D2-AE5A-0000F87571E3}{40B6664F-4972-11D1-A7CA-0000F87571E3}]'
    $lista = @()
    if ($obj.gPCMachineExtensionNames) { $lista = [regex]::Matches($obj.gPCMachineExtensionNames, '\[[^\]]+\]') | ForEach-Object Value }
    if ($lista -notcontains $cse) { $lista += $cse }
    $ext = ($lista | Sort-Object -Unique) -join ''

    $version = [int]$obj.versionNumber + 1          # parte de equipo = 16 bits bajos
    Set-ADObject -Identity $dnGPO -Replace @{ gPCMachineExtensionNames = $ext; versionNumber = $version }
    $gpt = Join-Path $rutaGPO 'GPT.INI'
    Set-Content -Path $gpt -Value "[General]`r`nVersion=$version`r`ndisplayName=$NombreGPO" -Encoding ASCII -Force
    Ok "Script de inicio: powershell.exe $param"
} else {
    Write-Host '  [SIMULAR] Ajustes: esperar a la red, sin límite de tiempo y script de inicio' -ForegroundColor Magenta
}

$vinculos = (Get-GPInheritance -Target $dnOU -ErrorAction SilentlyContinue).GpoLinks | Where-Object DisplayName -eq $NombreGPO
if ($vinculos) { Info "La GPO ya está vinculada a $dnOU" }
else { Hacer "GPO vinculada a $dnOU" { New-GPLink -Name $NombreGPO -Target $dnOU -LinkEnabled Yes | Out-Null } }

# ------------------------------------------------------------------ 7. redircmp
Paso '7. Contenedor por defecto de equipos nuevos'
$actual = $dom.ComputersContainer
if ($actual -eq $dnOU) { Info "Los equipos nuevos ya se crean en $dnOU" }
else {
    Info "Hoy los equipos nuevos se crean en: $actual"
    Info "Se cambiará a:                       $dnOU"
    Aviso 'Esto afecta a TODOS los equipos que se unan al dominio desde ahora.'
    if ($Simular) { Write-Host "  [SIMULAR] redircmp `"$dnOU`"" -ForegroundColor Magenta }
    else {
        $r = Read-Host '  ¿Aplicar el cambio ahora? (S/N)'
        if ($r -match '^[sS]') { & redircmp.exe $dnOU; Ok 'redircmp aplicado' }
        else { Aviso "No aplicado. Puede hacerlo luego con: redircmp `"$dnOU`"" }
    }
}

# ------------------------------------------------------------------ resumen
Paso 'Siguiente paso'
Write-Host @"
  Probar en un equipo piloto unido al dominio (PowerShell como administrador):

    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$UNC\_Script\Instalar-SoftwareBase.ps1" -Simular

  Para ver la GPO: gpmc.msc > $NombreGPO > pestaña Configuración.
  Logs de cada equipo: $UNC\_Logs
"@
