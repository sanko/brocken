param(
    [Parameter(Mandatory = $true)][string]$Exe,
    [int]$TimeoutMs = 30000
)

$src = @'
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class CrashTrace {
    [DllImport("kernel32", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern bool CreateProcess(string app, string cmd, IntPtr pa, IntPtr ta, bool inherit,
        uint flags, IntPtr env, string cwd, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32", SetLastError=true)]
    static extern bool WaitForDebugEvent(out DEBUG_EVENT e, uint ms);
    [DllImport("kernel32", SetLastError=true)]
    static extern bool ContinueDebugEvent(uint pid, uint tid, uint status);
    [DllImport("kernel32", SetLastError=true)]
    static extern bool TerminateProcess(IntPtr h, uint code);
    [DllImport("kernel32", SetLastError=true)]
    static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32", SetLastError=true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
    [DllImport("kernel32", SetLastError=true)]
    static extern IntPtr OpenThread(uint access, bool inherit, uint tid);
    [DllImport("kernel32", SetLastError=true)]
    static extern bool GetThreadContext(IntPtr h, IntPtr ctx);
    [DllImport("kernel32", SetLastError=true)]
    static extern bool ReadProcessMemory(IntPtr h, IntPtr addr, byte[] buf, IntPtr size, out IntPtr read);
    [DllImport("psapi", SetLastError=true)]
    static extern bool EnumProcessModules(IntPtr h, [Out] IntPtr[] mods, uint cb, out uint needed);
    [DllImport("psapi", CharSet=CharSet.Unicode)]
    static extern uint GetModuleBaseName(IntPtr h, IntPtr mod, StringBuilder name, uint size);
    [DllImport("psapi", SetLastError=true)]
    static extern bool GetModuleInformation(IntPtr h, IntPtr mod, out MODULEINFO mi, uint cb);

    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
    public struct STARTUPINFO {
        public int cb; public string lpReserved; public string lpDesktop; public string lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2; public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct PROCESS_INFORMATION { public IntPtr hProcess, hThread; public int dwProcessId, dwThreadId; }
    [StructLayout(LayoutKind.Sequential)]
    public struct EXCEPTION_RECORD {
        public uint ExceptionCode, ExceptionFlags; public IntPtr ExceptionRecord, ExceptionAddress;
        public uint NumberParameters, pad;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst=15)] public IntPtr[] ExceptionInformation;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct EXCEPTION_DEBUG_INFO { public EXCEPTION_RECORD ExceptionRecord; public uint dwFirstChance; }
    [StructLayout(LayoutKind.Sequential)]
    public struct DEBUG_EVENT { public uint dwDebugEventCode, dwProcessId, dwThreadId; public EXCEPTION_DEBUG_INFO Exception; }
    [StructLayout(LayoutKind.Sequential)]
    public struct MODULEINFO { public IntPtr lpBaseOfDll; public uint SizeOfImage; public IntPtr EntryPoint; }

    const uint DEBUG_ONLY_THIS_PROCESS = 0x2;
    const uint DBG_CONTINUE = 0x00010002;
    const uint DBG_EXCEPTION_NOT_HANDLED = 0x80010001;

    static byte[] ReadMem(IntPtr h, ulong addr, int size) {
        byte[] buf = new byte[size];
        IntPtr read;
        if (!ReadProcessMemory(h, new IntPtr((long)addr), buf, new IntPtr(size), out read)) return null;
        return buf;
    }
    static ulong U64(byte[] b, int o) { return BitConverter.ToUInt64(b, o); }

    static void DumpContext(IntPtr hp, uint tid, ulong baseAddr, ulong modSize, bool arm64) {
        IntPtr ht = OpenThread(0x0008 | 0x0002 | 0x0040, false, tid); // GET_CONTEXT|SUSPEND_RESUME|QUERY_INFO
        if (ht == IntPtr.Zero) { Console.WriteLine("  (cannot open thread " + Marshal.GetLastWin32Error() + ")"); return; }
        int size = 0x500;
        IntPtr raw = Marshal.AllocHGlobal(size + 16);
        IntPtr aligned = new IntPtr(((long)raw + 15) & ~15L);
        byte[] ctx = new byte[size];
        try {
            for (int i = 0; i < size; i++) Marshal.WriteByte(aligned, i, 0);
            if (arm64) Marshal.WriteInt32(aligned, 0x00, 0x00400003);
            else       Marshal.WriteInt32(aligned, 0x30, 0x00100003);
            if (!GetThreadContext(ht, aligned)) {
                Console.WriteLine("  (GetThreadContext failed " + Marshal.GetLastWin32Error() + ")");
                return;
            }
            Marshal.Copy(aligned, ctx, 0, size);
        } finally { Marshal.FreeHGlobal(raw); CloseHandle(ht); }

        ulong sp, fp, pc, lr = 0;
        if (arm64) {
            ulong[] x = new ulong[29];
            for (int i = 0; i < 29; i++) x[i] = U64(ctx, 8 + i * 8);
            fp = U64(ctx, 240); lr = U64(ctx, 248); sp = U64(ctx, 256); pc = U64(ctx, 264);
            Console.WriteLine("  REGS arm64");
            for (int i = 0; i < 8; i++) Console.WriteLine(string.Format("    x{0}=0x{1:X}", i, x[i]));
            for (int i = 19; i < 29; i++) Console.WriteLine(string.Format("    x{0}=0x{1:X}", i, x[i]));
            Console.WriteLine(string.Format("    fp=0x{0:X} lr=0x{1:X} sp=0x{2:X} pc=0x{3:X}", fp, lr, sp, pc));
        } else {
            sp = U64(ctx, 0x98); fp = U64(ctx, 0xa0); pc = U64(ctx, 0xf8);
            Console.WriteLine("  REGS x64");
            string[] names = { "rax","rcx","rdx","rbx","rsp","rbp","rsi","rdi","r8","r9","r10","r11","r12","r13","r14","r15" };
            int[] offs = { 0x78,0x80,0x88,0x90,0x98,0xa0,0xa8,0xb0,0xb8,0xc0,0xc8,0xd0,0xd8,0xe0,0xe8,0xf0 };
            for (int i = 0; i < names.Length; i++) Console.WriteLine(string.Format("    {0}=0x{1:X}", names[i], U64(ctx, offs[i])));
            Console.WriteLine(string.Format("    rip=0x{0:X}", pc));
        }

        // Frame-chain walk. Generated frames keep a standard [prev_fp][return] pair at fp.
        Console.WriteLine("  STACK");
        int depth = 0;
        ulong cur = fp;
        ulong prev = 0;
        while (cur != 0 && depth < 24 && cur > prev) {
            byte[] b = ReadMem(hp, cur, 16);
            if (b == null) break;
            ulong next = U64(b, 0);
            ulong ra = U64(b, 8);
            ulong rva = (baseAddr != 0 && ra >= baseAddr && ra < baseAddr + modSize) ? ra - baseAddr : 0;
            Console.WriteLine(string.Format("    #{0} fp=0x{1:X} ra=0x{2:X} rva=0x{3:X}", depth, cur, ra, rva));
            prev = cur; cur = next; depth++;
        }
    }

    public static int Run(string exe, int timeoutMs) {
        STARTUPINFO si = new STARTUPINFO();
        si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
        PROCESS_INFORMATION pi;
        string cmd = "\"" + exe + "\"";
        if (!CreateProcess(null, cmd, IntPtr.Zero, IntPtr.Zero, true, DEBUG_ONLY_THIS_PROCESS,
                IntPtr.Zero, System.IO.Path.GetDirectoryName(exe), ref si, out pi)) {
            Console.WriteLine("CreateProcess failed: " + Marshal.GetLastWin32Error());
            return 2;
        }

        bool arm64 = false;
        {
            // Brocken images are linked at 0x140000000; the PE header is mapped before any code runs.
            byte[] pe = ReadMem(pi.hProcess, 0x140000000UL, 0x200);
            if (pe != null) {
                int lfanew = BitConverter.ToInt32(pe, 0x3C);
                int machine = BitConverter.ToUInt16(pe, lfanew + 4);
                arm64 = (machine == 0xAA64);
                Console.WriteLine(string.Format("MODULE machine=0x{0:X4}", machine));
            }
        }

        int reported = 0;
        int rv = 0;
        while (true) {
            DEBUG_EVENT ev;
            if (!WaitForDebugEvent(out ev, (uint)timeoutMs)) {
                Console.WriteLine("WaitForDebugEvent timeout/failure: " + Marshal.GetLastWin32Error());
                TerminateProcess(pi.hProcess, 0);
                rv = 3;
                break;
            }
            if (ev.dwDebugEventCode == 1) {
                EXCEPTION_RECORD er = ev.Exception.ExceptionRecord;
                bool firstChance = ev.Exception.dwFirstChance != 0;
                if (er.ExceptionCode == 0x80000003 || er.ExceptionCode == 0x4000001F ||
                    er.ExceptionCode == 0x04242420 || er.ExceptionCode == 0xE0434352) {
                    ContinueDebugEvent(ev.dwProcessId, ev.dwThreadId, DBG_CONTINUE);
                    continue;
                }

                // A managed runtime or language runtime may raise and catch its own exceptions (Brocken's x64 SEH
                // throw uses RaiseException). Only an exception that reaches second chance is genuinely unhandled;
                // log the first-chance passes but keep going.
                if (firstChance) {
                    Console.WriteLine(string.Format("FIRSTCHANCE code=0x{0:X8} addr=0x{1:X}",
                        er.ExceptionCode, (ulong)er.ExceptionAddress.ToInt64()));
                    ContinueDebugEvent(ev.dwProcessId, ev.dwThreadId, DBG_EXCEPTION_NOT_HANDLED);
                    continue;
                }
                ulong addr = (ulong)er.ExceptionAddress.ToInt64();
                ulong info0 = 0, info1 = 0;
                if (er.ExceptionInformation != null && er.ExceptionInformation.Length > 0) info0 = (ulong)er.ExceptionInformation[0].ToInt64();
                if (er.ExceptionInformation != null && er.ExceptionInformation.Length > 1) info1 = (ulong)er.ExceptionInformation[1].ToInt64();
                ulong baseAddr = 0, modSize = 0;
                string modName = "?";
                IntPtr hp = OpenProcess(0x0410, false, (uint)ev.dwProcessId);
                if (hp != IntPtr.Zero) {
                    IntPtr[] mods = new IntPtr[1024];
                    uint needed = 0;
                    if (EnumProcessModules(hp, mods, (uint)(mods.Length * IntPtr.Size), out needed)) {
                        int count = (int)(needed / (uint)IntPtr.Size);
                        for (int i = 0; i < count && i < mods.Length; i++) {
                            MODULEINFO mi;
                            if (!GetModuleInformation(hp, mods[i], out mi, (uint)Marshal.SizeOf(typeof(MODULEINFO)))) continue;
                            ulong b = (ulong)mi.lpBaseOfDll.ToInt64();
                            ulong sz = (ulong)mi.SizeOfImage;
                            if (i == 0) { baseAddr = b; modSize = sz; }
                            if (addr >= b && addr < b + sz) {
                                baseAddr = b; modSize = sz;
                                StringBuilder sb = new StringBuilder(260);
                                GetModuleBaseName(hp, mods[i], sb, 260);
                                modName = sb.ToString();
                                break;
                            }
                        }
                    }
                }
                Console.WriteLine(string.Format(
                    "EXC code=0x{0:X8} first={1} addr=0x{2:X} base=0x{3:X} rva=0x{4:X} size=0x{5:X} access=0x{6:X} target=0x{7:X} module={8}",
                    er.ExceptionCode, ev.Exception.dwFirstChance, addr, baseAddr,
                    (baseAddr != 0 && addr >= baseAddr) ? addr - baseAddr : 0, modSize, info0, info1, modName));
                if (hp != IntPtr.Zero) {
                    DumpContext(hp, ev.dwThreadId, baseAddr, modSize, arm64);
                    CloseHandle(hp);
                }
                reported = 1;
                TerminateProcess(pi.hProcess, 1);
            }
            ContinueDebugEvent(ev.dwProcessId, ev.dwThreadId, DBG_EXCEPTION_NOT_HANDLED);
            if (ev.dwDebugEventCode == 5) { // EXIT_PROCESS_DEBUG_EVENT
                Console.WriteLine("EXIT");
                rv = reported;
                break;
            }
        }
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
        return rv;
    }
}
'@

Add-Type -TypeDefinition $src -Language CSharp | Out-Null
$code = [CrashTrace]::Run((Resolve-Path $Exe).Path, $TimeoutMs)
exit $code
