//
//  CDReaderViewModel.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using SimpleDiscToFile.Drive;
using SimpleDiscToFile.Encoders;
using SimpleDiscToFile.Engine;

namespace SimpleDiscToFile.ViewModels
{
    /// <summary>
    /// 画面の状態を持ち、操作に応じて CDReaderEngine を動かす。画面のスレッドだけで使う。
    /// ドライブへの命令は時間がかかるので、必ず Task.Run の中で行う。
    /// 値を変えたら Changed() を呼ぶと、画面とトラックリストがまとめて更新される
    /// </summary>
    public sealed class CDReaderViewModel : INotifyPropertyChanged
    {
        private const int MaxLogEntries = 1000;
        private static readonly TimeSpan IdleSpinDownDelay = TimeSpan.FromSeconds(6);
        private static readonly int[] Speeds = { 4, 8, 16, 24, 32, 40, 0xFFFF };

        public event PropertyChangedEventHandler PropertyChanged;
        /// <summary>エラーダイアログに出すメッセージ</summary>
        public event Action<string> ErrorOccurred;

        private readonly CDReaderBridge _bridge;
        private readonly Func<List<OpticalDriveInfo>> _findDrives;

        private List<OpticalDrive> _drives = new();
        private string _selectedDriveName;
        private List<TrackInfo> _tracks = new();
        private uint _leadOutLba;
        private int? _analyzingTrack;
        /// <summary>トラック番号ごとの読み込み処理の状態（終わったあとは結果の ✓ / ✗ だけが、次のリッピングかスキャンまで残る）</summary>
        private Dictionary<int, TrackProcessStatus> _trackStatuses = new();

        private CancellationTokenSource _ripCancellation;
        private CancellationTokenSource _pregapCancellation;
        private CancellationTokenSource _mediaInsertCancellation;
        private CancellationTokenSource _idleCancellation;
        /// <summary>動いているエンジンの処理（アプリの終了時に、後始末が終わるのを待つため）</summary>
        private Task _engineTask;

        /// <summary>排他アクセスを保持している（または取得中の）ドライブ。Windows からはディスクが見えなくなるので、その間もディスクありとして扱う</summary>
        private string _heldDriveName;
        private bool _isReleasingForRescan;

        /// <param name="bridge">テストで偽物に置き換えるための引数</param>
        /// <param name="findDrives">接続されている光学ドライブを調べる関数（同上）</param>
        public CDReaderViewModel(CDReaderBridge bridge = null, Func<List<OpticalDriveInfo>> findDrives = null)
        {
            _bridge = bridge ?? new CDReaderBridge();
            _findDrives = findDrives ?? CDReaderBridge.FindOpticalDrives;
            Loc.Instance.PropertyChanged += (_, _) =>
            {
                Changed();
                foreach (var row in Rows) row.Refresh();
            };
        }

        /// <summary>起動時に、ディスクが入っていれば読み込む</summary>
        public async void Start()
        {
            IsAutoScanning = true;
            Changed();
            // ドライブ一覧は ScanAsync が更新するので、スキャンしないときだけここで更新する
            var drives = await Task.Run(DrivesWithDisc);
            if (drives.Count == 0) await RefreshDrivesAsync();
            else await TryScanAsync();
            IsAutoScanning = false;
            Changed();
        }

        // MARK: - 画面の状態

        public ObservableCollection<TrackListRow> Rows { get; } = new();
        public ObservableCollection<LogEntry> LogEntries { get; } = new();

        public bool IsDiskInserted { get; private set; }
        public bool IsDiskMissing => !IsDiskInserted;
        public bool IsAutoScanning { get; private set; }
        public bool IsRipping { get; private set; }
        public bool IsScanningPregap { get; private set; }
        public bool IsNotScanningPregap => !IsScanningPregap;
        public bool IsPregapScanned { get; private set; }
        public bool IsC2Supported { get; private set; }
        public bool IsC2Unsupported => !IsC2Supported;
        /// <summary>事前チェックでは C2 対応だったのに、リッピング中に C2 情報を取得できなかった</summary>
        public bool IsC2InfoUnavailable { get; private set; }
        /// <summary>最後まで終わったリッピングで、保存できなかったトラックがあるか（完了表示を出さないときは null）</summary>
        public bool? RipCompletedWithFailure { get; private set; }

        private bool IsBusy => IsRipping || IsScanningPregap || IsAutoScanning;
        public bool CanOperate => !IsBusy;
        public bool CanStart => !IsBusy && IsDiskInserted;
        public bool CanChangeLosslessFormat => !IsBusy && EnableLosslessCompression;

        private OpticalDrive SelectedDrive => _drives.FirstOrDefault(d => d.Name == _selectedDriveName);
        public bool HasDrives => _drives.Count > 0;
        public bool HasNoDrives => !HasDrives;
        public bool SelectedDriveHasDisc => SelectedDrive?.HasDisc == true;
        public string SelectedDriveText => SelectedDrive == null ? "" : Loc.T("選択中のドライブ: {0}", SelectedDrive.DisplayName);
        public IReadOnlyList<Option> DriveOptions => _drives.Select(d => new Option(d.Name, d.DisplayName)).ToList();

        public string SelectedDriveName
        {
            get => _selectedDriveName;
            set => SelectDrive(value);
        }

        public PregapMode PregapMode { get; set; } = PregapMode.Keep;
        /// <summary>「除去する」は、ギャップ解析が終わるまで選べない</summary>
        public IReadOnlyList<Option> PregapOptions
        {
            get
            {
                var keep = new Option(PregapMode.Keep, Loc.T("除去しない"));
                return IsPregapScanned ? new[] { new Option(PregapMode.Remove, Loc.T("除去する")), keep } : new[] { keep };
            }
        }

        public int ReadSpeed { get; set; } = 0xFFFF;
        public IReadOnlyList<Option> SpeedOptions => Speeds.Select(s => new Option(s, SpeedLabel(s))).ToList();
        private static string SpeedLabel(int speed) => speed == 0xFFFF ? Loc.T("最大") : $"{speed} x";

        public ReadMode ReadMode { get; set; } = ReadMode.Standard;
        private ReadMode[] AvailableReadModes => IsC2Supported
            ? new[] { ReadMode.Standard, ReadMode.Accurate }
            : new[] { ReadMode.Quick, ReadMode.Standard };
        /// <summary>C2 対応のドライブでは「エラー時の処理:」、非対応のドライブでは「データのチェック:」の選択肢になる</summary>
        public IReadOnlyList<Option> ReadModeOptions => AvailableReadModes.Select(mode => new Option(mode, mode switch
        {
            ReadMode.Quick => Loc.T("行わない"),
            ReadMode.Accurate => Loc.T("より多くリトライし、エラーなしで読めたデータのみ使う"),
            _ => IsC2Supported ? Loc.T("リトライし、エラーが解消しなければ多く出たデータを使う") : Loc.T("行う")
        })).ToList();

        private bool _enableLosslessCompression;
        public bool EnableLosslessCompression
        {
            get => _enableLosslessCompression;
            set { _enableLosslessCompression = value; Changed(); }
        }

        public LosslessFormat LosslessFormat { get; set; } = LosslessFormat.Alac;
        public IReadOnlyList<Option> LosslessOptions { get; } =
            Enum.GetValues(typeof(LosslessFormat)).Cast<LosslessFormat>().Select(f => new Option(f, f.DisplayName())).ToList();

        private IAudioTrackEncoder CreateEncoder() => EnableLosslessCompression ? LosslessFormat.CreateEncoder() : new WavEncoder();

        /// <summary>ギャップ解析でインデックスが見つかったトラックがあるか（インデックスの設定は、あるときだけ画面に出す）</summary>
        public bool HasIndexes => _tracks.Any(t => t.Indexes.Count > 0);
        public bool HasUnreadablePregap => _tracks.Any(t => t.IsPregapUnreadable);

        private bool _showsIndexes = true;
        public bool ShowsIndexes
        {
            get => _showsIndexes;
            set { _showsIndexes = value; Changed(); }
        }

        /// <summary>インデックスのあるトラックをインデックスごとのファイルに分けて保存するか</summary>
        public bool SplitsByIndex { get; set; }

        /// <summary>保存するファイルの名前の付け方（保存先の選択画面で変える）</summary>
        public TrackFileNaming FileNaming { get; set; } = new();

        public string ExampleFileName(TrackFileNaming naming) => $"{naming.BaseName(1)}.{CreateEncoder().FileExtension}";

        /// <summary>いまの設定で保存するファイルのうち、保存先にすでに同じ名前があるもの（トラック順）</summary>
        public List<string> ExistingFileNames(string folder)
        {
            string extension = CreateEncoder().FileExtension;
            return MakeTrackPlans()
                .SelectMany(plan => plan.OutputFiles(FileNaming, extension))
                .Select(file => file.Name)
                .Where(name => File.Exists(Path.Combine(folder, name)))
                .ToList();
        }

        public void DismissRipCompletion()
        {
            RipCompletedWithFailure = null;
            Changed();
        }

        private void Changed()
        {
            SyncRows();
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(""));
        }

        /// <summary>トラックリストの行を、いまの状態に合わせる（行の数と並びが同じなら、中身だけを更新する）</summary>
        private void SyncRows()
        {
            var trackRows = Rows.OfType<TrackRow>().ToList();
            int indexCount = ShowsIndexes ? _tracks.Sum(t => t.Indexes.Count) : 0;
            bool isSameShape = trackRows.Count == _tracks.Count && Rows.Count == _tracks.Count + indexCount
                && trackRows.Zip(_tracks, (row, track) => row.Track.StartLba == track.StartLba && ReferenceEquals(row.Track.Indexes, track.Indexes)).All(same => same);
            if (!isSameShape)
            {
                Rows.Clear();
                trackRows.Clear();
                foreach (var track in _tracks)
                {
                    var row = new TrackRow(track);
                    trackRows.Add(row);
                    Rows.Add(row);
                    if (!ShowsIndexes) continue;
                    foreach (var index in track.Indexes) Rows.Add(new IndexRow(index, track.StartLba));
                }
            }
            for (int i = 0; i < _tracks.Count; i++) trackRows[i].Update(_tracks[i], StatusOf(_tracks[i].TrackNumber));
        }

        private TrackProcessStatus StatusOf(int trackNumber)
        {
            if (trackNumber == _analyzingTrack) return new TrackProcessStatus(TrackProcessKind.Analyzing);
            return _trackStatuses.TryGetValue(trackNumber, out var status) ? status : TrackProcessStatus.Idle;
        }

        // MARK: - 実行ログ

        public void AddLog(string message)
        {
            string line = $"[{DateTime.Now:HH:mm:ss}] {message}";
            Debug.WriteLine(line);
            LogEntries.Add(new LogEntry(line));
            while (LogEntries.Count > MaxLogEntries) LogEntries.RemoveAt(0);
        }

        // MARK: - ドライブ

        private List<string> DrivesWithDisc() => _findDrives().Where(d => d.HasDisc).Select(d => d.Name).ToList();

        private void SelectDrive(string driveName)
        {
            if (IsBusy || driveName == null || _selectedDriveName == driveName) return;
            var target = _drives.FirstOrDefault(d => d.Name == driveName);
            if (target == null) return;

            CancelMediaInsert();
            CancelIdleTasks();
            ReleaseHeldSession();
            ClearDisc();
            _selectedDriveName = driveName;
            SetC2Supported(false);
            AddLog($"ドライブを切り替えました: {target.DisplayName}{(target.HasDisc ? "" : " (ディスク未挿入)")}");
            Changed();
            if (target.HasDisc) _ = TryScanAsync();
        }

        private void SetC2Supported(bool isSupported)
        {
            IsC2Supported = isSupported;
            if (!AvailableReadModes.Contains(ReadMode)) ReadMode = ReadMode.Standard;
        }

        /// <summary>画面のディスクの情報を消す</summary>
        private void ClearDisc()
        {
            _tracks = new List<TrackInfo>();
            _trackStatuses = new Dictionary<int, TrackProcessStatus>();
            RipCompletedWithFailure = null;
            IsDiskInserted = false;
            IsPregapScanned = false;
            PregapMode = PregapMode.Keep;
        }

        private async Task RefreshDrivesAsync()
        {
            var found = await Task.Run(_findDrives);
            _drives = found.Select(d => new OpticalDrive(d.Name, d.Vendor, d.Product, d.HasDisc || d.Name == _heldDriveName)).ToList();

            if (SelectedDrive == null)
            {
                // 未選択または切断された場合は、ディスク挿入中のドライブを優先し、なければ先頭を選ぶ
                _selectedDriveName = (_drives.FirstOrDefault(d => d.HasDisc) ?? _drives.FirstOrDefault())?.Name;
            }
            if (!SelectedDriveHasDisc) SetC2Supported(false);

            AddLog(_drives.Count == 0
                ? "利用可能なCD/DVD/BDドライブが見つかりません。"
                : $"光学ドライブを検出 ({_drives.Count}台): {string.Join(", ", _drives.Select(d => d.DisplayName + (d.HasDisc ? "" : " (ディスク未挿入)")))}");
            Changed();
        }

        // MARK: - ディスクの挿入・取り出し、ドライブの接続（Windows からの通知）

        private bool IgnoresDeviceChanges => IsRipping || IsScanningPregap || _heldDriveName != null || _isReleasingForRescan;

        public async void HandleMediaInserted()
        {
            if (IgnoresDeviceChanges) return;
            CancelIdleTasks();
            var previousDiscDrives = _drives.Where(d => d.HasDisc).Select(d => d.Name).ToList();

            CancelMediaInsert();
            var cancellation = _mediaInsertCancellation = new CancellationTokenSource();
            var token = cancellation.Token;
            if (!IsDiskInserted) IsAutoScanning = true;
            Changed();
            AddLog("ディスクの挿入を検出しました。読み込みを準備しています...");
            try
            {
                await ScanInsertedDiscAsync(previousDiscDrives, token);
            }
            catch (OperationCanceledException)
            {
            }
            finally
            {
                // 続けて別の通知が来ていたら、その処理に任せる
                if (_mediaInsertCancellation == cancellation || _mediaInsertCancellation == null)
                {
                    IsAutoScanning = false;
                    Changed();
                }
            }
        }

        private async Task ScanInsertedDiscAsync(List<string> previousDiscDrives, CancellationToken token)
        {
            // 挿入の直後は、TOC の準備などが遅れることがあるためリトライする
            int scanAttempts = 0;
            for (int i = 0; i < 15; i++)
            {
                var discDrives = await Task.Run(DrivesWithDisc);
                token.ThrowIfCancellationRequested();
                string inserted = discDrives.FirstOrDefault(d => !previousDiscDrives.Contains(d));
                bool selectedHasDisc = discDrives.Contains(_selectedDriveName);

                if (inserted == null && (IsDiskInserted || !selectedHasDisc))
                {
                    await Task.Delay(300, token);
                    continue;
                }
                if (IsDiskInserted)
                {
                    // すでに別のドライブのディスクを表示中なら、現在の選択は奪わず一覧更新のみ行う
                    await RefreshDrivesAsync();
                    if (inserted != _selectedDriveName) AddLog($"別のドライブ（{inserted}）にディスクが挿入されました。ヘッダーのドライブ選択から切り替えできます。");
                    return;
                }
                // 選択中ドライブにディスクが入っていなければ、新しく挿入されたドライブへ切り替える
                if (!selectedHasDisc) _selectedDriveName = inserted;

                if (await TryScanAsync()) return;
                token.ThrowIfCancellationRequested();
                if (++scanAttempts >= 5)
                {
                    AddLog("自動スキャンを完了できませんでした。必要に応じて「CDドライブをスキャン」を実行してください。");
                    return;
                }
                await Task.Delay(500, token);
            }
        }

        public async void HandleMediaRemoved()
        {
            if (IgnoresDeviceChanges) return;
            CancelMediaInsert();
            CancelIdleTasks();
            bool hadDisc = IsDiskInserted;
            await RefreshDrivesAsync();
            // 選択中ドライブのディスクがまだ残っている場合は、別ドライブのイジェクトなので維持する
            if (SelectedDriveHasDisc) return;
            ClearDisc();
            if (hadDisc) AddLog("ディスクが取り出されました。");
            Changed();
        }

        public async void HandleDrivesChanged()
        {
            if (IgnoresDeviceChanges) return;
            CancelIdleTasks();
            string previous = _selectedDriveName;
            await RefreshDrivesAsync();
            // 選択していたドライブ自体が切断された場合はディスク表示をクリアする
            if (previous == null || previous == _selectedDriveName) return;
            ClearDisc();
            Changed();
            if (SelectedDriveHasDisc) await TryScanAsync();
        }

        private void CancelMediaInsert()
        {
            _mediaInsertCancellation?.Cancel();
            _mediaInsertCancellation = null;
        }

        // MARK: - 排他アクセス

        private bool IsHolding(string driveName) => _heldDriveName == driveName && _bridge.IsInExclusiveSession;

        private void ReleaseHeldSession()
        {
            _idleCancellation?.Cancel();
            _bridge.EndExclusiveSession();
            _heldDriveName = null;
        }

        /// <summary>排他アクセスをまだ保持していなければ取る。取れたら（または保持中なら）null、取れなければ理由を返す</summary>
        private async Task<ExclusiveSessionFailure> HoldExclusiveAccessAsync(string driveName)
        {
            if (IsHolding(driveName)) return null;
            if (_bridge.IsInExclusiveSession) ReleaseHeldSession();
            // 取得中は Windows からディスクが見えなくなるため、先に保持中として記録して誤検知を防ぐ
            _heldDriveName = driveName;
            var failure = await Task.Run(() => _bridge.StartExclusiveSession(driveName));
            if (failure != null && _heldDriveName == driveName) _heldDriveName = null;
            return failure;
        }

        /// <summary>保持中の排他アクセスが使えなくなっていたら（スリープなどでドライブが接続し直された場合）、手放してドライブを認識し直す。
        /// 同じディスクが入っていれば、トラックリストとギャップ解析の結果はそのまま使う</summary>
        private async Task RecoverFromReconnectionAsync(CancellationToken token)
        {
            if (_heldDriveName == null || !_bridge.IsInExclusiveSession) return;
            if (await Task.Run(_bridge.IsExclusiveSessionUsable)) return;

            AddLog("  └ [情報] ドライブが接続し直されたため、認識し直しています...");
            string previous = _heldDriveName;
            var others = _drives.Select(d => d.Name).Where(name => name != previous).ToList();
            ReleaseHeldSession();
            string reconnected = await Task.Run(() => CDReaderEngine.WaitForDisc(previous, others, token, drivesWithDisc: DrivesWithDisc));
            if (reconnected != null) _selectedDriveName = reconnected;
            await RefreshDrivesAsync();

            if (reconnected == null || !SelectedDriveHasDisc)
            {
                ClearDisc();
                throw SelectedDrive == null
                    ? new CDReaderException(CDReaderError.NoDriveFound)
                    : new CDReaderException(CDReaderError.NoDiscInSelectedDrive, SelectedDrive.DisplayName);
            }
            var scan = await Task.Run(() => CDReaderEngine.ScanDisc(_bridge, reconnected));
            token.ThrowIfCancellationRequested();
            if (scan == null) throw new CDReaderException(CDReaderError.CannotOpenDrive);
            if (!scan.HasTracks) throw new CDReaderException(CDReaderError.TocReadFailed);
            if (!scan.Toc.Lbas.SequenceEqual(TrackLbas()))
            {
                ClearDisc();
                await ScanAsync();
                throw new CDReaderException(CDReaderError.DiscChanged);
            }
            AddLog("  └ [情報] ✓ 同じディスクを確認しました。処理を続けます。");
        }

        /// <summary>各トラックの開始位置と、最後にリードアウト</summary>
        private List<uint> TrackLbas() => _tracks.Select(t => t.StartLba).Append(_leadOutLba).ToList();

        // MARK: - 操作していないときの回転停止と、取り出しの監視

        private void CancelIdleTasks()
        {
            _idleCancellation?.Cancel();
            _idleCancellation = null;
        }

        private void ScheduleIdleTasks(string driveName)
        {
            CancelIdleTasks();
            if (!IsDiskInserted) return;
            _idleCancellation = new CancellationTokenSource();
            _ = RunIdleAsync(() => SpinDownAsync(driveName, _idleCancellation.Token));
            _ = RunIdleAsync(() => PollMediaAsync(driveName, _idleCancellation.Token));
        }

        private static async Task RunIdleAsync(Func<Task> work)
        {
            try { await work(); }
            catch (OperationCanceledException) { }
        }

        private async Task SpinDownAsync(string driveName, CancellationToken token)
        {
            await Task.Delay(IdleSpinDownDelay, token);
            if (IsBusy || !IsDiskInserted || _selectedDriveName != driveName) return;
            AddLog("アイドル状態のため、ドライブをスピンダウンします...");
            if (!IsHolding(driveName))
            {
                AddLog("  └ [注意] 排他アクセスを保持していないため、スピンダウンをスキップしました。");
                return;
            }
            var failure = await Task.Run(() => _bridge.SetMotorRunning(false));
            token.ThrowIfCancellationRequested();
            AddLog(failure == null
                ? "  └ [情報] ✓ ドライブの回転が停止しました。（排他アクセスを保持して待機）"
                : $"  └ [注意] スピンダウンを実行できませんでした（ドライブ非対応の可能性があります）: {DriveLogText.CommandFailure(failure, DriveLogText.StopMotor)}");
        }

        /// <summary>排他アクセス中は Windows から取り出しの通知が来ないため、1秒ごとにドライブに尋ねる</summary>
        private async Task PollMediaAsync(string driveName, CancellationToken token)
        {
            while (IsHolding(driveName))
            {
                await Task.Delay(1000, token);
                var status = await Task.Run(_bridge.PollExclusiveMediaStatus);
                token.ThrowIfCancellationRequested();
                switch (status)
                {
                    case MediaStatus.Removed:
                        AddLog("物理操作によるディスクの取り出しを検出しました。");
                        ReleaseHeldSession();
                        ClearDisc();
                        await RefreshDrivesAsync();
                        return;
                    case MediaStatus.EjectRequested:
                        AddLog("ドライブの物理イジェクトボタン押下を検出しました。イジェクトを実行します...");
                        try { await EjectAsync(); }
                        catch (CDReaderException e) { AddLog($"エラー: {e.Message}"); }
                        return;
                    case MediaStatus.Unavailable:
                        return; // この問い合わせに対応していないドライブ
                }
            }
        }

        // MARK: - CD スキャン

        /// <summary>ボタン操作による再スキャン。失敗したらエラーダイアログを出す</summary>
        public async void StartScan()
        {
            if (IsBusy) return;
            try { await ScanAsync(); }
            catch (CDReaderException e) { ErrorOccurred?.Invoke(e.Message); }
        }

        /// <summary>自動のスキャン。失敗してもダイアログは出さない（理由はログに残る）</summary>
        private async Task<bool> TryScanAsync()
        {
            try
            {
                await ScanAsync();
                return true;
            }
            catch (CDReaderException)
            {
                return false;
            }
        }

        private async Task ScanAsync()
        {
            CancelIdleTasks();
            bool wasAutoScanning = IsAutoScanning;
            RipCompletedWithFailure = null;
            IsAutoScanning = true;
            Changed();
            try
            {
                await ScanCoreAsync();
            }
            catch (CDReaderException e)
            {
                AddLog($"エラー: {e.Message}");
                throw;
            }
            finally
            {
                IsAutoScanning = wasAutoScanning;
                Changed();
            }
        }

        private async Task ScanCoreAsync()
        {
            if (_bridge.IsInExclusiveSession)
            {
                string held = _heldDriveName;
                AddLog("排他アクセスを一時解放し、ドライブの再認識を待機しています...");
                _isReleasingForRescan = true;
                try
                {
                    ReleaseHeldSession();
                    await Task.Run(() => CDReaderEngine.WaitForDisc(held, null, CancellationToken.None, drivesWithDisc: DrivesWithDisc));
                }
                finally
                {
                    _isReleasingForRescan = false;
                }
            }

            await RefreshDrivesAsync();
            var drive = SelectedDrive ?? throw new CDReaderException(CDReaderError.NoDriveFound);
            if (!drive.HasDisc)
            {
                ClearDisc();
                throw new CDReaderException(CDReaderError.NoDiscInSelectedDrive, drive.DisplayName);
            }

            AddLog($"CDスキャンを開始します... (ドライブ: {drive.DisplayName})");
            var scan = await Task.Run(() => CDReaderEngine.ScanDisc(_bridge, drive.Name));
            if (scan == null) throw new CDReaderException(CDReaderError.CannotOpenDrive);
            SetC2Supported(scan.DriveDetails.IsC2Supported);
            if (!scan.HasTracks) throw new CDReaderException(CDReaderError.TocReadFailed);
            foreach (string line in DriveLogText.DriveSummary(scan, drive.DisplayName, drive.Name, AvailableReadModes)) AddLog(line);

            var lbas = scan.Toc.Lbas;
            ClearDisc();
            _leadOutLba = lbas.Last();
            _tracks = Enumerable.Range(0, lbas.Count - 1).Select(i => new TrackInfo(
                i + 1,
                lbas[i],
                lbas[i + 1] >= lbas[i] ? lbas[i + 1] - lbas[i] : 0,
                PreEmphasisStatuses.From(i < scan.Toc.PreEmphasisFlags.Count ? scan.Toc.PreEmphasisFlags[i] : null))).ToList();
            IsDiskInserted = true;
            IsC2InfoUnavailable = false;

            AddLog($"CDスキャン成功: {_tracks.Count}個のトラックを検出しました (Lead-Out LBA: {_leadOutLba}, プレギャップスキャン未完了)。");
            AddLog("[TOCトラック構成一覧]");
            foreach (var t in _tracks)
                AddLog($"  Track {t.TrackNumber:00}: LBA {t.StartLba,6} 〜 {t.StartLba + t.SectorCount,6} | 長さ: {SectorsText(t.SectorCount)} | プリエンファシス(TOC): {t.TocPreEmphasis.DisplayText()}");

            var failure = await HoldExclusiveAccessAsync(drive.Name);
            if (failure != null) AddLog($"  └ [注意] 排他アクセスの事前取得をスキップしました: {DriveLogText.ExclusiveSessionFailure(failure, drive.Name)}");
            ScheduleIdleTasks(drive.Name);
        }

        private static string SectorsText(uint sectors) => $"{sectors / 4500:00}:{sectors / 75 % 60:00}.{sectors % 75:00} ({sectors}セクタ)";

        // MARK: - イジェクト

        /// <summary>ボタン操作によるイジェクト。失敗したらエラーダイアログを出す</summary>
        public async void StartEject()
        {
            if (IsBusy) return;
            try { await EjectAsync(); }
            catch (CDReaderException e) { ErrorOccurred?.Invoke(e.Message); }
        }

        private async Task EjectAsync()
        {
            CancelIdleTasks();
            AddLog("ディスクのイジェクトを要求しました。");
            string driveName = _selectedDriveName ?? throw new CDReaderException(CDReaderError.NoDriveFound);
            // 出し終わるまで、ほかの操作とディスクの挿抜の通知を受け付けない
            bool wasAutoScanning = IsAutoScanning;
            IsAutoScanning = true;
            _isReleasingForRescan = true;
            Changed();
            try
            {
                var failure = await Task.Run(() => CDReaderEngine.EjectDisc(_bridge, driveName));
                ReleaseHeldSession();
                if (failure != null)
                {
                    AddLog($"エラー: ディスクをイジェクトできませんでした: {DriveLogText.EjectFailure(failure)}");
                    throw new CDReaderException(CDReaderError.EjectFailed);
                }
                ClearDisc();
                await RefreshDrivesAsync();
                AddLog("ディスクをイジェクトしました。");
            }
            finally
            {
                _isReleasingForRescan = false;
                IsAutoScanning = wasAutoScanning;
                Changed();
            }
        }

        // MARK: - エンジンとの連携
        //
        // リッピングでもギャップ解析でも、ViewModel は排他アクセスを取るだけで、
        // ドライブの準備から読み出し・後始末までを CDReaderEngine に任せる。その間にドライブを触るのはエンジンだけ。

        /// <summary>エンジンの処理を別のスレッドで動かし、通知されたイベントを順番どおりに画面へ反映する</summary>
        private async Task<TResult> RunEngineAsync<TEvent, TResult>(Action<TEvent> apply, Func<Action<TEvent>, TResult> work)
        {
            // 画面のスレッドには届いた順に渡される。await の続きも同じ列に並ぶので、戻ったときには全部反映し終わっている
            var context = SynchronizationContext.Current;
            var task = Task.Run(() => work(e => context.Post(_ => apply(e), null)));
            _engineTask = task;
            return await task;
        }

        /// <summary>いまのトラックリストと設定から、トラックごとの読み出し範囲と分け方を決める</summary>
        private List<RipTrackPlan> MakeTrackPlans()
        {
            var plans = RipPlanner.MakeTrackPlans(TrackLbas(), _tracks.Select(t => t.PregapSectors).ToList(), PregapMode);
            return SplitsByIndex ? plans.Zip(_tracks, (plan, track) => plan with { SplitIndexes = track.Indexes }).ToList() : plans;
        }

        // MARK: - リッピング

        public async void StartRipping(string folder)
        {
            if (!CanStart || _tracks.Count == 0) return;
            var encoder = CreateEncoder();
            AddLog($"リッピングを開始します (保存先: {folder}, 出力: {encoder.FormatName}, 読み出し: {DriveLogText.ReadModeName(ReadMode)}, ギャップ: {(PregapMode == PregapMode.Keep ? "除去しない" : "除去する")}, 速度: {SpeedLabel(ReadSpeed)}{(HasIndexes && SplitsByIndex ? ", インデックスに分割" : "")})");

            CancelIdleTasks();
            _ripCancellation = new CancellationTokenSource();
            IsRipping = true;
            RipCompletedWithFailure = null;
            IsC2InfoUnavailable = false;
            _trackStatuses = _tracks.ToDictionary(t => t.TrackNumber, _ => new TrackProcessStatus(TrackProcessKind.Waiting));
            Changed();

            string error = null;
            var stopwatch = Stopwatch.StartNew();
            try
            {
                var failedTracks = await RipAsync(folder, encoder, _ripCancellation.Token);
                RipCompletedWithFailure = failedTracks.Count > 0;
                AddLog($"CDリッピングが完了しました。 (総所要時間: {stopwatch.Elapsed:h\\:mm\\:ss})");
                if (failedTracks.Count > 0)
                    AddLog($"⚠️ 以下のトラックは読み込みに失敗し、ファイルが作成されませんでした: {string.Join(", ", failedTracks.Select(t => $"Track {t}"))}");
            }
            catch (OperationCanceledException)
            {
                AddLog("リッピングがユーザーによってキャンセルされました。");
            }
            catch (Exception e) when (e is CDReaderException or IOException or UnauthorizedAccessException or OutOfMemoryException)
            {
                AddLog($"リッピングエラー: {e.Message}{(e.InnerException == null ? "" : $" ({e.InnerException.Message})")}");
                error = e.Message;
            }

            IsRipping = false;
            _ripCancellation = null;
            // 結果の ✓ / ✗ は終わったあとも残し、順番待ちと読み込み中（中止・エラー時）だけ消す
            _trackStatuses = _trackStatuses.Where(s => s.Value.IsFinished).ToDictionary(s => s.Key, s => s.Value);
            Changed();
            if (_selectedDriveName != null) ScheduleIdleTasks(_selectedDriveName);
            if (error != null) ErrorOccurred?.Invoke(error);
        }

        private async Task<List<int>> RipAsync(string folder, IAudioTrackEncoder encoder, CancellationToken token)
        {
            await RecoverFromReconnectionAsync(token);
            string driveName = _selectedDriveName ?? throw new CDReaderException(CDReaderError.NoDriveFound);

            var failure = await HoldExclusiveAccessAsync(driveName);
            if (failure != null)
            {
                AddLog($"  └ [エラー] 排他アクセスセッションの開始に失敗しました: {DriveLogText.ExclusiveSessionFailure(failure, driveName)}");
                throw new CDReaderException(CDReaderError.CannotOpenDrive);
            }
            token.ThrowIfCancellationRequested();

            var job = new RipJob
            {
                Tracks = MakeTrackPlans(),
                LeadOutLba = _leadOutLba,
                RequestedReadMode = ReadMode,
                ReadSpeed = ReadSpeed,
                Encoder = encoder,
                DestinationFolder = folder,
                FileNaming = FileNaming
            };
            return await RunEngineAsync<RipEvent, List<int>>(e => ApplyRipEvent(e, job), emit => CDReaderEngine.Rip(job, _bridge, emit, token));
        }

        private void ApplyRipEvent(RipEvent e, RipJob job)
        {
            foreach (string line in DriveLogText.Rip(e, job)) AddLog(line);
            switch (e)
            {
                case RipEvent.ReadMethodDecided d:
                    SetC2Supported(d.Method.IsC2Supported);
                    break;
                case RipEvent.TrackStarted t:
                    _trackStatuses[t.Plan.TrackNumber] = new TrackProcessStatus(TrackProcessKind.Reading);
                    break;
                case RipEvent.TrackProgress p:
                    _trackStatuses[job.Tracks[p.Index].TrackNumber] = new TrackProcessStatus(TrackProcessKind.Reading, p.Fraction);
                    SyncRows(); // 変わるのは進捗の1か所だけなので、画面全体は更新しない
                    return;
                case RipEvent.TrackRead { Event: TrackReadEvent.C2Unavailable }:
                    IsC2InfoUnavailable = true;
                    break;
                case RipEvent.TrackFinished f:
                    _trackStatuses[f.TrackNumber] = TrackProcessStatus.FromResult(f.Result);
                    break;
                default:
                    return;
            }
            Changed();
        }

        public void CancelRipping()
        {
            if (_ripCancellation == null) return;
            AddLog("キャンセル要求を送信しました...");
            _ripCancellation.Cancel();
        }

        // MARK: - ギャップ解析

        public async void StartPregapScan()
        {
            if (!CanStart) return;
            CancelIdleTasks();
            _pregapCancellation = new CancellationTokenSource();
            IsScanningPregap = true;
            RipCompletedWithFailure = null;
            ResetPregapAnalysis();
            Changed();

            string error = null;
            try
            {
                await PregapScanAsync(_pregapCancellation.Token);
                IsPregapScanned = true;
                PregapMode = PregapMode.Remove;
                AddLog("プレギャップの精密解析が正常に完了しました。プレギャップ設定を「除去する」に自動設定しました。");
            }
            catch (OperationCanceledException)
            {
                ResetPregapAnalysis();
                AddLog("プレギャップ解析がユーザーによってキャンセルされました。");
            }
            catch (CDReaderException e)
            {
                ResetPregapAnalysis();
                AddLog($"プレギャップ解析エラー: {e.Message}");
                error = e.Message;
            }

            IsScanningPregap = false;
            _analyzingTrack = null;
            _pregapCancellation = null;
            Changed();
            if (_selectedDriveName != null) ScheduleIdleTasks(_selectedDriveName);
            if (error != null) ErrorOccurred?.Invoke(error);
        }

        /// <summary>読み取り中のトラックが終わるまでは解析中のままにし、後始末は StartPregapScan に任せる</summary>
        public void CancelPregapScan()
        {
            if (_pregapCancellation == null) return;
            AddLog("プレギャップ解析のキャンセル要求を送信しました...");
            _pregapCancellation.Cancel();
        }

        /// <summary>全トラックを解析していない状態に戻す（解析の開始時・中止時・エラー時）</summary>
        private void ResetPregapAnalysis()
        {
            IsPregapScanned = false;
            PregapMode = PregapMode.Keep;
            _tracks = _tracks.Select(t => t.WithoutPregapAnalysis()).ToList();
        }

        private async Task PregapScanAsync(CancellationToken token)
        {
            await RecoverFromReconnectionAsync(token);
            string driveName = _selectedDriveName ?? throw new CDReaderException(CDReaderError.NoDriveFound);

            // 取れなくても、エンジンがドライブを開いて解析する
            var failure = await HoldExclusiveAccessAsync(driveName);
            if (failure != null) AddLog($"  └ [注意] 排他アクセスを取得できませんでした: {DriveLogText.ExclusiveSessionFailure(failure, driveName)}");

            var starts = _tracks.Select(t => t.StartLba).ToList();
            uint leadOut = _leadOutLba;
            await RunEngineAsync<PregapScanEvent, bool>(ApplyPregapScanEvent, emit =>
            {
                CDReaderEngine.ScanPregaps(starts, leadOut, _bridge, driveName, emit, token);
                return true;
            });
            LogPregapSummary();
        }

        private void ApplyPregapScanEvent(PregapScanEvent e)
        {
            foreach (string line in DriveLogText.PregapScan(e, _tracks.Count)) AddLog(line);
            switch (e)
            {
                case PregapScanEvent.TrackStarted t:
                    _analyzingTrack = t.TrackNumber;
                    break;
                case PregapScanEvent.IndexesFinished i when i.Scan.Indexes.Count > 0:
                    _tracks[i.TrackNumber - 1] = _tracks[i.TrackNumber - 1] with { Indexes = i.Scan.Indexes };
                    break;
                case PregapScanEvent.TrackFinished t:
                    int index = t.TrackNumber - 1;
                    _tracks[index] = _tracks[index] with
                    {
                        PregapSectors = t.Pregap.Sectors,
                        IsPregapUnreadable = t.Pregap.IsUnreadable,
                        FirstSectorPreEmphasis = PreEmphasisStatuses.From(t.Scan?.FirstSectorPreEmphasis)
                    };
                    if (index > 0) _tracks[index - 1] = _tracks[index - 1] with { TrailingPregapSectors = t.Pregap.Sectors };
                    break;
            }
            Changed();
        }

        private void LogPregapSummary()
        {
            AddLog("========================================");
            AddLog($"[トラック＆ギャップ構成サマリー] (全{_tracks.Count}トラック / Lead-Out LBA: {_leadOutLba})");
            foreach (var t in _tracks)
            {
                uint end = t.StartLba + t.SectorCount;
                AddLog($"Track {t.TrackNumber:00}: TOC=[{t.StartLba}..{end}] ({SectorsText(t.SectorCount)})");
                AddLog($"  - 自身Index00: {t.PregapSectors}セクタ / 次Track Index00: {t.TrailingPregapSectors}セクタ");
                AddLog($"  - プリエンファシス: TOC={t.TocPreEmphasis.DisplayText()}, 先頭セクタ={t.FirstSectorPreEmphasis.DisplayText()}");
                if (t.Indexes.Count > 0)
                    AddLog($"  - インデックス: {string.Join(", ", t.Indexes.Select(i => $"{i.Number:00}=LBA {i.StartLba} ({TrackInfo.TimeText(i.SectorCount / 75)})"))}");
            }
            AddLog("========================================");
        }

        // MARK: - 終了

        /// <summary>アプリの終了時に、実行中の処理を止め、取り出しロックと排他アクセスを必ず解除する</summary>
        public void PrepareForTermination()
        {
            _ripCancellation?.Cancel();
            _pregapCancellation?.Cancel();
            CancelMediaInsert();
            CancelIdleTasks();
            // 書きかけのファイルを片付け終わるまで待つ（1回の読み出しのタイムアウトより少し長く）
            try { _engineTask?.Wait(TimeSpan.FromSeconds(15)); }
            catch (AggregateException) { }
            _bridge.Dispose();
        }
    }
}
