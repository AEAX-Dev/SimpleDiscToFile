//
//  ScsiDevice.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace SimpleDiscToFile.Drive
{
    /// <summary>1回の SCSI コマンドの結果</summary>
    public sealed class ScsiResult
    {
        /// <summary>コマンドを送れなかったときの Win32 エラー（送れたときは 0）</summary>
        public int Win32Error;
        public byte ScsiStatus;
        public byte SenseKey;
        public byte Asc;
        public byte Ascq;
        public int Transferred;
        /// <summary>受信したデータ（成功したときだけ。長さは Transferred）</summary>
        public byte[] Data = Array.Empty<byte>();

        public bool Succeeded => Win32Error == 0 && ScsiStatus == 0;

        /// <summary>回転し始めた直後やディスク交換直後の、少し待てば直る状態か</summary>
        public bool IsTransient =>
            Win32Error == 0 && ScsiStatus == 0x02 && (SenseKey == 0x06 || (SenseKey == 0x02 && Asc == 0x04));
    }

    /// <summary>
    /// 光学ドライブのハンドル。SPTI (IOCTL_SCSI_PASS_THROUGH_DIRECT) で SCSI コマンドを直接送る。
    /// macOS 版の SCSITaskDeviceInterface にあたる。スレッド安全ではないので、呼び出し側（CDReaderBridge）でロックすること。
    /// </summary>
    public sealed class ScsiDevice : IDisposable
    {
        /// <summary>
        /// 1回の転送の上限。USB 変換アダプタには 64KB を超えると失敗するものがあるため、
        /// ドライバがもっと大きい値を返しても 64KB までにする
        /// </summary>
        private const int MaxTransferLimit = 64 * 1024;

        private readonly SafeFileHandle _handle;
        private IntPtr _buffer;

        public int MaxTransferLength { get; }

        private ScsiDevice(SafeFileHandle handle)
        {
            _handle = handle;
            // ドライバが求めるアラインメントを必ず満たすよう、ページ境界に確保する
            _buffer = Native.VirtualAlloc(IntPtr.Zero, (UIntPtr)MaxTransferLimit, Native.MEM_COMMIT | Native.MEM_RESERVE, Native.PAGE_READWRITE);
            if (_buffer == IntPtr.Zero)
            {
                handle.Dispose();
                throw new OutOfMemoryException();
            }
            MaxTransferLength = QueryMaxTransferLength(handle);
        }

        /// <param name="driveName">"E:" の形のドライブ名</param>
        /// <param name="error">失敗したときの Win32 エラー</param>
        /// <returns>開けなければ null</returns>
        public static ScsiDevice Open(string driveName, out int error)
        {
            var handle = OpenHandle(driveName, Native.GENERIC_READ | Native.GENERIC_WRITE, out error);
            return handle == null ? null : new ScsiDevice(handle);
        }

        /// <summary>
        /// ファイルシステムを通さずにドライブを開く。排他アクセスは、この開き方のハンドルでないと取れない。
        /// 「\\.\E:」で開くと、ディスクをマウントしているファイルシステムのハンドルになり、
        /// CD-ROM ドライバからは誰が開いたのかわからず ERROR_INVALID_HANDLE になる（音楽 CD もマウントされる）
        /// </summary>
        public static ScsiDevice OpenDirect(string driveName, out int error)
        {
            uint? number;
            using (var volume = OpenHandle(driveName, Native.FILE_READ_ATTRIBUTES, out error))
            {
                if (volume == null) return null;
                number = QueryDeviceNumber(volume);
            }
            foreach (string path in FindCDRomPaths())
            {
                using (var candidate = OpenPath(path, Native.FILE_READ_ATTRIBUTES, out _))
                {
                    if (candidate == null || number == null || QueryDeviceNumber(candidate) != number) continue;
                }
                var handle = OpenPath(path, Native.GENERIC_READ | Native.GENERIC_WRITE, out error);
                return handle == null ? null : new ScsiDevice(handle);
            }
            error = Native.ERROR_FILE_NOT_FOUND;
            return null;
        }

        /// <summary>接続されている光学ドライブの、デバイスインターフェイスのパス</summary>
        private static string[] FindCDRomPaths()
        {
            var type = Native.GUID_DEVINTERFACE_CDROM;
            if (Native.CM_Get_Device_Interface_List_Size(out int length, ref type, null, 0) != 0) return Array.Empty<string>();
            var buffer = new char[length];
            if (Native.CM_Get_Device_Interface_List(ref type, null, buffer, length, 0) != 0) return Array.Empty<string>();
            return new string(buffer).Split(new[] { '\0' }, StringSplitOptions.RemoveEmptyEntries);
        }

        /// <summary>同じドライブかを見分けるための番号</summary>
        private static uint? QueryDeviceNumber(SafeFileHandle handle)
        {
            var output = new byte[12];
            return Control(handle, Native.IOCTL_STORAGE_GET_DEVICE_NUMBER, null, output, out _) == 0 ? BitConverter.ToUInt32(output, 4) : null;
        }

        private static SafeFileHandle OpenHandle(string driveName, uint access, out int error) => OpenPath(@"\\.\" + driveName, access, out error);

        private static SafeFileHandle OpenPath(string path, uint access, out int error)
        {
            var handle = Native.CreateFile(path, access, Native.FILE_SHARE_READ | Native.FILE_SHARE_WRITE,
                IntPtr.Zero, Native.OPEN_EXISTING, 0, IntPtr.Zero);
            error = handle.IsInvalid ? Marshal.GetLastWin32Error() : 0;
            if (!handle.IsInvalid) return handle;
            handle.Dispose();
            return null;
        }

        public void Dispose()
        {
            _handle.Dispose();
            if (_buffer != IntPtr.Zero)
            {
                Native.VirtualFree(_buffer, UIntPtr.Zero, Native.MEM_RELEASE);
                _buffer = IntPtr.Zero;
            }
        }

        // MARK: - SCSI コマンド

        /// <summary>コマンドを1つ送る。receiveLength が 0 ならデータ転送なし</summary>
        public ScsiResult Execute(byte[] cdb, int receiveLength, int timeoutSeconds)
        {
            if (receiveLength > MaxTransferLimit) throw new ArgumentOutOfRangeException(nameof(receiveLength));
            var result = new ScsiResult();
            Native.RtlZeroMemory(_buffer, (UIntPtr)MaxTransferLimit);

            var request = new Native.SptdWithSense
            {
                Sptd = new Native.ScsiPassThroughDirect
                {
                    Length = (ushort)Marshal.SizeOf<Native.ScsiPassThroughDirect>(),
                    CdbLength = (byte)cdb.Length,
                    SenseInfoLength = Native.SenseLength,
                    DataIn = receiveLength > 0 ? Native.SCSI_IOCTL_DATA_IN : Native.SCSI_IOCTL_DATA_UNSPECIFIED,
                    DataTransferLength = (uint)receiveLength,
                    TimeOutValue = (uint)timeoutSeconds,
                    DataBuffer = receiveLength > 0 ? _buffer : IntPtr.Zero,
                    SenseInfoOffset = (uint)Marshal.OffsetOf<Native.SptdWithSense>(nameof(Native.SptdWithSense.Sense)),
                    Cdb = new byte[16]
                },
                Sense = new byte[Native.SenseLength]
            };
            Array.Copy(cdb, request.Sptd.Cdb, cdb.Length);

            int size = Marshal.SizeOf<Native.SptdWithSense>();
            var memory = Marshal.AllocHGlobal(size);
            try
            {
                Marshal.StructureToPtr(request, memory, false);
                if (!Native.DeviceIoControl(_handle, Native.IOCTL_SCSI_PASS_THROUGH_DIRECT, memory, size, memory, size, out _, IntPtr.Zero))
                {
                    result.Win32Error = Marshal.GetLastWin32Error();
                    return result;
                }
                request = Marshal.PtrToStructure<Native.SptdWithSense>(memory);
            }
            finally
            {
                Marshal.FreeHGlobal(memory);
            }

            result.ScsiStatus = request.Sptd.ScsiStatus;
            result.Transferred = (int)Math.Min(request.Sptd.DataTransferLength, (uint)receiveLength);
            if (result.ScsiStatus != 0)
            {
                ReadSense(request.Sense, result);
            }
            else if (result.Transferred > 0)
            {
                result.Data = new byte[result.Transferred];
                Marshal.Copy(_buffer, result.Data, 0, result.Transferred);
            }
            return result;
        }

        private static void ReadSense(byte[] sense, ScsiResult result)
        {
            int code = sense[0] & 0x7F;
            if (code == 0x72 || code == 0x73) // descriptor 形式
            {
                result.SenseKey = (byte)(sense[1] & 0x0F);
                result.Asc = sense[2];
                result.Ascq = sense[3];
            }
            else
            {
                result.SenseKey = (byte)(sense[2] & 0x0F);
                result.Asc = sense[12];
                result.Ascq = sense[13];
            }
        }

        // MARK: - 排他アクセス

        /// <summary>ボリュームをロックする（他のアプリがファイルを開いていると失敗する）</summary>
        public int LockVolume() => Control(Native.FSCTL_LOCK_VOLUME, null, null, out _);

        /// <summary>ボリュームをマウント解除する（ロックできていなくても強制的に行う）</summary>
        public int DismountVolume() => Control(Native.FSCTL_DISMOUNT_VOLUME, null, null, out _);

        /// <summary>他のアプリや Windows からのアクセスを止め、このハンドルだけがドライブを使えるようにする</summary>
        /// <returns>Win32 エラー（成功は 0）</returns>
        public int LockExclusive()
        {
            // CDROM_EXCLUSIVE_LOCK { RequestType, Flags, CallerName[64] }
            var input = new byte[8 + 64];
            BitConverter.GetBytes(Native.ExclusiveAccessLockDevice).CopyTo(input, 0);
            BitConverter.GetBytes(Native.CDROM_LOCK_IGNORE_VOLUME).CopyTo(input, 4);
            Encoding.ASCII.GetBytes("SimpleDiscToFile").CopyTo(input, 8);
            return Control(Native.IOCTL_CDROM_EXCLUSIVE_ACCESS, input, null, out _);
        }

        public int UnlockExclusive()
        {
            var input = new byte[8];
            BitConverter.GetBytes(Native.ExclusiveAccessUnlockDevice).CopyTo(input, 0);
            return Control(Native.IOCTL_CDROM_EXCLUSIVE_ACCESS, input, null, out _);
        }

        /// <summary>排他アクセス中のアプリの名前（誰も使っていないか、わからなければ null）</summary>
        public string QueryExclusiveOwner()
        {
            var output = new byte[1 + 64];
            if (Control(Native.IOCTL_CDROM_EXCLUSIVE_ACCESS, new byte[8], output, out _) != 0 || output[0] == 0) return null;
            return Encoding.ASCII.GetString(output, 1, 64).TrimEnd('\0');
        }

        /// <summary>今もドライブにつながっているか（ドライブは動かさない）。接続し直されたハンドルでは false になる</summary>
        public bool IsConnected() => Control(Native.IOCTL_STORAGE_GET_DEVICE_NUMBER, null, new byte[12], out _) == 0;

        public int EjectMedia()
        {
            Control(Native.IOCTL_STORAGE_MEDIA_REMOVAL, new byte[] { 0 }, null, out _);
            return Control(Native.IOCTL_STORAGE_EJECT_MEDIA, null, null, out _);
        }

        private int Control(uint code, byte[] input, byte[] output, out int returned) => Control(_handle, code, input, output, out returned);

        private static int Control(SafeFileHandle handle, uint code, byte[] input, byte[] output, out int returned)
        {
            return Native.DeviceIoControl(handle, code, input, input?.Length ?? 0, output, output?.Length ?? 0, out returned, IntPtr.Zero)
                ? 0
                : Marshal.GetLastWin32Error();
        }

        // MARK: - 問い合わせ（ドライブを動かさず、読み書きの権限も要らない）

        /// <summary>ディスクが入っているか。別のアプリが排他アクセス中なら false になる</summary>
        public static bool HasDisc(string driveName)
        {
            using (var handle = OpenHandle(driveName, Native.FILE_READ_ATTRIBUTES, out _))
            {
                return handle != null && Control(handle, Native.IOCTL_STORAGE_CHECK_VERIFY2, null, null, out _) == 0;
            }
        }

        /// <summary>メーカー名と製品名（取得できなければ空文字）</summary>
        public static (string Vendor, string Product) QueryNames(string driveName)
        {
            using (var handle = OpenHandle(driveName, Native.FILE_READ_ATTRIBUTES, out _))
            {
                var descriptor = new byte[1024];
                if (handle == null || Control(handle, Native.IOCTL_STORAGE_QUERY_PROPERTY, PropertyQuery(0), descriptor, out int length) != 0 || length < 24)
                    return ("", "");
                return (ReadString(descriptor, 12), ReadString(descriptor, 16));
            }
        }

        private static string ReadString(byte[] descriptor, int offsetField)
        {
            int start = BitConverter.ToInt32(descriptor, offsetField);
            if (start <= 0 || start >= descriptor.Length) return "";
            int end = Array.IndexOf(descriptor, (byte)0, start);
            return Encoding.ASCII.GetString(descriptor, start, (end < 0 ? descriptor.Length : end) - start).Trim();
        }

        private static int QueryMaxTransferLength(SafeFileHandle handle)
        {
            const int page = 4096;
            var descriptor = new byte[64];
            if (Control(handle, Native.IOCTL_STORAGE_QUERY_PROPERTY, PropertyQuery(1), descriptor, out int length) != 0 || length < 16)
                return MaxTransferLimit;
            long bytes = BitConverter.ToUInt32(descriptor, 8);
            long pages = BitConverter.ToUInt32(descriptor, 12);
            if (pages > 1) bytes = Math.Min(bytes, (pages - 1) * page);
            return bytes < page ? page : (int)Math.Min(bytes, MaxTransferLimit);
        }

        /// <param name="propertyId">0: ドライブ、1: ドライブをつないでいるアダプタ</param>
        private static byte[] PropertyQuery(int propertyId)
        {
            var query = new byte[12];
            BitConverter.GetBytes(propertyId).CopyTo(query, 0);
            return query;
        }

        public static string ErrorText(int win32Error) => $"{new Win32Exception(win32Error).Message} (Win32: {win32Error})";

        private static class Native
        {
            public const uint GENERIC_READ = 0x80000000;
            public const uint GENERIC_WRITE = 0x40000000;
            public const uint FILE_READ_ATTRIBUTES = 0x80;
            public const uint FILE_SHARE_READ = 1;
            public const uint FILE_SHARE_WRITE = 2;
            public const uint OPEN_EXISTING = 3;

            public const uint MEM_COMMIT = 0x1000;
            public const uint MEM_RESERVE = 0x2000;
            public const uint MEM_RELEASE = 0x8000;
            public const uint PAGE_READWRITE = 4;

            public const uint IOCTL_SCSI_PASS_THROUGH_DIRECT = 0x0004D014;
            public const uint IOCTL_CDROM_EXCLUSIVE_ACCESS = 0x0002C05C;
            public const uint IOCTL_STORAGE_CHECK_VERIFY2 = 0x002D0800;
            public const uint IOCTL_STORAGE_QUERY_PROPERTY = 0x002D1400;
            public const uint IOCTL_STORAGE_GET_DEVICE_NUMBER = 0x002D1080;
            public const uint IOCTL_STORAGE_MEDIA_REMOVAL = 0x002D4804;
            public const uint IOCTL_STORAGE_EJECT_MEDIA = 0x002D4808;
            public const uint FSCTL_LOCK_VOLUME = 0x00090018;
            public const uint FSCTL_DISMOUNT_VOLUME = 0x00090020;

            public const int ExclusiveAccessLockDevice = 1;
            public const int ExclusiveAccessUnlockDevice = 2;
            public const int CDROM_LOCK_IGNORE_VOLUME = 1;

            public const byte SCSI_IOCTL_DATA_IN = 1;
            public const byte SCSI_IOCTL_DATA_UNSPECIFIED = 2;
            public const int SenseLength = 32;
            public const int ERROR_FILE_NOT_FOUND = 2;
            public static readonly Guid GUID_DEVINTERFACE_CDROM = new("53f56308-b6bf-11d0-94f2-00a0c91efb8b");

            [StructLayout(LayoutKind.Sequential)]
            public struct ScsiPassThroughDirect
            {
                public ushort Length;
                public byte ScsiStatus;
                public byte PathId;
                public byte TargetId;
                public byte Lun;
                public byte CdbLength;
                public byte SenseInfoLength;
                public byte DataIn;
                public uint DataTransferLength;
                public uint TimeOutValue;
                public IntPtr DataBuffer;
                public uint SenseInfoOffset;
                [MarshalAs(UnmanagedType.ByValArray, SizeConst = 16)] public byte[] Cdb;
            }

            [StructLayout(LayoutKind.Sequential)]
            public struct SptdWithSense
            {
                public ScsiPassThroughDirect Sptd;
                public uint Filler;
                [MarshalAs(UnmanagedType.ByValArray, SizeConst = SenseLength)] public byte[] Sense;
            }

            [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
            public static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);

            [DllImport("kernel32.dll", SetLastError = true)]
            [return: MarshalAs(UnmanagedType.Bool)]
            public static extern bool DeviceIoControl(SafeFileHandle device, uint code, IntPtr input, int inputSize, IntPtr output, int outputSize, out int returned, IntPtr overlapped);

            [DllImport("kernel32.dll", SetLastError = true)]
            [return: MarshalAs(UnmanagedType.Bool)]
            public static extern bool DeviceIoControl(SafeFileHandle device, uint code, [In] byte[] input, int inputSize, [Out] byte[] output, int outputSize, out int returned, IntPtr overlapped);

            [DllImport("kernel32.dll", SetLastError = true)]
            public static extern IntPtr VirtualAlloc(IntPtr address, UIntPtr size, uint type, uint protect);

            [DllImport("kernel32.dll", SetLastError = true)]
            [return: MarshalAs(UnmanagedType.Bool)]
            public static extern bool VirtualFree(IntPtr address, UIntPtr size, uint type);

            [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode, EntryPoint = "CM_Get_Device_Interface_List_SizeW")]
            public static extern int CM_Get_Device_Interface_List_Size(out int length, ref Guid type, string deviceId, int flags);

            [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode, EntryPoint = "CM_Get_Device_Interface_ListW")]
            public static extern int CM_Get_Device_Interface_List(ref Guid type, string deviceId, [Out] char[] buffer, int length, int flags);

            [DllImport("kernel32.dll")]
            public static extern void RtlZeroMemory(IntPtr destination, UIntPtr length);
        }
    }
}
