// The Windows service of the server. It starts the release named in <programs>\service\release,
// keeps its log in <home>\service and asks it to stop by closing its input, see PerimetrCloud.Leash.
// <home> is the folder of the data. The service needs no right to write to <programs>.
//   <programs>\service\perimetr-service.exe HOME           started by Windows
//   <programs>\service\perimetr-service.exe HOME console   the same without a service, until the input ends
//   <programs>\service\perimetr-service.exe patience NAME  gives the service NAME time to save at shutdown
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.ServiceProcess;
using System.Text.RegularExpressions;
using System.Threading;

static class Program
{
    static int Main(string[] args)
    {
        if (args.Length == 2 && args[0] == "patience") return Patience(args[1]);
        if (args.Length == 0 || !Path.IsPathRooted(args[0])) return 2;
        if (args.Length == 2 && args[1] == "console") return Attached(args[0]);
        if (args.Length != 1) return 2;
        ServiceBase.Run(new Service(args[0]));
        return 0;
    }

    // sc.exe has no command for this. The installer calls it as administrator.
    static int Patience(string name)
    {
        const uint Connect = 1, QueryAndChange = 3, PreshutdownInfo = 7;
        uint time = 180000;
        IntPtr manager = OpenSCManager(null, null, Connect), service = IntPtr.Zero;
        try
        {
            if (manager != IntPtr.Zero) service = OpenService(manager, name, QueryAndChange);
            if (service != IntPtr.Zero && ChangeServiceConfig2(service, PreshutdownInfo, ref time)) return 0;
            Console.Error.WriteLine(new Win32Exception(Marshal.GetLastWin32Error()).Message);
            return 1;
        }
        finally
        {
            if (service != IntPtr.Zero) CloseServiceHandle(service);
            if (manager != IntPtr.Zero) CloseServiceHandle(manager);
        }
    }

    [DllImport("advapi32", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr OpenSCManager(string machine, string database, uint access);
    [DllImport("advapi32", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr OpenService(IntPtr manager, string name, uint access);
    [DllImport("advapi32", EntryPoint = "ChangeServiceConfig2W", SetLastError = true)]
    static extern bool ChangeServiceConfig2(IntPtr service, uint level, ref uint time);
    [DllImport("advapi32")]
    static extern bool CloseServiceHandle(IntPtr handle);

    static int Attached(string home)
    {
        var ended = new ManualResetEvent(false);
        using (var server = new Server(home))
        {
            int status = 0;
            server.Start(code => { status = code; ended.Set(); });
            var input = new Thread(() =>
            {
                while (Console.In.ReadLine() != null) { }
                server.Close();
            });
            input.IsBackground = true;
            input.Start();
            ended.WaitOne();
            return status;
        }
    }
}

class Service : ServiceBase
{
    const int Preshutdown = 15, AcceptPreshutdown = 0x100;
    // Windows gives the service 180 seconds, the installer sets that.
    const int Longest = 170000;
    readonly Server server;
    readonly ManualResetEvent ended = new ManualResetEvent(false);
    volatile bool stopping;

    public Service(string home)
    {
        server = new Server(home);
        ServiceName = "Perimetr";
        AutoLog = false;
        // The ordinary shutdown message leaves about five seconds. This one comes
        // earlier and waits, but .NET Framework has no property for it.
        var field = typeof(ServiceBase).GetField("acceptedCommands", BindingFlags.Instance | BindingFlags.NonPublic);
        if (field == null) throw new InvalidOperationException("this .NET Framework is not supported");
        field.SetValue(this, (int)field.GetValue(this) | AcceptPreshutdown);
    }

    protected override void OnStart(string[] args)
    {
        server.Start(code =>
        {
            ended.Set();
            if (stopping) return;
            // Exit code 0 means a deliberate stop (such as handover takeover);
            // any other unexpected exit is a failure so Windows starts it again.
            if (code != 0) ExitCode = 1;
            Stop();
        });
    }

    protected override void OnCustomCommand(int command)
    {
        if (command == Preshutdown) Stop();
    }

    protected override void OnStop()
    {
        stopping = true;
        server.Close();
        var clock = Stopwatch.StartNew();
        do RequestAdditionalTime(30000);
        while (!ended.WaitOne(10000) && clock.ElapsedMilliseconds < Longest);
        if (!ended.WaitOne(0)) server.Kill();
    }
}

class Server : IDisposable
{
    const long LogSize = 5 * 1024 * 1024;
    readonly string programs = Path.GetDirectoryName(AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\'));
    readonly string home;
    readonly object gate = new object();
    readonly IntPtr job = CreateJobObject(IntPtr.Zero, null);
    Process process;
    bool closed;

    public Server(string home) { this.home = home; }

    public void Start(Action<int> ended)
    {
        string root = Path.Combine(programs, "releases", Word(Path.Combine(programs, "service", "release"), "^[0-9a-f]{12}$"));
        string[] versions = Word(Path.Combine(root, "releases", "start_erl.data"), "^[0-9.]+ [0-9.]+$").Split(' ');
        string version = Path.Combine(root, "releases", versions[1]);
        string program = Path.Combine(root, "erts-" + versions[0], "bin", "erl.exe");
        var start = new ProcessStartInfo(program, string.Join(" ", new[]
        {
            "-noshell", "-s elixir start_cli", "-mode embedded", "+fnu",
            "-config " + Quote(Path.Combine(version, "sys")),
            "-boot " + Quote(Path.Combine(version, "start")),
            "-boot_var RELEASE_LIB " + Quote(Path.Combine(root, "lib")),
            "-args_file " + Quote(Path.Combine(version, "vm.args")),
            "-extra --no-halt"
        }))
        {
            UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = root,
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true
        };
        foreach (string name in new List<string>(Names(start)))
            if (Regex.IsMatch(name, "^(ERL|ELIXIR|RELEASE|BASE|CLOUD|MIX|HEX)_", RegexOptions.IgnoreCase))
                start.EnvironmentVariables.Remove(name);
        start.EnvironmentVariables["RELEASE_ROOT"] = root;
        start.EnvironmentVariables["PERIMETR_HOST"] = "1";
        start.EnvironmentVariables["PERIMETR_HOME"] = home;
        // A crash dump would hold passwords and document text.
        start.EnvironmentVariables["ERL_CRASH_DUMP"] = "nul";
        start.EnvironmentVariables["ERL_CRASH_DUMP_BYTES"] = "0";

        process = Process.Start(start);
        // Holds everything the server starts. It does not end with the host: a lost
        // host closes the input, and the server ends in order.
        if (!AssignProcessToJobObject(job, process.Handle))
        {
            var error = new Win32Exception(Marshal.GetLastWin32Error());
            process.Kill();
            throw error;
        }
        Pump(process.StandardOutput.BaseStream);
        Pump(process.StandardError.BaseStream);
        var wait = new Thread(() =>
        {
            process.WaitForExit();
            int code = process.ExitCode;
            // A lost server leaves its database running, and that refuses the next start.
            Kill();
            ended(code);
        });
        wait.IsBackground = true;
        wait.Start();
    }

    public void Close()
    {
        lock (gate)
        {
            if (closed || process == null) return;
            closed = true;
            try { process.StandardInput.Close(); } catch (IOException) { }
        }
    }

    public void Kill() { TerminateJobObject(job, 1); }
    public void Dispose() { if (process != null) process.Dispose(); }

    void Pump(Stream from)
    {
        var pump = new Thread(() =>
        {
            var buffer = new byte[8192];
            try
            {
                for (int read; (read = from.Read(buffer, 0, buffer.Length)) > 0;) Write(buffer, read);
            }
            catch (IOException) { }
        });
        pump.IsBackground = true;
        pump.Start();
    }

    // A full disk or a locked log must not block the server.
    void Write(byte[] data, int size)
    {
        lock (gate)
        {
            try
            {
                string log = Path.Combine(home, "service", "service.log"), old = log + ".1";
                var info = new FileInfo(log);
                if (info.Exists && info.Length > LogSize)
                {
                    File.Delete(old);
                    File.Move(log, old);
                }
                using (var file = new FileStream(log, FileMode.Append, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete))
                    file.Write(data, 0, size);
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }
    }

    static IEnumerable<string> Names(ProcessStartInfo start)
    {
        foreach (string name in start.EnvironmentVariables.Keys) yield return name;
    }

    static string Word(string path, string pattern)
    {
        string text = File.ReadAllText(path).Trim();
        if (!Regex.IsMatch(text, pattern)) throw new InvalidDataException("damaged: " + path);
        return text;
    }

    static string Quote(string path) { return "\"" + path.Replace('\\', '/') + "\""; }

    [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateJobObject(IntPtr security, string name);
    [DllImport("kernel32", SetLastError = true)]
    static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32", SetLastError = true)]
    static extern bool TerminateJobObject(IntPtr job, uint status);
}
