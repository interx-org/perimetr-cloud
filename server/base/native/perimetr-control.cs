// The window and command line of the owner on Windows: state of the server, manual and
// outside encrypted copies, restoring local or outside copies, handover, logs and update.
// The folder of the data is closed to administrators too, so it is read and written in the
// backup mode of robocopy. The work itself is done by the service, see PerimetrCloud.Nightly,
// PerimetrCloud.Outside, PerimetrCloud.Restore and PerimetrCloud.Handover.
//   <programs>\control\perimetr-control.exe                 the window
//   <programs>\control\perimetr-control.exe status          address, version, documents, copies
//   <programs>\control\perimetr-control.exe address [IP]    move the server to a new IP (optional 2nd arg: CIDRs)
//   <programs>\control\perimetr-control.exe copy            make a copy now without stopping the server
//   <programs>\control\perimetr-control.exe outside PLACE   send every nightly copy, encrypted, to PLACE
//   <programs>\control\perimetr-control.exe restore COPY    restore a local copy or a .tar.gpg file (key on stdin)
//   <programs>\control\perimetr-control.exe share PLACE     systems use the data in turn; prints the code
//   <programs>\control\perimetr-control.exe join PLACE      another system; reads the code from the input
//   <programs>\control\perimetr-control.exe accept          takes the unfinished data of the other system
//   <programs>\control\perimetr-control.exe update          copy everything, then install the newest version
//   <programs>\control\perimetr-control.exe logs [LINES]    the last messages of the service
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;
using System.ServiceProcess;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;

[assembly: AssemblyTitle("Периметр Облако, сервер")]

static class Program
{
    const string Usage =
        "Периметр Облако, сервер\r\n\r\n" +
        "  perimetr-control.exe                  окно управления сервером\r\n" +
        "  perimetr-control.exe status           адрес, версия, редактор, копии\r\n" +
        "  perimetr-control.exe address [IP]     сменить IP-адрес сервера (необяз. 2-й арг. — сети)\r\n" +
        "  perimetr-control.exe copy             сделать копию сейчас без остановки сервера\r\n" +
        "  perimetr-control.exe outside ПАПКА    также шифровать ночные копии на другой диск\r\n" +
        "  perimetr-control.exe restore КОПИЯ    восстановить копию или файл .tar.gpg (пароль со входа)\r\n" +
        "  perimetr-control.exe share ПАПКА      поочерёдная работа систем; печатает код\r\n" +
        "  perimetr-control.exe join ПАПКА       подключить другую систему (код со входа)\r\n" +
        "  perimetr-control.exe accept           принять данные после аварийного выключения\r\n" +
        "  perimetr-control.exe update           скачать, проверить и установить новую версию\r\n" +
        "  perimetr-control.exe logs [СТРОК]     последние записи журнала службы";

    [DllImport("kernel32.dll")]
    static extern bool AttachConsole(int processId);

    [STAThread]
    static int Main(string[] args)
    {
        if (args.Length > 0) AttachConsole(-1);
        try
        {
            var server = new Installed();
            if (args.Length == 0) return Window(server);
            var output = new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false));
            output.AutoFlush = true;
            if (args.Length == 1 && (args[0] == "help" || args[0] == "--help" || args[0] == "-h"))
            {
                output.WriteLine(Usage);
                return 0;
            }
            if (args.Length == 1 && args[0] == "status")
            {
                output.WriteLine(server.Read().Text());
                return 0;
            }
            if ((args.Length >= 1 && args.Length <= 3) && args[0] == "address")
            {
                string ip = args.Length >= 2 ? args[1] : null;
                string clients = args.Length == 3 ? args[2] : null;
                string problem = server.ChangeAddress(ip, clients, output.WriteLine);
                if (problem != null)
                {
                    output.WriteLine(problem);
                    return 1;
                }
                output.WriteLine("Готово. Новый адрес: " + (server.Read().Address ?? ""));
                return 0;
            }
            if (args.Length == 1 && args[0] == "copy")
            {
                string problem = server.Copy(output.WriteLine);
                output.WriteLine(problem ?? "Готово");
                return problem == null ? 0 : 1;
            }
            if (args.Length == 2 && args[0] == "outside")
            {
                string problem = server.Outside(args[1], output.WriteLine);
                if (problem != null)
                {
                    output.WriteLine(problem);
                    return 1;
                }
                output.WriteLine("Копии вне сервера: " + Path.GetFullPath(args[1]));
                output.WriteLine("Пароль внешних копий (сохраните отдельно от сервера): " + (server.OutsideKey() ?? ""));
                return 0;
            }
            if (args.Length == 2 && args[0] == "restore")
            {
                string problem;
                if (!server.Read().Copies.Contains(args[1]) && File.Exists(args[1]))
                {
                    string key = Console.In.ReadLine() ?? "";
                    problem = server.RestoreArchive(args[1], key, output.WriteLine);
                }
                else
                {
                    problem = server.Restore(args[1], output.WriteLine);
                }
                output.WriteLine(problem ?? "Готово");
                return problem == null ? 0 : 1;
            }
            // The code comes from the input: arguments are visible to other users.
            if (args.Length == 2 && (args[0] == "share" || args[0] == "join"))
            {
                string code = args[0] == "join" ? (Console.In.ReadLine() ?? "") : null;
                string problem = server.Share(args[1], code, output.WriteLine);
                output.WriteLine(problem ?? (code == null ? "Код для других систем: " + server.SharedCode() : "Готово"));
                return problem == null ? 0 : 1;
            }
            if (args.Length == 1 && args[0] == "accept")
            {
                var state = server.Read();
                string problem = state.Waiting == null ? "Решение не требуется." : server.Accept(state.Waiting, output.WriteLine);
                output.WriteLine(problem ?? "Готово");
                return problem == null ? 0 : 1;
            }
            if ((args.Length == 1 || args.Length == 2) && args[0] == "logs")
            {
                int lines = 200;
                if (args.Length == 2 && (!int.TryParse(args[1], out lines) || lines < 1 || lines > 100000))
                {
                    output.WriteLine("Укажите число строк от 1 до 100000.");
                    return 2;
                }
                output.WriteLine(server.LogLines(lines));
                return 0;
            }
            if ((args.Length == 1 || (args.Length == 3 && args[1] == "--url")) && args[0] == "update")
            {
                string url = args.Length == 3 ? args[2] : Installed.DefaultUpdateUrl;
                string problem = server.Update(url, true, output.WriteLine);
                if (problem != null)
                {
                    output.WriteLine(problem);
                    return 1;
                }
                return 0;
            }
            output.WriteLine(Usage);
            return 2;
        }
        catch (Exception error)
        {
            if (args.Length == 0) MessageBox.Show(error.Message, "Периметр Облако", MessageBoxButtons.OK, MessageBoxIcon.Error);
            else Console.Error.WriteLine(error.Message);
            return 1;
        }
    }

    static int Window(Installed server)
    {
        bool first;
        // The installer waits until this window is closed.
        using (new Mutex(true, "Global\\" + server.Name + "ServerControl", out first))
        {
            if (!first) return 0;
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new Main(server));
            return 0;
        }
    }
}

class State
{
    public string Service, Ip, SuggestedIp, Address, Version, Documents, Code, Failure, CopyFailure, AddressFailure;
    public string OutsideTarget, OutsideLast;
    // The shared place of two systems; the unfinished data of the other one, and when it was written.
    public string Place, Waiting, WaitingTime, PlaceFailure;
    public bool Answers, MissingAddress;
    public List<string> Copies = new List<string>();

    public string Summary()
    {
        if (Answers) return "Сервер работает";
        if (MissingAddress && Ip != null) return "Сервер остановлен: у этого компьютера больше нет адреса " + Ip;
        return Service == "Running" ? "Сервер запускается или не отвечает" : "Сервер остановлен";
    }

    public string OutsideSummary()
    {
        if (OutsideTarget == null) return "не настроены (поломка диска уничтожит и копии)";
        return (OutsideLast ?? "пока нет") + " в " + OutsideTarget;
    }

    // The code itself is shown only in the window.
    public string Text()
    {
        var text = new StringBuilder();
        text.AppendLine(Summary());
        text.AppendLine("Адрес: " + (Address ?? "неизвестен"));
        if (MissingAddress) text.AppendLine("Сменить адрес сервера: perimetr-control.exe address " + (SuggestedIp ?? "<новый IP>"));
        if (Version != null) text.AppendLine("Версия: " + Version);
        text.AppendLine("Редактор документов: " + (Documents ?? "остановлен"));
        text.AppendLine("Код входа ожидает владельца: " + (Code == null ? "нет" : "да"));
        text.AppendLine("Копии вне сервера: " + OutsideSummary());
        if (AddressFailure != null) text.AppendLine("Последняя смена адреса не выполнена: " + AddressFailure);
        if (CopyFailure != null) text.AppendLine("Последняя операция копирования не выполнена: " + CopyFailure);
        if (Failure != null) text.AppendLine("Последнее восстановление не выполнено: " + Failure);
        if (Place != null) text.AppendLine("Общая папка систем: " + Place);
        if (Waiting != null) text.AppendLine("Другая система не завершила работу, её последние данные от " + WaitingTime);
        if (PlaceFailure != null) text.AppendLine("Последняя настройка общей папки не выполнена: " + PlaceFailure);
        text.AppendLine("Копии: " + Copies.Count);
        foreach (string copy in Copies) text.AppendLine("  " + copy);
        return text.ToString().TrimEnd();
    }
}

class UpdateManifest
{
    public string Version, Build, FileName, Sha256, Url;
}

class Installed
{
    public const string DefaultUpdateUrl = "https://github.com/interx-org/perimetr-cloud/releases/latest/download";
    static readonly Regex Tag = new Regex(@"\\(\d{8}T\d{6}Z-[0-9a-f]{8})\\?\s*$");
    public readonly string Name;
    readonly string programs, data, service;

    public Installed()
    {
        programs = Path.GetDirectoryName(AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\'));
        // The installer names both folders after the service.
        var name = Regex.Match(Path.GetFileName(programs) ?? "", "^([A-Za-z]{1,20}) Server$");
        if (!name.Success) throw new InvalidOperationException("Программа запущена не из папки сервера.");
        Name = name.Groups[1].Value;
        data = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), Name);
        service = Path.Combine(data, "service");
        CleanOldSelf();
    }

    void CleanOldSelf()
    {
        try
        {
            string old = Path.Combine(programs, "control", "perimetr-control.old");
            if (File.Exists(old)) File.Delete(old);
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    public string CurrentBuild()
    {
        string path = Path.Combine(programs, "service", "release");
        return File.Exists(path) ? File.ReadAllText(path, Encoding.UTF8).Trim() : null;
    }

    public State Read()
    {
        var state = new State();
        try { using (var c = new ServiceController(Name)) state.Service = c.Status.ToString(); }
        catch (InvalidOperationException) { state.Service = "Missing"; }
        state.Ip = Ip();
        state.Address = Address();
        state.Answers = state.Address != null && Answers(state.Address);
        state.MissingAddress = !state.Answers && state.Ip != null && !HasLocalAddress(state.Ip);
        if (state.MissingAddress) state.SuggestedIp = SuggestLocalAddress();
        state.Version = CurrentBuild();
        state.Documents = ReadDocuments(state.Answers);
        state.Code = Closed(Path.Combine(data, "state", "data"), "setup.code");
        state.Failure = Closed(service, "restore-failed.txt");
        state.CopyFailure = Closed(service, "copy-failed.txt");
        state.AddressFailure = Closed(service, "address-failed.txt");
        state.OutsideTarget = Field(Closed(data, "config.json"), "outside");
        if (state.OutsideTarget != null)
        {
            string sent = Closed(data, "outside.json");
            state.OutsideLast = Field(sent, "target") == state.OutsideTarget ? (Field(sent, "name") ?? "пока нет") : "пока нет";
        }
        state.Place = Field(Closed(data, "handover.json"), "place");
        string waiting = Closed(service, "handover-waiting.json");
        state.Waiting = Field(waiting, "digest");
        state.WaitingTime = Local(Field(waiting, "created"));
        state.PlaceFailure = Closed(service, "handover-failed.txt");
        string none = Path.Combine(programs, "control", "none");
        string list = Run("robocopy.exe", Quote(Path.Combine(data, "copies")) + " " + Quote(none) + " /L /B /E /LEV:2 /NFL /NJH /NJS /NC /NS /NP /R:0 /W:0").Item2;
        foreach (string line in list.Split('\n'))
        {
            var copy = Tag.Match(line);
            if (copy.Success) state.Copies.Add(copy.Groups[1].Value);
        }
        state.Copies.Sort(StringComparer.Ordinal);
        state.Copies.Reverse();
        return state;
    }

    string ReadDocuments(bool active)
    {
        if (!active) return "остановлен";
        string status = Closed(data, "status.json");
        string office = Field(status, "office");
        if (office == "ready") return "готов";
        if (office == "failed")
        {
            string why = Field(status, "reason");
            return why == null ? "недоступен" : "недоступен (" + why + ")";
        }
        return "запускается";
    }

    public string Log()
    {
        string text = Closed(service, "service.log") ?? "Журнал пуст.";
        return text.Length > 60000 ? text.Substring(text.Length - 60000) : text;
    }

    public string LogLines(int count)
    {
        string text = Closed(service, "service.log");
        if (string.IsNullOrEmpty(text)) return "Журнал пуст.";
        string[] all = text.Replace("\r\n", "\n").Split('\n');
        int start = Math.Max(0, all.Length - count);
        var part = new List<string>();
        for (int i = start; i < all.Length; i++) part.Add(all[i]);
        return string.Join(Environment.NewLine, part.ToArray());
    }

    public string Copy(Action<string> tell)
    {
        var state = Read();
        if (state.Service != "Running" || !state.Answers) return "Сначала запустите сервер.";
        if (state.Code != null) return "Сначала завершите первый вход владельца.";
        return AskOnline("{\"action\":\"copy\"}", "Создаётся резервная копия (сервер продолжает работу)", "Копия не создана. Причина: ", tell);
    }

    public string Outside(string place, Action<string> tell)
    {
        var state = Read();
        if (state.Service != "Running" || !state.Answers) return "Сначала запустите сервер.";
        if (state.Code != null) return "Сначала завершите первый вход владельца.";
        if (!Path.IsPathRooted(place) || !Directory.Exists(place)) return "Такой папки нет.";
        place = Path.GetFullPath(place);
        GrantServiceModify(place);
        return AskOnline("{\"action\":\"outside\",\"target\":" + Json(place) + "}",
            "Создаётся и шифруется первая внешняя копия (сервер продолжает работу)",
            "Внешние копии не настроены. Причина: ", tell);
    }

    public string OutsideKey() { return Closed(data, "copies.key"); }

    // Returns the reason of a failure, or null.
    public string Restore(string copy, Action<string> tell)
    {
        if (!Read().Copies.Contains(copy)) return "Такой копии нет.";
        return Ask("restore.json", "{\"copy\":\"" + copy + "\"}", null, "restore-failed.txt",
            "Копия проверяется и восстанавливается", "Копия не восстановлена, прежние данные на месте. Причина: ", tell);
    }

    public string RestoreArchive(string archivePath, string key, Action<string> tell)
    {
        if (string.IsNullOrWhiteSpace(archivePath) || !File.Exists(archivePath)) return "Файл внешней копии не найден.";
        if (string.IsNullOrWhiteSpace(key)) return "Введите пароль шифрования внешних копий.";
        string full = Path.GetFullPath(archivePath);
        string json = "{\"archive\":\"outside-restore.tar.gpg\",\"key\":" + Json(key.Trim()) + "}";
        return Ask("restore.json", json, () => StageFile(full, "outside-restore.tar.gpg"), "restore-failed.txt",
            "Внешняя копия расшифровывается, проверяется и восстанавливается",
            "Копия не восстановлена, прежние данные на месте. Причина: ", tell);
    }

    // The first system gives no code, the second one gives the code of the first.
    public string Share(string place, string code, Action<string> tell)
    {
        if (!Path.IsPathRooted(place) || !Directory.Exists(place)) return "Такой папки нет.";
        place = Path.GetFullPath(place);
        GrantServiceModify(place);
        string json = "{\"place\":" + Json(place) + (code == null ? "" : ",\"code\":" + Json(code.Trim())) + "}";
        return Ask("handover-request.json", json, null, "handover-failed.txt", "Общая папка проверяется",
            "Настройка не изменена. Причина: ", tell);
    }

    public string SharedCode() { return Closed(service, "handover-code.txt"); }

    public string Accept(string digest, Action<string> tell)
    {
        return Ask("handover-request.json", "{\"accept\":" + Json(digest) + "}", null, "handover-failed.txt",
            "Данные другой системы загружаются", "Данные не взяты. Причина: ", tell);
    }

    public string ChangeAddress(string ip, string clients, Action<string> tell)
    {
        var parts = new List<string>();
        if (!string.IsNullOrWhiteSpace(ip)) parts.Add("\"ip\":" + Json(ip.Trim()));
        if (!string.IsNullOrWhiteSpace(clients)) parts.Add("\"clients\":" + Json(clients.Trim()));
        string json = "{" + string.Join(",", parts.ToArray()) + "}";
        string problem = Ask("address.json", json, null, "address-failed.txt",
            "Сервер переключается на новый адрес и выпускает сертификат от прежнего CA",
            "Адрес не изменён. Причина: ", tell);
        if (problem == null)
        {
            string connect = Closed(data, "connect.json");
            if (!string.IsNullOrEmpty(connect))
            {
                try { File.WriteAllText(Path.Combine(programs, "connect.json"), connect, new UTF8Encoding(false)); }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
            }
            if (!string.IsNullOrWhiteSpace(clients) && Regex.IsMatch(clients.Trim(), "^[0-9./,]+$"))
            {
                Run("netsh.exe", "advfirewall firewall set rule name=" + Quote(Name + " Server") + " new remoteip=" + clients.Trim());
            }
        }
        return problem;
    }

    public UpdateManifest CheckUpdate(string baseUrl, out string problem)
    {
        problem = null;
        string clean = (baseUrl ?? DefaultUpdateUrl).Trim().TrimEnd('/', '\\');
        string json = null;
        if (Directory.Exists(clean))
        {
            string local = Path.Combine(clean, "latest-windows.json");
            if (!File.Exists(local)) { problem = "В папке обновления нет latest-windows.json."; return null; }
            json = File.ReadAllText(local, Encoding.UTF8);
        }
        else if (clean.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
        {
            string tempDir = MakeSystemTemp();
            try
            {
                string file = Path.Combine(tempDir, "latest-windows.json");
                var res = Run("curl.exe", "-fsSL --proto \"=https\" --retry 3 -m 30 -o " + Quote(file) + " " + Quote(clean + "/latest-windows.json"));
                if (res.Item1 != 0 || !File.Exists(file))
                {
                    problem = "Не удалось проверить обновление. Проверьте интернет и повторите.";
                    return null;
                }
                json = File.ReadAllText(file, Encoding.UTF8);
            }
            finally
            {
                try { Directory.Delete(tempDir, true); } catch (IOException) { }
            }
        }
        else
        {
            problem = "Адрес обновления должен начинаться с https:// или указывать на локальную папку.";
            return null;
        }

        var info = new UpdateManifest
        {
            Version = Field(json, "version"),
            Build = Field(json, "build"),
            FileName = Field(json, "file"),
            Sha256 = Field(json, "sha256"),
            Url = Field(json, "url")
        };
        if (string.IsNullOrEmpty(info.Version) ||
            !Regex.IsMatch(info.Build ?? "", "^[0-9a-f]{12}$") ||
            !Regex.IsMatch(info.Sha256 ?? "", "^[0-9a-fA-F]{64}$") ||
            string.IsNullOrEmpty(info.FileName) ||
            Path.GetFileName(info.FileName) != info.FileName)
        {
            problem = "Описание обновления повреждено.";
            return null;
        }
        return info;
    }

    public string Update(string baseUrl, bool wait, Action<string> tell)
    {
        tell("Проверка новой версии…");
        string problem;
        UpdateManifest info = CheckUpdate(baseUrl, out problem);
        if (problem != null) return problem;
        if (string.Equals(CurrentBuild(), info.Build, StringComparison.OrdinalIgnoreCase))
        {
            tell("Установлена последняя версия (" + info.Version + ").");
            return null;
        }

        string tempDir = MakeSystemTemp();
        bool keepForDetached = false;
        try
        {
            string installer = Path.Combine(tempDir, info.FileName);
            string clean = (baseUrl ?? DefaultUpdateUrl).Trim().TrimEnd('/', '\\');
            tell("Загрузка Периметр Облако " + info.Version + "…");
            if (Directory.Exists(clean))
            {
                string src = Path.Combine(clean, info.FileName);
                if (!File.Exists(src)) return "Файл установщика " + info.FileName + " не найден.";
                File.Copy(src, installer, true);
            }
            else
            {
                string dlUrl = !string.IsNullOrEmpty(info.Url) ? info.Url : (clean + "/" + info.FileName);
                if (!dlUrl.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
                    return "Небезопасный адрес пакета обновления.";
                var dl = Run("curl.exe", "-fL --proto \"=https\" --retry 3 -sS -o " + Quote(installer) + " " + Quote(dlUrl));
                if (dl.Item1 != 0 || !File.Exists(installer))
                    return "Не удалось скачать пакет обновления; служба не изменена.";
            }

            string actual = Sha256Hex(installer);
            if (!string.Equals(actual, info.Sha256, StringComparison.OrdinalIgnoreCase))
                return "Контрольная сумма пакета обновления не совпала; служба не изменена.";

            if (wait)
            {
                tell("Копия данных и установка версии " + info.Version + "…");
                var start = new ProcessStartInfo(installer, "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART")
                {
                    UseShellExecute = false
                };
                using (var proc = Process.Start(start))
                {
                    proc.WaitForExit();
                    if (proc.ExitCode != 0)
                        return "Обновление не завершено (код " + proc.ExitCode + "). Работает прежняя версия.";
                }
                tell("Обновлено до версии " + info.Version + ".");
                return null;
            }
            else
            {
                keepForDetached = true;
                string cmd = "/d /c \"" + Quote(installer) + " /SILENT /NORESTART & rd /s /q " + Quote(tempDir) + "\"";
                var start = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "cmd.exe"), cmd)
                {
                    UseShellExecute = false,
                    CreateNoWindow = true
                };
                Process.Start(start);
                return null;
            }
        }
        finally
        {
            if (!keepForDetached)
            {
                try { Directory.Delete(tempDir, true); } catch (IOException) { }
            }
        }
    }

    static string MakeSystemTemp()
    {
        var rights = new DirectorySecurity();
        rights.SetAccessRuleProtection(true, false);
        foreach (var who in new[] { WellKnownSidType.BuiltinAdministratorsSid, WellKnownSidType.LocalSystemSid })
            rights.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(who, null), FileSystemRights.FullControl,
                InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
        string dir = Path.Combine(Path.GetTempPath(), "perimetr-upd-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(dir, rights);
        return dir;
    }

    static string Sha256Hex(string path)
    {
        using (var sha = SHA256.Create())
        using (var stream = File.OpenRead(path))
        {
            byte[] hash = sha.ComputeHash(stream);
            var sb = new StringBuilder(64);
            foreach (byte b in hash) sb.Append(b.ToString("x2"));
            return sb.ToString();
        }
    }

    void GrantServiceModify(string place)
    {
        // A stick with exFAT has no rights; on NTFS the service needs its own.
        if (new DriveInfo(Path.GetPathRoot(place)).DriveFormat == "NTFS")
        {
            var folder = new DirectoryInfo(place);
            var rights = folder.GetAccessControl();
            rights.AddAccessRule(new FileSystemAccessRule(new NTAccount("NT SERVICE", Name), FileSystemRights.Modify,
                InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
            folder.SetAccessControl(rights);
        }
    }

    string AskOnline(string json, string doing, string refused, Action<string> tell)
    {
        if (Closed(service, "copy-request.json") != null)
            return "Другая операция копирования уже выполняется. Подождите.";
        Write("copy-request.json", json);
        tell(doing);
        var clock = Stopwatch.StartNew();
        while (Closed(service, "copy-request.json") != null)
        {
            if (clock.Elapsed.TotalHours > 2) return "Копирование идёт больше двух часов. Посмотрите журнал.";
            using (var c = new ServiceController(Name))
            {
                if (c.Status != ServiceControllerStatus.Running)
                    return "Служба сервера остановилась во время копирования. Посмотрите журнал.";
            }
            Thread.Sleep(1000);
        }
        string failure = Closed(service, "copy-failed.txt");
        return failure == null ? null : refused + failure;
    }

    // A copy, also the nightly one, runs inside the service and would break off with it.
    // Its mark is written by PerimetrCloud.Nightly; a start of the service removes an old one.
    string AfterCopy(ServiceController c, Action<string> tell)
    {
        var clock = Stopwatch.StartNew();
        bool told = false;
        while (true)
        {
            c.Refresh();
            if (c.Status != ServiceControllerStatus.Running || Closed(service, "copying.txt") == null) return null;
            if (clock.Elapsed.TotalHours > 2)
                return "Резервная копия идёт больше двух часов. Ничего не изменено. Посмотрите журнал.";
            if (!told) tell("Идёт резервная копия, сервер остановится после неё");
            told = true;
            Thread.Sleep(2000);
        }
    }

    // Leaves a request to the service, which does it at its start. Returns the reason of a failure, or null.
    string Ask(string file, string json, Action beforeWrite, string failed, string doing, string refused, Action<string> tell)
    {
        using (var c = new ServiceController(Name))
        {
            string wait = AfterCopy(c, tell);
            if (wait != null) return wait;
            tell("Сервер сохраняет открытые документы и останавливается");
            if (c.Status != ServiceControllerStatus.Stopped)
            {
                c.Stop();
                c.WaitForStatus(ServiceControllerStatus.Stopped, TimeSpan.FromSeconds(200));
            }
            try
            {
                if (beforeWrite != null) beforeWrite();
                Write(file, json);
            }
            finally { c.Start(); }

            tell(doing);
            var clock = Stopwatch.StartNew();
            while (Closed(service, file) != null)
            {
                if (clock.Elapsed.TotalHours > 2) return "Работа идёт больше двух часов. Посмотрите журнал.";
                Thread.Sleep(2000);
            }
            string failure = Closed(service, failed);
            if (failure != null)
            {
                c.Refresh();
                if (c.Status != ServiceControllerStatus.Running) return refused + failure;
            }
            tell("Сервер запускается");
            clock.Restart();
            string address;
            while ((address = Address()) == null || !Answers(address))
            {
                if (failure != null)
                {
                    c.Refresh();
                    if (c.Status != ServiceControllerStatus.Running) return refused + failure;
                }
                if (clock.Elapsed.TotalMinutes > 3) return (failure == null ? "" : failure + ". ") + "Сервер не ответил. Посмотрите журнал.";
                Thread.Sleep(1000);
            }
            return failure == null ? null : refused + failure;
        }
    }

    void StageFile(string sourceFile, string targetName)
    {
        Private(temp =>
        {
            File.Copy(sourceFile, Path.Combine(temp, targetName), true);
            int code = Run("robocopy.exe", Quote(temp) + " " + Quote(service) + " " + Quote(targetName) + " /B /COPY:D /IS /IT /R:2 /W:1").Item1;
            if (code < 0 || code >= 8) throw new IOException("Не скопирован " + targetName + ": код " + code);
            return null;
        });
    }

    static string Json(string text) { return "\"" + text.Replace("\\", "\\\\").Replace("\"", "\\\"") + "\""; }

    static string Field(string json, string name)
    {
        var found = Regex.Match(json ?? "", "\"" + name + "\":\\s*\"((?:[^\"\\\\]|\\\\.)*)\"");
        return found.Success ? Regex.Replace(found.Groups[1].Value, @"\\(.)", "$1") : null;
    }

    static string Local(string time)
    {
        DateTime at;
        return DateTime.TryParse(time, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out at) ? at.ToString("dd.MM.yyyy HH:mm") : time;
    }

    string Ip()
    {
        string json = Closed(data, "connect.json") ?? "";
        var ip = Regex.Match(json, "\"ip\":\"([0-9.]+)\"");
        return ip.Success ? ip.Groups[1].Value : null;
    }

    string Address()
    {
        string json = Closed(data, "connect.json") ?? "";
        var ip = Regex.Match(json, "\"ip\":\"([0-9.]+)\"");
        var port = Regex.Match(json, "\"port\":([0-9]+)");
        return ip.Success && port.Success ? "https://" + ip.Groups[1].Value + ":" + port.Groups[1].Value + "/" : null;
    }

    static bool IsPrivateIPv4(IPAddress addr)
    {
        if (addr == null || addr.AddressFamily != AddressFamily.InterNetwork) return false;
        byte[] b = addr.GetAddressBytes();
        return b[0] == 10 || (b[0] == 172 && b[1] >= 16 && b[1] <= 31) || (b[0] == 192 && b[1] == 168);
    }

    public static bool HasLocalAddress(string text)
    {
        IPAddress wanted;
        if (!IPAddress.TryParse(text ?? "", out wanted)) return false;
        try
        {
            foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (nic.OperationalStatus != OperationalStatus.Up) continue;
                foreach (var uni in nic.GetIPProperties().UnicastAddresses)
                    if (uni.Address.Equals(wanted)) return true;
            }
        }
        catch (NetworkInformationException) { return true; }
        return false;
    }

    public static string SuggestLocalAddress()
    {
        string fallback = null;
        try
        {
            foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (nic.OperationalStatus != OperationalStatus.Up ||
                    nic.NetworkInterfaceType == NetworkInterfaceType.Loopback ||
                    nic.NetworkInterfaceType == NetworkInterfaceType.Tunnel) continue;
                var props = nic.GetIPProperties();
                bool hasGw = props.GatewayAddresses.Count > 0;
                foreach (var uni in props.UnicastAddresses)
                {
                    if (!IsPrivateIPv4(uni.Address)) continue;
                    if (hasGw) return uni.Address.ToString();
                    if (fallback == null) fallback = uni.Address.ToString();
                }
            }
        }
        catch (NetworkInformationException) { }
        return fallback;
    }

    static bool Answers(string address)
    {
        return Run("curl.exe", "-k -s -f -m 5 -o NUL " + address + "health").Item1 == 0;
    }

    string Closed(string folder, string file)
    {
        return Private(temp =>
        {
            Run("robocopy.exe", Quote(folder) + " " + Quote(temp) + " " + Quote(file) + " /B /COPY:D /R:1 /W:1");
            string path = Path.Combine(temp, file);
            string text = File.Exists(path) ? File.ReadAllText(path, Encoding.UTF8).Trim() : "";
            return text == "" ? null : text;
        });
    }

    void Write(string file, string text)
    {
        Private(temp =>
        {
            File.WriteAllText(Path.Combine(temp, file), text, new UTF8Encoding(false));
            int code = Run("robocopy.exe", Quote(temp) + " " + Quote(service) + " " + Quote(file) + " /B /COPY:D /IS /IT /R:2 /W:1").Item1;
            if (code < 0 || code >= 8) throw new IOException("Не записан " + file + ": код " + code);
            return null;
        });
    }

    // Below the programs, where only administrators write, and closed to readers.
    string Private(Func<string, string> work)
    {
        var rights = new DirectorySecurity();
        rights.SetAccessRuleProtection(true, false);
        foreach (var who in new[] { WellKnownSidType.BuiltinAdministratorsSid, WellKnownSidType.LocalSystemSid })
            rights.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(who, null), FileSystemRights.FullControl,
                InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
        string temp = Path.Combine(programs, "control", "tmp-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(temp, rights);
        try { return work(temp); }
        finally { Directory.Delete(temp, true); }
    }

    static Tuple<int, string> Run(string tool, string arguments)
    {
        var start = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, tool), arguments)
        {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true
        };
        using (var process = Process.Start(start))
        {
            string text = process.StandardOutput.ReadToEnd();
            process.WaitForExit();
            return Tuple.Create(process.ExitCode, text);
        }
    }

    static string Quote(string text) { return "\"" + text + "\""; }
}

class Main : Form
{
    readonly Installed server;
    readonly Label summary = new Label(), details = new Label(), step = new Label();
    readonly LinkLabel address = new LinkLabel();
    readonly TextBox code = new TextBox();
    readonly Label codeTitle = new Label();
    readonly ListView copies = new ListView();
    readonly Button copyNow = new Button(), outside = new Button(), restore = new Button(), restoreFile = new Button();
    readonly Button changeAddress = new Button(), share = new Button(), accept = new Button(), update = new Button(), refresh = new Button(), log = new Button();
    State seen;
    bool busy;

    public Main(Installed server)
    {
        this.server = server;
        Text = "Периметр Облако, сервер";
        Font = SystemFonts.MessageBoxFont;
        AutoScaleMode = AutoScaleMode.Font;
        ClientSize = new Size(760, 540);
        MinimumSize = new Size(620, 480);
        StartPosition = FormStartPosition.CenterScreen;

        var table = new TableLayoutPanel { Dock = DockStyle.Fill, Padding = new Padding(14), ColumnCount = 1 };
        table.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        summary.AutoSize = details.AutoSize = step.AutoSize = address.AutoSize = codeTitle.AutoSize = true;
        summary.Font = new Font(Font.FontFamily, Font.Size * 1.4f);
        details.Margin = new Padding(3, 4, 3, 0);
        table.SizeChanged += (s, e) =>
        {
            int maxWidth = Math.Max(200, table.ClientSize.Width - table.Padding.Horizontal - 8);
            details.MaximumSize = new Size(maxWidth, 0);
            codeTitle.MaximumSize = new Size(maxWidth, 0);
            step.MaximumSize = new Size(maxWidth, 0);
        };
        address.LinkClicked += (s, e) => Open();
        codeTitle.Text = "Код входа владельца, действует один раз. Никому его не пересылайте.";
        codeTitle.Margin = new Padding(3, 10, 3, 0);
        code.ReadOnly = true;
        code.Dock = DockStyle.Fill;
        var title = new Label { Text = "Копии данных", AutoSize = true, Margin = new Padding(3, 12, 3, 3) };
        copies.View = View.Details;
        copies.FullRowSelect = true;
        copies.MultiSelect = false;
        copies.HideSelection = false;
        copies.Dock = DockStyle.Fill;
        copies.Columns.Add("Когда сделана", 220);
        copies.Columns.Add("Имя", 340);
        copies.SelectedIndexChanged += (s, e) => Allow();
        copyNow.Text = "Сделать копию";
        outside.Text = "Копии вне сервера…";
        restore.Text = "Восстановить выбранную…";
        restoreFile.Text = "Восстановить из файла…";
        changeAddress.Text = "Адрес сервера…";
        share.Text = "Общие данные систем…";
        accept.Text = "Взять данные другой системы…";
        update.Text = "Обновить сервер…";
        refresh.Text = "Обновить";
        log.Text = "Журнал";
        accept.Visible = false;
        foreach (var b in new[] { copyNow, outside, restore, restoreFile, changeAddress, share, accept, update, refresh, log })
        {
            b.AutoSize = true;
            b.Padding = new Padding(6, 2, 6, 2);
        }
        copyNow.Click += (s, e) => CopyNow();
        outside.Click += (s, e) => ConfigureOutside();
        restore.Click += (s, e) => Restore();
        restoreFile.Click += (s, e) => RestoreFromFile();
        changeAddress.Click += (s, e) => ChangeAddress();
        share.Click += (s, e) => Share();
        accept.Click += (s, e) => Accept();
        update.Click += (s, e) => UpdateServer();
        refresh.Click += (s, e) => Reload();
        log.Click += (s, e) => ShowLog();
        var buttons = new FlowLayoutPanel { AutoSize = true, Dock = DockStyle.Fill };
        buttons.Controls.AddRange(new Control[] { copyNow, outside, restore, restoreFile, changeAddress, share, accept, update, refresh, log });
        foreach (var row in new Control[] { summary, address, details, codeTitle, code, title, copies, step, buttons })
        {
            table.RowStyles.Add(row == copies ? new RowStyle(SizeType.Percent, 100) : new RowStyle(SizeType.AutoSize));
            table.Controls.Add(row);
        }
        Controls.Add(table);
        codeTitle.Visible = code.Visible = false;
        Shown += (s, e) => Reload();
        FormClosing += (s, e) =>
        {
            if (!busy) return;
            e.Cancel = true;
            MessageBox.Show(this, "Дождитесь окончания работы.", Text);
        };
    }

    void Allow()
    {
        bool settled = seen != null && seen.Answers && seen.Code == null;
        copyNow.Enabled = outside.Enabled = !busy && settled;
        restore.Enabled = !busy && copies.SelectedItems.Count == 1;
        restoreFile.Enabled = changeAddress.Enabled = refresh.Enabled = log.Enabled = share.Enabled = accept.Enabled = update.Enabled = !busy;
    }

    async void Reload() { await Work("Проверка сервера", Load); }

    new async Task Load()
    {
        var state = await Task.Run(() => server.Read());
        seen = state;
        summary.Text = state.Summary() + (state.Waiting == null ? "" : ". Другая система не завершила работу");
        accept.Visible = state.Waiting != null;
        address.Text = state.Address ?? "";
        var info = new StringBuilder();
        info.Append("Редактор документов: ").Append(state.Documents ?? "остановлен");
        if (state.Version != null) info.Append("   •   Сборка: ").Append(state.Version);
        info.AppendLine();
        info.Append("Копии вне сервера: ").Append(state.OutsideSummary());
        if (state.Place != null) info.AppendLine().Append("Общая папка систем: ").Append(state.Place);
        if (state.MissingAddress)
            info.AppendLine().Append("Сменился IP-адрес компьютера. Чтобы переключить сервер на ")
                .Append(state.SuggestedIp ?? "новый адрес").Append(", нажмите «Адрес сервера…».");
        details.Text = info.ToString();
        codeTitle.Visible = code.Visible = state.Code != null;
        code.Text = state.Code ?? "";
        copies.Items.Clear();
        foreach (string copy in state.Copies)
            copies.Items.Add(new ListViewItem(new[] { Time(copy), copy }));
    }

    async void CopyNow()
    {
        await Work("Создание резервной копии", async () =>
        {
            string problem = await Task.Run(() => server.Copy(t => BeginInvoke((Action)(() => step.Text = t))));
            await Load();
            MessageBox.Show(this, problem ?? "Резервная копия создана.", Text,
                MessageBoxButtons.OK, problem == null ? MessageBoxIcon.Information : MessageBoxIcon.Error);
        });
    }

    async void ConfigureOutside()
    {
        string folder;
        using (var dialog = new FolderBrowserDialog
        {
            Description = "Выберите папку на другом диске или внешнем накопителе для зашифрованных ночных копий (cloud-*.tar.gpg):",
            SelectedPath = seen != null && seen.OutsideTarget != null ? seen.OutsideTarget : ""
        })
        {
            if (dialog.ShowDialog(this) != DialogResult.OK) return;
            folder = dialog.SelectedPath;
        }
        await Work("Настройка внешних копий", async () =>
        {
            string problem = await Task.Run(() => server.Outside(folder, t => BeginInvoke((Action)(() => step.Text = t))));
            string key = problem == null ? await Task.Run(() => server.OutsideKey()) : null;
            await Load();
            if (problem == null && key != null)
            {
                ShowText("Пароль внешних копий",
                    "Каждая ночная копия теперь также шифруется и сохраняется в " + folder + ".\r\n" +
                    "Сразу сохраните этот пароль отдельно от сервера (например, в менеджере паролей): без него зашифрованные копии не открыть:\r\n\r\n" + key);
            }
            else
            {
                MessageBox.Show(this, problem ?? "Внешние копии настроены.", Text,
                    MessageBoxButtons.OK, problem == null ? MessageBoxIcon.Information : MessageBoxIcon.Error);
            }
        });
    }

    async void Restore()
    {
        string copy = copies.SelectedItems[0].SubItems[1].Text;
        string question = "Вернуть данные на " + Time(copy) + "?\n\n" +
            "Всё, что сделано позже, исчезнет из облака. Нынешние данные останутся на диске отдельной папкой.\n\n" +
            "Сотрудники временно не смогут работать. После восстановления владелец входит по новому коду и заново включает сотрудников.";
        if (MessageBox.Show(this, question, Text, MessageBoxButtons.OKCancel, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) != DialogResult.OK) return;
        await Work("Восстановление", async () =>
        {
            string problem = await Task.Run(() => server.Restore(copy, t => BeginInvoke((Action)(() => step.Text = t))));
            await Load();
            MessageBox.Show(this, problem ?? "Данные восстановлены. Откройте адрес сервера и введите код входа из этого окна.", Text,
                MessageBoxButtons.OK, problem == null ? MessageBoxIcon.Information : MessageBoxIcon.Error);
        });
    }

    async void RestoreFromFile()
    {
        string archive, key;
        using (var dialog = new OutsideRestoreWindow(Font))
        {
            if (dialog.ShowDialog(this) != DialogResult.OK) return;
            archive = dialog.ArchivePath;
            key = dialog.Password;
        }
        string question = "Восстановить данные из файла " + Path.GetFileName(archive) + "?\n\n" +
            "Нынешние данные останутся на диске отдельной папкой. После восстановления старые пароли не действуют: владелец входит по новому коду и заново включает сотрудников.";
        if (MessageBox.Show(this, question, Text, MessageBoxButtons.OKCancel, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) != DialogResult.OK) return;
        await Work("Восстановление из файла", async () =>
        {
            string problem = await Task.Run(() => server.RestoreArchive(archive, key, t => BeginInvoke((Action)(() => step.Text = t))));
            await Load();
            MessageBox.Show(this, problem ?? "Данные восстановлены. Откройте адрес сервера и введите код входа из этого окна.", Text,
                MessageBoxButtons.OK, problem == null ? MessageBoxIcon.Information : MessageBoxIcon.Error);
        });
    }

    async void ChangeAddress()
    {
        string ip, clients;
        using (var window = new AddressWindow(Font, seen == null ? null : seen.Ip, seen == null ? null : seen.SuggestedIp))
        {
            if (window.ShowDialog(this) != DialogResult.OK) return;
            ip = window.Ip;
            clients = window.Clients;
        }
        await Work("Смена адреса сервера", async () =>
        {
            string problem = await Task.Run(() => server.ChangeAddress(ip, clients, t => BeginInvoke((Action)(() => step.Text = t))));
            await Load();
            MessageBox.Show(this, problem ?? "Адрес сервера обновлён. Данные, пароли и корневой сертификат сохранены.", Text,
                MessageBoxButtons.OK, problem == null ? MessageBoxIcon.Information : MessageBoxIcon.Error);
        });
    }

    async void Share()
    {
        string place, code;
        using (var window = new SharedWindow(Font, seen == null ? null : seen.Place))
        {
            if (window.ShowDialog(this) != DialogResult.OK) return;
            place = window.Place;
            code = window.Code;
        }
        await Work("Настройка общей папки", async () =>
        {
            string problem = await Task.Run(() => server.Share(place, code, t => BeginInvoke((Action)(() => step.Text = t))));
            string own = problem == null && code == null ? await Task.Run(() => server.SharedCode()) : null;
            await Load();
            if (own != null) ShowText("Код для других систем", "Введите этот код при подключении другой системы или компьютера. Храните его как пароль:\r\n\r\n" + own);
            else MessageBox.Show(this, problem ?? "Системы работают с одними данными по очереди.", Text,
                MessageBoxButtons.OK, problem == null ? MessageBoxIcon.Information : MessageBoxIcon.Error);
        });
    }

    async void Accept()
    {
        string question = "Другая система была выключена не полностью. Её последние данные от " + seen.WaitingTime + ".\n\n" +
            "Изменения, сделанные там позже, сюда не попадут. Взять эти данные?";
        if (MessageBox.Show(this, question, Text, MessageBoxButtons.OKCancel, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) != DialogResult.OK) return;
        string digest = seen.Waiting;
        await Work("Данные другой системы", async () =>
        {
            string problem = await Task.Run(() => server.Accept(digest, t => BeginInvoke((Action)(() => step.Text = t))));
            await Load();
            MessageBox.Show(this, problem ?? "Данные взяты.", Text, MessageBoxButtons.OK, problem == null ? MessageBoxIcon.Information : MessageBoxIcon.Error);
        });
    }

    async void UpdateServer()
    {
        bool closingForInstaller = false;
        await Work("Проверка обновлений", async () =>
        {
            string checkErr = null;
            UpdateManifest info = await Task.Run(() => server.CheckUpdate(Installed.DefaultUpdateUrl, out checkErr));
            if (checkErr != null)
            {
                MessageBox.Show(this, checkErr, Text, MessageBoxButtons.OK, MessageBoxIcon.Error);
                return;
            }
            if (string.Equals(server.CurrentBuild(), info.Build, StringComparison.OrdinalIgnoreCase))
            {
                MessageBox.Show(this, "Установлена последняя версия (" + info.Version + ").", Text, MessageBoxButtons.OK, MessageBoxIcon.Information);
                return;
            }
            string question = "Доступна новая версия Периметр Облако " + info.Version + ".\n\n" +
                "Установщик скачает и проверит пакет, сделает резервную копию и обновит сервер (при неудаче вернётся прежняя версия). Продолжить?";
            if (MessageBox.Show(this, question, Text, MessageBoxButtons.OKCancel, MessageBoxIcon.Question) != DialogResult.OK) return;
            string problem = await Task.Run(() => server.Update(Installed.DefaultUpdateUrl, false, t => BeginInvoke((Action)(() => step.Text = t))));
            if (problem != null)
            {
                MessageBox.Show(this, problem, Text, MessageBoxButtons.OK, MessageBoxIcon.Error);
                return;
            }
            closingForInstaller = true;
        });
        if (closingForInstaller) Close();
    }

    void ShowText(string title, string text)
    {
        using (var window = new Form { Text = title, Font = Font, ClientSize = new Size(580, 180), StartPosition = FormStartPosition.CenterParent, ShowInTaskbar = false })
        {
            window.Controls.Add(new TextBox { Multiline = true, ReadOnly = true, Dock = DockStyle.Fill, Text = text });
            window.ShowDialog(this);
        }
    }

    async void ShowLog()
    {
        await Work("Чтение журнала", async () =>
        {
            string text = await Task.Run(() => server.Log());
            using (var window = new Form { Text = "Журнал сервера", Font = Font, ClientSize = new Size(800, 500), StartPosition = FormStartPosition.CenterParent, ShowInTaskbar = false })
            {
                var box = new TextBox { Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Both, WordWrap = false, Dock = DockStyle.Fill, Text = Regex.Replace(text, "\r?\n", "\r\n") };
                window.Controls.Add(box);
                window.Shown += (s, e) => { box.SelectionStart = box.TextLength; box.ScrollToCaret(); };
                window.ShowDialog(this);
            }
        });
    }

    async Task Work(string what, Func<Task> work)
    {
        if (busy) return;
        busy = true;
        step.Text = what;
        Allow();
        try { await work(); }
        catch (Exception error) { MessageBox.Show(this, error.Message, Text, MessageBoxButtons.OK, MessageBoxIcon.Error); }
        finally
        {
            busy = false;
            step.Text = "";
            Allow();
        }
    }

    // Through the shell of the user: a browser must not get the rights of this window.
    void Open()
    {
        if (address.Text != "") Process.Start(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe"), "\"" + address.Text + "\"");
    }

    static string Time(string copy)
    {
        return DateTime.ParseExact(copy.Substring(0, 16), "yyyyMMdd'T'HHmmss'Z'", CultureInfo.InvariantCulture,
            DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal).ToLocalTime().ToString("dd.MM.yyyy HH:mm");
    }
}

class OutsideRestoreWindow : Form
{
    readonly TextBox file = new TextBox(), password = new TextBox();

    public string ArchivePath { get { return file.Text.Trim(); } }
    public string Password { get { return password.Text.Trim(); } }

    public OutsideRestoreWindow(Font font)
    {
        Text = "Восстановление из внешней копии";
        Font = font;
        AutoScaleMode = AutoScaleMode.Font;
        ClientSize = new Size(560, 250);
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = MinimizeBox = ShowInTaskbar = false;
        StartPosition = FormStartPosition.CenterParent;

        var table = new TableLayoutPanel { Dock = DockStyle.Fill, Padding = new Padding(14), ColumnCount = 2 };
        table.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        table.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        var about = new Label { AutoSize = true, MaximumSize = new Size(520, 0), Text = "Выберите зашифрованный файл внешней копии (cloud-*.tar.gpg) и введите сохранённый пароль шифрования (copies.key):" };
        var browse = new Button { Text = "Выбрать…", AutoSize = true };
        var keyLabel = new Label { AutoSize = true, Text = "Пароль шифрования внешних копий:", Margin = new Padding(3, 10, 3, 2) };
        file.Dock = password.Dock = DockStyle.Fill;
        password.UseSystemPasswordChar = true;
        browse.Click += (s, e) =>
        {
            using (var dialog = new OpenFileDialog { Filter = "Зашифрованные копии (*.tar.gpg;*.gpg)|*.tar.gpg;*.gpg|Все файлы (*.*)|*.*" })
                if (dialog.ShowDialog(this) == DialogResult.OK) file.Text = dialog.FileName;
        };
        var ok = new Button { Text = "Восстановить", AutoSize = true };
        var cancel = new Button { Text = "Отмена", AutoSize = true, DialogResult = DialogResult.Cancel };
        ok.Click += (s, e) =>
        {
            if (ArchivePath == "" || Password == "") MessageBox.Show(this, "Выберите файл копии и введите пароль шифрования.", Text);
            else DialogResult = DialogResult.OK;
        };
        var buttons = new FlowLayoutPanel { AutoSize = true, Dock = DockStyle.Fill, Margin = new Padding(0, 10, 0, 0) };
        buttons.Controls.AddRange(new Control[] { ok, cancel });
        table.Controls.Add(about, 0, 0);
        table.Controls.Add(file, 0, 1);
        table.Controls.Add(browse, 1, 1);
        table.Controls.Add(keyLabel, 0, 2);
        table.Controls.Add(password, 0, 3);
        table.Controls.Add(buttons, 0, 4);
        foreach (Control wide in new Control[] { about, keyLabel, password, buttons }) table.SetColumnSpan(wide, 2);
        Controls.Add(table);
        AcceptButton = ok;
        CancelButton = cancel;
    }
}

// Asks for the shared folder and, on the second system, for the code of the first.
class SharedWindow : Form
{
    readonly TextBox place = new TextBox(), code = new TextBox();
    readonly RadioButton first = new RadioButton(), second = new RadioButton();

    public string Place { get { return place.Text.Trim(); } }
    public string Code { get { return second.Checked ? code.Text.Trim() : null; } }

    public SharedWindow(Font font, string present)
    {
        Text = "Общие данные систем";
        Font = font;
        AutoScaleMode = AutoScaleMode.Font;
        ClientSize = new Size(560, 300);
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = MinimizeBox = ShowInTaskbar = false;
        StartPosition = FormStartPosition.CenterParent;

        var table = new TableLayoutPanel { Dock = DockStyle.Fill, Padding = new Padding(14), ColumnCount = 2 };
        table.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        table.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        var about = new Label { AutoSize = true, MaximumSize = new Size(520, 0), Text = "Несколько систем или компьютеров по очереди работают с одними данными. Выберите общую папку или флешку (exFAT)." };
        var browse = new Button { Text = "Выбрать…", AutoSize = true };
        place.Text = present ?? "";
        place.Dock = code.Dock = DockStyle.Fill;
        first.Text = "Это первая система, данные уже здесь";
        second.Text = "Другая система. Код первой системы:";
        first.AutoSize = second.AutoSize = first.Checked = true;
        code.Enabled = false;
        second.CheckedChanged += (s, e) => code.Enabled = second.Checked;
        browse.Click += (s, e) =>
        {
            using (var dialog = new FolderBrowserDialog { SelectedPath = Place })
                if (dialog.ShowDialog(this) == DialogResult.OK) place.Text = dialog.SelectedPath;
        };
        var ok = new Button { Text = "Настроить", AutoSize = true };
        var cancel = new Button { Text = "Отмена", AutoSize = true, DialogResult = DialogResult.Cancel };
        ok.Click += (s, e) =>
        {
            if (Place == "" || Code == "") MessageBox.Show(this, "Укажите папку, а для другой системы ещё и код.", Text);
            else DialogResult = DialogResult.OK;
        };
        var buttons = new FlowLayoutPanel { AutoSize = true, Dock = DockStyle.Fill };
        buttons.Controls.AddRange(new Control[] { ok, cancel });
        table.Controls.Add(about, 0, 0);
        table.Controls.Add(place, 0, 1);
        table.Controls.Add(browse, 1, 1);
        table.Controls.Add(first, 0, 2);
        table.Controls.Add(second, 0, 3);
        table.Controls.Add(code, 0, 4);
        table.Controls.Add(buttons, 0, 5);
        foreach (Control wide in new Control[] { about, first, second, code, buttons }) table.SetColumnSpan(wide, 2);
        Controls.Add(table);
        AcceptButton = ok;
        CancelButton = cancel;
    }
}

class AddressWindow : Form
{
    readonly TextBox ip = new TextBox(), clients = new TextBox();

    public string Ip { get { return ip.Text.Trim(); } }
    public string Clients { get { return clients.Text.Trim(); } }

    public AddressWindow(Font font, string currentIp, string suggestedIp)
    {
        Text = "Адрес сервера";
        Font = font;
        AutoScaleMode = AutoScaleMode.Font;
        ClientSize = new Size(560, 260);
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = MinimizeBox = ShowInTaskbar = false;
        StartPosition = FormStartPosition.CenterParent;

        var table = new TableLayoutPanel { Dock = DockStyle.Fill, Padding = new Padding(14), ColumnCount = 1 };
        table.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        var about = new Label
        {
            AutoSize = true,
            MaximumSize = new Size(520, 0),
            Text = "Сервер переключится на новый IPv4-адрес этого компьютера и выпустит сертификат от прежнего корневого CA (документы, пароли и доверие сертификату сохраняются)."
        };
        var ipLabel = new Label { AutoSize = true, Text = "Новый IP-адрес этого компьютера:", Margin = new Padding(3, 10, 3, 2) };
        var clientsLabel = new Label { AutoSize = true, Text = "Разрешённые сети (необязательно, например 192.168.1.0/24):", Margin = new Padding(3, 10, 3, 2) };
        ip.Text = suggestedIp ?? currentIp ?? Installed.SuggestLocalAddress() ?? "";
        ip.Dock = clients.Dock = DockStyle.Fill;
        var ok = new Button { Text = "Сменить адрес", AutoSize = true };
        var cancel = new Button { Text = "Отмена", AutoSize = true, DialogResult = DialogResult.Cancel };
        ok.Click += (s, e) =>
        {
            if (Ip == "") MessageBox.Show(this, "Укажите IP-адрес этого компьютера.", Text);
            else DialogResult = DialogResult.OK;
        };
        var buttons = new FlowLayoutPanel { AutoSize = true, Dock = DockStyle.Fill, Margin = new Padding(0, 10, 0, 0) };
        buttons.Controls.AddRange(new Control[] { ok, cancel });
        table.Controls.AddRange(new Control[] { about, ipLabel, ip, clientsLabel, clients, buttons });
        Controls.Add(table);
        AcceptButton = ok;
        CancelButton = cancel;
    }
}
