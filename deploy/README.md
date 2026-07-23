# Схема развертывания

Развертывание выполняется **поплощадочно** и состоит из двух частей:
серверная (на WSUS площадки) и Zabbix (импорт шаблонов и линковка).
Начинать с одной пилотной площадки, остальные — после обкатки.

## Схема

```
[WSUS площадки]
   |  scheduled task 'Zabbix WSUS pending export', каждые 5 мин, под SYSTEM
   |  windowsUpdatesWsusExport.ps1 -OutFile C:\inetpub\wsus-status\pending.json
   |  (атомарная запись: *.tmp -> rename; при сбое старый файл не трогается,
   |   ошибка — в журнал Application, источник WsusExport)
   v
[C:\inetpub\wsus-status\pending.json]
   |  {"_meta":{...служебный блок...}, "fqdn1": 3, "fqdn2": 0, ...}
   |  отдаётся vdir'ом /wsus-status сайта 'WSUS Administration' (порт 8530)
   v
[Zabbix-прокси площадки]
   |-- HTTP agent на КАЖДОМ целевом узле: JSONPath $['{HOST.HOST}'] -> число,
   |   триггер > 0                        (шаблон 'WSUS Windows updates pending')
   `-- HTTP agent на WSUS-хосте: JSONPath $._meta -> свежесть/полнота выгрузки
                                          (шаблон 'WSUS export health')
```

Контракт JSON: плоский объект `FQDN -> pending`, плюс служебный ключ `_meta`
(`generated` — unixtime формирования, `wsus`, `hostsTotal`, `hostsPending`,
`sumPending`, `downstream`). `_meta` не может совпасть с FQDN и клиентскому
JSONPath не мешает.

## Предусловия (проверить до начала)

- WSUS-реплика площадки **листовая**: разведочный прогон экспортёра пишет
  зелёное «Downstream нет». Если нет — стоп, разбирать топологию.
- Разведочный прогон **сходится с консолью** реплики (сумма `needing`), а
  FQDN в JSON-срезе посимвольно (включая регистр) совпадают с именами узлов
  в Zabbix.
- Zabbix-сервер **6.0+** (шаблоны в YAML формата 6.0).
- Zabbix-прокси площадки имеет сетевой доступ к WSUS на **8530/tcp**
  (обычно уже открыт — это порт синхронизации агентов Windows Update).

## Часть 1: WSUS-сервер площадки (от администратора)

1. Скопировать каталог репозитория на сервер, например в `C:\Tools\zabbix-wsus`.
2. Создать каталог выгрузки и виртуальный каталог IIS:

   ```powershell
   powershell -ExecutionPolicy Bypass -File C:\Tools\zabbix-wsus\deploy\installIisVdir.ps1
   ```

3. Зарегистрировать scheduled task (сразу сделает первый прогон):

   ```powershell
   powershell -ExecutionPolicy Bypass -File C:\Tools\zabbix-wsus\deploy\installExportTask.ps1
   ```

4. Проверить отдачу (с самого сервера, затем с прокси площадки):

   ```powershell
   Invoke-WebRequest http://localhost:8530/wsus-status/pending.json -UseBasicParsing
   ```

   ```bash
   curl -s http://<wsus-fqdn>:8530/wsus-status/pending.json | head -c 500
   ```

Оба install-скрипта идемпотентны: повторный запуск безопасен и применяет
новые параметры. Обновление экспортёра = копирование новой версии `.ps1`
поверх старой, задача подхватит на следующем запуске.

## Часть 2: Zabbix

1. Импортировать оба шаблона из `zabbix/`:
   `template_wsus_updates_pending.yaml`, `template_wsus_export_health.yaml`.
2. В **шаблоне площадки** задать макрос `{$WSUS}` = FQDN WSUS-сервера
   площадки. Ни один из двух шаблонов НАРОЧНО не объявляет `{$WSUS}` у себя —
   чтобы пустое значение не перекрыло значение шаблона площадки.
3. Прилинковать `WSUS Windows updates pending` к шаблону площадки (метрика
   появится на всех узлах площадки). Для обкатки — сначала напрямую к
   2–3 тестовым узлам.
4. Завести WSUS-сервер площадки как хост в Zabbix (если его ещё нет) и
   прилинковать `WSUS export health` + шаблон площадки (ради `{$WSUS}`;
   иначе задать `{$WSUS}` макросом хоста).

Тюнинг по месту (макросы шаблонов): `{$WSUS.INTERVAL}` (5m),
`{$WSUS.NODATA}` (30m), `{$WSUS.MAXAGE}` (30m), `{$WSUS.PORT}` (8530).

## Проверки после развертывания

- На WSUS-хосте: элемент «Время формирования» показывает недавнее время,
  «хостов в выгрузке» совпадает с консолью реплики, триггеры молчат.
- На тестовых узлах: значение приходит и совпадает с консолью WSUS для
  этого компьютера.
- Узлы с item в состоянии **unsupported** — кандидаты на расхождение FQDN
  (регистр!) или незарегистрированные в WSUS машины; разобрать каждый.
- Негативный тест: остановить/отключить задачу — через `{$WSUS.MAXAGE}`
  должен загореться «Выгрузка WSUS устарела»; включить обратно — погаснуть.

## Откат (на площадке)

```powershell
Unregister-ScheduledTask -TaskName 'Zabbix WSUS pending export' -Confirm:$false
Remove-WebVirtualDirectory -Site 'WSUS Administration' -Name 'wsus-status'
Remove-Item C:\inetpub\wsus-status -Recurse -Force
```

В Zabbix — отлинковать шаблоны. Сам WSUS ни на одном шаге не менялся.

## Известные ограничения

- Потолок скорости гашения триггера — отчёт клиента в WSUS (detection
  frequency, по умолчанию до ~22 ч). Частота выгрузки и опроса это не лечит;
  в процесс раскатки нужно встраивать форс-репорт (`wuauclt /reportnow` /
  USO). Подробнее — CLAUDE.md п.6; сквозной замер лага ещё не проводился.
- Выгрузка отдаётся по HTTP без аутентификации (анонимный vdir): в ней нет
  секретов — только FQDN и число обновлений, доступ и так есть у всей сети
  площадки. Если это станет неприемлемо — переход на 8531/https и
  `{$WSUS.PORT}`.
