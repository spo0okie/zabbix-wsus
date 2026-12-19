using System;
using System.Collections.Generic;
using System.IO;
using System.Web;
using System.Web.Hosting;
using WsusLive;
using Microsoft.UpdateServices.Administration;

// Минимальная имитация WSUS для запуска тестов на ПК без роли WSUS.
namespace Microsoft.UpdateServices.Administration
{
    public enum ApprovedStates { LatestRevisionApproved }
    public enum UpdateApprovalAction { NotApproved, Install, Uninstall }
    public enum UpdateInstallationState { Unknown, Installed, NotApplicable, Failed, Downloaded, NotInstalled, InstalledPendingReboot }

    /// <summary>Параметры запроса компьютеров.</summary>
    public class ComputerTargetScope { public string NameIncludes; public bool IncludeDownstreamComputerTargets; }
    /// <summary>Параметры отбора обновлений.</summary>
    public class UpdateScope { public ApprovedStates ApprovedStates; }
    /// <summary>Состояние и эффективное одобрение одного обновления.</summary>
    public class IUpdateInstallationInfo
    {
        public UpdateApprovalAction UpdateApprovalAction = UpdateApprovalAction.Install;
        public UpdateInstallationState UpdateInstallationState;
    }

    /// <summary>Компьютер с изменяемым набором отчётов.</summary>
    public class IComputerTarget
    {
        public string FullDomainName;
        public DateTime LastReportedStatusTime = DateTime.UtcNow;
        public List<IUpdateInstallationInfo> Rows = new List<IUpdateInstallationInfo>();

        /// <summary>Возвращает состояние на момент запроса.</summary>
        public List<IUpdateInstallationInfo> GetUpdateInstallationInfoPerUpdate(UpdateScope scope) { return Rows; }
    }

    /// <summary>Возвращает тестовые компьютеры либо имитирует сбой API.</summary>
    public class AdminProxy
    {
        public static List<IComputerTarget> Machines = new List<IComputerTarget>();
        public static bool Offline;
        /// <summary>Имитирует открытие нового подключения.</summary>
        public static AdminProxy GetUpdateServer()
        {
            if (Offline) throw new Exception("WSUS offline");
            return new AdminProxy();
        }
        /// <summary>Включает частичные совпадения, как поиск по подстроке.</summary>
        public List<IComputerTarget> GetComputerTargets(ComputerTargetScope scope)
        {
            if (scope.IncludeDownstreamComputerTargets || String.IsNullOrEmpty(scope.NameIncludes))
                throw new Exception("Invalid scope");
            return Machines;
        }
    }
}

/// <summary>Проверяет реальные HTTP-ответы обработчика без установки IIS.</summary>
class LiveTests
{
    static int count;

    /// <summary>Сверяет код, тело ответа и запрет кэширования.</summary>
    static void Expect(int code, string body, string query = "host=PC.example.org")
    {
        var output = new StringWriter();
        var request = new SimpleWorkerRequest("/", AppDomain.CurrentDomain.BaseDirectory, "status.ashx", query, output);
        var context = new HttpContext(request);
        new Status().ProcessRequest(context);
        context.Response.Flush();
        if (context.Response.StatusCode != code || output.ToString() != body ||
            context.Response.Cache.GetCacheability() != HttpCacheability.NoCache)
            throw new Exception(String.Format("Test {0}: expected {1}/{2}, got {3}/{4}", count + 1,
                code, body, context.Response.StatusCode, output));
        count++;
    }

    /// <summary>Проверяет обычные состояния, переходы между опросами и ошибки.</summary>
    static void Main()
    {
        if (Status.Allowed("192.0.2.1", "192.0.2.10") || !Status.Allowed("192.0.2.1", "192.0.2.10,192.0.2.1"))
            throw new Exception("Invalid proxy filter");
        Expect(400, "", "");
        Expect(400, "", "host=pc");
        Expect(400, "", "host=pc.example.org&host=other.example.org");
        AdminProxy.Machines.Add(new IComputerTarget { FullDomainName = "otherpc.example.org" });
        Expect(404, "");
        var pc = new IComputerTarget { FullDomainName = "pc.example.org" };
        AdminProxy.Machines.Add(pc);
        Expect(200, "1");
        var update = new IUpdateInstallationInfo();
        pc.Rows.Add(update);
        Expect(503, "");
        foreach (var state in new[] { UpdateInstallationState.Downloaded, UpdateInstallationState.Failed,
            UpdateInstallationState.InstalledPendingReboot, UpdateInstallationState.NotInstalled })
        {
            update.UpdateInstallationState = state;
            Expect(200, "0");
        }
        update.UpdateApprovalAction = UpdateApprovalAction.NotApproved;
        Expect(200, "1");
        update.UpdateApprovalAction = UpdateApprovalAction.Uninstall;
        Expect(200, "1");
        update.UpdateApprovalAction = UpdateApprovalAction.Install;
        update.UpdateInstallationState = UpdateInstallationState.Installed;
        Expect(200, "1");
        update.UpdateInstallationState = UpdateInstallationState.NotApplicable;
        Expect(200, "1");
        pc.Rows.Insert(0, new IUpdateInstallationInfo());
        update.UpdateInstallationState = UpdateInstallationState.Failed;
        Expect(200, "0");
        pc.LastReportedStatusTime = DateTime.MinValue;
        Expect(503, "");
        AdminProxy.Machines.Add(pc);
        Expect(409, "");
        AdminProxy.Offline = true;
        Expect(503, "");
        Console.WriteLine("OK: {0} HTTP tests + proxy filter", count);
    }
}
