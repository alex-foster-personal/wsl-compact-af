// vhd_compact.cs: interruptible VHDX compaction through virtdisk.dll.
//
// Why virtdisk.dll and not `diskpart compact vdisk`: CompactVirtualDisk can run asynchronously, so CancelIoEx can
// stop it part way. vhd_selftest.ps1 checks on a scratch disk that a stopped run changes no data.
// The API reports no usable percentage for compaction, so progress is shown as elapsed time and file size.
//
// Must stay C# 5: Windows PowerShell 5.1 compiles it with Add-Type.
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public static class WslVhd
{
    [StructLayout(LayoutKind.Sequential)] struct StorageType { public uint DeviceId; public Guid Vendor; }
    [StructLayout(LayoutKind.Sequential)] struct Progress { public uint Status; public ulong Current; public ulong Completion; }
    [StructLayout(LayoutKind.Sequential)] struct CompactParams { public uint Version; public uint Reserved; }
    [StructLayout(LayoutKind.Sequential)] struct CreateParams { public uint Version; public uint Padding; public Guid Id; public ulong MaximumSize; public uint BlockSize; public uint SectorSize; public IntPtr Parent; public IntPtr Source; }

    [DllImport("virtdisk.dll", CharSet = CharSet.Unicode)] static extern uint OpenVirtualDisk(ref StorageType t, string path, uint access, uint flags, IntPtr p, out SafeFileHandle h);
    [DllImport("virtdisk.dll", CharSet = CharSet.Unicode)] static extern uint CreateVirtualDisk(ref StorageType t, string path, uint access, IntPtr sd, uint flags, uint prov, ref CreateParams p, IntPtr o, out SafeFileHandle h);
    [DllImport("virtdisk.dll")] static extern uint CompactVirtualDisk(SafeFileHandle h, uint flags, ref CompactParams p, IntPtr overlapped);
    [DllImport("virtdisk.dll")] static extern uint GetVirtualDiskOperationProgress(SafeFileHandle h, IntPtr overlapped, out Progress p);
    [DllImport("virtdisk.dll")] static extern uint AttachVirtualDisk(SafeFileHandle h, IntPtr sd, uint flags, uint prov, IntPtr p, IntPtr o);
    [DllImport("virtdisk.dll")] static extern uint DetachVirtualDisk(SafeFileHandle h, uint flags, uint prov);
    [DllImport("virtdisk.dll", CharSet = CharSet.Unicode)] static extern uint GetVirtualDiskPhysicalPath(SafeFileHandle h, ref int bytes, char[] path);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool CancelIoEx(SafeFileHandle h, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern SafeFileHandle CreateFile(string n, uint a, uint s, IntPtr sec, uint c, uint f, IntPtr t);

    const uint PENDING = 997;               // ERROR_IO_PENDING
    const uint METAOPS = 0x00200000;        // VIRTUAL_DISK_ACCESS_METAOPS
    const uint ALL_ACCESS = 0x003f0000;     // VIRTUAL_DISK_ACCESS_ALL
    static volatile bool interrupted;       // set by Ctrl+C while a compaction runs

    static StorageType Vhdx()
    {
        return new StorageType { DeviceId = 3, Vendor = new Guid("EC984AEC-A0F9-47e9-901F-71415A66345B") };
    }

    public static string ErrorText(uint rc) { return new Win32Exception(unchecked((int)rc)).Message; }

    static Win32Exception Fail(uint rc, string what)
    {
        return new Win32Exception(unchecked((int)rc), what + " (" + rc + "): " + ErrorText(rc));
    }

    static SafeFileHandle Open(string path, uint access)
    {
        var t = Vhdx();
        SafeFileHandle h;
        uint rc = OpenVirtualDisk(ref t, path, access, 0, IntPtr.Zero, out h);
        if (rc != 0) throw Fail(rc, "open " + path);
        return h;
    }

    // Can this file be compacted now? Opens it for metadata work and closes it. 0 = yes, 32 = something holds it.
    public static uint Probe(string path)
    {
        var t = Vhdx();
        SafeFileHandle h;
        uint rc = OpenVirtualDisk(ref t, path, METAOPS, 0, IntPtr.Zero, out h);
        if (rc == 0) h.Dispose();
        return rc;
    }

    // flags: 1 = NO_ZERO_SCAN (the quick stage), 0 = also scan for blocks of zeros (the full stage).
    // Stops when stopFile appears, on Ctrl+C, or once deadlineS seconds have passed.
    // Returns JSON: outcome (done, stopped or deadline), seconds, before_bytes, after_bytes.
    public static string Compact(string path, uint flags, string stopFile, int deadlineS)
    {
        var clock = Stopwatch.StartNew();
        long before = new FileInfo(path).Length;
        string outcome = "done";
        using (var h = Open(path, METAOPS))
        using (var ev = new ManualResetEvent(false))
        {
            IntPtr o = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(NativeOverlapped)));
            bool pending = false;
            ConsoleCancelEventHandler onCancel = delegate(object sender, ConsoleCancelEventArgs e) { e.Cancel = true; interrupted = true; };
            interrupted = false;
            Console.CancelKeyPress += onCancel;
            try
            {
                var ov = new NativeOverlapped { EventHandle = ev.SafeWaitHandle.DangerousGetHandle() };
                Marshal.StructureToPtr(ov, o, false);
                var p = new CompactParams { Version = 1 };
                uint rc = CompactVirtualDisk(h, flags, ref p, o);
                if (rc != 0 && rc != PENDING) throw Fail(rc, "compact");
                pending = true;
                bool cancelled = false;
                double nextReport = 10;
                while (true)
                {
                    Progress pr;
                    uint g = GetVirtualDiskOperationProgress(h, o, out pr);
                    if (g != 0) throw Fail(g, "progress");
                    if (pr.Status != PENDING)
                    {
                        pending = false;
                        if (pr.Status == 0) outcome = interrupted ? "stopped" : "done";   // finished first; a late Ctrl+C must still skip later stages
                        else if (!(cancelled && (pr.Status == 995 || pr.Status == 1223))) throw Fail(pr.Status, "compact ended");
                        break;
                    }
                    if (!cancelled)
                    {
                        if (interrupted || (!string.IsNullOrEmpty(stopFile) && File.Exists(stopFile))) outcome = "stopped";
                        else if (clock.Elapsed.TotalSeconds > deadlineS) outcome = "deadline";
                        if (outcome != "done")
                        {
                            cancelled = true;
                            if (!CancelIoEx(h, o))
                            {
                                int err = Marshal.GetLastWin32Error();
                                if (err != 1168) throw new Win32Exception(err, "cancel (" + err + ")");   // 1168: already finished
                            }
                        }
                    }
                    if (clock.Elapsed.TotalSeconds >= nextReport)
                    {
                        nextReport += 10;
                        Console.WriteLine("  still working: " + (int)clock.Elapsed.TotalSeconds + " s, file " + (new FileInfo(path).Length >> 20) + " MiB");
                    }
                    Thread.Sleep(cancelled ? 50 : 200);
                }
            }
            finally
            {
                bool safeToFree = true;
                if (pending) { CancelIoEx(h, o); safeToFree = ev.WaitOne(60000); }   // Windows still writes to o until the I/O ends
                Console.CancelKeyPress -= onCancel;
                if (safeToFree) Marshal.FreeHGlobal(o);
            }
        }
        long after = new FileInfo(path).Length;
        return "{\"outcome\":\"" + outcome + "\",\"seconds\":" + (int)clock.Elapsed.TotalSeconds
             + ",\"before_bytes\":" + before + ",\"after_bytes\":" + after + "}";
    }

    // ----- Used by vhd_selftest.ps1 on a scratch VHDX only. Never call these on a real disk: Fill overwrites it. -----
    // The raw device is the one Windows reports for the attached handle, never a disk number chosen here.
    static T OnRaw<T>(string path, Func<FileStream, T> f)
    {
        using (var h = Open(path, ALL_ACCESS))
        {
            uint rc = AttachVirtualDisk(h, IntPtr.Zero, 0x2, 0, IntPtr.Zero, IntPtr.Zero);   // NO_DRIVE_LETTER
            if (rc != 0) throw Fail(rc, "attach");
            try
            {
                var buf = new char[512]; int n = 1024;
                rc = GetVirtualDiskPhysicalPath(h, ref n, buf);
                if (rc != 0) throw Fail(rc, "physical path");
                string dev = new string(buf).Split('\0')[0];
                using (var d = CreateFile(dev, 0xC0000000, 3, IntPtr.Zero, 3, 0x80, IntPtr.Zero))
                {
                    if (d.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error(), "open " + dev);
                    using (var s = new FileStream(d, FileAccess.ReadWrite, 1 << 20)) { T r = f(s); s.Flush(); return r; }
                }
            }
            finally { DetachVirtualDisk(h, 0, 0); }
        }
    }

    public static void Create(string path, int mib)   // dynamic VHDX with 1 MiB blocks
    {
        var t = Vhdx();
        var p = new CreateParams { Version = 1, Id = Guid.NewGuid(), MaximumSize = (ulong)mib << 20, BlockSize = 1 << 20, SectorSize = 512 };
        SafeFileHandle h;
        uint rc = CreateVirtualDisk(ref t, path, ALL_ACCESS, IntPtr.Zero, 0, 0, ref p, IntPtr.Zero, out h);
        if (rc != 0) throw Fail(rc, "create");
        h.Dispose();
    }

    static byte[] Pattern(int i) { var b = new byte[1 << 20]; new Random(i).NextBytes(b); return b; }

    // Write random data to MiB 8..mib-1, then zero every MiB not divisible by 3, so about two thirds can be freed.
    public static void Fill(string path, int mib)
    {
        OnRaw<int>(path, s => {
            for (int i = 8; i < mib; i++) { s.Position = (long)i << 20; s.Write(Pattern(i), 0, 1 << 20); }
            s.Flush();
            var z = new byte[1 << 20];
            for (int i = 8; i < mib; i++) if (i % 3 != 0) { s.Position = (long)i << 20; s.Write(z, 0, z.Length); }
            return 0;
        });
    }

    public static int Verify(string path, int mib)   // number of MiB that differ from what Fill left
    {
        return OnRaw<int>(path, s => {
            int bad = 0; var b = new byte[1 << 20];
            for (int i = 8; i < mib; i++)
            {
                s.Position = (long)i << 20; int got = 0;
                while (got < b.Length) { int k = s.Read(b, got, b.Length - got); if (k <= 0) break; got += k; }
                if (got < b.Length) { bad++; continue; }
                var want = i % 3 != 0 ? new byte[1 << 20] : Pattern(i);
                for (int j = 0; j < b.Length; j++) if (b[j] != want[j]) { bad++; break; }
            }
            return bad;
        });
    }
}
