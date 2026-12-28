//
//  CDReaderBridge.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using SimpleDiscToFile.Engine;

namespace SimpleDiscToFile.Drive
{
    /// <summary>
    /// 光学ドライブへの命令をまとめたもの（macOS 版の CDReaderBridge.m にあたる）。
    /// ドライブから読み取れた値と失敗の種類だけを返す。画面やログに出す文章は呼び出し側が作る。
    /// virtual のメソッドは、テストで偽物に置き換えるためのもの。
    /// </summary>
    public class CDReaderBridge : ISectorReader, IDisposable
    {
        private const int AudioBytes = 2352;
        private const int C2Bytes = 294;
        /// <summary>読めなかった記録は、診断ログに出す分（先頭の一部）だけ残す</summary>
        private const int MaxRecordedQReadFailures = 30;

        private const int ErrorFileNotFound = 2;
        private const int ErrorPathNotFound = 3;
        private const int ErrorAccessDenied = 5;
        private const int ErrorSharingViolation = 32;
        private const int ErrorDeviceNotExist = 55;
        private const int ErrorBusy = 170;
        private const int ErrorNoSuchDevice = 433;
        private const int ErrorDeviceNotConnected = 1167;

        /// <summary>ドライブへの命令を1つずつにする（同じスレッドからは重ねて取れる）</summary>
        private readonly object _gate = new();
        private ScsiDevice _device;
        private volatile bool _isExclusive;

        private QScanMode _activeScanMode;
        /// <summary>トラック1付近で実際に読めた方式</summary>
        private QScanMode _firstTrackScanMode;
        /// <summary>前回のギャップ解析より後に選んだ方式</summary>
        private QScanMode _newlySelectedScanMode;
        private bool _isQFormatNewlyDetermined;
        private int _currentScanningTrack;
        private List<QReadFailure> _qReadFailures = new();

        /// <summary>今選ばれている Q サブチャネルの読み出し方式</summary>
        public QScanMode ScanMode => _activeScanMode;
        /// <summary>Q サブチャネルの値の形式を決めた根拠（未判定なら null）</summary>
        public QFormatEvidence QFormat { get; private set; }

        public void Dispose()
        {
            EndExclusiveSession();
            CloseDrive();
        }

        // MARK: - ドライブの一覧

        /// <summary>接続されている光学ドライブ（ディスク未挿入も含む）。Windows に問い合わせるだけで、ドライブは動かさない</summary>
        public static List<OpticalDriveInfo> FindOpticalDrives()
        {
            return DriveInfo.GetDrives()
                .Where(d => d.DriveType == DriveType.CDRom)
                .Select(d =>
                {
                    string name = d.Name.TrimEnd('\\');
                    var (vendor, product) = ScsiDevice.QueryNames(name);
                    return new OpticalDriveInfo(name, vendor, product, ScsiDevice.HasDisc(name));
                })
                .ToList();
        }

        // MARK: - ドライブを開く・閉じる

        public virtual bool OpenDrive(string driveName)
        {
            lock (_gate)
            {
                CloseDrive();
                ResetQSubchannelScanState();
                // ディスクが見えた直後は Windows がドライブを使用中のことがあるので、少し待って開き直す
                for (int attempt = 0; attempt < 15; attempt++)
                {
                    _device = ScsiDevice.Open(driveName, out int error);
                    if (_device != null) return true;
                    Debug.WriteLine($"[CDReaderBridge] open {driveName} failed: {error}");
                    if (error != ErrorAccessDenied && error != ErrorSharingViolation && error != ErrorBusy) break;
                    Thread.Sleep(100);
                }
                return false;
            }
        }

        public virtual void CloseDrive()
        {
            lock (_gate)
            {
                if (_isExclusive) return;
                _device?.Dispose();
                _device = null;
            }
        }

        public bool IsDriveOpen => _device != null;

        // MARK: - 排他アクセス

        /// <summary>ディスクをマウント解除して、ドライブの排他アクセスを取る。取れたら null、取れなければ理由を返す</summary>
        public virtual ExclusiveSessionFailure StartExclusiveSession(string driveName)
        {
            lock (_gate)
            {
                if (_isExclusive) return null;
                CloseDrive();

                const int maxAttempts = 20;
                var errors = new List<int>();
                string owner = null;
                bool isOpened = false;
                for (int attempt = 0; attempt < maxAttempts; attempt++)
                {
                    if (attempt > 0) Thread.Sleep(100);
                    // マウント解除したまま排他アクセスに移れるよう、取り終わるまでボリュームも開いておく
                    using var volume = ScsiDevice.Open(driveName, out int error);
                    var device = volume == null ? null : ScsiDevice.OpenDirect(driveName, out error);
                    isOpened = device != null;
                    if (device == null)
                    {
                        errors.Add(error);
                        if (error != ErrorAccessDenied && error != ErrorSharingViolation && error != ErrorBusy) break;
                        continue;
                    }
                    volume.LockVolume(); // 他のアプリがディスクを開いていると失敗するが、そのまま強制的にマウント解除する
                    volume.DismountVolume();
                    error = device.LockExclusive();
                    if (error == 0)
                    {
                        _device = device;
                        _isExclusive = true;
                        return null;
                    }
                    errors.Add(error);
                    owner = device.QueryExclusiveOwner();
                    device.Dispose();
                }

                int last = errors.Last();
                return new ExclusiveSessionFailure(FailureKind(last, isOpened, owner), last) { AttemptErrors = errors, Owner = owner };
            }
        }

        private static ExclusiveSessionFailureKind FailureKind(int error, bool isOpened, string owner)
        {
            if (owner != null) return ExclusiveSessionFailureKind.InUse;
            switch (error)
            {
                case ErrorFileNotFound:
                case ErrorPathNotFound:
                case ErrorDeviceNotExist:
                case ErrorNoSuchDevice:
                case ErrorDeviceNotConnected:
                    return ExclusiveSessionFailureKind.DriveNotFound;
                case ErrorAccessDenied:
                    return isOpened ? ExclusiveSessionFailureKind.InUse : ExclusiveSessionFailureKind.NotPermitted;
                case ErrorSharingViolation:
                case ErrorBusy:
                    return ExclusiveSessionFailureKind.InUse;
                default:
                    return ExclusiveSessionFailureKind.AccessFailed;
            }
        }

        public virtual void EndExclusiveSession()
        {
            lock (_gate)
            {
                if (!_isExclusive) return;
                // 手放す前に、メディア取り出しロックを必ず解除する
                SetMediumRemovalPrevented(false);
                _device.UnlockExclusive();
                _isExclusive = false;
                CloseDrive();
            }
        }

        public virtual bool IsInExclusiveSession => _isExclusive;

        /// <summary>
        /// 保持中の排他アクセスで、今もドライブに命令を出せるか（ドライブは動かさない）。
        /// PC のスリープなどでドライブが接続し直されると、保持したままでも false になる
        /// </summary>
        public virtual bool IsExclusiveSessionUsable()
        {
            lock (_gate) return _isExclusive && _device.IsConnected();
        }

        // MARK: - 排他アクセス中の命令（成功したら null、失敗したら理由を返す）

        /// <summary>START STOP UNIT でモーターを起動 / 停止する（終わるまで待つ）</summary>
        public virtual DriveCommandFailure SetMotorRunning(bool running) =>
            RunExclusive(new byte[] { 0x1B, 0, 0, 0, (byte)(running ? 0x01 : 0x00), 0 }, 15);

        /// <summary>SET CD SPEED で読み込み速度を設定する</summary>
        /// <param name="multiplier">倍速数（0xFFFF は最大）</param>
        public virtual DriveCommandFailure SetReadSpeed(int multiplier)
        {
            int kbps = multiplier > 0 && multiplier != 0xFFFF ? Math.Min(multiplier * 176, 0xFFFF) : 0xFFFF;
            var cdb = new byte[12];
            cdb[0] = 0xBB;
            cdb[2] = (byte)(kbps >> 8);
            cdb[3] = (byte)kbps;
            cdb[4] = 0xFF; // 書き込み速度は変えない
            cdb[5] = 0xFF;
            return RunExclusive(cdb, 5);
        }

        /// <summary>PREVENT ALLOW MEDIUM REMOVAL でメディアの取り出しを禁止 / 許可する</summary>
        public virtual DriveCommandFailure SetMediumRemovalPrevented(bool prevented) =>
            RunExclusive(new byte[] { 0x1E, 0, 0, 0, (byte)(prevented ? 1 : 0), 0 }, 5);

        /// <summary>START STOP UNIT (LoEj=1) でディスクを出す</summary>
        public virtual DriveCommandFailure EjectExclusive()
        {
            lock (_gate)
            {
                SetMediumRemovalPrevented(false);
                return RunExclusive(new byte[] { 0x1B, 0, 0, 0, 0x02, 0 }, 15);
            }
        }

        /// <summary>GET EVENT STATUS NOTIFICATION でメディアの状態を確認する</summary>
        public virtual MediaStatus PollExclusiveMediaStatus()
        {
            lock (_gate)
            {
                if (!_isExclusive) return MediaStatus.Unavailable;
                var cdb = new byte[10];
                cdb[0] = 0x4A;
                cdb[1] = 0x01; // Polled
                cdb[4] = 0x10; // Media クラス
                cdb[8] = 8;
                var result = _device.Execute(cdb, 8, 3);
                if (result.Win32Error is ErrorFileNotFound or ErrorDeviceNotExist or ErrorNoSuchDevice or ErrorDeviceNotConnected)
                    return MediaStatus.Removed;
                if (!result.Succeeded || result.Transferred < 4) return MediaStatus.Unavailable;
                return ParseMediaStatus(result.Data);
            }
        }

        public static MediaStatus ParseMediaStatus(byte[] data)
        {
            bool hasNoEvent = (data[2] & 0x80) != 0;
            if (hasNoEvent || (data[2] & 0x07) != 0x04 || data.Length < 8) return MediaStatus.Present;
            int eventCode = data[4] & 0x0F;
            bool isDoorOpen = (data[5] & 0x01) != 0;
            bool isMediaPresent = (data[5] & 0x02) != 0;
            if (isDoorOpen || !isMediaPresent || eventCode == 0x03) return MediaStatus.Removed;
            return eventCode == 0x01 ? MediaStatus.EjectRequested : MediaStatus.Present;
        }

        /// <summary>ドライブが C2 エラーポインタの取得に対応しているか</summary>
        public virtual bool CheckC2Support()
        {
            lock (_gate)
            {
                if (!_isExclusive) return false;
                var details = new DriveDetails();
                ReadCapabilities(details);
                return details.IsC2Supported;
            }
        }

        private DriveCommandFailure RunExclusive(byte[] cdb, int timeoutSeconds)
        {
            lock (_gate)
            {
                if (!_isExclusive) return new DriveCommandFailure(DriveCommandFailureStage.NoSession);
                var result = Run(cdb, 0, timeoutSeconds);
                if (result.Succeeded) return null;
                var failure = DriveCommandFailure.From(result);
                Debug.WriteLine($"[CDReaderBridge] command 0x{cdb[0]:X2} failed: {failure}");
                return failure;
            }
        }

        /// <summary>コマンドを送る。スピンアップ直後などの一時的な状態なら、少し待ってやり直す</summary>
        private ScsiResult Run(byte[] cdb, int receiveLength, int timeoutSeconds)
        {
            const int maxAttempts = 4;
            for (int attempt = 1; ; attempt++)
            {
                var result = _device.Execute(cdb, receiveLength, timeoutSeconds);
                if (!result.IsTransient || attempt == maxAttempts) return result;
                Thread.Sleep(250);
            }
        }

        // MARK: - イジェクト（排他アクセスなし）

        /// <summary>Windows の機能でディスクを出す（失敗したら Win32 エラー、成功は 0）</summary>
        public static int EjectWithWindows(string driveName)
        {
            using (var device = ScsiDevice.Open(driveName, out int error))
            {
                if (device == null) return error;
                device.LockVolume();
                device.DismountVolume();
                return device.EjectMedia();
            }
        }

        // MARK: - ドライブの情報

        /// <summary>INQUIRY と MODE SENSE でドライブの機種と能力を調べる</summary>
        public virtual DriveDetails GetDriveDetails()
        {
            lock (_gate)
            {
                var details = new DriveDetails();
                if (_device == null)
                {
                    details.Failure = new DriveCommandFailure(DriveCommandFailureStage.NoSession);
                    return details;
                }
                var result = Run(new byte[] { 0x12, 0, 0, 0, 96, 0 }, 96, 5);
                if (!result.Succeeded || result.Transferred < 36)
                {
                    details.Failure = DriveCommandFailure.From(result, 96);
                }
                else
                {
                    var data = result.Data;
                    details.Vendor = Encoding.ASCII.GetString(data, 8, 8).Trim(' ', '\0');
                    details.Product = Encoding.ASCII.GetString(data, 16, 16).Trim(' ', '\0');
                    details.Revision = Encoding.ASCII.GetString(data, 32, 4).Trim(' ', '\0');
                    details.InquiryFlags = data[7];
                    for (int i = 58; i <= 72 && i + 1 < data.Length; i += 2)
                    {
                        int descriptor = (data[i] << 8) | data[i + 1];
                        if (descriptor != 0) details.VersionDescriptors.Add((ushort)descriptor);
                    }
                }
                ReadCapabilities(details);
                return details;
            }
        }

        /// <summary>Mode Page 0x2A (CD/DVD Capabilities and Mechanical Status) を読む</summary>
        private void ReadCapabilities(DriveDetails details)
        {
            var cdb = new byte[10];
            cdb[0] = 0x5A; // MODE SENSE (10)
            cdb[1] = 0x08; // DBD
            cdb[2] = 0x2A;
            cdb[8] = 64;
            var result = Run(cdb, 64, 5);
            if (!result.Succeeded || result.Transferred < 8)
            {
                details.CapabilityPageState = DriveCapabilityPageState.CommandFailed;
                details.CapabilityPageValue = result.ScsiStatus;
                return;
            }
            var data = result.Data;
            int offset = 8 + ((data[6] << 8) | data[7]);
            if (offset + 5 < data.Length && (data[offset] & 0x3F) == 0x2A)
            {
                byte capabilities = data[offset + 5];
                details.CapabilityPageState = DriveCapabilityPageState.Read;
                details.CapabilityPageValue = capabilities;
                details.IsAccurateStreamSupported = (capabilities & 0x02) != 0;
                details.IsC2Supported = (capabilities & 0x10) != 0;
            }
            else
            {
                details.CapabilityPageState = DriveCapabilityPageState.UnexpectedPage;
                details.CapabilityPageValue = offset < data.Length ? (byte)(data[offset] & 0x3F) : (byte)0xFF;
            }
        }

        // MARK: - TOC

        /// <summary>挿入されている CD の TOC（目次）を読む。失敗したら null</summary>
        public virtual DiscToc ReadToc()
        {
            lock (_gate)
            {
                if (_device == null) return null;
                var raw = ReadTocData(format: 2, msf: true);
                var toc = raw == null ? null : TocParser.ParseRaw(raw, lba => ReadQ(QScanMode.QOnly, lba) ?? ReadQ(QScanMode.UserQ, lba));
                if (toc != null && toc.Lbas.Count >= 2) return toc;

                // 生の TOC を返さないドライブでは、Windows の標準的な読み方と同じ LBA 形式で読む
                var formatted = ReadTocData(format: 0, msf: false);
                return formatted == null ? toc : TocParser.ParseFormatted(formatted) ?? toc;
            }
        }

        private byte[] ReadTocData(byte format, bool msf)
        {
            const int size = 2048; // 99 トラックでも収まる大きさ
            var cdb = new byte[10];
            cdb[0] = 0x43;
            cdb[1] = (byte)(msf ? 0x02 : 0);
            cdb[2] = format;
            cdb[6] = (byte)(format == 2 ? 1 : 0); // 最初のセッション / トラック
            cdb[7] = size >> 8;
            cdb[8] = size & 0xFF;
            var result = Run(cdb, size, 15);
            return result.Succeeded ? result.Data : null;
        }

        // MARK: - 音声の読み出し

        /// <summary>
        /// READ CD で音声を読む。1回の転送の上限を超えないように分けて読み、結果をつなげて返す。
        /// 読めなければ null
        /// </summary>
        public virtual SectorReadResult ReadSectors(uint lba, int count, bool c2)
        {
            lock (_gate)
            {
                if (_device == null) return null;
                int sectorSize = AudioBytes + (c2 ? C2Bytes : 0);
                int maxSectors = Math.Max(1, _device.MaxTransferLength / sectorSize);
                var audio = new byte[count * AudioBytes];
                var errorOffsets = new SortedSet<int>();
                bool isC2Unavailable = false;

                for (int done = 0; done < count;)
                {
                    int sectors = Math.Min(maxSectors, count - done);
                    int expected = sectors * sectorSize;
                    // 0x10: 音声、0x02: C2 エラーポインタ (294 bytes)
                    var result = ReadCd(lba + (uint)done, sectors, (byte)(0x10 | (c2 ? 0x02 : 0)), 0, expected);
                    if (!result.Succeeded)
                    {
                        Debug.WriteLine($"[CDReaderBridge] READ CD failed at {lba + done}: {DriveCommandFailure.From(result, expected)}");
                        return null;
                    }

                    if (result.Transferred >= expected)
                    {
                        for (int s = 0; s < sectors; s++)
                        {
                            int source = s * sectorSize;
                            Buffer.BlockCopy(result.Data, source, audio, (done + s) * AudioBytes, AudioBytes);
                            if (c2 && HasNonZero(result.Data, source + AudioBytes, C2Bytes)) errorOffsets.Add(done + s);
                        }
                    }
                    else if (c2 && result.Transferred == sectors * AudioBytes)
                    {
                        // C2 情報なしで、音声だけが返された
                        isC2Unavailable = true;
                        Buffer.BlockCopy(result.Data, 0, audio, done * AudioBytes, result.Transferred);
                    }
                    else
                    {
                        return null; // 大きさが合わないデータは使わない
                    }
                    done += sectors;
                }
                return new SectorReadResult(audio, errorOffsets.Count, errorOffsets, isC2Unavailable);
            }
        }

        private static bool HasNonZero(byte[] data, int offset, int count)
        {
            for (int i = offset; i < offset + count; i++)
                if (data[i] != 0) return true;
            return false;
        }

        /// <param name="area">読む内容（0x10: 音声、0x02: C2、0x00: なし）</param>
        /// <param name="subchannel">0: なし、1: RAW P-W (96 bytes)、2: Q (16 bytes)</param>
        private ScsiResult ReadCd(uint lba, int sectors, byte area, byte subchannel, int length)
        {
            var cdb = new byte[12];
            cdb[0] = 0xBE;
            cdb[2] = (byte)(lba >> 24);
            cdb[3] = (byte)(lba >> 16);
            cdb[4] = (byte)(lba >> 8);
            cdb[5] = (byte)lba;
            cdb[6] = (byte)(sectors >> 16);
            cdb[7] = (byte)(sectors >> 8);
            cdb[8] = (byte)sectors;
            cdb[9] = area;
            cdb[10] = subchannel;
            return Run(cdb, length, 10);
        }

        // MARK: - Q サブチャネル

        public virtual void ResetQSubchannelScanState()
        {
            _activeScanMode = QScanMode.Undetermined;
            _firstTrackScanMode = QScanMode.Undetermined;
            _newlySelectedScanMode = QScanMode.Undetermined;
            _isQFormatNewlyDetermined = false;
            QFormat = null;
        }

        /// <summary>方式を指定して 1 セクタの Q サブチャネル（12 バイト）を読む。読めなければ null</summary>
        protected virtual byte[] ReadQ(QScanMode mode, uint lba)
        {
            lock (_gate)
            {
                if (_device == null) return null;
                bool hasAudio = mode is QScanMode.UserQ or QScanMode.All;
                bool isRaw = mode is QScanMode.Pack or QScanMode.All;
                int offset = hasAudio ? AudioBytes : 0;
                int length = offset + (isRaw ? 96 : 16);
                var result = ReadCd(lba, 1, (byte)(hasAudio ? 0x10 : 0), (byte)(isRaw ? 1 : 2), length);
                if (!result.Succeeded || result.Transferred < offset + (isRaw ? 96 : 12))
                {
                    if (_qReadFailures.Count < MaxRecordedQReadFailures)
                        _qReadFailures.Add(new QReadFailure(mode, lba, DriveCommandFailure.From(result, length)));
                    return null;
                }
                var q = new byte[12];
                if (isRaw) ExtractQ(result.Data, offset, q);
                else Array.Copy(result.Data, offset, q, 0, 12);
                return q;
            }
        }

        /// <summary>RAW P-W 96 バイトの各バイトの bit 6 を集めて、Q チャネルの 12 バイトを作る</summary>
        public static void ExtractQ(byte[] raw, int offset, byte[] q)
        {
            for (int i = 0; i < 12; i++)
            {
                int value = 0;
                for (int bit = 0; bit < 8; bit++) value = (value << 1) | ((raw[offset + i * 8 + bit] >> 6) & 1);
                q[i] = (byte)value;
            }
        }

        private static bool IsPosition(byte[] q) =>
            (q[0] & 0x0F) == 1 && ((q[1] >= 1 && q[1] <= 0x99) || q[1] == 0xAA) && q[2] <= 0x99;

        /// <summary>MCN / ISRC のセクタか（中身が空のものは除く）</summary>
        private static bool IsNonPosition(byte[] q) =>
            (q[0] & 0x0F) is 2 or 3 && q.Skip(1).Any(b => b != 0);

        /// <summary>試す順番。Q だけを読む形 (READ CD の 9 バイト目 = 0、10 バイト目 = 2) は動作確認済みなので、最初に試す</summary>
        private static readonly QScanMode[] CandidateModes = { QScanMode.QOnly, QScanMode.UserQ, QScanMode.Pack, QScanMode.All };

        /// <summary>1 セクタの Q サブチャネルを、ドライブに合った方式を選んで読む。読めなければ null</summary>
        public virtual byte[] ReadQSubchannel(uint lba)
        {
            if (!IsDriveOpen && !IsInExclusiveSession) return null;

            // 読み始めの位置で方式を決められなかったトラックは、トラック1付近で読めた方式で残りを読む
            if (_activeScanMode == QScanMode.NotFound)
                return _firstTrackScanMode == QScanMode.Undetermined ? null : ReadQ(_firstTrackScanMode, lba);

            // トラック1 (LBA 0 付近) では、方式を固定せずに順に試すだけにする
            if (_currentScanningTrack == 1)
            {
                byte[] fallback = null;
                foreach (var mode in CandidateModes)
                {
                    var candidate = ReadQ(mode, lba);
                    if (candidate == null) continue;
                    if (IsPosition(candidate))
                    {
                        _firstTrackScanMode = mode;
                        return candidate;
                    }
                    if (fallback == null && IsNonPosition(candidate)) fallback = candidate;
                }
                return fallback;
            }

            if (_activeScanMode != QScanMode.Undetermined) return ReadQ(_activeScanMode, lba);

            foreach (var mode in CandidateModes)
            {
                if (!CanReadPositions(mode, lba)) continue;
                _activeScanMode = mode;
                _newlySelectedScanMode = mode;
                return ReadQ(mode, lba);
            }
            _activeScanMode = QScanMode.NotFound;
            _newlySelectedScanMode = QScanMode.NotFound;
            return null;
        }

        /// <summary>
        /// この方式で位置情報を読めるか。MCN / ISRC や単発の欠損、トラック境界で誤って「読めない」とならないよう、
        /// 最大 10 セクタの範囲から位置情報のセクタを 2 つ見つけて、トラック番号のつじつまが合うかを見る
        /// </summary>
        private bool CanReadPositions(QScanMode mode, uint lba)
        {
            int firstTrack = -1;
            for (uint offset = 0; offset < 10; offset++)
            {
                var q = ReadQ(mode, lba + offset);
                if (q == null && offset == 0)
                {
                    // 1 セクタ目で失敗したら次も試し、両方失敗ならこの方式を打ち切る
                    q = ReadQ(mode, lba + 1);
                    if (q == null) return false;
                    offset = 1;
                }
                if (q == null || !IsPosition(q)) continue;
                byte track = q[1];
                if (firstTrack < 0)
                {
                    firstTrack = track;
                    continue;
                }
                bool isConsistent = track == firstTrack || track == firstTrack + 1 || track == 0xAA
                    || (Bcd.IsValid((byte)firstTrack) && Bcd.IsValid(track) && Bcd.ToDecimal(track) == Bcd.ToDecimal((byte)firstTrack) + 1);
                if (isConsistent) return true;
            }
            return false;
        }

        /// <summary>Q サブチャネルの読み出し方式と BCD / Binary 形式を事前に判定する</summary>
        public virtual void ProbeQSubchannelCapabilities() => DetectQFormatIfNeeded();

        private void DetectQFormatIfNeeded()
        {
            if (QFormat != null) return;
            QFormat = DetectQFormat();
            _isQFormatNewlyDetermined = true;
        }

        private QFormatEvidence DetectQFormat()
        {
            // RAW P-W から取り出した値は、必ずディスクに書かれたままの BCD
            if (_activeScanMode is QScanMode.Pack or QScanMode.All) return new QFormatEvidence(QFormatEvidenceKind.RawPW, true, 0, 0);

            // 位置のわかっているセクタ (LBA 10〜15 = 00:02:10〜00:02:15) を読み、フレームの値で判定する
            for (uint lba = 10; lba <= 15; lba++)
            {
                var q = ReadQSubchannel(lba);
                if (q == null || (q[0] & 0x0F) != 1) continue;
                int expected = (int)((lba + 150) % 75);
                byte frame = q[9];
                if (frame == expected) return new QFormatEvidence(QFormatEvidenceKind.MatchedBinary, false, lba, frame);
                if (Bcd.IsValid(frame) && Bcd.ToDecimal(frame) == expected) return new QFormatEvidence(QFormatEvidenceKind.MatchedBcd, true, lba, frame);
            }
            return new QFormatEvidence(QFormatEvidenceKind.Undetermined, true, 0, 0);
        }

        // MARK: - ギャップの検出

        /// <summary>指定したトラックのプレギャップ (INDEX 00) を調べる。ドライブが開かれていなければ null</summary>
        public virtual PregapScanResult DetectPregap(int trackNumber, uint startLba)
        {
            _currentScanningTrack = trackNumber;
            _qReadFailures = new List<QReadFailure>();
            // 前のトラックの読み始めが読めなかっただけなら、このトラックで改めて方式を判定する
            if (_activeScanMode == QScanMode.NotFound) _activeScanMode = QScanMode.Undetermined;
            if (!IsDriveOpen && !IsInExclusiveSession) return null;

            DetectQFormatIfNeeded();
            bool isBcd = QFormat.IsBcd;
            int Track(byte[] q) => Bcd.Decode(q[1], isBcd);
            int Index(byte[] q) => Bcd.Decode(q[2], isBcd);
            bool IsPositionInfo(byte[] q) => (q[0] & 0x0F) == 1;

            // トラック1は必ず LBA 0 から、トラック2以降は開始位置の 8 秒（600 セクタ）手前から順に読む
            uint scanStart = trackNumber == 1 ? 0 : startLba > 600 ? startLba - 600 : startLba > 0 ? 1u : 0;
            var result = new PregapScanResult { TrackNumber = trackNumber, StartLba = startLba, ScanStartLba = scanStart };

            void CheckPreEmphasis(byte[] q)
            {
                if (IsPositionInfo(q) && Track(q) == trackNumber && TocParser.HasPreEmphasis(q[0] >> 4)) result.HasPreEmphasis = true;
            }
            void FoundIndex01(uint lba, byte[] q)
            {
                result.Index01Found = true;
                result.Index01Sample = new QSubchannelSample(lba, q);
            }

            var startQ = ReadQSubchannel(scanStart);
            result.StartSample = new QSubchannelSample(scanStart, startQ);
            if (startQ != null)
            {
                result.AnySectorRead = true;
                CheckPreEmphasis(startQ);
                if (IsPositionInfo(startQ) && Track(startQ) == trackNumber && Index(startQ) == 1) FoundIndex01(scanStart, startQ);
            }

            uint length = 0;
            int state = 0; // 0: ギャップの外、1: INDEX 00 を1つ見つけた、2: 続けて見つけた（ギャップの中）
            int nonGapStreak = 0;
            int index01Streak = 0;
            bool reachedIndex01 = false;
            QSubchannelSample previous = null;

            for (uint lba = scanStart; lba < startLba; lba++)
            {
                var q = ReadQSubchannel(lba);
                if (q == null)
                {
                    result.ReadFailureCount++;
                    if (!result.Index01Found) result.UnreadSectorCount++;
                }
                else
                {
                    result.AnySectorRead = true;
                    result.ReadOkCount++;
                    if (!IsPositionInfo(q))
                    {
                        result.NonPositionCount++;
                    }
                    else
                    {
                        int track = Track(q), index = Index(q);
                        CheckPreEmphasis(q);
                        if (track == trackNumber && index == 0) result.Index00Count++;

                        // トラック番号か INDEX の変化点を記録する（最大 5 組）
                        var sample = new QSubchannelSample(lba, q);
                        if (previous != null && (q[1] != previous.Data[1] || q[2] != previous.Data[2]) && result.TransitionSamples.Count < 10)
                        {
                            result.TransitionSamples.Add(previous);
                            result.TransitionSamples.Add(sample);
                        }
                        previous = sample;

                        if (track == trackNumber && index == 1 && !result.Index01Found) FoundIndex01(lba, q);

                        if (!reachedIndex01)
                        {
                            if (track == trackNumber && index == 0)
                            {
                                if (state == 2) result.IgnoredGlitchCount += (uint)nonGapStreak;
                                nonGapStreak = 0;
                                index01Streak = 0;
                                if (state < 2) state++;
                            }
                            else if (track == trackNumber && index == 1)
                            {
                                if (state == 2)
                                {
                                    index01Streak++;
                                    nonGapStreak++;
                                    if (index01Streak >= 2)
                                    {
                                        // 2 セクタ続けて INDEX 01 なら確定。1 セクタ目で加えた分を戻す
                                        reachedIndex01 = true;
                                        if (length > 0) length--;
                                    }
                                }
                                else
                                {
                                    state = 0;
                                    nonGapStreak = 0;
                                    index01Streak = 0;
                                }
                            }
                            else
                            {
                                // 別のトラックか、単発の読み誤り。2 セクタ続けてギャップの外なら最初からやり直す
                                index01Streak = 0;
                                if (state == 2 && ++nonGapStreak < 2)
                                {
                                    // 単発なら読み誤りとみなして、ギャップの中のままにする
                                }
                                else
                                {
                                    state = 0;
                                    nonGapStreak = 0;
                                    length = 0;
                                }
                                // ここまでは前の曲だと確認できたので、これより手前で読めなかったセクタはギャップに関係しない
                                if (state == 0 && track != trackNumber) result.UnreadSectorCount = 0;
                            }
                        }
                    }
                }
                if (!reachedIndex01) length = state > 0 ? length + 1 : 0;
            }
            // 最後の 1 セクタだけが INDEX 01 だったときは、その分を除く
            if (state == 2 && !reachedIndex01 && index01Streak == 1 && length > 0) length--;

            // 開始位置の前後を読む
            byte[] firstSectorQ = null;
            for (uint lba = startLba >= 2 ? startLba - 2 : 0; lba <= startLba + 1; lba++)
            {
                var q = ReadQSubchannel(lba);
                if (lba == startLba) firstSectorQ = q;
                result.BoundarySamples.Add(new QSubchannelSample(lba, q));
            }
            if (firstSectorQ != null)
            {
                result.FirstSectorPreEmphasis = TocParser.HasPreEmphasis(firstSectorQ[0] >> 4);
            }

            // 手前で INDEX 01 が見つからなければ、開始位置のセクタで確かめる
            if (!result.Index01Found)
            {
                var q = firstSectorQ ?? ReadQSubchannel(startLba);
                if (q != null)
                {
                    CheckPreEmphasis(q);
                    if (IsPositionInfo(q) && Index(q) == 1)
                    {
                        FoundIndex01(startLba, q);
                        result.AnySectorRead = true;
                    }
                }
            }

            // トラック1だけは、INDEX 01 の開始点の絶対時間をそのままギャップの長さとする
            if (trackNumber == 1 && result.Index01Found)
            {
                var q = result.Index01Sample.Data;
                length = (Bcd.Decode(q[7], isBcd) * 60u + Bcd.Decode(q[8], isBcd)) * 75u + Bcd.Decode(q[9], isBcd);
            }

            result.SectorCount = length;
            result.FinalState = state;
            result.SelectedScanMode = _newlySelectedScanMode;
            result.FormatEvidence = QFormat;
            result.IsFormatNewlyDetermined = _isQFormatNewlyDetermined;
            result.ReadFailures = _qReadFailures;
            _newlySelectedScanMode = QScanMode.Undetermined;
            _isQFormatNewlyDetermined = false;
            return result;
        }
    }
}
