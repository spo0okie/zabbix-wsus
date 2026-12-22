<#
.SYNOPSIS
    Копирует комплект на один WSUS и запускает installLive.ps1 через PsExec.
.PARAMETER ArmsAddress
    Необязательный список IP серверов ARMS через запятую.
#>
param(
    [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9.-]*$')][string]$Server,
    [Parameter(Mandatory)][string]$ProxyAddress,
    [Parameter(Mandatory)][string]$Archive,
    [string]$ArmsAddress
)

$ErrorActionPreference = 'Stop'
# Проверяем каждый адрес до подключения к серверу.
$addresses = foreach ($ip in $ProxyAddress.Split(',')) {
    [Net.IPAddress]::Parse($ip.Trim()).ToString()
}
# Передаём только нормализованные IP, без исходной строки командной строки.
$arms = if ($ArmsAddress) {
    foreach ($ip in $ArmsAddress.Split(',')) { [Net.IPAddress]::Parse($ip.Trim()).ToString() }
}
$zip = Get-Item -LiteralPath $Archive
$psexec = Get-Command PsExec.exe, PsExec64.exe -CommandType Application -ErrorAction SilentlyContinue |
    Select-Object -First 1 -ExpandProperty Source
if (!$psexec) { throw 'Добавьте каталог с PsExec.exe или PsExec64.exe в PATH.' }

# ADMIN$ соответствует каталогу Windows на целевом сервере.
$folder = "zabbix-wsus-$([guid]::NewGuid())"
$stage = "\\$Server\ADMIN$\$folder"
$files = 'WsusLive.dll', 'deploy\installLive.ps1', 'deploy\site\status.ashx', 'deploy\site\updates.ashx', 'deploy\site\web.config'
Add-Type -AssemblyName System.IO.Compression.FileSystem
$package = [IO.Compression.ZipFile]::OpenRead($zip.FullName)
$created = $false
try {
    # Проверяем комплект до подключения. В ZIP встречаются оба разделителя пути.
    $entries = @{}
    foreach ($entry in $package.Entries) {
        $entries[$entry.FullName.Replace('/', '\')] = $entry
    }
    foreach ($file in $files) {
        if (!$entries[$file].Length) { throw "В архиве отсутствует или пуст файл $file." }
    }

    Write-Host "Установка на $Server из $($zip.FullName)"
    New-Item -ItemType Directory -Path $stage | Out-Null
    $created = $true
    New-Item -ItemType Directory -Path "$stage\deploy\site" -Force | Out-Null
    foreach ($file in $files) {
        # Извлекаем только известные файлы, сохраняя структуру автономного комплекта.
        [IO.Compression.ZipFileExtensions]::ExtractToFile($entries[$file], "$stage\$file")
    }

    # Передаём по одному адресу на строку, чтобы длина аргумента PsExec не зависела от списка.
    Set-Content -LiteralPath "$stage\proxy.txt" -Value $addresses -Encoding UTF8
    $armsOption = ''
    if ($arms) {
        Set-Content -LiteralPath "$stage\arms.txt" -Value $arms -Encoding UTF8
        $armsOption = ' -ArmsAddress (Get-Content -LiteralPath $dir\arms.txt -ErrorAction Stop)'
    }
    $command = "`$dir = Join-Path `$env:windir '$folder'; & `$dir\deploy\installLive.ps1 -ProxyAddress (Get-Content -LiteralPath `$dir\proxy.txt -ErrorAction Stop)$armsOption; exit `$LASTEXITCODE"
    & $psexec "\\$Server" -h powershell.exe -NoProfile -NonInteractive -Command $command
    $result = $LASTEXITCODE
} finally {
    # Удаляем только созданный этим запуском каталог, сохраняя код PsExec.
    $package.Dispose()
    if ($created) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction Continue }
}
exit $result
