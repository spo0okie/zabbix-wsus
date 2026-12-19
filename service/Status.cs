using System;
using System.Configuration;
using System.Net;
using System.Text.RegularExpressions;
using System.Web;
using Microsoft.UpdateServices.Administration;

namespace WsusLive
{
    /// <summary>Обработчик IIS для прямой проверки одного компьютера через локальный WSUS.</summary>
    public sealed class Status : IHttpHandler
    {
        // Между запросами состояние компьютера не сохраняется.
        public bool IsReusable { get { return true; } }

        /// <summary>Принимает GET от прокси площадки и выдаёт один бит либо ошибку без значения.</summary>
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
                if (!Allowed(request.UserHostAddress, ConfigurationManager.AppSettings["ProxyAddresses"]))
                {
                    response.StatusCode = 403;
                    return;
                }
                if (request.HttpMethod != "GET")
                {
                    response.StatusCode = 405;
                    return;
                }

                string value;
                response.StatusCode = Check(request.QueryString["host"], out value);
                if (value != null) response.Write(value);
            }
            catch (Exception ex)
            {
                // Детали исключений WSUS остаются на сервере.
                response.StatusCode = 503;
                System.Diagnostics.Trace.TraceError("WSUS: {0}", ex);
            }
        }

        /// <summary>Сверяет адрес TCP-клиента со списком IP прокси, разрешая локальную диагностику.</summary>
        internal static bool Allowed(string remote, string addresses)
        {
            IPAddress ip;
            if (!IPAddress.TryParse(remote, out ip)) return false;
            if (IPAddress.IsLoopback(ip)) return true;
            foreach (var address in (addresses ?? "").Split(','))
            {
                IPAddress allowed;
                if (IPAddress.TryParse(address, out allowed) && allowed.Equals(ip)) return true;
            }
            return false;
        }

        /// <summary>Возвращает HTTP-код для FQDN. Только при успехе записывает в value строку 0 или 1.</summary>
        internal static int Check(string host, out string value)
        {
            value = null;
            if (String.IsNullOrEmpty(host) || host.Length > 253 ||
                !Regex.IsMatch(host, @"\A(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\z"))
                return 400;

            var wsus = AdminProxy.GetUpdateServer();
            var scope = new ComputerTargetScope { NameIncludes = host, IncludeDownstreamComputerTargets = false };
            IComputerTarget computer = null;
            foreach (IComputerTarget candidate in wsus.GetComputerTargets(scope))
            {
                // NameIncludes ищет подстроку. Совпадение должно быть полным и единственным.
                if (!String.Equals(candidate.FullDomainName, host, StringComparison.OrdinalIgnoreCase)) continue;
                if (computer != null) return 409;
                computer = candidate;
            }
            if (computer == null) return 404;
            if (computer.LastReportedStatusTime == DateTime.MinValue) return 503;

            var updates = new UpdateScope { ApprovedStates = ApprovedStates.LatestRevisionApproved };
            bool unknown = false;
            foreach (IUpdateInstallationInfo info in computer.GetUpdateInstallationInfoPerUpdate(updates))
            {
                // Учитываем действие одобрения для этой машины с учётом её групп.
                if (info.UpdateApprovalAction != UpdateApprovalAction.Install) continue;
                switch (info.UpdateInstallationState)
                {
                    case UpdateInstallationState.NotInstalled:
                    case UpdateInstallationState.Downloaded:
                    case UpdateInstallationState.Failed:
                    case UpdateInstallationState.InstalledPendingReboot:
                        value = "0";
                        return 200;
                    case UpdateInstallationState.Installed:
                    case UpdateInstallationState.NotApplicable:
                        break;
                    default:
                        // Неопределённость не отменяет доказанный пропуск в следующей строке.
                        unknown = true;
                        break;
                }
            }
            if (unknown) return 503;
            value = "1";
            return 200;
        }
    }
}
