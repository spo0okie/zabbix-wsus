# Собирает обработчик с тестовым API, не требует IIS или подключения к WSUS.
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$out = New-Item -ItemType Directory -Force -Path (Join-Path $root 'out')
$exe = Join-Path $out.FullName 'LiveTests.exe'
$compiler = Join-Path $env:windir 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
& $compiler /nologo /codepage:65001 "/out:$exe" /reference:System.Web.dll /reference:System.Web.Extensions.dll (Join-Path $root 'service\Updates.cs') /reference:System.Configuration.dll (Join-Path $root 'service\Status.cs') (Join-Path $PSScriptRoot 'LiveTests.cs')
if ($LASTEXITCODE -ne 0) { throw 'Compilation failed' }
& $exe
if ($LASTEXITCODE -ne 0) { throw 'Tests failed' }
