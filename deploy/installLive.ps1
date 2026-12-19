<#
.SYNOPSIS
    Устанавливает приложение IIS для чтения статуса локального WSUS.
.DESCRIPTION
    Запускать администратором в Windows PowerShell 5.1 x64 на WSUS.
    Номера шагов совпадают с разделом «Ручная установка» в deploy/README.md.
    Создаёт отдельный пул и добавляет его учётную запись в WSUS Reporters.
    Не изменяет одобрения, настройки WSUS и БД.
.PARAMETER ProxyAddress
    IP-адреса Zabbix Proxy, с которых разрешены запросы к обработчику.
.PARAMETER SiteName
    Точное имя сайта в IIS. Если пропустить, скрипт найдёт сайт по приложению ApiRemoting30.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][System.Net.IPAddress[]]$ProxyAddress,
    [ValidateNotNullOrEmpty()][string]$SiteName
)

# Возвращает имя одного сайта IIS. При ошибке выбора останавливает установку до изменения IIS.
function Resolve-WsusSiteName {
    param([string]$RequestedName)

    $sites = @(Get-Website)
    if ($RequestedName) {
        # Сравниваем имена целиком, чтобы опечатка не привела к выбору другого сайта.
        foreach ($website in $sites) {
            if ($website.Name -eq $RequestedName) { return $website.Name }
        }
        throw "Сайт «$RequestedName» не найден. Сайты IIS: $($sites.Name -join ', ')."
    }

    # Название сайта зависит от языка Windows. Путь приложения управления WSUS одинаков.
    $candidates = @()
    foreach ($website in $sites) {
        $applications = Get-WebApplication -Site $website.Name
        if ($applications.Path -contains '/ApiRemoting30') {
            $candidates += $website.Name
        }
    }
    if ($candidates.Count -eq 0) {
        throw "Не найден сайт с ApiRemoting30. Укажите -SiteName. Сайты IIS: $($sites.Name -join ', ')."
    }
    if ($candidates.Count -gt 1) {
        throw "Найдено несколько сайтов WSUS. Укажите -SiteName. Варианты: $($candidates -join ', ')."
    }
    return $candidates[0]
}

$ErrorActionPreference = 'Stop'
Import-Module WebAdministration
$pool = 'ZabbixWsusLive'
$app = 'wsus-live'
$root = Join-Path $env:SystemDrive 'inetpub\ZabbixWsusLive'
$bin = Join-Path $root 'bin'
$dll = Join-Path $PSScriptRoot '..\WsusLive.dll'

# Шаг 1. Проверить сервер и файлы
# Вручную проверяем сайт в диспетчере IIS, а ASP.NET в диспетчере серверов.
$configFile = Join-Path $PSScriptRoot 'site\web.config'
$handler = Join-Path $PSScriptRoot 'site\status.ashx'
foreach ($file in $configFile, $handler) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Не найден файл $file." }
}
$api = [Reflection.Assembly]::LoadWithPartialName('Microsoft.UpdateServices.Administration')
if (-not $api) { throw 'Не найдена библиотека WSUS Admin API.' }
$site = Resolve-WsusSiteName -RequestedName $SiteName
Write-Host "Выбран сайт IIS «$site»."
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

# Шаг 2. Проверить готовую WsusLive.dll
# DLL лежит в корне распакованного релиза. В архиве исходников её нет.
if (-not (Test-Path -LiteralPath $dll -PathType Leaf)) {
    throw 'Скачайте zabbix-wsus.zip из GitHub Releases и распакуйте архив целиком. Не найдена WsusLive.dll.'
}
if ([Reflection.AssemblyName]::GetAssemblyName($dll).Name -ne 'WsusLive') {
    throw 'Проверьте файл WsusLive.dll в распакованном архиве.'
}

# Шаг 3. Создать пул приложений и каталог
# В IIS это «Пулы приложений» → «Добавить пул приложений». Папку bin создаём на диске.
if (-not $existing) {
    New-WebAppPool -Name $pool | Out-Null
    Set-ItemProperty "IIS:\AppPools\$pool" -Name managedRuntimeVersion -Value 'v4.0'
    Set-ItemProperty "IIS:\AppPools\$pool" -Name managedPipelineMode -Value 'Integrated'
    # Код 4 означает запуск от имени собственной учётной записи пула (ApplicationPoolIdentity).
    Set-ItemProperty "IIS:\AppPools\$pool" -Name processModel.identityType -Value 4
    New-Item -ItemType Directory -Path $bin -Force | Out-Null
}

# Шаг 4. Назначить права
# Вручную добавляем учётную запись пула в локальную группу WSUS Reporters.
# Для добавления в локальную группу через PowerShell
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

# Шаг 5. Разместить файлы и указать IP прокси
# Берём те же файлы, что и при ручной установке. Меняем только список IP в копии web.config.
[xml]$config = Get-Content -LiteralPath $configFile -Raw -Encoding UTF8
$proxySetting = $config.SelectSingleNode('/configuration/appSettings/add[@key="ProxyAddresses"]')
$proxySetting.SetAttribute('value', ($ProxyAddress -join ','))
$config.Save((Join-Path $root 'web.config'))
Copy-Item -LiteralPath $handler -Destination $root -Force
Copy-Item -LiteralPath $dll -Destination $bin -Force

# Шаг 6. Добавить приложение в IIS
# В IIS это «Сайты» → выбранный на шаге 1 сайт WSUS → «Добавить приложение».
if (-not $existing) {
    New-WebApplication -Site $site -Name $app -PhysicalPath $root -ApplicationPool $pool | Out-Null
}

# Шаг 7. Настроить проверку подлинности
# В IIS открываем «Проверка подлинности» у приложения wsus-live.
# Прокси подключается без пароля. Его IP проверяет сам обработчик.
# Меняем параметры только для wsus-live, остальные приложения сайта не затрагиваем.
$location = "$site/$app"
$auth = 'system.webServer/security/authentication'
Set-WebConfigurationProperty -PSPath 'MACHINE/WEBROOT/APPHOST' -Location $location `
    -Filter "$auth/anonymousAuthentication" -Name enabled -Value $true
Set-WebConfigurationProperty -PSPath 'MACHINE/WEBROOT/APPHOST' -Location $location `
    -Filter "$auth/windowsAuthentication" -Name enabled -Value $false

# Шаг 8. Перезапустить пул приложений
# В IIS выбираем «Перезапустить» для ZabbixWsusLive, чтобы применить права WSUS Reporters.
if ((Get-WebAppPoolState -Name $pool).Value -eq 'Started') {
    Restart-WebAppPool -Name $pool
} else {
    Start-WebAppPool -Name $pool
}

# Шаг 9. Проверить ответ сервиса
# Имя реального ПК и доступ с прокси проверяет инженер после установки.
Write-Host 'Для проверки замените pc.example.org на имя компьютера из WSUS и откройте адрес на сервере.'
Write-Host "http://localhost:8530/$app/status.ashx?host=pc.example.org"
