<#
.SYNOPSIS
    Устанавливает приложение IIS для чтения статуса локального WSUS.
.DESCRIPTION
    Запускать администратором в Windows PowerShell 5.1 x64 на WSUS.
    Номера шагов совпадают с разделом «Ручная установка» в deploy/README.md.
    Добавляет учётную запись пула в группу чтения WSUS по SID из реестра.
    Отдельный скрипт скачивает ZIP. В распакованном релизе использует локальные файлы.
    Не изменяет одобрения, настройки WSUS и БД.
.PARAMETER ProxyAddress
    IP-адреса Zabbix Proxy, с которых разрешены запросы к обработчику.
.PARAMETER ArmsAddress
    IP серверов ARMS. При обновлении без параметра сохраняется прежний список. Для сброса передайте @().
.PARAMETER SiteName
    Точное имя сайта в IIS. Если пропустить, скрипт найдёт сайт по приложению ApiRemoting30.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][System.Net.IPAddress[]]$ProxyAddress,
    [ValidateNotNullOrEmpty()][string]$SiteName,
    [System.Net.IPAddress[]]$ArmsAddress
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

# Находит локальную группу чтения по идентификатору, который сохранил установщик WSUS.
function Get-WsusReportersGroup {
    $setup = 'HKLM:\SOFTWARE\Microsoft\Update Services\Server\Setup'
    $sid = (Get-ItemProperty -LiteralPath $setup -Name WsusReportersSid -ErrorAction SilentlyContinue).WsusReportersSid
    if (-not $sid) {
        throw "В $setup отсутствует WsusReportersSid. Проверьте установку WSUS."
    }

    # По имени можно случайно выбрать другую группу. При несовпадении SID останавливаемся.
    $group = Get-CimInstance -ClassName Win32_Group -Filter 'LocalAccount = TRUE' |
        Where-Object { $_.SID -eq $sid }
    if (-not $group) {
        throw "Локальная группа чтения WSUS с SID $sid не найдена. Проверьте настройку WSUS."
    }
    return $group.Name
}

# Добавляет учётную запись пула в группу чтения WSUS. Повторный запуск безопасен.
function Add-WsusPoolMember {
    param($Group, [string]$PoolSid)

    # IsMember может не распознать виртуальную учётную запись пула по SID.
    # Сам Windows проверяет членство при добавлении, поэтому вызываем Add напрямую.
    try {
        $Group.Add("WinNT://$PoolSid")
    } catch {
        # PowerShell оборачивает ошибку ADSI. Проверяем исходный код Windows,
        # чтобы не зависеть от языка сообщения. 1378 означает «уже в группе».
        $alreadyMember = 0x80070562
        if ($_.Exception.GetBaseException().HResult -ne $alreadyMember) {
            throw
        }
        Write-Host 'Учётная запись пула уже входит в группу чтения WSUS.'
    }
}

# Возвращает каталог комплекта. При запуске из распакованного ZIP интернет не нужен.
function Get-WsusPackage {
    param([string]$ScriptDirectory)

    $parent = Split-Path $ScriptDirectory -Parent
    if ((Split-Path $ScriptDirectory -Leaf) -eq 'deploy' -and
        (Test-Path -LiteralPath (Join-Path $parent 'WsusLive.dll') -PathType Leaf)) {
        return $parent
    }

    # Windows PowerShell 5.1 на старых серверах может по умолчанию не использовать TLS 1.2.
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $release = Invoke-RestMethod -UseBasicParsing -Uri 'https://api.github.com/repos/spo0okie/zabbix-wsus/releases/latest'
    $asset = $release.assets | Where-Object { $_.name -eq 'zabbix-wsus.zip' }
    if (-not $asset -or -not $asset.digest) {
        throw 'В последнем релизе отсутствует zabbix-wsus.zip или его контрольная сумма.'
    }

    # В новый каталог не попадут файлы от предыдущей установки.
    $folder = Join-Path $env:TEMP ("zabbix-wsus-" + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $folder | Out-Null
    $zip = Join-Path $folder 'zabbix-wsus.zip'
    $package = Join-Path $folder 'package'
    Write-Host "Скачиваем zabbix-wsus.zip из релиза $($release.tag_name)…"
    Invoke-WebRequest -UseBasicParsing -Uri $asset.browser_download_url -OutFile $zip

    # Сверяем ZIP с данными GitHub до распаковки и до любых изменений в IIS.
    $hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
    if ("sha256:$hash" -ne $asset.digest) {
        throw 'Контрольная сумма ZIP не совпала с SHA-256 релиза. Установка остановлена.'
    }
    Expand-Archive -LiteralPath $zip -DestinationPath $package
    Write-Host "Комплект распакован в $package"
    return $package
}

$ErrorActionPreference = 'Stop'
Import-Module WebAdministration
$pool = 'ZabbixWsusLive'
$app = 'wsus-live'
$root = Join-Path $env:SystemDrive 'inetpub\ZabbixWsusLive'
$bin = Join-Path $root 'bin'

# Шаг 1. Проверить сервер и файлы
# Вручную проверяем сайт в диспетчере IIS, а ASP.NET в диспетчере серверов.
$api = [Reflection.Assembly]::LoadWithPartialName('Microsoft.UpdateServices.Administration')
if (-not $api) { throw 'Не найдена библиотека WSUS Admin API.' }
$site = Resolve-WsusSiteName -RequestedName $SiteName
Write-Host "Выбран сайт IIS «$site»."
if (-not (Get-WindowsFeature Web-Asp-Net45).Installed) { throw 'Сначала установите компонент Web-Asp-Net45.' }
$groupName = Get-WsusReportersGroup
Write-Host "Группа чтения WSUS «$groupName»."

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
$package = Get-WsusPackage -ScriptDirectory $PSScriptRoot
$dll = Join-Path $package 'WsusLive.dll'
$configFile = Join-Path $package 'deploy\site\web.config'
$handler = Join-Path $package 'deploy\site\status.ashx'
$updates = Join-Path $package 'deploy\site\updates.ashx'
foreach ($file in $dll, $configFile, $handler, $updates) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Не найден файл $file." }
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
# Добавляем учётную запись пула в группу, найденную на шаге 1.
# Для добавления в локальную группу через PowerShell
# переводим имя виртуальной учётной записи в её идентификатор Windows (SID).
$identity = "IIS APPPOOL\$pool"
$account = New-Object System.Security.Principal.NTAccount($identity)
$sid = $account.Translate([System.Security.Principal.SecurityIdentifier])
$group = [ADSI]"WinNT://$env:COMPUTERNAME/$groupName,group"
Add-WsusPoolMember -Group $group -PoolSid $sid.Value

# Пул и анонимный пользователь IIS (IUSR, S-1-5-17) получают чтение и запуск (RX).
# Флаги OI и CI распространяют права на файлы и подкаталоги приложения.
& icacls.exe $root /grant "$($identity):(OI)(CI)RX" '*S-1-5-17:(OI)(CI)RX' | Out-Null
if ($LASTEXITCODE -ne 0) { throw "Не удалось назначить права на каталог $root." }

# Настраивает отдельный доступ ARMS, сохраняя разрешения при обычном обновлении.
function Set-ArmsAccess {
    param([xml]$Config, [string]$Path, [bool]$Specified, [Net.IPAddress[]]$Addresses)
    $xpath = '/configuration/appSettings/add[@key="ArmsAddresses"]'
    $value = $Addresses -join ','
    if (!$Specified -and (Test-Path -LiteralPath $Path)) {
        [xml]$previous = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        $value = [string]$previous.SelectSingleNode($xpath).value
    }
    $Config.SelectSingleNode($xpath).SetAttribute('value', $value)
}

# Шаг 5. Разместить файлы и указать IP прокси и ARMS
# Берём те же файлы, что и при ручной установке. Меняем только список IP в копии web.config.
[xml]$config = Get-Content -LiteralPath $configFile -Raw -Encoding UTF8
$proxySetting = $config.SelectSingleNode('/configuration/appSettings/add[@key="ProxyAddresses"]')
$proxySetting.SetAttribute('value', ($ProxyAddress -join ','))
$webConfig = Join-Path $root 'web.config'
Set-ArmsAccess $config $webConfig ($PSBoundParameters.ContainsKey('ArmsAddress')) $ArmsAddress
$config.Save($webConfig)
Copy-Item -LiteralPath $updates -Destination $root -Force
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
# В IIS выбираем «Перезапустить» для ZabbixWsusLive, чтобы применить права группы чтения.
if ((Get-WebAppPoolState -Name $pool).Value -eq 'Started') {
    Restart-WebAppPool -Name $pool
} else {
    Start-WebAppPool -Name $pool
}

# Шаг 9. Проверить ответ сервиса
# Имя реального ПК и доступ с прокси проверяет инженер после установки.
Write-Host 'Для проверки замените pc.example.org на имя компьютера из WSUS и откройте адрес на сервере.'
Write-Host "http://localhost:8530/$app/status.ashx?host=pc.example.org"
Write-Host "http://localhost:8530/$app/updates.ashx?host=pc.example.org"
