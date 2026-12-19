using System;
using System.Configuration;
using System.Net;
using System.Web;
using Microsoft.UpdateServices.Administration;

namespace WsusLive
{
    /// <summary>Проверяет обновления одного компьютера по запросу Zabbix.</summary>
    public sealed class Status : IHttpHandler
    {
        // IIS может повторно использовать обработчик. Данные WSUS читаем при каждом запросе.
        public bool IsReusable { get { return true; } }

        /// <summary>Точка входа IIS. Возвращает 1 или 0. При ошибке Zabbix не получит значение.</summary>
        public void ProcessRequest(HttpContext context)
        {
            var request = context.Request;
            var response = context.Response;

            // Запрещаем кэширование и подмену пустого ответа страницей ошибки IIS.
            response.Cache.SetCacheability(HttpCacheability.NoCache);
            response.Cache.SetNoStore();
            response.TrySkipIisCustomErrors = true;
            response.ContentType = "text/plain";

            try
            {
                string proxies = ConfigurationManager.AppSettings["ProxyAddresses"];
                if (!Allowed(request.UserHostAddress, proxies))
                {
                    response.StatusCode = 403;
                    return;
                }

                if (request.HttpMethod != "GET")
                {
                    response.StatusCode = 405;
                    return;
                }

                // Например, для status.ashx?host=pc.example.org получим pc.example.org.
                Check(request.QueryString["host"], response);
            }
            catch (Exception ex)
            {
                // Ошибка связи с WSUS ничего не говорит об установке обновлений.
                response.StatusCode = 503;
                System.Diagnostics.Trace.TraceError("WSUS: {0}", ex);
            }
        }

        /// <summary>Разрешает запросы с самого сервера и с IP прокси из web.config.</summary>
        internal static bool Allowed(string remote, string addresses)
        {
            IPAddress client;
            if (!IPAddress.TryParse(remote, out client)) return false;
            if (IPAddress.IsLoopback(client)) return true;
            if (String.IsNullOrEmpty(addresses)) return false;

            // Сравниваем целые IP, чтобы разрешение для 192.0.2.10 не давало доступ с 192.0.2.1.
            foreach (string address in addresses.Split(','))
            {
                IPAddress proxy;
                if (IPAddress.TryParse(address, out proxy) && proxy.Equals(client))
                    return true;
            }
            return false;
        }

        /// <summary>Ищет единственную запись компьютера среди клиентов WSUS и его реплик.</summary>
        private static void Check(string host, HttpResponse response)
        {
            if (String.IsNullOrWhiteSpace(host) || host.Length > 253)
            {
                response.StatusCode = 400;
                return;
            }

            // GetUpdateServer() без параметров возвращает объект местного сервера WSUS.
            // Через него читаем отчёты, уже полученные сервером. К самому ПК не подключаемся.
            var wsus = AdminProxy.GetUpdateServer();

            // ComputerTargetScope задаёт условия поиска. Запрос уйдёт при вызове GetComputerTargets.
            var scope = new ComputerTargetScope();
            scope.NameIncludes = host; // Имя компьютера содержит строку из параметра host.
            // Включаем компьютеры, сведения о которых нижестоящие WSUS передали этому серверу.
            // Отдельно подключаться к каждой реплике не нужно.
            scope.IncludeDownstreamComputerTargets = true;

            // GetComputerTargets возвращает список подходящих компьютеров, возможно пустой.
            // candidate — очередная запись WSUS, computer — найденное точное совпадение.
            IComputerTarget computer = null;
            foreach (IComputerTarget candidate in wsus.GetComputerTargets(scope))
            {
                // FullDomainName — полное имя из WSUS. Запрос pc.example.org может вернуть
                // и testpc.example.org, поэтому сравниваем имена целиком без учёта регистра.
                if (!String.Equals(candidate.FullDomainName, host, StringComparison.OrdinalIgnoreCase))
                    continue;

                if (computer != null)
                {
                    // Две записи с одним именем. Нельзя определить, чей отчёт верный.
                    response.StatusCode = 409;
                    return;
                }
                computer = candidate;
            }

            if (computer == null)
            {
                response.StatusCode = 404;
                return;
            }

            // Передаём саму запись из WSUS. По ней можно запросить обновления именно этого ПК.
            CheckUpdates(computer, response);
        }

        /// <summary>Возвращает 0 при подтверждённом пропуске и 1, если в отчёте таких пропусков нет.</summary>
        private static void CheckUpdates(IComputerTarget computer, HttpResponse response)
        {
            // LastReportedStatusTime — время последнего отчёта ПК о состоянии обновлений.
            // DateTime.MinValue означает, что ПК зарегистрирован, но ещё ни разу не отчитался.
            if (computer.LastReportedStatusTime == DateTime.MinValue)
            {
                response.StatusCode = 503;
                return;
            }

            // UpdateScope — фильтр для следующего запроса. Выбираем обновления, у которых
            // последняя редакция одобрена хотя бы для одной группы компьютеров на сервере.
            var updates = new UpdateScope();
            updates.ApprovedStates = ApprovedStates.LatestRevisionApproved;

            // Один запрос возвращает список состояний обновлений для выбранного ПК.
            // В каждой записи info есть два важных для нас поля. Например, Install и Downloaded
            // означают, что обновление назначено этому ПК, но пока только скачано.
            foreach (IUpdateInstallationInfo info in computer.GetUpdateInstallationInfoPerUpdate(updates))
            {
                // UpdateApprovalAction — что WSUS предписывает этому ПК с учётом его групп.
                // Если установка назначена только другой группе, пропускаем это обновление.
                if (info.UpdateApprovalAction != UpdateApprovalAction.Install)
                    continue;

                // UpdateInstallationState — что сам ПК сообщил WSUS об этом обновлении.
                switch (info.UpdateInstallationState)
                {
                    case UpdateInstallationState.NotInstalled:           // Не установлено.
                    case UpdateInstallationState.Downloaded:             // Только скачано.
                    case UpdateInstallationState.Failed:                 // Установка завершилась ошибкой.
                    case UpdateInstallationState.InstalledPendingReboot: // Нужна перезагрузка.
                        // Любого из этих состояний достаточно для ответа 0.
                        response.Write("0");
                        return;

                    default:
                        // Включая Unknown. Проверяем дальше, пока не найдём явный пропуск.
                        continue;
                }
            }

            // Подтверждённых пропусков нет, даже если часть статусов неизвестна.
            response.Write("1");
        }
    }
}
