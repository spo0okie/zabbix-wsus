<#
.SYNOPSIS
    Устанавливает приложение IIS для чтения статуса локального WSUS.
.DESCRIPTION
    Запускать администратором в Windows PowerShell 5.1 x64 на WSUS.
    Создаёт отдельный пул и добавляет его учётную запись в WSUS Reporters.
    Не изменяет одобрения, настройки WSUS и БД.
.PARAMETER ProxyAddress
    IP-адреса Zabbix Proxy, с которых разрешены запросы к обработчику.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][System.Net.IPAddress[]]$ProxyAddress)

$ErrorActionPreference = 'Stop'
Import-Module WebAdministration
$site = 'WSUS Administration'
$pool = 'ZabbixWsusLive'
$app = 'wsus-live'
$root = Join-Path $env:SystemDrive 'inetpub\ZabbixWsusLive'
$bin = Join-Path $root 'bin'
$source = Join-Path $PSScriptRoot '..\service\Status.cs'

# 1. Проверяем, что на сервере есть всё необходимое для работы приложения.
$compiler = Join-Path $env:windir 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$api = [Reflection.Assembly]::LoadWithPartialName('Microsoft.UpdateServices.Administration')
if (-not $api) { throw 'Не найдена библиотека WSUS Admin API.' }
if (-not (Get-Website -Name $site)) { throw "Не найден сайт IIS «$site»." }
if (-not (Get-WindowsFeature Web-Asp-Net45).Installed) { throw 'Сначала установите компонент Web-Asp-Net45.' }

# При обновлении проверяем путь и пул, чтобы не перезаписать чужое приложение.
$existing = Get-WebApplication -Site $site -Name $app
if ($existing) {
    if ($existing.physicalPath -ne $root -or $existing.applicationPool -ne $pool) {
        throw "Приложение $app уже использует другой каталог или пул IIS."
    }
} elseif ((Test-Path "IIS:\AppPools\$pool") -or (Test-Path $root)) {
    throw "Проверьте существующий пул $pool и каталог $root перед установкой."
}

# 2. Компилируем Status.cs во временном каталоге с библиотекой местного WSUS.
# При ошибке сборки рабочая версия в IIS останется на месте.
$build = New-Item -ItemType Directory -Path (Join-Path $env:TEMP ([guid]::NewGuid().ToString()))
$dll = Join-Path $build.FullName 'WsusLive.dll'
& $compiler /nologo /target:library /codepage:65001 "/out:$dll" `
    "/reference:$($api.Location)" /reference:System.Web.dll /reference:System.Configuration.dll $source
if ($LASTEXITCODE -ne 0) { throw 'Не удалось собрать WsusLive.dll. См. сообщение компилятора выше.' }

# 3. Отдельный пул позволяет перезапускать проверку без остановки WSUS.
if (-not $existing) {
    New-WebAppPool -Name $pool | Out-Null
    Set-ItemProperty "IIS:\AppPools\$pool" -Name managedRuntimeVersion -Value 'v4.0'
    # Код 4 означает запуск от имени собственной учётной записи пула (ApplicationPoolIdentity).
    Set-ItemProperty "IIS:\AppPools\$pool" -Name processModel.identityType -Value 4
    New-Item -ItemType Directory -Path $bin -Force | Out-Null
}

# 4. Даём пулу право читать отчёты WSUS. Для добавления в локальную группу
# переводим имя виртуальной учётной записи в её идентификатор Windows (SID).
$identity = "IIS APPPOOL\$pool"
$account = New-Object System.Security.Principal.NTAccount($identity)
$sid = $account.Translate([System.Security.Principal.SecurityIdentifier])
$group = [ADSI]"WinNT://$env:COMPUTERNAME/WSUS Reporters,group"
$member = "WinNT://$($sid.Value)"
if (-not $group.IsMember($member)) { $group.Add($member) }

# Пул и анонимный пользователь IIS (IUSR, S-1-5-17) получают чтение и запуск (RX).
# Флаги OI и CI распространяют права на файлы и подкаталоги приложения.
& icacls.exe $root /grant "$($identity):(OI)(CI)RX" '*S-1-5-17:(OI)(CI)RX' | Out-Null
if ($LASTEXITCODE -ne 0) { throw "Не удалось назначить права на каталог $root." }

# 5. Записываем разрешённые IP в web.config и отключаем кэширование ответов IIS.
$addresses = $ProxyAddress -join ','
@"
<configuration>
  <appSettings>
    <add key="ProxyAddresses" value="$addresses" />
  </appSettings>
  <system.web>
    <compilation debug="false" />
    <caching><outputCache enableOutputCache="false" /></caching>
  </system.web>
</configuration>
"@ | Set-Content -LiteralPath (Join-Path $root 'web.config') -Encoding UTF8
Copy-Item -LiteralPath $dll -Destination $bin -Force
Remove-Item -LiteralPath $dll
Remove-Item -LiteralPath $build.FullName

# При запросе status.ashx IIS вызовет метод ProcessRequest из WsusLive.dll.
'<%@ WebHandler Language="C#" Class="WsusLive.Status" %>' |
    Set-Content -LiteralPath (Join-Path $root 'status.ashx') -Encoding ASCII
if (-not $existing) {
    New-WebApplication -Site $site -Name $app -PhysicalPath $root -ApplicationPool $pool | Out-Null
}

# 6. Прокси подключается без пароля. Его IP проверяет сам обработчик.
# Меняем параметры только для wsus-live, остальные приложения сайта не затрагиваем.
$location = "$site/$app"
$auth = 'system.webServer/security/authentication'
Set-WebConfigurationProperty -PSPath 'MACHINE/WEBROOT/APPHOST' -Location $location `
    -Filter "$auth/anonymousAuthentication" -Name enabled -Value $true
Set-WebConfigurationProperty -PSPath 'MACHINE/WEBROOT/APPHOST' -Location $location `
    -Filter "$auth/windowsAuthentication" -Name enabled -Value $false

# Перезапуск нужен, чтобы пул получил новые права группы WSUS Reporters.
if ((Get-WebAppPoolState -Name $pool).Value -eq 'Started') {
    Restart-WebAppPool -Name $pool
} else {
    Start-WebAppPool -Name $pool
}
Write-Host 'Для проверки замените pc.example.org на имя компьютера из WSUS и откройте адрес на сервере.'
Write-Host "http://localhost:8530/$app/status.ashx?host=pc.example.org"
