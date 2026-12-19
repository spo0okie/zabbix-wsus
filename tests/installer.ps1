# Проверяем функции установщика без обращения к реестру, IIS и GitHub.
$ErrorActionPreference = 'Stop'
$file = Join-Path $PSScriptRoot '..\deploy\installLive.ps1'
$errors = $null
$script = [Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$errors)
if ($errors) { throw $errors }

# Загружаем только определения функций. Команды установки не выполняются.
foreach ($statement in $script.EndBlock.Statements) {
    if ($statement -is [Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($statement.Extent.Text))
    }
}

# Проверяет, что команда прервана именно с ожидаемым сообщением.
function Assert-InstallError($Command, $Expected) {
    try { & $Command }
    catch {
        if ($_.Exception.Message.Contains($Expected)) { return }
        throw
    }
    throw "Не получена ожидаемая ошибка: $Expected"
}

# Имитируем запись реестра WSUS и две группы с разными SID.
function Get-ItemProperty { [pscustomobject]@{ WsusReportersSid = $registrySid } }
function Get-CimInstance {
    [pscustomobject]@{ Name = 'WSUS Reporters'; SID = 'S-1-5-21-1-2-3-1001' }
    [pscustomobject]@{ Name = 'Чтение отчётов'; SID = 'S-1-5-21-1-2-3-1002' }
}
$registrySid = 'S-1-5-21-1-2-3-1002'
if ((Get-WsusReportersGroup) -ne 'Чтение отчётов') { throw 'Группа выбрана не по SID.' }
$registrySid = 'S-1-5-21-1-2-3-1003'
Assert-InstallError { Get-WsusReportersGroup } 'не найдена'
$registrySid = $null
Assert-InstallError { Get-WsusReportersGroup } 'WsusReportersSid'

# Подменяем сетевые запросы. Настоящий ZIP создаём из одного тестового файла.
function Invoke-RestMethod { return $release }
function Invoke-WebRequest {
    param([switch]$UseBasicParsing, $Uri, $OutFile)
    Copy-Item -LiteralPath $testZip -Destination $OutFile
}
$work = Join-Path $env:TEMP ([guid]::NewGuid().ToString())
New-Item -ItemType Directory -Path $work | Out-Null
Set-Content -Path "$work\WsusLive.dll" -Value 'test'
$testZip = Join-Path $work 'test.zip'
Compress-Archive -Path "$work\WsusLive.dll" -DestinationPath $testZip
$asset = @{ name = 'zabbix-wsus.zip'; digest = 'sha256:wrong'; browser_download_url = 'test' }
$release = @{ tag_name = 'test'; assets = @($asset) }
Assert-InstallError { Get-WsusPackage $work } 'Контрольная сумма'
$asset.digest = 'sha256:' + (Get-FileHash $testZip).Hash.ToLowerInvariant()
$package = Get-WsusPackage $work
if ((Get-Content "$package\WsusLive.dll") -ne 'test') { throw 'Ошибка распаковки.' }

# Без ответа GitHub комплект из папки deploy должен по-прежнему открываться.
$release = $null
if ((Get-WsusPackage "$package\deploy") -ne $package) { throw 'Ошибка автономной установки.' }
Write-Host 'OK: выбор группы, проверка SHA-256, распаковка и автономный режим.'
