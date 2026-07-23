# installExportTask.ps1
# ИЗМЕНЯЕТ СИСТЕМУ (не WSUS): регистрирует scheduled task периодической выгрузки
# JSON и источник журнала событий 'WsusExport' (туда экспортёр пишет ошибки).
# Сам WSUS не трогает — экспортёр остаётся read-only по отношению к WSUS.
#
# Запускать: на WSUS-сервере площадки, от администратора, ПОСЛЕ installIisVdir.ps1
# (каталог для JSON должен уже существовать). Повторный запуск безопасен —
# задача перерегистрируется с новыми параметрами.

#Requires -Version 4.0
#Requires -RunAsAdministrator

param(
    # Имя задачи в планировщике.
    [string]$TaskName = 'Zabbix WSUS pending export',
    # Путь к экспортёру; по умолчанию — рядом, на уровень выше каталога deploy.
    [string]$ScriptPath = (Join-Path (Split-Path $PSScriptRoot -Parent) 'windowsUpdatesWsusExport.ps1'),
    # Куда писать JSON. Должен совпадать с каталогом, который отдаёт IIS (installIisVdir.ps1).
    [string]$OutFile = 'C:\inetpub\wsus-status\pending.json',
    # Период выгрузки в минутах (звено [3] цепочки задержек — можно смело уменьшать).
    [int]$IntervalMinutes = 5
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $ScriptPath)) { throw "Экспортёр не найден: $ScriptPath" }
if (-not (Test-Path -LiteralPath (Split-Path $OutFile -Parent))) {
    throw "Каталог для JSON не существует: $(Split-Path $OutFile -Parent). Сначала запустите installIisVdir.ps1."
}

# Источник в журнале Application: экспортёр пишет туда ошибки боевого режима.
if (-not [System.Diagnostics.EventLog]::SourceExists('WsusExport')) {
    New-EventLog -LogName Application -Source 'WsusExport'
}

# Действие: PowerShell без профиля; все ошибки экспортёр сам кладёт в журнал.
$action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$ScriptPath`" -OutFile `"$OutFile`""

# Триггер: каждые N минут, бессрочно. Длительность повторения задана конечной
# (10 лет), потому что планировщик Server 2012 R2 не принимает [TimeSpan]::MaxValue.
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).Date `
    -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes) `
    -RepetitionDuration (New-TimeSpan -Days 3650)

# SYSTEM задан SID'ом, а не именем — на локализованных Windows имя другое.
$principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -RunLevel Highest

# Параллельные запуски не плодим; лимит времени — WSUS API бывает медленным,
# но не настолько; StartWhenAvailable — навёрстывать пропуски после перезагрузки.
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -StartWhenAvailable

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Principal $principal -Settings $settings -Force | Out-Null

# Первый прогон сразу — чтобы файл появился и было что проверять.
Start-ScheduledTask -TaskName $TaskName

Write-Host "Задача '$TaskName' зарегистрирована (каждые $IntervalMinutes мин) и запущена." -ForegroundColor Green
Write-Host "Проверка через минуту-две:"
Write-Host "  Get-Content `"$OutFile`" | ConvertFrom-Json | Select-Object -ExpandProperty _meta"
Write-Host "Ошибки выгрузки смотреть: журнал Application, источник WsusExport."
