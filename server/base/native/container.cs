// The part of the helper that runs the editor apart from everything else.
//
//   perimetr-run contain xNAME xWORK xAPP xENV xCWD ENGINE INSIDE GATEWAY xPROGRAM [xARG ...]
//
// Runs PROGRAM in the AppContainer NAME without any capability: no network, no files of
// the user, only the system and APP, read-only, and WORK. ENV has lines NAME=VALUE. All
// its processes are in one job with limits and end with it or with this process.
//
// Ports 0 0 0: a short program, its output is ours, nobody can reach it.
// Otherwise PROGRAM listens inside on 127.0.0.1:ENGINE and reaches the server at
// 127.0.0.1:INSIDE. The first line of our input is "OURS THEIRS", two secrets of 64
// characters. We print "port N": a connection there that starts with OURS leads to
// ENGINE. One to INSIDE leads to GATEWAY of the server, where we send THEIRS first.
// While it runs, \\?\NAME is another name of WORK: a path with no closed folder above it.
// The end of our input ends everything. When one side closes, the connection is over.
//
//   perimetr-run halt xNAME        ends everything in the job and waits for it
//   perimetr-run limits xNAME      prints the limits that Windows keeps for the job
//   perimetr-run forget xNAME      removes the profile of the container
//   perimetr-run erase xFOLDER     removes a folder, links in it are not followed
//
// Loopback addresses of a container cannot be reached from outside. So a copy of this
// program runs inside ("bridge") and opens connections to our pipe, which only this
// user and the container may use. Its first byte is I (idle: waits for one byte, then
// leads to the engine) or O (the engine calls the server).
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.IO.Pipes;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

// Without it .NET refuses long paths of the form \\?\.
[assembly: System.Runtime.Versioning.TargetFramework(".NETFramework,Version=v4.8")]

static partial class PerimetrRun
{
    const ulong Memory = 4096UL * 1048576;
    const uint Processes = 512, Processors = 2;
    const int Secret = 64, Offers = 8, MostIdle = 64, Most = 1000;

    static bool Isolates(string command)
    {
        return Array.IndexOf(new[] { "contain", "bridge", "halt", "limits", "forget", "erase", "discard" }, command) >= 0;
    }

    static int Isolated(string[] a)
    {
        if (a[0] == "contain" && a.Length >= 10)
        {
            if (a[6] == "0") return Contain(a);
            // The server reads our output only.
            try { return Contain(a); }
            catch (Exception error) { Say("perimetr-run: " + error.Message); return 126; }
        }
        if (a[0] == "bridge" && a.Length == 4) return Bridge(Text(a[1]), int.Parse(a[2]), int.Parse(a[3]));
        if (a[0] == "discard" && a.Length == 4) return Discard(Text(a[1]), Text(a[2]), Text(a[3]));
        if (a.Length != 2) throw new ArgumentException("arguments");
        if (a[0] == "halt") return Halt(Text(a[1]));
        if (a[0] == "limits") return Limits(Text(a[1]));
        if (a[0] == "forget") { Good(DeleteAppContainerProfile(Text(a[1]))); return 0; }
        if (a[0] == "erase") { Erase(@"\\?\" + Path.GetFullPath(Text(a[1]))); return 0; }
        throw new ArgumentException("arguments");
    }

    // ---- The container

    static int Contain(string[] a)
    {
        string name = Text(a[1]), work = Native(a[2]), app = Native(a[3]), folder = Native(a[5]);
        int engine = int.Parse(a[6]), inside = int.Parse(a[7]), gateway = int.Parse(a[8]);
        string program = Native(a[9]);
        bool relay = engine != 0;
        if (!Path.IsPathRooted(program) || !File.Exists(program)) return 127;
        var line = new StringBuilder(Quote(program));
        for (int i = 10; i < a.Length; i++) line.Append(' ').Append(Quote(Text(a[i])));

        IntPtr ownIn = GetStdHandle(-10), ownOut = GetStdHandle(-11), ownErr = GetStdHandle(-12);
        foreach (var own in new[] { ownIn, ownOut, ownErr }) SetHandleInformation(own, Inherit, 0);
        string[] secrets = null;
        if (relay)
        {
            secrets = FirstLine(ownIn).Split(' ');
            if (secrets.Length != 2 || secrets[0].Length != Secret || secrets[1].Length != Secret)
                throw new ArgumentException("secrets");
            if (work == "") throw new ArgumentException("work");
            // Leaving closes the job, and that ends everything in it.
            var watch = new Thread(() =>
            {
                var buffer = new byte[256];
                uint read;
                while (ReadFile(ownIn, buffer, 256, out read, IntPtr.Zero) && read > 0) { }
                ExitProcess(1);
            });
            watch.IsBackground = true;
            watch.Start();
        }

        var sid = Profile(name);
        using (var one = new Mutex(false, @"Local\perimetr-container"))
        {
            try { one.WaitOne(); } catch (AbandonedMutexException) { }
            try
            {
                Station(sid);
                if (app != "") Grant(app, sid, FileSystemRights.ReadAndExecute, relay);
                if (work != "") Grant(work, sid, FileSystemRights.Modify, relay);
                if (relay)
                {
                    Unname(name);
                    Check(DefineDosDevice(RawTarget | Quiet, name, @"\??\" + Path.GetFullPath(work)));
                }
            }
            finally { one.ReleaseMutex(); }
        }

        // Windows points TEMP and LOCALAPPDATA of a container here, but does not make it.
        if (work != "") Directory.CreateDirectory(Path.Combine(work, "Packages", name, "AC", "Temp"));

        IntPtr job = relay ? NamedJob(name) : CreateJobObject(IntPtr.Zero, null);
        Check(job != IntPtr.Zero);
        Limit(job, KillOnClose);
        Restrict(job);

        IntPtr self = GetCurrentProcess(), output, errors;
        Check(DuplicateHandle(self, ownOut, self, out output, 0, true, SameAccess));
        if (relay) errors = output;
        else if (!DuplicateHandle(self, ownErr, self, out errors, 0, true, SameAccess)) errors = Open("NUL", 0x40000000, 3);
        var start = new Starter
        {
            Sid = sid, Job = job, Input = Open("NUL", 0x80000000, 3), Output = output, Errors = errors,
            Environment = Block(work, Text(a[4])),
            Folder = folder != "" ? folder : work != "" ? work : Environment.SystemDirectory
        };

        IntPtr bridge = IntPtr.Zero;
        if (relay)
        {
            string pipe = "perimetr-" + Guid.NewGuid().ToString("N") + Guid.NewGuid().ToString("N");
            var outer = new Outer(pipe, sid, gateway, secrets[0], secrets[1]);
            string copy = Path.Combine(work, "perimetr-bridge.exe");
            File.Copy(System.Reflection.Assembly.GetExecutingAssembly().Location, copy, true);
            string arguments = " bridge x" + Convert.ToBase64String(Encoding.UTF8.GetBytes(pipe)) + " " + engine + " " + inside;
            bridge = start.Run(copy, new StringBuilder(Quote(copy) + arguments));
            for (int i = 0; !outer.Ready.Wait(100); i++)
            {
                if (WaitForSingleObject(bridge, 0) == 0) throw new InvalidOperationException("the bridge ended");
                if (i > 450) throw new TimeoutException("the bridge did not answer");
            }
            Say("port " + outer.Listen());
        }

        IntPtr child = start.Run(program, line);
        CloseHandle(output);
        if (errors != output) CloseHandle(errors);
        var wait = relay ? new[] { child, bridge } : new[] { child };
        uint ended = WaitForMultipleObjects((uint)wait.Length, wait, false, Infinite);
        if (ended == 1) return 125;
        Check(ended == 0);
        uint status;
        Check(GetExitCodeProcess(child, out status));
        return unchecked((int)status);
    }

    const uint RawTarget = 1, RemoveName = 2, Quiet = 8;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true, EntryPoint = "DefineDosDeviceW")]
    static extern bool DefineDosDevice(uint flags, string name, string target);

    // Names pile up, one could be left from a crash.
    static void Unname(string name)
    {
        for (int i = 0; i < 100 && DefineDosDevice(RemoveName | Quiet, name, null); i++) { }
    }

    static string Native(string value) { return Text(value).Replace('/', '\\'); }

    static void Say(string text)
    {
        var raw = Encoding.UTF8.GetBytes(text + "\n");
        using (var output = Console.OpenStandardOutput()) { output.Write(raw, 0, raw.Length); output.Flush(); }
    }

    static string FirstLine(IntPtr input)
    {
        var text = new StringBuilder();
        var one = new byte[1];
        uint read;
        while (text.Length < 200)
        {
            if (!ReadFile(input, one, 1, out read, IntPtr.Zero) || read == 0) break;
            if (one[0] == '\n') return text.ToString();
            text.Append((char)one[0]);
        }
        throw new ArgumentException("input");
    }

    static void Good(int result) { if (result != 0) throw new Win32Exception(result); }

    static SecurityIdentifier Profile(string name)
    {
        IntPtr sid;
        int result = CreateAppContainerProfile(name, name, name, IntPtr.Zero, 0, out sid);
        if (result == unchecked((int)0x800700B7)) result = DeriveAppContainerSidFromAppContainerName(name, out sid);
        Good(result);
        return new SecurityIdentifier(sid);
    }

    // The rule is inherited by everything in the folder, so that has to be ours alone.
    static void Grant(string folder, SecurityIdentifier sid, FileSystemRights rights, bool again)
    {
        var kind = File.GetAttributes(folder);
        if ((kind & FileAttributes.Directory) == 0 || (kind & FileAttributes.ReparsePoint) != 0)
            throw new IOException("not a plain folder: " + folder);
        var rules = Directory.GetAccessControl(folder, AccessControlSections.Access);
        if (!again)
            foreach (FileSystemAccessRule rule in rules.GetAccessRules(true, false, typeof(SecurityIdentifier)))
                if (rule.IdentityReference.Equals(sid) && (rule.FileSystemRights & rights) == rights) return;
        rules.AddAccessRule(new FileSystemAccessRule(sid, rights,
            InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit,
            PropagationFlags.None, AccessControlType.Allow));
        Directory.SetAccessControl(folder, rules);
    }

    // Programs without a login have a station of their own that no container may use, and
    // most programs end at once without one. The station of a person is never opened.
    static void Station(SecurityIdentifier sid)
    {
        string name = ObjectName(GetProcessWindowStation());
        if (string.Equals(name, "WinSta0", StringComparison.OrdinalIgnoreCase)) return;
        IntPtr station = OpenWindowStation(name, false, 0x60000);
        Check(station != IntPtr.Zero);
        IntPtr desktop = OpenDesktop(ObjectName(GetThreadDesktop(GetCurrentThreadId())), 0, false, 0x60000);
        Check(desktop != IntPtr.Zero);
        Admit(station, sid, 0xF037F);
        Admit(desktop, sid, 0xF01FF);
    }

    static void Admit(IntPtr handle, SecurityIdentifier sid, int mask)
    {
        int need;
        uint kind = 4;
        GetUserObjectSecurity(handle, ref kind, null, 0, out need);
        var old = new byte[need];
        Check(GetUserObjectSecurity(handle, ref kind, old, need, out need));
        var rules = new RawSecurityDescriptor(old, 0);
        if (rules.DiscretionaryAcl == null) return;
        foreach (GenericAce entry in rules.DiscretionaryAcl)
        {
            var known = entry as CommonAce;
            if (known != null && known.SecurityIdentifier == sid) return;
        }
        rules.DiscretionaryAcl.InsertAce(rules.DiscretionaryAcl.Count,
            new CommonAce(AceFlags.None, AceQualifier.AccessAllowed, mask, sid, false, null));
        var raw = new byte[rules.BinaryLength];
        rules.GetBinaryForm(raw, 0);
        Check(SetUserObjectSecurity(handle, ref kind, raw));
    }

    static string ObjectName(IntPtr handle)
    {
        var text = new StringBuilder(256);
        int need;
        Check(GetUserObjectInformation(handle, 2, text, 512, out need));
        return text.ToString();
    }

    // Nothing of our own environment. The names have to be sorted.
    static IntPtr Block(string work, string given)
    {
        string root = Environment.GetFolderPath(Environment.SpecialFolder.Windows), system = Environment.SystemDirectory;
        var all = new SortedDictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        all["SystemRoot"] = all["windir"] = root;
        all["SystemDrive"] = Path.GetPathRoot(root).TrimEnd('\\');
        all["ComSpec"] = Path.Combine(system, "cmd.exe");
        all["PATH"] = system + ";" + root;
        all["PATHEXT"] = ".COM;.EXE;.BAT;.CMD";
        all["OS"] = "Windows_NT";
        all["NUMBER_OF_PROCESSORS"] = Environment.ProcessorCount.ToString();
        if (work != "")
            foreach (var name in new[] { "TEMP", "TMP", "USERPROFILE", "APPDATA", "LOCALAPPDATA" }) all[name] = work;
        foreach (var line in given.Split(new[] { '\n' }, StringSplitOptions.RemoveEmptyEntries))
        {
            int at = line.IndexOf('=');
            if (at < 1 || line.IndexOf('\0') >= 0) throw new ArgumentException("environment");
            all[line.Substring(0, at)] = line.Substring(at + 1);
        }
        var text = new StringBuilder();
        foreach (var pair in all) text.Append(pair.Key).Append('=').Append(pair.Value).Append('\0');
        return Marshal.StringToHGlobalUni(text.Append('\0').ToString());
    }

    sealed class Starter
    {
        public SecurityIdentifier Sid;
        public IntPtr Job, Input, Output, Errors, Environment;
        public string Folder;

        // From its first moment in the container and in the job, with these handles only.
        public IntPtr Run(string program, StringBuilder line)
        {
            var raw = new byte[Sid.BinaryLength];
            Sid.GetBinaryForm(raw, 0);
            var capabilities = new Capabilities { Sid = Marshal.AllocHGlobal(raw.Length) };
            Marshal.Copy(raw, 0, capabilities.Sid, raw.Length);
            int size = Marshal.SizeOf(typeof(Capabilities));
            IntPtr container = Marshal.AllocHGlobal(size);
            Marshal.StructureToPtr(capabilities, container, false);

            var handles = Errors == Output ? new[] { Input, Output } : new[] { Input, Output, Errors };
            IntPtr inherited = Marshal.AllocHGlobal(handles.Length * IntPtr.Size);
            Marshal.Copy(handles, 0, inherited, handles.Length);
            IntPtr jobs = Marshal.AllocHGlobal(IntPtr.Size);
            Marshal.WriteIntPtr(jobs, Job);

            IntPtr length = IntPtr.Zero;
            InitializeProcThreadAttributeList(IntPtr.Zero, 3, 0, ref length);
            var start = new StartupInfoEx { List = Marshal.AllocHGlobal(length) };
            Check(InitializeProcThreadAttributeList(start.List, 3, 0, ref length));
            Attribute(start.List, 0x20009, container, size);
            Attribute(start.List, 0x20002, inherited, handles.Length * IntPtr.Size);
            Attribute(start.List, 0x2000D, jobs, IntPtr.Size);
            start.Info.cb = Marshal.SizeOf(typeof(StartupInfoEx));
            start.Info.dwFlags = 0x100;
            start.Info.hStdInput = Input;
            start.Info.hStdOutput = Output;
            start.Info.hStdError = Errors;
            ProcessInformation child;
            Check(CreateProcess(program, line, IntPtr.Zero, IntPtr.Zero, true,
                0x80000 | NoWindow | UnicodeEnvironment, Environment, Folder, ref start, out child));
            CloseHandle(child.hThread);
            return child.hProcess;
        }

        static void Attribute(IntPtr list, int kind, IntPtr value, int size)
        {
            Check(UpdateProcThreadAttribute(list, 0, (IntPtr)kind, value, (IntPtr)size, IntPtr.Zero, IntPtr.Zero));
        }
    }

    // ---- The job

    static string JobName(string name) { return @"Global\" + name; }

    // Also this user without administrator rights may end what an administrator started.
    static IntPtr NamedJob(string name)
    {
        IntPtr old = OpenJobObject(4, false, JobName(name));
        if (old != IntPtr.Zero) { CloseHandle(old); throw new InvalidOperationException("it is still running"); }
        var rules = new RawSecurityDescriptor("D:P(A;;GA;;;SY)(A;;GA;;;" + WindowsIdentity.GetCurrent().User.Value + ")");
        var raw = new byte[rules.BinaryLength];
        rules.GetBinaryForm(raw, 0);
        var security = new SecurityAttributes { nLength = Marshal.SizeOf(typeof(SecurityAttributes)) };
        security.lpSecurityDescriptor = Marshal.AllocHGlobal(raw.Length);
        Marshal.Copy(raw, 0, security.lpSecurityDescriptor, raw.Length);
        return CreateJobObject(ref security, JobName(name));
    }

    static uint Rate() { return Math.Min(10000, Processors * 10000 / (uint)Environment.ProcessorCount); }

    // What Windows refuses here is missing in "limits", and the server says so.
    static void Restrict(IntPtr job)
    {
        var limits = new ExtendedLimits();
        limits.Basic.LimitFlags = KillOnClose | 0x200 | 0x8;
        limits.Basic.ActiveProcessLimit = Processes;
        limits.JobMemoryLimit = (UIntPtr)Memory;
        SetInformationJobObject(job, 9, ref limits, (uint)Marshal.SizeOf(typeof(ExtendedLimits)));
        var rate = new CpuRate { Flags = 5, Rate = Rate() };
        SetInformationJobObject(job, 15, ref rate, (uint)Marshal.SizeOf(typeof(CpuRate)));
    }

    static int Limits(string name)
    {
        IntPtr job = OpenJobObject(4, false, JobName(name));
        if (job == IntPtr.Zero) return 1;
        ExtendedLimits limits;
        CpuRate rate;
        if (QueryInformationJobObject(job, 9, out limits, (uint)Marshal.SizeOf(typeof(ExtendedLimits)), IntPtr.Zero))
        {
            if ((limits.Basic.LimitFlags & 0x200) != 0 && limits.JobMemoryLimit == (UIntPtr)Memory) Console.WriteLine("memory");
            if ((limits.Basic.LimitFlags & 0x8) != 0 && limits.Basic.ActiveProcessLimit == Processes) Console.WriteLine("processes");
        }
        if (QueryInformationJobObject(job, 15, out rate, (uint)Marshal.SizeOf(typeof(CpuRate)), IntPtr.Zero)
            && (rate.Flags & 5) == 5 && rate.Rate == Rate()) Console.WriteLine("processor");
        return 0;
    }

    static int Halt(string name)
    {
        Unname(name);
        // The name is gone when the processes and the helper that started them are.
        for (int i = 0; i < 200; i++)
        {
            IntPtr job = OpenJobObject(8, false, JobName(name));
            if (job == IntPtr.Zero)
            {
                int code = Marshal.GetLastWin32Error();
                if (code == 2) return 0;
                throw new Win32Exception(code);
            }
            bool done = TerminateJobObject(job, 1);
            CloseHandle(job);
            if (!done) throw new InvalidOperationException("its processes cannot be ended");
            Thread.Sleep(50);
        }
        throw new TimeoutException("its processes do not end");
    }

    // ---- Files

    static void Erase(string path)
    {
        FileAttributes kind;
        try { kind = File.GetAttributes(path); }
        catch (FileNotFoundException) { return; }
        catch (DirectoryNotFoundException) { return; }
        bool folder = (kind & FileAttributes.Directory) != 0;
        if (folder && (kind & FileAttributes.ReparsePoint) == 0)
            foreach (var entry in Retry(path, true, () => Directory.GetFileSystemEntries(path))) Erase(entry);
        Retry(path, folder, () =>
        {
            if ((kind & FileAttributes.ReadOnly) != 0) File.SetAttributes(path, kind & ~FileAttributes.ReadOnly);
            // Of a link only the link itself.
            if (folder) Directory.Delete(path, false); else File.Delete(path);
            return 0;
        });
    }

    // The converter names a job at random. Its input tells whose it is.
    static int Discard(string folder, string kind, string sha256)
    {
        foreach (var job in Directory.GetDirectories(folder.Replace('/', '\\'), "conv_*"))
        {
            if ((File.GetAttributes(job) & FileAttributes.ReparsePoint) != 0) continue;
            string input = Path.Combine(job, "origin." + kind), found;
            if (!File.Exists(input)) continue;
            using (var hash = System.Security.Cryptography.SHA256.Create())
            using (var stream = File.OpenRead(input))
                found = BitConverter.ToString(hash.ComputeHash(stream)).Replace("-", "").ToLowerInvariant();
            if (found == sha256) Erase(job);
        }
        return 0;
    }

    // The editor could have closed its files to us. We own them.
    static T Retry<T>(string path, bool folder, Func<T> work)
    {
        try { return work(); }
        catch (UnauthorizedAccessException)
        {
            if ((File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0) throw;
            var user = WindowsIdentity.GetCurrent().User;
            if (folder)
            {
                var rules = new DirectorySecurity();
                rules.AddAccessRule(new FileSystemAccessRule(user, FileSystemRights.FullControl, AccessControlType.Allow));
                Directory.SetAccessControl(path, rules);
            }
            else
            {
                var rules = new FileSecurity();
                rules.AddAccessRule(new FileSystemAccessRule(user, FileSystemRights.FullControl, AccessControlType.Allow));
                File.SetAccessControl(path, rules);
            }
            return work();
        }
    }

    // ---- The relay

    static void Go(Task task) { }

    static async Task Pump(Stream from, Stream to)
    {
        var buffer = new byte[65536];
        int read;
        while ((read = await from.ReadAsync(buffer, 0, buffer.Length).ConfigureAwait(false)) > 0)
            await to.WriteAsync(buffer, 0, read).ConfigureAwait(false);
    }

    // Until one side closes. What it sent before still arrives.
    static async Task Join(Stream pipe, TcpClient peer)
    {
        try
        {
            peer.NoDelay = true;
            var net = peer.GetStream();
            Task sent = Pump(net, pipe), received = Pump(pipe, net);
            if (await Task.WhenAny(sent, received).ConfigureAwait(false) == received)
            {
                peer.Client.Shutdown(SocketShutdown.Send);
                await Task.WhenAny(sent, Task.Delay(2000)).ConfigureAwait(false);
            }
        }
        catch (Exception) { }
        finally { pipe.Dispose(); peer.Close(); }
    }

    // Exactly this many bytes within five seconds, else null.
    static async Task<byte[]> Take(Stream from, int count)
    {
        var buffer = new byte[count];
        var limit = Task.Delay(5000);
        for (int have = 0; have < count;)
        {
            var read = from.ReadAsync(buffer, have, count - have);
            if (await Task.WhenAny(read, limit).ConfigureAwait(false) != read) return null;
            int got = await read.ConfigureAwait(false);
            if (got == 0) return null;
            have += got;
        }
        return buffer;
    }

    sealed class Outer
    {
        readonly string pipe, ours, theirs;
        readonly int gateway;
        readonly PipeSecurity rules = new PipeSecurity();
        readonly ConcurrentQueue<Stream> idle = new ConcurrentQueue<Stream>();
        readonly SemaphoreSlim offered = new SemaphoreSlim(0);
        readonly SemaphoreSlim calls = new SemaphoreSlim(Most), answers = new SemaphoreSlim(Most);
        public readonly ManualResetEventSlim Ready = new ManualResetEventSlim(false);

        public Outer(string pipe, SecurityIdentifier sid, int gateway, string ours, string theirs)
        {
            this.pipe = pipe; this.gateway = gateway; this.ours = ours; this.theirs = theirs;
            rules.AddAccessRule(new PipeAccessRule(WindowsIdentity.GetCurrent().User, PipeAccessRights.FullControl, AccessControlType.Allow));
            rules.AddAccessRule(new PipeAccessRule(sid, PipeAccessRights.ReadWrite, AccessControlType.Allow));
            for (int i = 0; i < 4; i++) Go(Pipes());
        }

        public int Listen()
        {
            var listener = new TcpListener(IPAddress.Loopback, 0);
            listener.ExclusiveAddressUse = true;
            listener.Start();
            Go(Clients(listener));
            return ((IPEndPoint)listener.LocalEndpoint).Port;
        }

        async Task Pipes()
        {
            while (true)
            {
                NamedPipeServerStream one = null;
                bool open = false;
                try
                {
                    one = new NamedPipeServerStream(pipe, PipeDirection.InOut, NamedPipeServerStream.MaxAllowedServerInstances,
                        PipeTransmissionMode.Byte, PipeOptions.Asynchronous, 65536, 65536, rules);
                    await one.WaitForConnectionAsync().ConfigureAwait(false);
                    open = true;
                }
                catch (Exception) { if (one != null) one.Dispose(); }
                if (open) Go(Piped(one)); else await Task.Delay(50).ConfigureAwait(false);
            }
        }

        async Task Piped(Stream one)
        {
            bool kept = false;
            await calls.WaitAsync().ConfigureAwait(false);
            try
            {
                var kind = await Take(one, 1).ConfigureAwait(false);
                if (kind == null) return;
                if (kind[0] == 'I' && idle.Count < MostIdle)
                {
                    kept = true;
                    idle.Enqueue(one);
                    offered.Release();
                    Ready.Set();
                }
                else if (kind[0] == 'O')
                {
                    using (var server = new TcpClient())
                    {
                        await server.ConnectAsync(IPAddress.Loopback, gateway).ConfigureAwait(false);
                        var first = Encoding.ASCII.GetBytes(theirs);
                        await server.GetStream().WriteAsync(first, 0, first.Length).ConfigureAwait(false);
                        await Join(one, server).ConfigureAwait(false);
                    }
                }
            }
            catch (Exception) { }
            finally { if (!kept) one.Dispose(); calls.Release(); }
        }

        async Task Clients(TcpListener listener)
        {
            while (true)
            {
                TcpClient client = null;
                try { client = await listener.AcceptTcpClientAsync().ConfigureAwait(false); }
                catch (Exception) { }
                if (client != null) Go(Answer(client)); else await Task.Delay(50).ConfigureAwait(false);
            }
        }

        async Task Answer(TcpClient client)
        {
            await answers.WaitAsync().ConfigureAwait(false);
            try
            {
                var said = await Take(client.GetStream(), Secret).ConfigureAwait(false);
                if (said == null) return;
                int wrong = 0;
                for (int i = 0; i < Secret; i++) wrong |= said[i] ^ ours[i];
                if (wrong != 0) return;
                var engine = await Engine().ConfigureAwait(false);
                if (engine != null) await Join(engine, client).ConfigureAwait(false);
            }
            catch (Exception) { }
            finally { client.Close(); answers.Release(); }
        }

        async Task<Stream> Engine()
        {
            while (await offered.WaitAsync(10000).ConfigureAwait(false))
            {
                Stream one;
                if (!idle.TryDequeue(out one)) continue;
                try
                {
                    await one.WriteAsync(new byte[] { 1 }, 0, 1).ConfigureAwait(false);
                    return one;
                }
                catch (Exception) { one.Dispose(); }
            }
            return null;
        }
    }

    static int Bridge(string pipe, int engine, int inside)
    {
        var listener = new TcpListener(IPAddress.Loopback, inside);
        listener.ExclusiveAddressUse = true;
        listener.Start();
        for (int i = 0; i < Offers; i++) Go(Offer(pipe, engine));
        while (true)
        {
            try { Go(Call(pipe, listener.AcceptTcpClient())); }
            catch (SocketException) { Thread.Sleep(50); }
        }
    }

    static async Task<Stream> Reach(string pipe, char kind)
    {
        var one = new NamedPipeClientStream(".", pipe, PipeDirection.InOut, PipeOptions.Asynchronous);
        try
        {
            await Task.Run(() => one.Connect(5000)).ConfigureAwait(false);
            await one.WriteAsync(new[] { (byte)kind }, 0, 1).ConfigureAwait(false);
            return one;
        }
        catch (Exception) { one.Dispose(); return null; }
    }

    static async Task Offer(string pipe, int engine)
    {
        while (true)
        {
            var one = await Reach(pipe, 'I').ConfigureAwait(false);
            int read = 0;
            try { if (one != null) read = await one.ReadAsync(new byte[1], 0, 1).ConfigureAwait(false); }
            catch (Exception) { }
            if (read == 1) Go(Lead(one, engine));
            else
            {
                if (one != null) one.Dispose();
                await Task.Delay(50).ConfigureAwait(false);
            }
        }
    }

    static async Task Lead(Stream one, int engine)
    {
        using (var peer = new TcpClient())
        {
            try { await peer.ConnectAsync(IPAddress.Loopback, engine).ConfigureAwait(false); }
            catch (Exception) { one.Dispose(); return; }
            await Join(one, peer).ConfigureAwait(false);
        }
    }

    static async Task Call(string pipe, TcpClient peer)
    {
        var one = await Reach(pipe, 'O').ConfigureAwait(false);
        if (one == null) peer.Close(); else await Join(one, peer).ConfigureAwait(false);
    }

    [StructLayout(LayoutKind.Sequential)]
    struct Capabilities { public IntPtr Sid, List; public uint Count, Reserved; }

    [StructLayout(LayoutKind.Sequential)]
    struct StartupInfoEx { public StartupInfo Info; public IntPtr List; }

    [StructLayout(LayoutKind.Sequential)]
    struct CpuRate { public uint Flags, Rate; }

    [DllImport("userenv", CharSet = CharSet.Unicode)]
    static extern int CreateAppContainerProfile(string name, string display, string text, IntPtr list, uint count, out IntPtr sid);
    [DllImport("userenv", CharSet = CharSet.Unicode)]
    static extern int DeriveAppContainerSidFromAppContainerName(string name, out IntPtr sid);
    [DllImport("userenv", CharSet = CharSet.Unicode)] static extern int DeleteAppContainerProfile(string name);
    [DllImport("user32")] static extern IntPtr GetProcessWindowStation();
    [DllImport("user32")] static extern IntPtr GetThreadDesktop(uint thread);
    [DllImport("kernel32")] static extern uint GetCurrentThreadId();
    [DllImport("user32", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr OpenWindowStation(string name, bool inherit, uint access);
    [DllImport("user32", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr OpenDesktop(string name, uint flags, bool inherit, uint access);
    [DllImport("user32", SetLastError = true)]
    static extern bool GetUserObjectSecurity(IntPtr handle, ref uint kind, byte[] rules, int size, out int need);
    [DllImport("user32", SetLastError = true)]
    static extern bool SetUserObjectSecurity(IntPtr handle, ref uint kind, byte[] rules);
    [DllImport("user32", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool GetUserObjectInformation(IntPtr handle, int kind, StringBuilder text, int size, out int need);
    [DllImport("kernel32", SetLastError = true)]
    static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref IntPtr size);
    [DllImport("kernel32", SetLastError = true)]
    static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr kind, IntPtr value, IntPtr size, IntPtr old, IntPtr oldSize);
    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CreateProcess(string program, StringBuilder line, IntPtr processSecurity, IntPtr threadSecurity,
        bool inherit, uint flags, IntPtr environment, string folder, ref StartupInfoEx start, out ProcessInformation child);
    [DllImport("kernel32")]
    static extern uint WaitForMultipleObjects(uint count, IntPtr[] handles, bool all, uint time);
    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateJobObject(ref SecurityAttributes security, string name);
    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr OpenJobObject(uint access, bool inherit, string name);
    [DllImport("kernel32", SetLastError = true)]
    static extern bool SetInformationJobObject(IntPtr job, int kind, ref CpuRate rate, uint size);
    [DllImport("kernel32", SetLastError = true)]
    static extern bool QueryInformationJobObject(IntPtr job, int kind, out ExtendedLimits limits, uint size, IntPtr length);
    [DllImport("kernel32", SetLastError = true)]
    static extern bool QueryInformationJobObject(IntPtr job, int kind, out CpuRate rate, uint size, IntPtr length);
}
