# installIisVdir.ps1
# ИЗМЕНЯЕТ СИСТЕМУ (не WSUS): создаёт каталог выгрузки, выдаёт NTFS-права,
# добавляет виртуальный каталог в IIS-сайт WSUS и настраивает аутентификацию.
# Данные самого WSUS не трогает.
#
# Почему сайт WSUS (порт 8530), а не отдельный сайт: 8530/tcp уже открыт в
# файрволах до всех клиентов (это порт синхронизации агентов Windows Update),
# для Zabbix-прокси чаще всего тоже — нового правила обычно не требуется.
#
# Запускать: на WSUS-сервере площадки, от администратора. Повторный запуск безопасен.

#Requires -Version 4.0
#Requires -RunAsAdministrator

param(
    # Имя IIS-сайта WSUS (стандартное для роли WSUS, от локали не зависит).
    [string]$SiteName = 'WSUS Administration',
    # Имя виртуального каталога — часть URL: http://<wsus>:8530/<VDirName>/pending.json
    [string]$VDirName = 'wsus-status',
    # Физический каталог, куда scheduled task пишет JSON.
    [string]$PhysicalPath = 'C:\inetpub\wsus-status'
)

$ErrorActionPreference = 'Stop'
Import-Module WebAdministration

if (-not (Get-Website -Name $SiteName)) { throw "IIS-сайт '$SiteName' не найден. Это точно WSUS-сервер?" }

# 1. Каталог + NTFS-права. Субъекты заданы SID'ами — работает на локализованных Windows:
#    SYSTEM (S-1-5-18) — полный доступ: под ним пишет scheduled task;
#    IUSR (S-1-5-17), IIS_IUSRS (S-1-5-32-568), NETWORK SERVICE (S-1-5-20) — чтение
#    (анонимный пользователь IIS и пул WsusPool, который работает от Network Service).
if (-not (Test-Path -LiteralPath $PhysicalPath)) {
    New-Item -ItemType Directory -Path $PhysicalPath | Out-Null
}
icacls $PhysicalPath /grant '*S-1-5-18:(OI)(CI)F' '*S-1-5-17:(OI)(CI)R' '*S-1-5-32-568:(OI)(CI)R' '*S-1-5-20:(OI)(CI)R' | Out-Null
if ($LASTEXITCODE -ne 0) { throw "icacls завершился с кодом $LASTEXITCODE" }

# 2. web.config рядом с данными: MIME для .json и запрет кэширования.
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'web.config') `
    -Destination (Join-Path $PhysicalPath 'web.config') -Force

# 3. Виртуальный каталог в сайте WSUS.
if (-not (Get-WebVirtualDirectory -Site $SiteName -Name $VDirName)) {
    New-WebVirtualDirectory -Site $SiteName -Name $VDirName -PhysicalPath $PhysicalPath | Out-Null
}

# 4. Аутентификация: анонимная — вкл (Zabbix-прокси ходит без учётки), Windows — выкл.
#    Секции аутентификации заперты на уровне сервера (overrideModeDefault="Deny"),
#    поэтому пишем в applicationHost.config через -Location, а не в web.config каталога.
Set-WebConfigurationProperty -PSPath 'MACHINE/WEBROOT/APPHOST' -Location "$SiteName/$VDirName" `
    -Filter 'system.webServer/security/authentication/anonymousAuthentication' -Name enabled -Value $true
Set-WebConfigurationProperty -PSPath 'MACHINE/WEBROOT/APPHOST' -Location "$SiteName/$VDirName" `
    -Filter 'system.webServer/security/authentication/windowsAuthentication' -Name enabled -Value $false

Write-Host "Виртуальный каталог готов: http://$($env:COMPUTERNAME):8530/$VDirName/" -ForegroundColor Green
Write-Host "После первого прогона задачи выгрузки проверить:"
Write-Host "  Invoke-WebRequest http://localhost:8530/$VDirName/pending.json -UseBasicParsing"
