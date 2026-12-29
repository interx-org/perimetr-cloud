// The window of the owner on Windows: state of the server, its copies, restoring one of them.
// The folder of the data is closed to administrators too, so it is read and written in the
// backup mode of robocopy. The work itself is done by the service, see PerimetrCloud.Restore
// and PerimetrCloud.Handover.
//   <programs>\control\perimetr-control.exe                 the window
//   <programs>\control\perimetr-control.exe status          the same as text
//   <programs>\control\perimetr-control.exe restore COPY    the same without questions
//   <programs>\control\perimetr-control.exe share PLACE     systems use the data in turn; prints the code
//   <programs>\control\perimetr-control.exe join PLACE      another system; reads the code from the input
//   <programs>\control\perimetr-control.exe accept          takes the unfinished data of the other system
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Reflection;
using System.Security.AccessControl;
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
    [STAThread]
    static int Main(string[] args)
    {
        try
        {
            var server = new Installed();
            if (args.Length == 0) return Window(server);
            var output = new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false));
            output.AutoFlush = true;
            if (args.Length == 1 && args[0] == "status")
            {
                output.WriteLine(server.Read().Text());
                return 0;
            }
            if (args.Length == 2 && args[0] == "restore")
            {
                string problem = server.Restore(args[1], output.WriteLine);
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
    public string Service, Address, Code, Failure;
    // The shared place of two systems; the unfinished data of the other one, and when it was written.
    public string Place, Waiting, WaitingTime, PlaceFailure;
    public bool Answers;
    public List<string> Copies = new List<string>();

    public string Summary()
    {
        if (Answers) return "Сервер работает";
        return Service == "Running" ? "Сервер запускается или не отвечает" : "Сервер остановлен";
    }

    // The code itself is shown only in the window.
    public string Text()
    {
        var text = new StringBuilder();
        text.AppendLine(Summary());
        text.AppendLine("Адрес: " + (Address ?? "неизвестен"));
        text.AppendLine("Код входа ожидает владельца: " + (Code == null ? "нет" : "да"));
        if (Failure != null) text.AppendLine("Последнее восстановление не выполнено: " + Failure);
        if (Place != null) text.AppendLine("Общая папка систем: " + Place);
        if (Waiting != null) text.AppendLine("Другая система не завершила работу, её последние данные от " + WaitingTime);
        if (PlaceFailure != null) text.AppendLine("Последняя настройка общей папки не выполнена: " + PlaceFailure);
        text.AppendLine("Копии: " + Copies.Count);
        foreach (string copy in Copies) text.AppendLine("  " + copy);
        return text.ToString().TrimEnd();
    }
}

class Installed
{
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
    }

    public State Read()
    {
        var state = new State();
        try { using (var c = new ServiceController(Name)) state.Service = c.Status.ToString(); }
        catch (InvalidOperationException) { state.Service = "Missing"; }
        state.Address = Address();
        state.Answers = state.Address != null && Answers(state.Address);
        state.Code = Closed(Path.Combine(data, "state", "data"), "setup.code");
        state.Failure = Closed(service, "restore-failed.txt");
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

    public string Log()
    {
        string text = Closed(service, "service.log") ?? "Журнал пуст.";
        return text.Length > 60000 ? text.Substring(text.Length - 60000) : text;
    }

    // Returns the reason of a failure, or null.
    public string Restore(string copy, Action<string> tell)
    {
        if (!Read().Copies.Contains(copy)) return "Такой копии нет.";
        return Ask("restore.json", "{\"copy\":\"" + copy + "\"}", "restore-failed.txt",
            "Копия проверяется и восстанавливается", "Копия не восстановлена, прежние данные на месте. Причина: ", tell);
    }

    // The first system gives no code, the second one gives the code of the first.
    public string Share(string place, string code, Action<string> tell)
    {
        if (!Path.IsPathRooted(place) || !Directory.Exists(place)) return "Такой папки нет.";
        place = Path.GetFullPath(place);
        // A stick with exFAT has no rights; on NTFS the service needs its own.
        if (new DriveInfo(Path.GetPathRoot(place)).DriveFormat == "NTFS")
        {
            var folder = new DirectoryInfo(place);
            var rights = folder.GetAccessControl();
            rights.AddAccessRule(new FileSystemAccessRule(new NTAccount("NT SERVICE", Name), FileSystemRights.Modify,
                InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
            folder.SetAccessControl(rights);
        }
        string json = "{\"place\":" + Json(place) + (code == null ? "" : ",\"code\":" + Json(code.Trim())) + "}";
        return Ask("handover-request.json", json, "handover-failed.txt", "Общая папка проверяется",
            "Настройка не изменена. Причина: ", tell);
    }

    public string SharedCode() { return Closed(service, "handover-code.txt"); }

    public string Accept(string digest, Action<string> tell)
    {
        return Ask("handover-request.json", "{\"accept\":" + Json(digest) + "}", "handover-failed.txt",
            "Данные другой системы загружаются", "Данные не взяты. Причина: ", tell);
    }

    // Leaves a request to the service, which does it at its start. Returns the reason of a failure, or null.
    string Ask(string file, string json, string failed, string doing, string refused, Action<string> tell)
    {
        using (var c = new ServiceController(Name))
        {
            tell("Сервер сохраняет открытые документы и останавливается");
            if (c.Status != ServiceControllerStatus.Stopped)
            {
                c.Stop();
                c.WaitForStatus(ServiceControllerStatus.Stopped, TimeSpan.FromSeconds(200));
            }
            try { Write(file, json); }
            finally { c.Start(); }

            tell(doing);
            var clock = Stopwatch.StartNew();
            while (Closed(service, file) != null)
            {
                if (clock.Elapsed.TotalHours > 2) return "Работа идёт больше двух часов. Посмотрите журнал.";
                Thread.Sleep(2000);
            }
            string failure = Closed(service, failed);
            tell("Сервер запускается");
            clock.Restart();
            string address;
            while ((address = Address()) == null || !Answers(address))
            {
                if (clock.Elapsed.TotalMinutes > 3) return (failure == null ? "" : failure + ". ") + "Сервер не ответил. Посмотрите журнал.";
                Thread.Sleep(1000);
            }
            return failure == null ? null : refused + failure;
        }
    }

    static string Json(string text) { return "\"" + text.Replace("\\", "\\\\").Replace("\"", "\\\"") + "\""; }

    static string Field(string json, string name)
    {
        var found = Regex.Match(json ?? "", "\"" + name + "\":\"((?:[^\"\\\\]|\\\\.)*)\"");
        return found.Success ? Regex.Replace(found.Groups[1].Value, @"\\(.)", "$1") : null;
    }

    static string Local(string time)
    {
        DateTime at;
        return DateTime.TryParse(time, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out at) ? at.ToString("dd.MM.yyyy HH:mm") : time;
    }

    string Address()
    {
        string json = Closed(data, "connect.json") ?? "";
        var ip = Regex.Match(json, "\"ip\":\"([0-9.]+)\"");
        var port = Regex.Match(json, "\"port\":([0-9]+)");
        return ip.Success && port.Success ? "https://" + ip.Groups[1].Value + ":" + port.Groups[1].Value + "/" : null;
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
    readonly Label summary = new Label(), step = new Label();
    readonly LinkLabel address = new LinkLabel();
    readonly TextBox code = new TextBox();
    readonly Label codeTitle = new Label();
    readonly ListView copies = new ListView();
    readonly Button restore = new Button(), refresh = new Button(), log = new Button(), share = new Button(), accept = new Button();
    State seen;
    bool busy;

    public Main(Installed server)
    {
        this.server = server;
        Text = "Периметр Облако, сервер";
        Font = SystemFonts.MessageBoxFont;
        AutoScaleMode = AutoScaleMode.Font;
        ClientSize = new Size(620, 460);
        MinimumSize = new Size(520, 420);
        StartPosition = FormStartPosition.CenterScreen;

        var table = new TableLayoutPanel { Dock = DockStyle.Fill, Padding = new Padding(14), ColumnCount = 1 };
        summary.AutoSize = step.AutoSize = address.AutoSize = codeTitle.AutoSize = true;
        summary.Font = new Font(Font.FontFamily, Font.Size * 1.4f);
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
        copies.Columns.Add("Имя", 300);
        copies.SelectedIndexChanged += (s, e) => Allow();
        restore.Text = "Восстановить выбранную копию…";
        refresh.Text = "Обновить";
        log.Text = "Журнал";
        share.Text = "Общие данные систем…";
        accept.Text = "Взять данные другой системы…";
        accept.Visible = false;
        foreach (var b in new[] { restore, refresh, log, share, accept }) { b.AutoSize = true; b.Padding = new Padding(6, 2, 6, 2); }
        restore.Click += (s, e) => Restore();
        refresh.Click += (s, e) => Reload();
        log.Click += (s, e) => ShowLog();
        share.Click += (s, e) => Share();
        accept.Click += (s, e) => Accept();
        var buttons = new FlowLayoutPanel { AutoSize = true, Dock = DockStyle.Fill };
        buttons.Controls.AddRange(new Control[] { restore, share, accept, refresh, log });
        foreach (var row in new Control[] { summary, address, codeTitle, code, title, copies, step, buttons })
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
        restore.Enabled = !busy && copies.SelectedItems.Count == 1;
        refresh.Enabled = log.Enabled = share.Enabled = accept.Enabled = !busy;
    }

    async void Reload() { await Work("Проверка сервера", Load); }

    new async Task Load()
    {
        var state = await Task.Run(() => server.Read());
        seen = state;
        summary.Text = state.Summary() + (state.Waiting == null ? "" : ". Другая система не завершила работу");
        accept.Visible = state.Waiting != null;
        address.Text = state.Address ?? "";
        codeTitle.Visible = code.Visible = state.Code != null;
        code.Text = state.Code ?? "";
        copies.Items.Clear();
        foreach (string copy in state.Copies)
            copies.Items.Add(new ListViewItem(new[] { Time(copy), copy }));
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

    void ShowText(string title, string text)
    {
        using (var window = new Form { Text = title, Font = Font, ClientSize = new Size(560, 160), StartPosition = FormStartPosition.CenterParent, ShowInTaskbar = false })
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
