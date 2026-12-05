using System.Runtime.InteropServices;
using System.Text;

namespace DOUY.Pc;

internal static class PcSessionStore
{
    private const string Target = "DOUY.Pc/Session";
    private const uint Generic = 1;
    private const uint LocalMachine = 2;

    public static string? Read()
    {
        if (!CredRead(Target, Generic, 0, out var pointer))
            return null;
        try
        {
            var credential = Marshal.PtrToStructure<Credential>(pointer);
            return Marshal.PtrToStringUni(credential.Blob, checked((int)credential.BlobSize / 2));
        }
        finally
        {
            CredFree(pointer);
        }
    }

    public static bool Write(string session)
    {
        var blob = Marshal.StringToCoTaskMemUni(session);
        try
        {
            var credential = new Credential
            {
                Type = Generic,
                TargetName = Target,
                BlobSize = (uint)Encoding.Unicode.GetByteCount(session),
                Blob = blob,
                Persist = LocalMachine,
                UserName = "DOUY",
            };
            return CredWrite(ref credential, 0);
        }
        finally
        {
            Marshal.ZeroFreeCoTaskMemUnicode(blob);
        }
    }

    public static void Clear() => CredDelete(Target, Generic, 0);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct Credential
    {
        public uint Flags;
        public uint Type;
        public string TargetName;
        public IntPtr Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public uint BlobSize;
        public IntPtr Blob;
        public uint Persist;
        public uint AttributeCount;
        public IntPtr Attributes;
        public IntPtr TargetAlias;
        public string UserName;
    }

    [DllImport("advapi32.dll", EntryPoint = "CredReadW", CharSet = CharSet.Unicode)]
    private static extern bool CredRead(string target, uint type, uint flags, out IntPtr credential);

    [DllImport("advapi32.dll", EntryPoint = "CredWriteW", CharSet = CharSet.Unicode)]
    private static extern bool CredWrite(ref Credential credential, uint flags);

    [DllImport("advapi32.dll", EntryPoint = "CredDeleteW", CharSet = CharSet.Unicode)]
    private static extern bool CredDelete(string target, uint type, uint flags);

    [DllImport("advapi32.dll")]
    private static extern void CredFree(IntPtr credential);
}
