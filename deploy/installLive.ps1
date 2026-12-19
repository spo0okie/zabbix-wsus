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
$compiler = Join-Path ([Runtime.InteropServices.RuntimeEnvironment]::GetRuntimeDirectory()) 'csc.exe'
$api = [Reflection.Assembly]::LoadWithPartialName('Microsoft.UpdateServices.Administration')
if (!$api) { throw 'WSUS Admin API not found' }
if (!(Get-Website -Name $site)) { throw "IIS site not found: $site" }
if (!(Get-WindowsFeature Web-Asp-Net45).Installed) { throw 'Install Web-Asp-Net45 first' }
$existing = Get-WebApplication -Site $site -Name $app
if ($existing -and ($existing.physicalPath -ne $root -or $existing.applicationPool -ne $pool)) {
    throw "Conflicting IIS application: $app"
}
if (!$existing -and ((Test-Path "IIS:\AppPools\$pool") -or (Test-Path $root))) {
    throw "Check existing pool or folder before installation: $pool, $root"
}

# Сначала проверяем сборку против API именно этой версии WSUS.
$build = New-Item -ItemType Directory -Path (Join-Path $env:TEMP ([guid]::NewGuid().ToString()))
$dll = Join-Path $build.FullName 'WsusLive.dll'
& $compiler /nologo /target:library /codepage:65001 "/out:$dll" "/reference:$($api.Location)" /reference:System.Web.dll /reference:System.Configuration.dll $source
if ($LASTEXITCODE -ne 0) { throw 'WsusLive compilation failed' }

# Отдельный пул не требует изменения WsusPool или перезапуска всего IIS.
if (!$existing) {
    New-WebAppPool -Name $pool | Out-Null
    Set-ItemProperty "IIS:\AppPools\$pool" -Name managedRuntimeVersion -Value 'v4.0'
    Set-ItemProperty "IIS:\AppPools\$pool" -Name processModel.identityType -Value 4
    New-Item -ItemType Directory -Path $bin -Force | Out-Null
}
$identity = "IIS APPPOOL\$pool"
$account = New-Object System.Security.Principal.NTAccount($identity)
$sid = $account.Translate([System.Security.Principal.SecurityIdentifier])
$group = [ADSI]"WinNT://$env:COMPUTERNAME/WSUS Reporters,group"
$member = "WinNT://$($sid.Value)"
if (!$group.IsMember($member)) { $group.Add($member) }
& icacls.exe $root /grant "$($identity):(OI)(CI)RX" '*S-1-5-17:(OI)(CI)RX' | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'icacls failed' }

# В каталог сайта попадают только сборка, точка входа и список адресов.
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
'<%@ WebHandler Language="C#" Class="WsusLive.Status" %>' |
    Set-Content -LiteralPath (Join-Path $root 'status.ashx') -Encoding ASCII
if (!$existing) {
    New-WebApplication -Site $site -Name $app -PhysicalPath $root -ApplicationPool $pool | Out-Null
}
$location = "$site/$app"
Set-WebConfigurationProperty -PSPath 'MACHINE/WEBROOT/APPHOST' -Location $location -Filter 'system.webServer/security/authentication/anonymousAuthentication' -Name enabled -Value $true
Set-WebConfigurationProperty -PSPath 'MACHINE/WEBROOT/APPHOST' -Location $location -Filter 'system.webServer/security/authentication/windowsAuthentication' -Name enabled -Value $false
if ((Get-WebAppPoolState -Name $pool).Value -eq 'Started') {
    Restart-WebAppPool -Name $pool
} else {
    Start-WebAppPool -Name $pool
}
Write-Host "http://localhost:8530/$app/status.ashx?host=pc.example.org"
