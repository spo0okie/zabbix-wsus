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
        public static List<IComputerTarget> DownstreamMachines = new List<IComputerTarget>();
        public static bool Offline;
        /// <summary>Имитирует открытие нового подключения.</summary>
        public static AdminProxy GetUpdateServer()
        {
            if (Offline) throw new Exception("WSUS offline");
            return new AdminProxy();
        }
        /// <summary>Ищет по части имени среди местных ПК и, по запросу, клиентов реплик.</summary>
        public List<IComputerTarget> GetComputerTargets(ComputerTargetScope scope)
        {
            var computers = new List<IComputerTarget>(Machines);
            if (scope.IncludeDownstreamComputerTargets)
                computers.AddRange(DownstreamMachines);

            return computers.FindAll(pc =>
                pc.FullDomainName.IndexOf(scope.NameIncludes, StringComparison.OrdinalIgnoreCase) >= 0);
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
        // Только пустые, пробельные и слишком длинные имена отклоняем до поиска.
        Expect(400, "", "");
        Expect(400, "", "host=");
        Expect(400, "", "host=%20%20");
        Expect(400, "", "host=" + new string('a', 254));
        Expect(404, "", "host=" + new string('a', 253));
        Expect(404, "", "host=pc.example.org&host=other.example.org");

        // Короткое имя принимается, но только при точном совпадении с записью WSUS.
        AdminProxy.Machines.Add(new IComputerTarget { FullDomainName = "otherpc.example.org" });
        Expect(404, "");
        Expect(404, "", "host=pc");
        AdminProxy.Machines.Add(new IComputerTarget { FullDomainName = "PC" });
        Expect(200, "1", "host=pc");

        // Запрашиваем один и тот же компьютер, меняя данные на стороне WSUS.
        var pc = new IComputerTarget { FullDomainName = "pc.example.org" };
        AdminProxy.Machines.Add(pc);
        Expect(200, "1"); // Нет обязательных обновлений.

        // На центральном сервере этот компьютер известен только по отчёту реплики.
        var remote = new IComputerTarget { FullDomainName = "branch.example.org" };
        AdminProxy.DownstreamMachines.Add(remote);
        var remoteUpdate = new IUpdateInstallationInfo { UpdateInstallationState = UpdateInstallationState.NotInstalled };
        remote.Rows.Add(remoteUpdate);
        Expect(200, "0", "host=BRANCH.example.org");
        remoteUpdate.UpdateInstallationState = UpdateInstallationState.Installed;
        Expect(200, "1", "host=branch.example.org");
        Expect(200, "1"); // Местный компьютер по-прежнему виден.

        // Отчёт реплики: 478 неприменимых, 87 установленных и 80 неизвестных.
        remote.Rows.Clear();
        for (int i = 0; i < 478; i++)
            remote.Rows.Add(new IUpdateInstallationInfo { UpdateInstallationState = UpdateInstallationState.NotApplicable });
        for (int i = 0; i < 87; i++)
            remote.Rows.Add(new IUpdateInstallationInfo { UpdateInstallationState = UpdateInstallationState.Installed });
        for (int i = 0; i < 80; i++)
            remote.Rows.Add(new IUpdateInstallationInfo { UpdateInstallationState = UpdateInstallationState.Unknown });
        Expect(200, "1", "host=branch.example.org");
        // Одно явно неустановленное обновление в конце списка должно вызвать тревогу.
        remote.Rows.Add(new IUpdateInstallationInfo { UpdateInstallationState = UpdateInstallationState.NotInstalled });
        Expect(200, "0", "host=branch.example.org");

        // При совпадении имён на двух серверах нельзя выбирать отчёт наугад.
        AdminProxy.Machines.Add(new IComputerTarget { FullDomainName = "branch.example.org" });
        Expect(409, "", "host=branch.example.org");

        var update = new IUpdateInstallationInfo();
        pc.Rows.Add(update);
        Expect(200, "1"); // Только Unknown, подтверждённых пропусков нет.
        update.UpdateInstallationState = UpdateInstallationState.Downloaded;
        Expect(200, "0");
        update.UpdateInstallationState = UpdateInstallationState.Failed;
        Expect(200, "0");
        update.UpdateInstallationState = UpdateInstallationState.InstalledPendingReboot;
        Expect(200, "0");
        update.UpdateInstallationState = UpdateInstallationState.NotInstalled;
        Expect(200, "0");

        // Без одобрения на установку пропуск не учитывается.
        update.UpdateApprovalAction = UpdateApprovalAction.NotApproved;
        Expect(200, "1");
        update.UpdateApprovalAction = UpdateApprovalAction.Uninstall;
        Expect(200, "1");
        update.UpdateApprovalAction = UpdateApprovalAction.Install;
        update.UpdateInstallationState = UpdateInstallationState.Installed;
        Expect(200, "1");
        update.UpdateInstallationState = UpdateInstallationState.NotApplicable;
        Expect(200, "1");
        // Первое обновление неизвестно, но по второму уже есть подтверждённая ошибка.
        pc.Rows.Insert(0, new IUpdateInstallationInfo());
        update.UpdateInstallationState = UpdateInstallationState.Failed;
        Expect(200, "0");
        // Нет отчёта, имя дублируется или WSUS недоступен.
        pc.LastReportedStatusTime = DateTime.MinValue;
        Expect(503, "");
        AdminProxy.Machines.Add(pc);
        Expect(409, "");
        AdminProxy.Offline = true;
        Expect(503, "");
        Console.WriteLine("OK: {0} HTTP tests + proxy filter", count);
    }
}
