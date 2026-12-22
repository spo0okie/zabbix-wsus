<#
.SYNOPSIS
    Сравнивает ответ IIS и прямой запрос к WSUS для одного компьютера.
.DESCRIPTION
    Запускайте в Windows PowerShell 5.1 на сервере WSUS. Настройки WSUS и IIS не меняет.
    IIS работает от имени пула, а прямой запрос выполняется от имени оператора.
.PARAMETER ComputerName
    Полное имя компьютера из параметра host.
.PARAMETER Arms
    Проверить сводку и список обновлений, вывести Location без перехода и ParentServerId.
.PARAMETER UnknownCsv
    Сохранить подробности назначенных обновлений со статусом Unknown в указанный CSV.
    Существующий файл не перезаписывается.
#>
param(
    [Parameter(Mandatory)][string]$ComputerName,
    [string]$UnknownCsv,
    [switch]$Arms
)

$ErrorActionPreference = 'Stop'

# Показывает код ответа, включая HTTP 4xx и 5xx. При успехе выводит значение метрики.
function Test-LiveRequest {
    param([string]$Url)

    try {
        $result = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 30
        return "HTTP $($result.StatusCode), ответ $($result.Content)"
    } catch {
        $response = $_.Exception.Response
        if ($response) {
            return "HTTP $([int]$response.StatusCode), тип $($response.ContentType)"
        }
        return $_.Exception.Message
    }
}

# Возвращает одну строку отчёта. Если WSUS не выдаст карточку, сохраняем GUID и причину.
function Get-UnknownUpdateDetails {
    param($Row, [datetime]$LastReport)

    $item = [ordered]@{
        UpdateId = $Row.UpdateId
        KB = ''
        Title = ''
        Products = ''
        Classification = ''
        Revision = $null
        Superseded = $null
        ArrivalUtc = ''
        LastReportUtc = $LastReport.ToString('yyyy-MM-dd HH:mm:ss')
        AfterReport = $null
        Error = ''
    }
    try {
        # Строка отчёта ПК содержит статус и GUID. Название и KB берём из карточки WSUS.
        $update = $Row.GetUpdate()
        if (-not $update) { throw 'WSUS не вернул карточку обновления.' }
        $item.Title = $update.Title
        $item.KB = $update.KnowledgebaseArticles -join ', '
        $item.Products = $update.ProductTitles -join ', '
        $item.Classification = $update.UpdateClassificationTitle
        $item.Revision = $update.Id.RevisionNumber
        $item.Superseded = $update.IsSuperseded
        # ArrivalDate относится к поступлению этой редакции на опрашиваемый WSUS.
        $item.ArrivalUtc = $update.ArrivalDate.ToString('yyyy-MM-dd HH:mm:ss')
        $item.AfterReport = $update.ArrivalDate -gt $LastReport
    } catch {
        $item.Error = $_.Exception.GetBaseException().Message
    }
    return [pscustomobject]$item
}

# Без host исправный обработчик возвращает 400 ещё до обращения к WSUS.
$url = 'http://localhost:8530/wsus-live/status.ashx'
$computerUrl = $url + '?host=' + [Uri]::EscapeDataString($ComputerName)
Write-Host "IIS без host (ожидается 400): $(Test-LiveRequest $url)"
Write-Host "IIS для $($ComputerName): $(Test-LiveRequest $computerUrl)"

try {
    # Проверяем маршрут локально, без автоматического перехода с IP головного сервера.
    if ($Arms) {
        foreach ($suffix in '', '&details=1') {
            $uri = $computerUrl.Replace('/status.ashx', '/updates.ashx') + $suffix
            $request = [Net.HttpWebRequest]::Create($uri)
            $request.AllowAutoRedirect = $false
            $request.Timeout = 30000
            $response = $null
            try {
                try { $response = $request.GetResponse() }
                catch [Net.WebException] {
                    $response = $_.Exception.Response
                    if (!$response) { throw }
                }
                Write-Host "ARMS $uri HTTP $([int]$response.StatusCode) $($response.Headers['Location'])"
                if ([int]$response.StatusCode -ne 302) {
                    $reader = [IO.StreamReader]::new($response.GetResponseStream())
                    try { Write-Host ($reader.ReadToEnd()) } finally { $reader.Dispose() }
                }
            } finally { if ($response) { $response.Dispose() } }
        }
    }
    $step = 'Подключение к локальному WSUS'
    $api = [Reflection.Assembly]::LoadWithPartialName('Microsoft.UpdateServices.Administration')
    if (-not $api) { throw 'Не найдена библиотека WSUS Admin API.' }
    $wsus = [Microsoft.UpdateServices.Administration.AdminProxy]::GetUpdateServer()

    # Повторяем фильтр Status.cs, включая точное сравнение имени без учёта регистра.
    $step = 'GetComputerTargets'
    $scope = New-Object Microsoft.UpdateServices.Administration.ComputerTargetScope
    $scope.NameIncludes = $ComputerName
    $scope.IncludeDownstreamComputerTargets = $true
    $computers = @($wsus.GetComputerTargets($scope) | Where-Object { $_.FullDomainName -eq $ComputerName })
    Write-Host "Точных совпадений с учётом реплик: $($computers.Count)"
    if ($computers.Count -eq 0) { Write-Host '404 — нет точного совпадения.'; return }
    if ($computers.Count -gt 1) { Write-Host '409 — имя дублируется.'; return }

    $step = 'LastReportedStatusTime'
    $pc = $computers[0]
    if ($Arms) {
        Write-Host "ParentServerId: $($pc.ParentServerId)"
        if ($pc.ParentServerId -ne [guid]::Empty) {
            Write-Host "Ожидается 302 на $($wsus.GetDownstreamServer($pc.ParentServerId).FullDomainName)"
        }
    }
    Write-Host "Последний отчёт (UTC): $($pc.LastReportedStatusTime.ToString('yyyy-MM-dd HH:mm:ss'))"
    if ($pc.LastReportedStatusTime -eq [DateTime]::MinValue) {
        Write-Host '503 — у этого WSUS нет первого отчёта компьютера.'
        return
    }

    $step = 'GetUpdateInstallationInfoPerUpdate'
    $updates = New-Object Microsoft.UpdateServices.Administration.UpdateScope
    $updates.ApprovedStates = [Microsoft.UpdateServices.Administration.ApprovedStates]::LatestRevisionApproved
    $rows = $pc.GetUpdateInstallationInfoPerUpdate($updates)
    Write-Host "Строк от WSUS: $($rows.Count)"

    # Проверяем одобрения на установку для этого компьютера с учётом его групп.
    $step = 'Чтение UpdateApprovalAction и UpdateInstallationState'
    $required = @($rows | Where-Object { $_.UpdateApprovalAction -eq 'Install' })
    Write-Host "Назначено на установку: $($required.Count)"
    $states = $required | Group-Object -Property UpdateInstallationState
    foreach ($state in $states) { Write-Host "  $($state.Name): $($state.Count)" }

    # Только эти четыре состояния вызывают тревогу. Unknown остаётся в диагностике.
    $pending = 'NotInstalled', 'Downloaded', 'Failed', 'InstalledPendingReboot'
    if ($states | Where-Object { $_.Name -in $pending }) {
        Write-Host 'Прямой запрос: HTTP 200, ответ 0.'
    } else {
        Write-Host 'Прямой запрос: HTTP 200, ответ 1.'
    }

    # Дополнительные обращения к WSUS нужны только при явном запросе подробностей.
    if ($UnknownCsv) {
        $step = 'Подготовка списка Unknown'
        $unknown = @($required | Where-Object { $_.UpdateInstallationState -eq 'Unknown' })
        if ($unknown.Count -eq 0) {
            Write-Host 'Назначенных обновлений со статусом Unknown нет. CSV не создавался.'
            return
        }
        if (Test-Path -LiteralPath $UnknownCsv) { throw "Файл уже существует: $UnknownCsv" }
        Write-Host "Получаем карточки WSUS для $($unknown.Count) обновлений Unknown..."
        $details = foreach ($row in $unknown) {
            Get-UnknownUpdateDetails -Row $row -LastReport $pc.LastReportedStatusTime
        }
        $step = 'Запись CSV'
        $details = @($details | Sort-Object ArrivalUtc, Title)
        $details | Export-Csv -LiteralPath $UnknownCsv -Delimiter ';' -Encoding UTF8 -NoTypeInformation -NoClobber
        Write-Host "CSV: $((Resolve-Path -LiteralPath $UnknownCsv).Path)"
        Write-Host "Поступили после последнего отчёта: $(@($details | Where-Object AfterReport).Count)"
        Write-Host "Заменены более новыми обновлениями: $(@($details | Where-Object Superseded).Count)"
        Write-Host "Ошибок чтения карточек: $(@($details | Where-Object Error).Count)"
        foreach ($item in $details) {
            if ($item.Error) { Write-Warning "$($item.UpdateId): $($item.Error)" }
            else { Write-Host "$($item.ArrivalUtc)  $($item.Title)" }
        }
    }
} catch {
    Write-Host "Прямой запрос: ошибка на этапе $step."
    # PowerShell может скрыть подробности WSUS во вложенном исключении.
    $errorDetail = $_.Exception
    while ($errorDetail) {
        Write-Host "$($errorDetail.GetType().FullName): $($errorDetail.Message)"
        $errorDetail = $errorDetail.InnerException
    }
    exit 1
}
