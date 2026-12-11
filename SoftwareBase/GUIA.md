# Software base automático al unir un equipo al dominio

Cuando un equipo nuevo se une al dominio y se reinicia, una GPO ejecuta `Instalar-SoftwareBase.ps1` como SYSTEM. El script instala los programas marcados en `apps.json`, salta los que ya están instalados y deja un log en el servidor.

Contenido de esta carpeta:

| Archivo | Para qué sirve |
|---|---|
| `Instalar-SoftwareBase.ps1` | El script. No hace falta editarlo. |
| `apps.json` | **La lista de programas.** Aquí se elige qué se instala. |
| `Office/configuracion-office.xml` | Idioma, arquitectura y apps de Microsoft 365. |
| `GUIA.md` | Esta guía. |
| `Configurar-Servidor.ps1` | Prepara el servidor de una vez: carpetas, permisos, OU y GPO. |

---

## Atajo: preparar el servidor con un solo script

Los pasos 1, 4 y 5 los hace `Configurar-Servidor.ps1`. Copie la carpeta `SoftwareBase` completa al servidor `pe-srv-dom4` (por ejemplo a `C:\Temp\SoftwareBase`) y, en PowerShell como administrador del dominio:

```powershell
# 1) Ver qué haría, sin cambiar nada
powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\Temp\SoftwareBase\Configurar-Servidor.ps1 -Simular
# 2) Aplicarlo
powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\Temp\SoftwareBase\Configurar-Servidor.ps1
```

Antes de redirigir los equipos nuevos a la OU (`redircmp`), el script pide confirmación. Puede ejecutarlo varias veces: lo que ya está hecho lo salta. Las secciones siguientes explican cada paso por si prefiere hacerlo a mano.

---

## 1. Preparar las carpetas en el servidor

Todo va dentro de la carpeta compartida que ya existe. Solo hay que crear las subcarpetas `_Script`, `_Logs`, `Office` y `Teams`. SAP Business One se instala desde su propio servidor.

```
\\pe-srv-dom4\INSTALADORES DE INICIO DE SESION
   _Script\
      Instalar-SoftwareBase.ps1
      apps.json
   _Logs\                       (un .log por equipo + resumen.csv)
   Office\
      setup.exe                 (Office Deployment Tool)
      configuracion-office.xml
   Teams\
      teamsbootstrapper.exe

\\pe-sap-prd\B1_SHR             (cliente de SAP Business One, sin mover)
```

**Permisos.** El script corre como la cuenta del equipo, no como un usuario. Por eso los permisos se dan al grupo **Equipos del dominio** (*Domain Computers*):

| Dónde | Pestaña Compartir | Pestaña Seguridad (NTFS) |
|---|---|---|
| `\\pe-srv-dom4\INSTALADORES DE INICIO DE SESION` | Cambiar | Lectura y ejecución |
| Subcarpeta `_Logs` | (hereda del recurso) | Modificar |
| `\\pe-sap-prd\B1_SHR` | Lectura | Lectura y ejecución |

El recurso compartido necesita "Cambiar" solo para que los equipos puedan escribir en `_Logs`. NTFS sigue dejando el resto en solo lectura. Deje "Administradores del dominio" con Control total.

Use siempre las rutas con el nombre del servidor, nunca una letra de unidad mapeada ni la IP: al arrancar, el equipo no tiene unidades mapeadas.

**Instaladores que hay que descargar:**

- **Office:** descargue la *Office Deployment Tool* desde el Centro de descargas de Microsoft. Ejecútela, extraiga `setup.exe` en `Office\` y copie ahí `configuracion-office.xml`.
- **Teams (nuevo):** descargue `teamsbootstrapper.exe` desde la página de Microsoft *"Bulk deploy the new Microsoft Teams desktop client"* y cópielo en `Teams\`.
- **SAP Business One:** no se copia. Se instala desde `\\pe-sap-prd\B1_SHR`; confirme en `apps.json` la ruta exacta del `setup.exe` del cliente.
- Chrome, Adobe Reader, Zoom, 7-Zip, Power BI y Python **no necesitan instalador**: los descarga WinGet de internet.

---

## 2. Elegir los programas (`apps.json`)

Abra `\\pe-srv-dom4\INSTALADORES DE INICIO DE SESION\_Script\apps.json` con el Bloc de notas o con VS Code. Cada programa es un bloque así:

```json
{
  "Nombre": "Zoom Workplace",
  "Instalar": true,
  "Metodo": "winget",
  "Id": "Zoom.Zoom",
  "Deteccion": { "Tipo": "Registro", "Valor": "Zoom*" }
}
```

### Activar o desactivar un programa

Cambie `"Instalar": true` por `"Instalar": false`, o al revés. No hace falta nada más.

### Instalar un programa solo en ciertos equipos

Agregue `SoloEquipos` con patrones del nombre del equipo. `*` significa "cualquier cosa":

```json
"SoloEquipos": [ "PC-CONT-*", "PC-VENT-*" ]
```

Con eso, SAP se instala solo en los equipos de Contabilidad y Ventas. Por eso es importante respetar la **nomenclatura** de nombres de equipo.

### Agregar un programa que está en WinGet

1. En cualquier PC con Windows, busque el Id del programa:
   ```
   winget search "nombre del programa"
   ```
2. Copie el **Id** exacto (por ejemplo `Notepad++.Notepad++`).
3. Agregue un bloque a la lista. Fíjese en las comas entre bloques:
   ```json
   {
     "Nombre": "Notepad++",
     "Instalar": true,
     "Metodo": "winget",
     "Id": "Notepad++.Notepad++",
     "Deteccion": { "Tipo": "Registro", "Valor": "Notepad++*" }
   }
   ```

### Agregar un programa con instalador propio (MSI o EXE)

Copie el instalador a `INSTALADORES DE INICIO DE SESION` y agregue un bloque:

```json
{
  "Nombre": "Mi programa",
  "Instalar": true,
  "Metodo": "msi",
  "Archivo": "MiPrograma\\instalador.msi",
  "Argumentos": "",
  "Deteccion": { "Tipo": "Registro", "Valor": "Mi Programa*" }
}
```

- Con `"Metodo": "msi"` el script ya agrega `/qn /norestart`, que es la instalación silenciosa.
- Con `"Metodo": "exe"` hay que poner en `Argumentos` los parámetros silenciosos del fabricante. Suelen ser `/S`, `/silent`, `/quiet` o `/verysilent`.
- En las rutas de JSON la barra invertida se escribe doble: `\\`.
- `{Carpeta}` dentro de `Argumentos` se reemplaza por la ruta de `INSTALADORES DE INICIO DE SESION`.

### El campo Deteccion

Le dice al script cómo saber si el programa ya está instalado, para no reinstalarlo:

| Tipo | Valor | Ejemplo |
|---|---|---|
| `Registro` | Nombre que aparece en "Aplicaciones instaladas". Acepta `*`. | `"Adobe Acrobat*"` |
| `Archivo` | Ruta de un archivo del programa. | `"%ProgramFiles%\\7-Zip\\7z.exe"` |
| `Appx` | Nombre del paquete de la Tienda. | `"MSTeams"` |

Para ver el nombre exacto en el registro, en un equipo que ya tenga el programa ejecute:

```powershell
Get-ItemProperty HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*,
                 HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\* |
  Select-Object DisplayName | Sort-Object DisplayName
```

### Otros campos opcionales

| Campo | Para qué | Por defecto |
|---|---|---|
| `TiempoMaximoMin` | Minutos máximos de instalación antes de cancelarla. | 30 |
| `CodigosExito` | Códigos de salida extra que significan "correcto", por ejemplo `[ 1 ]`. | 0, 3010, 1641 |
| `Alcance` | Para WinGet: `machine`, `user` o `ninguno` si el paquete no acepta `--scope`. | `machine` |
| `Nota` | Comentario libre; el script lo ignora. | |

### Muy importante: subir la versión

Cada vez que cambie `apps.json`, **suba el número de `"Version"`** (por ejemplo de `"1"` a `"2"`).

Los equipos que ya terminaron solo vuelven a revisar la lista cuando cambia la versión. Así, si agrega un programa y sube la versión, se instala en todos los equipos donde aplique la GPO en su siguiente reinicio.

Antes de guardar, verifique que el JSON sea válido. En PowerShell:

```powershell
Get-Content "\\pe-srv-dom4\INSTALADORES DE INICIO DE SESION\_Script\apps.json" -Raw | ConvertFrom-Json | Out-Null
```

Si no muestra ningún error, el archivo está bien.

---

## 3. Probar en un equipo piloto (antes de la GPO)

1. Una un equipo de prueba al dominio.
2. Abra PowerShell **como administrador** y simule primero. No instala nada; solo dice qué haría:
   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File "\\pe-srv-dom4\INSTALADORES DE INICIO DE SESION\_Script\Instalar-SoftwareBase.ps1" -Simular
   ```
3. Para probarlo de verdad **como SYSTEM**, igual que lo hará la GPO, use PsExec de Sysinternals:
   ```
   psexec -s -i powershell.exe -NoProfile -ExecutionPolicy Bypass -File "\\pe-srv-dom4\INSTALADORES DE INICIO DE SESION\_Script\Instalar-SoftwareBase.ps1" -Forzar
   ```
4. Revise `C:\ProgramData\SoftwareBase\Logs\` y `\\pe-srv-dom4\INSTALADORES DE INICIO DE SESION\_Logs\NOMBRE-EQUIPO.log`.

---

## 4. Crear la OU y redirigir los equipos nuevos

1. En **Usuarios y equipos de Active Directory**, cree la OU `Equipos-Nuevos`.
2. Haga que todo equipo que se una al dominio caiga ahí. En el controlador de dominio, como administrador:
   ```
   redircmp "OU=Equipos-Nuevos,DC=empresa,DC=local"
   ```
   Cambie `DC=empresa,DC=local` por su dominio.

---

## 5. Crear la GPO

En **Administración de directivas de grupo**: clic derecho en la OU `Equipos-Nuevos` → *Crear un GPO en este dominio y vincularlo aquí* → nombre: `Instalacion-Software-Base`. Edítela:

**a) Script de inicio**

*Configuración del equipo → Directivas → Configuración de Windows → Scripts (inicio o apagado) → Inicio → pestaña **Scripts** → Agregar:*

- Nombre del script:
  ```
  C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe
  ```
- Parámetros:
  ```
  -NoProfile -ExecutionPolicy Bypass -File "\\pe-srv-dom4\INSTALADORES DE INICIO DE SESION\_Script\Instalar-SoftwareBase.ps1"
  ```

Se usa la pestaña *Scripts* con `powershell.exe` en lugar de la pestaña *Scripts de PowerShell* porque así se controla la directiva de ejecución.

**b) Esperar a la red al arrancar**

*Configuración del equipo → Directivas → Plantillas administrativas → Sistema → Inicio de sesión → **Esperar siempre a la red en el inicio del equipo y el inicio de sesión** → Habilitada.*

**c) Quitar el límite de tiempo de los scripts**

Por defecto Windows corta los scripts a los 10 minutos, y Office tarda más.

*Configuración del equipo → Directivas → Plantillas administrativas → Sistema → Scripts → **Especificar el tiempo de espera máximo para scripts de directiva de grupo** → Habilitada → **0** segundos* (sin límite).

Mientras se instala el software, el equipo muestra "Espere" antes de la pantalla de inicio de sesión. Es lo esperado: así nadie usa el equipo a medio instalar.

**d) (Opcional) Que también se apliquen los cambios futuros**

Si quiere que agregar un programa a la lista llegue también a los equipos que ya están en uso, vincule la misma GPO a las OU finales de cada área. El script es rápido cuando no hay nada nuevo: lee la versión y termina.

---

## 6. Flujo diario para un equipo nuevo

1. Encender, renombrar según la nomenclatura (`PC-ÁREA-001`) y unir al dominio.
2. Reiniciar. Al arrancar se instala todo solo; puede tardar entre 20 y 60 minutos según la red.
3. Revisar `\\pe-srv-dom4\INSTALADORES DE INICIO DE SESION\_Logs\resumen.csv`. Ábralo en Excel; está separado por `;`. La columna **Estado** debe decir `Completado`.
4. Mover el equipo a la OU final de su área y entregarlo.

---

## 7. Revisar resultados y problemas comunes

**Dónde ver qué pasó:**

- `\\pe-srv-dom4\INSTALADORES DE INICIO DE SESION\_Logs\resumen.csv`: una fila por ejecución de cada equipo.
- `\\pe-srv-dom4\INSTALADORES DE INICIO DE SESION\_Logs\NOMBRE-EQUIPO.log`: detalle de la última ejecución.
- En el equipo, `C:\ProgramData\SoftwareBase\Logs\`: todos los logs, más los `*-msi.log` de cada MSI.
- Registro del equipo, `HKLM\SOFTWARE\SoftwareBase`: `Estado`, `Version`, `Fecha` y `Errores`.

**Para obligar a un equipo a revisar todo de nuevo**, borre la clave `HKLM\SOFTWARE\SoftwareBase` y reinicie, o ejecute el script con `-Forzar`.

| Síntoma en el log | Causa probable | Qué hacer |
|---|---|---|
| `No hay acceso a \\pe-srv-dom4\INSTALADORES DE INICIO DE SESION` | Permisos o red | Dar Lectura a *Equipos del dominio*; revisar la directiva de esperar a la red. |
| `WinGet no está disponible` | Windows recién instalado sin *Instalador de aplicación* actualizado | Actualizar *App Installer* desde Microsoft Store o con Windows Update y reintentar; o pasar esa app a `msi` o `exe`. |
| `terminó con código X` | El instalador falló | Buscar el código; en MSI, revisar el `*-msi.log`. |
| `no se detecta instalada` | El campo `Deteccion` no coincide | Corregir `Valor` con el nombre exacto del registro (ver sección 2). |
| `Se superó el tiempo máximo` | Instalador colgado esperando una ventana | Revisar los argumentos silenciosos; subir `TiempoMaximoMin` si solo es lento. |
| El script no corre | GPO no aplica | En el equipo: `gpresult /r /scope computer` y verificar que esté en la OU correcta. |
