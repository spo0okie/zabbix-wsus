using System;
using System.Collections.Generic;
using System.Web;
using System.Web.Script.Serialization;
using Microsoft.UpdateServices.Administration;

namespace WsusLive
{
    /// <summary>Сводка и детализация для панели ARMS.</summary>
    public sealed class Updates : Handler
    {
        protected override string AddressKey { get { return "ArmsAddresses"; } }

        /// <summary>Сериализует весь ответ до записи в IIS.</summary>
        private static void Json(HttpResponse response, object data)
        {
            string body = new JavaScriptSerializer().Serialize(data);
            response.ContentType = "application/json";
            response.Write(body);
        }

        /// <summary>Скрывает внутренние сообщения WSUS.</summary>
        protected override void Error(HttpResponse response, int code, string reason)
        {
            response.StatusCode = code;
            Json(response, new { error = reason });
        }

        /// <summary>Перенаправляет к реплике до чтения её отчёта.</summary>
        protected override bool Route(HttpContext context, IUpdateServer server, IComputerTarget pc)
        {
            var request = context.Request;
            var details = request.QueryString["details"];
            if (details != null && details != "1")
            {
                Error(context.Response, 400, "invalid_details");
                return true;
            }
            if (pc.ParentServerId == Guid.Empty) return false;

            string name = server.GetDownstreamServer(pc.ParentServerId).FullDomainName;
            if (Uri.CheckHostName(name) != UriHostNameType.Dns)
                throw new InvalidOperationException("Неизвестный сервер WSUS");

            // Используем порт IIS и фиксированный путь, без заголовка Host.
            var target = new UriBuilder(request.IsSecureConnection ? "https" : "http",
                name, Int32.Parse(request.ServerVariables["SERVER_PORT"]), "/wsus-live/updates.ashx");
            target.Query = "host=" + Uri.EscapeDataString(request.QueryString["host"])
                + (details == "1" ? "&details=1" : "");
            context.Response.StatusCode = 302;
            context.Response.RedirectLocation = target.Uri.AbsoluteUri;
            return true;
        }

        /// <summary>Строит счётчики и запрошенные строки за один проход.</summary>
        protected override void Render(HttpContext context, IComputerTarget pc)
        {
            var seen = new HashSet<Guid>();
            var items = context.Request.QueryString["details"] == "1" ? new List<object>() : null;
            int pending = 0, failed = 0, reboot = 0, unknown = 0;
            foreach (var row in Rows(pc))
            {
                if (!seen.Add(row.UpdateId)) continue;
                var state = row.UpdateInstallationState;
                if (state == UpdateInstallationState.Unknown) { unknown++; continue; }
                if (state == UpdateInstallationState.InstalledPendingReboot) reboot++;
                else pending++;
                if (state == UpdateInstallationState.Failed) failed++;
                if (items != null) items.Add(Describe(row));
            }
            var result = new Dictionary<string, object> {
                { "host", pc.FullDomainName },
                { "lastReportedUtc", pc.LastReportedStatusTime.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", System.Globalization.CultureInfo.InvariantCulture) },
                { "pending", pending }, { "failed", failed }, { "reboot", reboot }, { "unknown", unknown }
            };
            if (items != null) result.Add("updates", items);
            Json(context.Response, result);
        }

        /// <summary>При недоступности метаданных сохраняет идентификатор и статус.</summary>
        private static object Describe(IUpdateInstallationInfo row)
        {
            var kb = new List<string>();
            string title = "";
            try
            {
                var update = row.GetUpdate();
                title = update.Title ?? "";
                foreach (string article in update.KnowledgebaseArticles)
                    kb.Add(article.StartsWith("KB", StringComparison.OrdinalIgnoreCase) ? article : "KB" + article);
            }
            catch (Exception ex)
            {
                System.Diagnostics.Trace.TraceWarning("WSUS {0}: {1}", row.UpdateId, ex.Message);
            }
            return new { id = row.UpdateId, kb, title, state = row.UpdateInstallationState.ToString() };
        }
    }
}
