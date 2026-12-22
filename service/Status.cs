using System;
using System.Collections.Generic;
using System.Configuration;
using System.Net;
using System.Web;
using Microsoft.UpdateServices.Administration;

namespace WsusLive
{
    /// <summary>Общий вход IIS для проверки Zabbix и панели ARMS.</summary>
    public abstract class Handler : IHttpHandler
    {
        public bool IsReusable { get { return true; } }
        protected abstract string AddressKey { get; }

        /// <summary>Проверяет доступ и ищет единственную запись, включая клиентов реплик.</summary>
        public void ProcessRequest(HttpContext context)
        {
            var request = context.Request;
            var response = context.Response;
            response.Cache.SetCacheability(HttpCacheability.NoCache);
            response.Cache.SetNoStore();
            response.TrySkipIisCustomErrors = true;
            response.ContentType = "text/plain";
            try
            {
                if (!Allowed(request.UserHostAddress, ConfigurationManager.AppSettings[AddressKey]))
                    Error(response, 403, "forbidden");
                else if (request.HttpMethod != "GET")
                    Error(response, 405, "method");
                else
                    Check(context);
            }
            catch (Exception ex)
            {
                response.Clear();
                Error(response, 503, "wsus_unavailable");
                System.Diagnostics.Trace.TraceError("WSUS: {0}", ex);
            }
        }

        /// <summary>При ошибке метрику Zabbix оставляем пустой.</summary>
        protected virtual void Error(HttpResponse response, int code, string reason)
        {
            response.StatusCode = code;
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
        private void Check(HttpContext context)
        {
            var response = context.Response;
            string host = context.Request.QueryString["host"];
            if (String.IsNullOrWhiteSpace(host) || host.Length > 253)
            {
                Error(response, 400, "invalid_host");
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
                    Error(response, 409, "duplicate");
                    return;
                }
                computer = candidate;
            }

            if (computer == null)
            {
                Error(response, 404, "not_found");
                return;
            }

            // На головном сервере отчёт реплики может отставать или отсутствовать.
            if (Route(context, wsus, computer)) return;
            if (computer.LastReportedStatusTime == DateTime.MinValue)
                Error(response, 503, "no_report");
            else
                Render(context, computer);
        }

        /// <summary>По умолчанию Zabbix работает с локальной копией отчёта.</summary>
        protected virtual bool Route(HttpContext context, IUpdateServer server, IComputerTarget pc)
        {
            return false;
        }

        /// <summary>Формирует ответ по отчёту клиента.</summary>
        protected abstract void Render(HttpContext context, IComputerTarget pc);

        /// <summary>Отбирает назначенные ПК обновления, включая неизвестные для сводки.</summary>
        protected static IEnumerable<IUpdateInstallationInfo> Rows(IComputerTarget pc)
        {
            var scope = new UpdateScope { ApprovedStates = ApprovedStates.LatestRevisionApproved };
            foreach (IUpdateInstallationInfo row in pc.GetUpdateInstallationInfoPerUpdate(scope))
            {
                if (row.UpdateApprovalAction != UpdateApprovalAction.Install) continue;
                switch (row.UpdateInstallationState)
                {
                    case UpdateInstallationState.Unknown:
                    case UpdateInstallationState.NotInstalled:
                    case UpdateInstallationState.Downloaded:
                    case UpdateInstallationState.Failed:
                    case UpdateInstallationState.InstalledPendingReboot:
                        yield return row;
                        break;
                }
            }
        }
    }

    /// <summary>Булева метрика Zabbix без загрузки метаданных.</summary>
    public sealed class Status : Handler
    {
        protected override string AddressKey { get { return "ProxyAddresses"; } }

        /// <summary>Первого подтверждённого пропуска достаточно для тревоги.</summary>
        protected override void Render(HttpContext context, IComputerTarget pc)
        {
            foreach (var row in Rows(pc))
            {
                if (row.UpdateInstallationState == UpdateInstallationState.Unknown) continue;
                context.Response.Write("0");
                return;
            }
            context.Response.Write("1");
        }
    }
}
