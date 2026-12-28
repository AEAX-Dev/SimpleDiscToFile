//
//  DeviceChangeWatcher.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Runtime.InteropServices;

namespace SimpleDiscToFile.Controls
{
    /// <summary>ディスクの挿抜とドライブの接続の通知（WM_DEVICECHANGE）を、ウィンドウで受け取る</summary>
    public sealed partial class DeviceChangeWatcher
    {
        private delegate IntPtr SubclassProc(IntPtr window, uint message, IntPtr wParam, IntPtr lParam, UIntPtr id, UIntPtr data);

        // ウィンドウがある間、解放されないように持っておく
        private readonly SubclassProc _callback;

        public event Action MediaInserted;
        public event Action MediaRemoved;
        public event Action DrivesChanged;

        public DeviceChangeWatcher(IntPtr window)
        {
            _callback = OnMessage;
            SetWindowSubclass(window, _callback, UIntPtr.Zero, UIntPtr.Zero);
        }

        private IntPtr OnMessage(IntPtr window, uint message, IntPtr wParam, IntPtr lParam, UIntPtr id, UIntPtr data)
        {
            const uint WM_DEVICECHANGE = 0x0219;
            const int DBT_DEVICEARRIVAL = 0x8000;
            const int DBT_DEVICEREMOVECOMPLETE = 0x8004;
            const int DBT_DEVTYP_VOLUME = 2;
            const int DBTF_MEDIA = 1;

            int change = (int)(wParam.ToInt64() & 0xFFFF);
            // DEV_BROADCAST_VOLUME { size, devicetype, reserved, unitmask, flags }
            if (message == WM_DEVICECHANGE && (change is DBT_DEVICEARRIVAL or DBT_DEVICEREMOVECOMPLETE)
                && lParam != IntPtr.Zero && Marshal.ReadInt32(lParam, 4) == DBT_DEVTYP_VOLUME)
            {
                bool isMedia = (Marshal.ReadInt16(lParam, 16) & DBTF_MEDIA) != 0;
                if (!isMedia) DrivesChanged?.Invoke();
                else if (change == DBT_DEVICEARRIVAL) MediaInserted?.Invoke();
                else MediaRemoved?.Invoke();
            }
            return DefSubclassProc(window, message, wParam, lParam);
        }

        [DllImport("comctl32.dll")]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool SetWindowSubclass(IntPtr window, SubclassProc callback, UIntPtr id, UIntPtr data);

        [DllImport("comctl32.dll")]
        private static extern IntPtr DefSubclassProc(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);
    }
}
