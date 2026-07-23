# windowsUpdatesWsusExport.ps1
# ЭКСПОРТЁР ПЛОЩАДКИ: WSUS Admin API -> плоский JSON "FQDN -> pending".
# По отношению к WSUS — ТОЛЬКО ЧТЕНИЕ, ничего не меняет.
# Единственная запись на диск — JSON-файл по пути из -OutFile (если задан).
#
# Два режима:
#   без параметров      — разведочный: сводка, топ-10 и JSON-срез в консоль
#                         (сверка с консолью WSUS, проверка регистра FQDN);
#   -OutFile <путь>     — боевой (для scheduled task): тихо собрать и атомарно
#                         перезаписать JSON; при сбое старый файл НЕ трогается
#                         (сработает триггер устаревания в Zabbix), ошибка
#                         уходит в журнал Application от источника 'WsusExport'.
#
# Запускать: на самом WSUS-сервере площадки (там есть сборка
#   Microsoft.UpdateServices.Administration и запрос к localhost — без double-hop).
# Учётка: член "WSUS Administrators" или "WSUS Reporters" (для чтения хватит
#   Reporters). Scheduled task гоняет под SYSTEM — на самом сервере ему хватает прав.
#
# Модель: локальный scope, downstream НЕ включаем — каждая реплика отдаёт
#   только свои хосты, так метрика ляжет на конкретный целевой узел без двойного учёта.

param(
    # Путь итогового JSON-файла (боевой режим). Пусто — разведочный режим.
    [string]$OutFile
)

# --- Сводка счётчиков по одному компьютеру ---
# Инкапсулирует один вызов GetSummariesPerComputerTarget (один round-trip к API,
# поэтому быстро) и раскладку статусов на две величины: строгую "needing"
# (для сверки с консолью) и широкую "pending" (то, что реально шлём в Zabbix).
function Get-WsusPendingByHost {
    <#
    .SYNOPSIS
        Возвращает по каждому компьютеру локального WSUS количество
        одобренных, но не установленных обновлений.
    .DESCRIPTION
        Идёт по локальным (не downstream) хостам. Для каждого суммирует статусы
        одобренных обновлений. "pending" (широкий счётчик, отдаётся в JSON) =
        NotInstalled + Downloaded + Failed + InstalledPendingReboot — по требованию
        считаем не установленным всё, что не доведено до Installed, вне зависимости
        от причины. "needingStrict" (NotInstalled + Downloaded) считается отдельно
        только для сверки с числом "нуждающихся" в консоли WSUS.
    .PARAMETER Wsus
        Объект IUpdateServer (подключение к локальному WSUS).
    .OUTPUTS
        [pscustomobject] с полями:
          Data          - Hashtable  FQDN -> [int] pending (для JSON)
          SumPending    - [int]      суммарный широкий счётчик по всем хостам
          SumNeeding    - [int]      суммарный строгий счётчик (сверка с консолью)
          HostsPending  - [int]      сколько хостов имеют pending > 0
          HostsTotal    - [int]      всего локальных хостов
    #>
    param(
        [Parameter(Mandatory)]
        $Wsus
    )

    # Карта Id (Guid компьютера) -> FQDN. Строим один раз, затем ищем по ней.
    # GetComputerTargets() без аргументов на листовой реплике = все её локальные хосты.
    $nameById = @{}
    foreach ($t in $Wsus.GetComputerTargets()) { $nameById[$t.Id] = $t.FullDomainName }

    # Область: только одобренные обновления (то, что реально катаем), локальные хосты.
    $updateScope = New-Object Microsoft.UpdateServices.Administration.UpdateScope
    $updateScope.ApprovedStates = [Microsoft.UpdateServices.Administration.ApprovedStates]::LatestRevisionApproved
    $computerScope = New-Object Microsoft.UpdateServices.Administration.ComputerTargetScope
    # IncludeDownstreamComputerTargets НЕ трогаем (по умолчанию $false) — локальный охват.

    $data = @{}
    $sumPending = 0
    $sumNeeding = 0

    foreach ($s in $Wsus.GetSummariesPerComputerTarget($updateScope, $computerScope)) {
        # строгий "needing" — как считает домашняя страница консоли
        $needing = $s.NotInstalledCount + $s.DownloadedCount
        # широкий "pending" — то, что уходит в метрику: + ошибки и ожидание перезагрузки
        $pending = $needing + $s.FailedCount + $s.InstalledPendingRebootCount

        # сопоставляем сводку с именем хоста; при промахе кладём Guid как запасной ключ
        $fqdn = $nameById[$s.ComputerTargetId]
        if ([string]::IsNullOrEmpty($fqdn)) { $fqdn = $s.ComputerTargetId.ToString() }

        $data[$fqdn] = [int]$pending
        $sumPending += $pending
        $sumNeeding += $needing
    }

    $hostsPending = ($data.Values | Where-Object { $_ -gt 0 }).Count

    return [pscustomobject]@{
        Data         = $data
        SumPending   = $sumPending
        SumNeeding   = $sumNeeding
        HostsPending = $hostsPending
        HostsTotal   = $data.Count
    }
}

# --- Подключение к локальному WSUS и сбор (общая часть обоих режимов) ---
try {
    [void][reflection.assembly]::LoadWithPartialName('Microsoft.UpdateServices.Administration')
    $wsus = [Microsoft.UpdateServices.Administration.AdminProxy]::GetUpdateServer()
    $ds = $wsus.GetDownstreamServers()
    $r = Get-WsusPendingByHost -Wsus $wsus

    if ($OutFile) {
        # --- Боевой режим: JSON с блоком _meta, атомарная запись ---
        # _meta — служебный ключ для шаблона здоровья выгрузки; с FQDN хоста
        # он не совпадёт никогда, поэтому клиентскому JSONPath не мешает.
        $doc = $r.Data.Clone()
        $doc['_meta'] = @{
            generated    = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() # unixtime для fuzzytime() в Zabbix
            wsus         = $wsus.Name
            hostsTotal   = $r.HostsTotal
            hostsPending = $r.HostsPending
            sumPending   = $r.SumPending
            downstream   = $ds.Count  # >0 = реплика перестала быть листовой, локальный scope недосчитывает
        }
        $json = ConvertTo-Json -InputObject $doc -Depth 3 -Compress

        # Атомарная замена: пишем во временный файл в том же каталоге и
        # переименовываем поверх — клиент никогда не получит полуфайл.
        # UTF-8 без BOM: BOM в начале ответа ломает JSONPath-препроцессинг.
        $tmp = "$OutFile.tmp"
        [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $OutFile -Force
        exit 0
    }
} catch {
    if ($OutFile) {
        # Боевой режим: молча в консоль нельзя (её никто не видит) — пишем в журнал.
        # Источник 'WsusExport' регистрирует deploy-скрипт установки задачи.
        try {
            Write-EventLog -LogName Application -Source 'WsusExport' -EntryType Error -EventId 1 `
                -Message "Сбой выгрузки WSUS -> $OutFile : $($_.Exception.Message)"
        } catch { } # источник не зарегистрирован — не падаем вторично, код возврата скажет своё
        exit 1
    }
    throw # разведочный режим: показать ошибку как есть
}

# --- Разведочный режим: диагностика в консоль ---
Write-Host "WSUS: $($wsus.Name), версия $($wsus.Version)" -ForegroundColor Cyan

# Проверка предположения о плоской иерархии: если у ЭТОЙ реплики есть свои
# нижестоящие серверы, локальный scope недосчитает хостов. Ожидаем: пусто.
if ($ds.Count -gt 0) {
    Write-Host "ВНИМАНИЕ: у этого WSUS есть $($ds.Count) нижестоящих серверов — реплика НЕ листовая, локальный scope недосчитает." -ForegroundColor Red
} else {
    Write-Host "Downstream нет — реплика листовая, локальный scope корректен." -ForegroundColor Green
}

Write-Host "`n[Сводка для сверки с консолью реплики]" -ForegroundColor Yellow
Write-Host ("  Всего локальных хостов:                 {0}" -f $r.HostsTotal)
Write-Host ("  Хостов с непоставленными (pending>0):   {0}" -f $r.HostsPending)
Write-Host ("  Сумма 'needing' (сверьте с консолью):   {0}" -f $r.SumNeeding)
Write-Host ("  Сумма 'pending' (уйдёт в метрику):      {0}" -f $r.SumPending)
Write-Host "  Примечание: 'needing' сопоставим с числом 'нуждающихся' в консоли;" -ForegroundColor DarkGray
Write-Host "  'pending' будет чуть больше на величину failed + ожидающих перезагрузки." -ForegroundColor DarkGray

# --- Топ-10 хостов по числу непоставленных: быстрый глазной контроль ---
Write-Host "`n[Топ-10 хостов по pending]" -ForegroundColor Yellow
$r.Data.GetEnumerator() |
    Sort-Object Value -Descending |
    Select-Object -First 10 @{ N = 'Хост'; E = { $_.Key } }, @{ N = 'Pending'; E = { $_.Value } } |
    Format-Table -AutoSize

# --- Итоговый JSON (плоский: FQDN -> число). Это и будет отдаваться по HTTP. ---
# ConvertTo-Json сам экранирует спецсимволы, ручной JsonEsc здесь не нужен.
Write-Host "[JSON-срез]" -ForegroundColor Yellow
ConvertTo-Json -InputObject $r.Data -Compress