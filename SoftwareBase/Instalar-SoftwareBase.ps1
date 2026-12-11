<#
.SYNOPSIS
    Instala el software base de la empresa en equipos unidos al dominio.

.DESCRIPTION
    Pensado para ejecutarse como script de inicio de equipo (GPO), con la cuenta SYSTEM,
    cada vez que el equipo arranca.

    1. Lee la lista de programas desde apps.json.
    2. Si este equipo ya completó la misma versión de la lista, termina sin hacer nada.
    3. Por cada programa marcado con "Instalar": true que aplique a este equipo:
         - si ya está instalado, lo salta;
         - si no, lo instala en silencio (WinGet, MSI o EXE) y valida el código de salida;
         - si falla, reintenta y, si vuelve a fallar, lo anota como ERROR.
    4. Guarda un log local y una copia en la carpeta de logs del servidor.
    5. Deja una marca en el registro para no repetir el trabajo en el siguiente arranque.

    Para agregar o quitar programas solo se edita apps.json (ver GUIA.md).

.PARAMETER Config
    Ruta de apps.json. Por defecto, el que está junto a este script.

.PARAMETER Simular
    Muestra qué haría en este equipo, sin instalar nada ni dejar marca.

.PARAMETER Forzar
    Revisa todas las apps aunque el equipo ya esté marcado como completado.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File \\servidor\Software$\_Script\Instalar-SoftwareBase.ps1 -Simular
#>
[CmdletBinding()]
param(
    [string]$Config = (Join-Path $PSScriptRoot 'apps.json'),
    [switch]$Simular,
    [switch]$Forzar
)

$ErrorActionPreference = 'Stop'
$Equipo      = $env:COMPUTERNAME
$Inicio      = Get-Date
$CarpetaBase = Join-Path $env:ProgramData 'SoftwareBase'
$CarpetaLog  = Join-Path $CarpetaBase 'Logs'
$ArchivoLog  = Join-Path $CarpetaLog ('{0}_{1:yyyyMMdd_HHmmss}.log' -f $Equipo, $Inicio)
$ClaveMarca  = 'HKLM:\SOFTWARE\SoftwareBase'

# Códigos de salida que se consideran éxito.
#   0           correcto
#   3010, 1641  correcto, requiere reinicio (MSI)
#  -1978335189  WinGet: no hay actualización aplicable (ya está al día)
#  -1978335135  WinGet: el paquete ya está instalado
$CodigosExitoBase = @(0, 3010, 1641, -1978335189, -1978335135)
$CodigosReinicio  = @(3010, 1641)

# ---------------------------------------------------------------- utilidades

function Write-Log {
    param(
        [Parameter(Mandatory)][string]$Mensaje,
        [ValidateSet('INFO', 'OK', 'AVISO', 'ERROR')][string]$Nivel = 'INFO'
    )
    if (-not (Test-Path $CarpetaLog)) { New-Item -ItemType Directory -Path $CarpetaLog -Force | Out-Null }
    $linea = '{0:yyyy-MM-dd HH:mm:ss} [{1,-5}] {2}' -f (Get-Date), $Nivel, $Mensaje
    Add-Content -Path $ArchivoLog -Value $linea -Encoding UTF8
    Write-Host $linea
}

function Get-Valor {
    # Lee una propiedad opcional de la app; si no existe devuelve el valor por defecto.
    param($Objeto, [string]$Nombre, $PorDefecto = $null)
    $p = $Objeto.PSObject.Properties[$Nombre]
    if ($p -and $null -ne $p.Value -and "$($p.Value)" -ne '') { return $p.Value }
    return $PorDefecto
}

function Expand-Ruta {
    # Reemplaza {Carpeta} por la carpeta de instaladores y expande variables como %ProgramFiles%.
    param([string]$Texto)
    if (-not $Texto) { return $Texto }
    $t = $Texto.Replace('{Carpeta}', $script:CarpetaInstaladores)
    return [Environment]::ExpandEnvironmentVariables($t)
}

function Resolve-Instalador {
    # "Archivo" puede ser relativo a CarpetaInstaladores (Office\setup.exe)
    # o una ruta completa a otro servidor (\\192.168.10.15\b1_shr\...\setup.exe).
    param([string]$Archivo)
    $a = Expand-Ruta $Archivo
    if ([System.IO.Path]::IsPathRooted($a)) { return $a }
    return (Join-Path $script:CarpetaInstaladores $a)
}

function Test-AplicaAlEquipo {
    param($App)
    $patrones = @(Get-Valor $App 'SoloEquipos' @())
    if ($patrones.Count -eq 0) { return $true }
    foreach ($p in $patrones) { if ($Equipo -like $p) { return $true } }
    return $false
}

function Test-Instalada {
    param($App)
    $det = Get-Valor $App 'Deteccion'
    if (-not $det) { return $false }
    $valor = Expand-Ruta $det.Valor
    try {
    switch ($det.Tipo) {
        'Registro' {
            $rutas = @(
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
            )
            $hallado = Get-ItemProperty -Path $rutas -ErrorAction SilentlyContinue |
                Where-Object { $_.PSObject.Properties['DisplayName'] -and $_.DisplayName -like $valor }
            return [bool]$hallado
        }
        'Archivo' { return (Test-Path -LiteralPath $valor) }
        'Appx' {
            $hallado = Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -like $valor }
            return [bool]$hallado
        }
        default {
            Write-Log "Tipo de detección desconocido '$($det.Tipo)' en '$($App.Nombre)'. Use Registro, Archivo o Appx." 'AVISO'
            return $false
        }
    }
    } catch {
        Write-Log "No se pudo comprobar si '$($App.Nombre)' está instalada: $($_.Exception.Message)" 'AVISO'
        return $false
    }
}

function Get-RutaWinget {
    # Como SYSTEM, winget no está en el PATH: se busca dentro de WindowsApps.
    $cmd = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidatos = Get-ChildItem -Path "$env:ProgramFiles\WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe" -ErrorAction SilentlyContinue
    if (-not $candidatos) { return $null }
    $mejor = $candidatos | Sort-Object -Descending -Property @{ Expression = {
        try { [version](($_.Directory.Name -split '_')[1]) } catch { [version]'0.0' }
    } } | Select-Object -First 1
    return $mejor.FullName
}

function Invoke-Proceso {
    param(
        [Parameter(Mandatory)][string]$Archivo,
        [string]$Argumentos,
        [int]$TiempoMaximoMin = 30,
        [string]$Directorio
    )
    $p = @{ FilePath = $Archivo; PassThru = $true; WindowStyle = 'Hidden' }
    if ($Argumentos) { $p.ArgumentList = $Argumentos }
    if ($Directorio) { $p.WorkingDirectory = $Directorio }
    $proc = Start-Process @p
    $null = $proc.Handle   # necesario para que ExitCode quede disponible
    if (-not $proc.WaitForExit($TiempoMaximoMin * 60 * 1000)) {
        try { $proc.Kill() } catch { }
        Write-Log "Se superó el tiempo máximo de $TiempoMaximoMin min; se detuvo el proceso." 'AVISO'
        return -999
    }
    return [int]$proc.ExitCode
}

function Install-App {
    param($App)
    $metodo  = Get-Valor $App 'Metodo' 'winget'
    $tiempo  = [int](Get-Valor $App 'TiempoMaximoMin' 30)
    $extra   = Expand-Ruta (Get-Valor $App 'Argumentos' '')
    $nombreSeguro = ($App.Nombre -replace '[^\w\-]', '_')

    switch ($metodo) {
        'winget' {
            if (-not $script:Winget) {
                Write-Log "WinGet no está disponible en este equipo; no se puede instalar '$($App.Nombre)'." 'ERROR'
                return -998
            }
            $a = "install --id `"$($App.Id)`" --exact --source winget --silent --accept-package-agreements --accept-source-agreements --disable-interactivity"
            $alcance = Get-Valor $App 'Alcance' 'machine'
            if ($alcance -ne 'ninguno') { $a += " --scope $alcance" }
            if ($extra) { $a += " $extra" }
            return Invoke-Proceso -Archivo $script:Winget -Argumentos $a -TiempoMaximoMin $tiempo -Directorio (Split-Path $script:Winget)
        }
        'msi' {
            $ruta = Resolve-Instalador $App.Archivo
            if (-not (Test-Path -LiteralPath $ruta)) { Write-Log "No se encontró el instalador: $ruta" 'ERROR'; return -997 }
            $logMsi = Join-Path $CarpetaLog "$nombreSeguro-msi.log"
            $a = "/i `"$ruta`" /qn /norestart $extra /L*v `"$logMsi`""
            return Invoke-Proceso -Archivo "$env:SystemRoot\System32\msiexec.exe" -Argumentos $a -TiempoMaximoMin $tiempo
        }
        'exe' {
            $ruta = Resolve-Instalador $App.Archivo
            if (-not (Test-Path -LiteralPath $ruta)) { Write-Log "No se encontró el instalador: $ruta" 'ERROR'; return -997 }
            return Invoke-Proceso -Archivo $ruta -Argumentos $extra -TiempoMaximoMin $tiempo -Directorio (Split-Path $ruta)
        }
        default {
            Write-Log "Método '$metodo' no válido en '$($App.Nombre)'. Use winget, msi o exe." 'ERROR'
            return -996
        }
    }
}

# ---------------------------------------------------------------- configuración

try {
    $cfg = Get-Content -Path $Config -Raw -Encoding UTF8 | ConvertFrom-Json
} catch {
    Write-Log "No se pudo leer la configuración '$Config': $($_.Exception.Message)" 'ERROR'
    exit 1
}

$script:CarpetaInstaladores = $cfg.CarpetaInstaladores
$CarpetaLogsRed = Get-Valor $cfg 'CarpetaLogs'
$Reintentos     = [int](Get-Valor $cfg 'Reintentos' 1)
$VersionLista   = "$($cfg.Version)"

# Si este equipo ya terminó esta misma versión de la lista, no hay nada que hacer.
$marca = Get-ItemProperty -Path $ClaveMarca -ErrorAction SilentlyContinue
if (-not $Forzar -and -not $Simular -and $marca -and
    $marca.Estado -eq 'Completado' -and $marca.Version -eq $VersionLista) {
    exit 0
}

Write-Log "==== Software base | Equipo: $Equipo | Lista versión: $VersionLista | Usuario: $env:USERNAME ===="
if ($Simular) { Write-Log 'Modo SIMULAR: no se instalará nada.' 'AVISO' }

# Esperar a que la carpeta de instaladores esté accesible (la red puede tardar al arrancar).
$intentos = 0
while (-not (Test-Path -LiteralPath $script:CarpetaInstaladores)) {
    $intentos++
    if ($intentos -gt 10) {
        Write-Log "No hay acceso a $($script:CarpetaInstaladores) tras 5 minutos. Revise la red y los permisos de 'Equipos del dominio'." 'ERROR'
        exit 1
    }
    Write-Log "Sin acceso a $($script:CarpetaInstaladores); nuevo intento en 30 s ($intentos/10)." 'AVISO'
    Start-Sleep -Seconds 30
}

$script:Winget = Get-RutaWinget
if ($script:Winget) {
    Write-Log "WinGet encontrado: $($script:Winget)"
    if (-not $Simular) {
        $codigo = Invoke-Proceso -Archivo $script:Winget -Argumentos 'source update --disable-interactivity' -TiempoMaximoMin 5 -Directorio (Split-Path $script:Winget)
        Write-Log "Actualización de fuentes de WinGet: código $codigo"
    }
} else {
    Write-Log 'WinGet no está disponible; las apps con Metodo "winget" fallarán. Use msi o exe como alternativa.' 'AVISO'
}

# ---------------------------------------------------------------- instalación

$resultados = @()
$requiereReinicio = $false

foreach ($app in $cfg.Aplicaciones) {
    $nombre = $app.Nombre
    $estado = ''

    if (-not (Get-Valor $app 'Instalar' $false)) {
        $estado = 'NO SELECCIONADA'
    } elseif (-not (Test-AplicaAlEquipo $app)) {
        $estado = 'NO APLICA'
    } elseif (Test-Instalada $app) {
        $estado = 'YA INSTALADA'
    } elseif ($Simular) {
        $estado = 'SE INSTALARÍA'
    } else {
        $exitos = @($CodigosExitoBase) + @(Get-Valor $app 'CodigosExito' @())
        $estado = 'ERROR'
        for ($i = 0; $i -le $Reintentos; $i++) {
            if ($i -gt 0) { Write-Log "Reintento $i de $Reintentos para '$nombre'." 'AVISO' }
            Write-Log "Instalando '$nombre'..."
            try {
                $codigo = Install-App $app
            } catch {
                Write-Log "Excepción al instalar '$nombre': $($_.Exception.Message)" 'ERROR'
                $codigo = -995
            }
            if ($exitos -contains $codigo) {
                if ($CodigosReinicio -contains $codigo) { $requiereReinicio = $true }
                if ((Get-Valor $app 'Deteccion') -and -not (Test-Instalada $app)) {
                    Write-Log "'$nombre' terminó con código $codigo pero no se detecta instalada. Revise el campo Deteccion." 'ERROR'
                } else {
                    $estado = 'OK'
                    break
                }
            } else {
                Write-Log "'$nombre' terminó con código $codigo." 'AVISO'
            }
        }
    }

    $nivel = switch ($estado) { 'OK' { 'OK' } 'ERROR' { 'ERROR' } default { 'INFO' } }
    Write-Log ("{0,-35} {1}" -f $nombre, $estado) $nivel
    $resultados += [pscustomobject]@{ App = $nombre; Estado = $estado }
}

# ---------------------------------------------------------------- resumen

$errores = @($resultados | Where-Object Estado -eq 'ERROR')
$estadoFinal = if ($errores.Count -eq 0) { 'Completado' } else { 'ConErrores' }
$duracion = [int]((Get-Date) - $Inicio).TotalMinutes

Write-Log "==== Resultado: $estadoFinal | Errores: $($errores.Count) | Duración: $duracion min ====" $(if ($errores.Count) { 'ERROR' } else { 'OK' })

if (-not $Simular) {
    if (-not (Test-Path $ClaveMarca)) { New-Item -Path $ClaveMarca -Force | Out-Null }
    Set-ItemProperty -Path $ClaveMarca -Name Estado  -Value $estadoFinal
    Set-ItemProperty -Path $ClaveMarca -Name Version -Value $VersionLista
    Set-ItemProperty -Path $ClaveMarca -Name Fecha   -Value ('{0:yyyy-MM-dd HH:mm}' -f (Get-Date))
    Set-ItemProperty -Path $ClaveMarca -Name Errores -Value (($errores | ForEach-Object App) -join ', ')
}

# Copia del log y fila de resumen en el servidor.
if ($CarpetaLogsRed -and -not $Simular) {
    try {
        Copy-Item -Path $ArchivoLog -Destination (Join-Path $CarpetaLogsRed "$Equipo.log") -Force
        $fila = [pscustomobject]@{
            Fecha   = '{0:yyyy-MM-dd HH:mm}' -f (Get-Date)
            Equipo  = $Equipo
            Version = $VersionLista
            Estado  = $estadoFinal
            Errores = ($errores | ForEach-Object App) -join ' | '
        }
        $fila | Export-Csv -Path (Join-Path $CarpetaLogsRed 'resumen.csv') -Append -NoTypeInformation -Encoding UTF8 -Delimiter ';'
    } catch {
        Write-Log "No se pudo copiar el log a $CarpetaLogsRed : $($_.Exception.Message)" 'AVISO'
    }
}

if ($requiereReinicio -and -not $Simular -and (Get-Valor $cfg 'ReiniciarSiHaceFalta' $false)) {
    Write-Log 'Una instalación pidió reinicio. El equipo se reiniciará en 60 segundos.' 'AVISO'
    & "$env:SystemRoot\System32\shutdown.exe" /r /t 60 /c "Software base instalado. Reinicio necesario." | Out-Null
}

if ($errores.Count) { exit 1 } else { exit 0 }
