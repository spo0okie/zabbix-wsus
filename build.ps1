<#
.SYNOPSIS
    Собирает out\zabbix-wsus.zip в Windows PowerShell 5.1 с установленным WSUS API.
    Для установки готового релиза на сервере этот скрипт не нужен.
#>
$ErrorActionPreference = 'Stop'
$api = [Reflection.Assembly]::LoadWithPartialName('Microsoft.UpdateServices.Administration')
if (-not $api) { throw 'Не найден компонент Windows Server UpdateServices-API.' }
Write-Host "WSUS API: $($api.FullName)"

# Новый каталог исключает попадание файлов прошлых сборок и тестов в релиз.
$out = New-Item -ItemType Directory -Force -Path (Join-Path $PSScriptRoot 'out')
$package = Join-Path $out.FullName ([guid]::NewGuid().ToString())
New-Item -ItemType Directory -Path $package | Out-Null
$dll = Join-Path $package 'WsusLive.dll'
$source = Join-Path $PSScriptRoot 'service\Status.cs'
$compiler = Join-Path $env:windir 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
& $compiler /nologo /target:library /optimize+ /codepage:65001 "/out:$dll" `
    "/reference:$($api.Location)" /reference:System.Web.dll /reference:System.Web.Extensions.dll (Join-Path $PSScriptRoot 'service\Updates.cs') /reference:System.Configuration.dll $source
if ($LASTEXITCODE -ne 0) { throw 'Не удалось собрать WsusLive.dll.' }

# В архиве оставляем только файлы для инженера. Саму библиотеку WSUS предоставляет сервер.
$files = @(
    'ARMS.md'
    'integrations\arms\autoload.php'
    'integrations\arms\WsusProvider.php'
    'integrations\arms\views\panel.php'
    'README.md'
    'deploy\README.md'
    'deploy\installLive.ps1'
    'deploy\installRemote.bat'
    'deploy\installRemote.ps1'
    'deploy\testLive.ps1'
    'deploy\site\status.ashx'
    'deploy\site\updates.ashx'
    'deploy\site\web.config'
    'zabbix\template_wsus_compliance.yaml'
)
foreach ($file in $files) {
    $target = Join-Path $package $file
    New-Item -ItemType Directory -Path (Split-Path $target) -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $file) -Destination $target
}
$zip = Join-Path $out.FullName 'zabbix-wsus.zip'
Compress-Archive -Path "$package\*" -DestinationPath $zip -Force
# Отдельный установщик в GitHub Releases совпадает с файлом внутри архива.
Copy-Item -LiteralPath "$package\deploy\installLive.ps1" -Destination $out.FullName -Force
Write-Host "Готово: $zip"
