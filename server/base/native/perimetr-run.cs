// Starts one program for the server on Windows, as /bin/sh does on Ubuntu.
//
//   perimetr-run MODE xLOG xPROGRAM [xARG ...]
//
// MODE is quiet (no stderr), merge (stderr into the output) or log (all output is
// appended to LOG). Every x-value is base64 of UTF-8, so no quoting rule applies.
// The program gets no input. It and everything it starts end when our own input is
// closed or this process is gone. What is left after a normal end keeps running.
//
//   perimetr-run protect|private xFOLDER
//
// protect opens a folder to this user and the system only; private exits with 0 when
// that is so, the folder is on a local NTFS disk and no link is on the way to it.
//
//   perimetr-run space xFOLDER          prints the free bytes for this user
//   perimetr-run alive PID              the process exists
//   perimetr-run holds xPROGRAM PID     some process runs PROGRAM, or PID may do so
//   perimetr-run serves xPROGRAM PID PORT
//                                       PID runs PROGRAM and listens on 127.0.0.1:PORT
//
// The commands for the editor are in container.cs.
//
// The answer is the exit code: 0 yes, 1 no, anything else means it is not known.
using System;
using System.Diagnostics;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Threading;

static partial class PerimetrRun
{
    const uint Inherit = 1, KillOnClose = 0x2000, Suspended = 0x4, NoWindow = 0x08000000;
    const uint UnicodeEnvironment = 0x400, SameAccess = 2, Infinite = 0xFFFFFFFF;
    static readonly IntPtr Invalid = new IntPtr(-1);

    static int Main(string[] args)
    {
        try
        {
            if (args.Length == 2 && (args[0] == "protect" || args[0] == "private"))
                return Folder(Text(args[1]).Replace('/', '\\'), args[0] == "protect") ? 0 : 1;
            if (args.Length == 2 && args[0] == "space")
            {
                string folder = Path.GetFullPath(Text(args[1]));
                if (!Directory.Exists(folder)) return 1;
                Console.WriteLine(new DriveInfo(Path.GetPathRoot(folder)).AvailableFreeSpace);
                return 0;
            }
            if (args.Length == 2 && args[0] == "alive") return Alive(int.Parse(args[1])) ? 0 : 1;
            if (args.Length == 3 && args[0] == "holds")
                return Holds(Text(args[1]), int.Parse(args[2])) ? 0 : 1;
            if (args.Length == 4 && args[0] == "serves")
                return Serves(Text(args[1]), int.Parse(args[2]), int.Parse(args[3])) ? 0 : 1;
            if (args.Length > 0 && Isolates(args[0])) return Isolated(args);
            return Run(args);
        }
        catch (Exception error)
        {
            Console.Error.WriteLine("perimetr-run: " + error.Message);
            return 126;
        }
    }

    static int Run(string[] args)
    {
        if (args.Length < 3) throw new ArgumentException("usage: MODE LOG PROGRAM [ARG ...]");
        string mode = args[0], log = Text(args[1]), program = Text(args[2]).Replace('/', '\\');
        if (mode != "quiet" && mode != "merge" && mode != "log") throw new ArgumentException("mode");
        if (!Path.IsPathRooted(program) || !File.Exists(program)) return 127;

        var line = new StringBuilder(Quote(program));
        for (int i = 3; i < args.Length; i++) line.Append(' ').Append(Quote(Text(args[i])));

        IntPtr ownIn = GetStdHandle(-10), ownOut = GetStdHandle(-11), ownErr = GetStdHandle(-12);
        // A database that stays behind must not hold the pipes of the server.
        foreach (var own in new[] { ownIn, ownOut, ownErr }) SetHandleInformation(own, Inherit, 0);

        IntPtr input = Open("NUL", 0x80000000, 3), output, errors;
        if (mode == "log") { output = Open(log, 0x4 | 0x100000, 4); errors = output; }
        else
        {
            IntPtr self = GetCurrentProcess();
            Check(DuplicateHandle(self, ownOut, self, out output, 0, true, SameAccess));
            errors = mode == "merge" ? output : Open("NUL", 0x40000000, 3);
        }

        IntPtr job = CreateJobObject(IntPtr.Zero, null);
        Check(job != IntPtr.Zero);
        Limit(job, KillOnClose);

        var start = new StartupInfo();
        start.cb = Marshal.SizeOf(typeof(StartupInfo));
        start.dwFlags = 0x100;
        start.hStdInput = input; start.hStdOutput = output; start.hStdError = errors;
        ProcessInformation child;
        if (!CreateProcess(program, line, IntPtr.Zero, IntPtr.Zero, true,
            Suspended | NoWindow | UnicodeEnvironment, IntPtr.Zero, null, ref start, out child))
        {
            int code = Marshal.GetLastWin32Error();
            if (code == 2 || code == 3) return 127;
            throw new Win32Exception(code);
        }
        if (!AssignProcessToJobObject(job, child.hProcess))
        {
            int code = Marshal.GetLastWin32Error();
            TerminateProcess(child.hProcess, 1);
            throw new Win32Exception(code);
        }
        CloseHandle(input);
        CloseHandle(output);
        if (errors != output) CloseHandle(errors);

        var watch = new Thread(() =>
        {
            var buffer = new byte[256];
            uint read;
            while (ReadFile(ownIn, buffer, (uint)buffer.Length, out read, IntPtr.Zero) && read > 0) { }
            TerminateJobObject(job, 1);
            ExitProcess(1);
        });
        watch.IsBackground = true;
        watch.Start();

        ResumeThread(child.hThread);
        WaitForSingleObject(child.hProcess, Infinite);
        uint status;
        Check(GetExitCodeProcess(child.hProcess, out status));
        Limit(job, 0);
        return unchecked((int)status);
    }

    static bool Alive(int pid)
    {
        foreach (var process in Process.GetProcesses()) if (process.Id == pid) return true;
        return false;
    }

    static bool Holds(string program, int pid)
    {
        string name = Path.GetFileNameWithoutExtension(program);
        foreach (var process in Process.GetProcessesByName(name))
        {
            string image = Image(process.Id);
            if (image == null ? process.Id == pid : Same(image, program)) return true;
        }
        return false;
    }

    static bool Serves(string program, int pid, int port)
    {
        string image = Image(pid);
        if (image == null || !Same(image, program)) return false;
        int size = 0;
        GetExtendedTcpTable(IntPtr.Zero, ref size, false, 2, 3, 0);
        for (int attempt = 0; attempt < 5; attempt++)
        {
            size += 4096;
            IntPtr table = Marshal.AllocHGlobal(size);
            try
            {
                uint result = GetExtendedTcpTable(table, ref size, false, 2, 3, 0);
                if (result == 122) continue;
                if (result != 0) throw new Win32Exception((int)result);
                bool found = false;
                // Rows of six numbers: state, address, port, remote address and port, process.
                for (int i = 0, row = 4; i < Marshal.ReadInt32(table); i++, row += 24)
                {
                    int raw = Marshal.ReadInt32(table, row + 8);
                    if (Marshal.ReadInt32(table, row + 4) != 0x0100007F) continue;
                    if (((raw & 0xFF) << 8 | (raw >> 8 & 0xFF)) != port) continue;
                    if (Marshal.ReadInt32(table, row + 20) != pid) return false;
                    found = true;
                }
                return found;
            }
            finally { Marshal.FreeHGlobal(table); }
        }
        throw new InvalidOperationException("the list of listeners keeps changing");
    }

    static bool Same(string one, string other)
    {
        return string.Equals(Path.GetFullPath(one), Path.GetFullPath(other), StringComparison.OrdinalIgnoreCase);
    }

    // The program file of a process, null when it is gone or may not be examined.
    static string Image(int pid)
    {
        IntPtr process = OpenProcess(0x1000, false, pid);
        if (process == IntPtr.Zero) return null;
        try
        {
            var path = new StringBuilder(32768);
            int size = path.Capacity;
            return QueryFullProcessImageName(process, 0, path, ref size) ? path.ToString() : null;
        }
        finally { CloseHandle(process); }
    }

    static bool Folder(string path, bool protect)
    {
        const AceFlags all = AceFlags.ObjectInherit | AceFlags.ContainerInherit;
        if (!string.Equals(Path.GetFullPath(path), path, StringComparison.OrdinalIgnoreCase)) return false;
        var drive = new DriveInfo(Path.GetPathRoot(path));
        if (drive.DriveType != DriveType.Fixed || drive.DriveFormat != "NTFS") return false;
        if ((File.GetAttributes(path) & FileAttributes.Directory) == 0) return false;
        for (string part = path; part != null; part = Path.GetDirectoryName(part))
            if ((File.GetAttributes(part) & FileAttributes.ReparsePoint) != 0) return false;

        var user = WindowsIdentity.GetCurrent().User;
        var system = new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null);
        var admins = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
        if (protect)
        {
            var rules = new DirectorySecurity();
            rules.SetAccessRuleProtection(true, false);
            rules.SetOwner(user);
            foreach (var who in new[] { user, system })
                rules.AddAccessRule(new FileSystemAccessRule(who, FileSystemRights.FullControl,
                    InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit,
                    PropagationFlags.None, AccessControlType.Allow));
            Directory.SetAccessControl(path, rules);
        }

        var raw = new RawSecurityDescriptor(Directory.GetAccessControl(path).GetSecurityDescriptorBinaryForm(), 0);
        // An elevated administrator creates folders in the name of the group.
        if (raw.Owner != user && raw.Owner != system && raw.Owner != admins) return false;
        if (raw.DiscretionaryAcl == null) return false;
        bool own = false;
        foreach (GenericAce entry in raw.DiscretionaryAcl)
        {
            var ace = entry as CommonAce;
            if (ace == null || ace.AceType != AceType.AccessAllowed) return false;
            if ((ace.AceFlags & ~AceFlags.Inherited) != all) return false;
            if (ace.SecurityIdentifier != user && ace.SecurityIdentifier != system) return false;
            if (ace.SecurityIdentifier == user && ace.AccessMask == (int)FileSystemRights.FullControl) own = true;
        }
        return own;
    }

    static string Text(string value)
    {
        if (!value.StartsWith("x")) throw new ArgumentException("encoding");
        return new UTF8Encoding(false, true).GetString(Convert.FromBase64String(value.Substring(1)));
    }

    // The rules of CommandLineToArgvW and of the C runtime.
    static string Quote(string value)
    {
        if (value.IndexOf('\0') >= 0) throw new ArgumentException("zero character");
        if (value != "" && value.IndexOfAny(new[] { ' ', '\t', '\n', '\v', '"' }) < 0) return value;
        var text = new StringBuilder("\"");
        int slashes = 0;
        foreach (char c in value)
        {
            if (c == '\\') { slashes++; continue; }
            text.Append('\\', c == '"' ? slashes * 2 + 1 : slashes).Append(c);
            slashes = 0;
        }
        return text.Append('\\', slashes * 2).Append('"').ToString();
    }

    static IntPtr Open(string path, uint access, uint creation)
    {
        var security = new SecurityAttributes();
        security.nLength = Marshal.SizeOf(typeof(SecurityAttributes));
        security.bInheritHandle = 1;
        IntPtr handle = CreateFile(path, access, 7, ref security, creation, 0x80, IntPtr.Zero);
        Check(handle != Invalid);
        return handle;
    }

    static void Limit(IntPtr job, uint flags)
    {
        var limits = new ExtendedLimits();
        limits.Basic.LimitFlags = flags;
        Check(SetInformationJobObject(job, 9, ref limits, (uint)Marshal.SizeOf(typeof(ExtendedLimits))));
    }

    static void Check(bool done) { if (!done) throw new Win32Exception(Marshal.GetLastWin32Error()); }

    [StructLayout(LayoutKind.Sequential)]
    struct SecurityAttributes { public int nLength; public IntPtr lpSecurityDescriptor; public int bInheritHandle; }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct StartupInfo
    {
        public int cb; public string lpReserved, lpDesktop, lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2; public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct ProcessInformation { public IntPtr hProcess, hThread; public int dwProcessId, dwThreadId; }

    [StructLayout(LayoutKind.Sequential)]
    struct BasicLimits
    {
        public long PerProcessUserTimeLimit, PerJobUserTimeLimit; public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize; public uint ActiveProcessLimit;
        public UIntPtr Affinity; public uint PriorityClass, SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct ExtendedLimits
    {
        public BasicLimits Basic; public ulong Io0, Io1, Io2, Io3, Io4, Io5;
        public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
    }

    [DllImport("iphlpapi")]
    static extern uint GetExtendedTcpTable(IntPtr table, ref int size, bool sorted, int family, int kind, int reserved);
    [DllImport("kernel32")] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32", CharSet = CharSet.Unicode)]
    static extern bool QueryFullProcessImageName(IntPtr process, int flags, StringBuilder path, ref int size);
    [DllImport("kernel32")] static extern IntPtr GetStdHandle(int id);
    [DllImport("kernel32")] static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32")] static extern bool SetHandleInformation(IntPtr handle, uint mask, uint flags);
    [DllImport("kernel32")] static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32")] static extern uint ResumeThread(IntPtr thread);
    [DllImport("kernel32")] static extern uint WaitForSingleObject(IntPtr handle, uint time);
    [DllImport("kernel32")] static extern bool TerminateProcess(IntPtr process, uint code);
    [DllImport("kernel32")] static extern bool TerminateJobObject(IntPtr job, uint code);
    [DllImport("kernel32")] static extern void ExitProcess(uint code);
    [DllImport("kernel32", SetLastError = true)] static extern bool GetExitCodeProcess(IntPtr process, out uint code);
    [DllImport("kernel32", SetLastError = true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateJobObject(IntPtr security, string name);
    [DllImport("kernel32", SetLastError = true)]
    static extern bool SetInformationJobObject(IntPtr job, int kind, ref ExtendedLimits limits, uint size);
    [DllImport("kernel32", SetLastError = true)]
    static extern bool ReadFile(IntPtr file, byte[] buffer, uint size, out uint read, IntPtr overlapped);
    [DllImport("kernel32", SetLastError = true)]
    static extern bool DuplicateHandle(IntPtr from, IntPtr handle, IntPtr to, out IntPtr copy, uint access, bool inherit, uint options);
    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFile(string path, uint access, uint share, ref SecurityAttributes security, uint creation, uint flags, IntPtr template);
    [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CreateProcess(string program, StringBuilder line, IntPtr processSecurity, IntPtr threadSecurity,
        bool inherit, uint flags, IntPtr environment, string folder, ref StartupInfo start, out ProcessInformation child);
}
