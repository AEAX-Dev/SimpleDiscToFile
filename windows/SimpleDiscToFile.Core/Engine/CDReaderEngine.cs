//
//  CDReaderEngine.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;
using SimpleDiscToFile.Drive;
using SimpleDiscToFile.Encoders;

namespace SimpleDiscToFile.Engine
{
    /// <summary>CD スキャンで読み取れた事実</summary>
    public sealed class DiscScan
    {
        public DriveDetails DriveDetails;
        /// <summary>TOC を読めなければ null</summary>
        public DiscToc Toc;
        public QFormatEvidence QFormat;
        public QScanMode QScanMode;

        public bool HasTracks => Toc != null && Toc.Lbas.Count >= 2;
    }

    /// <summary>ディスクを出せなかった理由</summary>
    /// <param name="Command">ドライブへの直接の命令が失敗した理由（排他アクセスを持っておらず、命令しなかったときは null）</param>
    /// <param name="WindowsError">Windows の機能で出そうとしたときの Win32 エラー</param>
    public sealed record EjectFailure(DriveCommandFailure Command, int WindowsError);

    /// <summary>ギャップ解析中に起きたこと。値だけを持ち、文章は持たない</summary>
    public abstract record PregapScanEvent
    {
        /// <summary>排他アクセスを使って解析を始め、ディスクを回し始めた</summary>
        public sealed record SpinUpStarted : PregapScanEvent;
        /// <param name="Failure">成功なら null（失敗しても、読み出しで自動的に回ることがあるので解析は続ける）</param>
        public sealed record SpinUpFinished(DriveCommandFailure Failure) : PregapScanEvent;
        public sealed record TrackStarted(int TrackNumber, uint StartLba) : PregapScanEvent;
        /// <param name="Scan">読み取れた事実（ドライブが開かれておらず解析できなかったとき null）</param>
        public sealed record TrackFinished(int TrackNumber, PregapLength Pregap, PregapScanResult Scan) : PregapScanEvent;
        /// <summary>トラックの中のインデックスを調べ終えた（トラックの終わりを決めるため、次のトラックの TrackFinished より後に届く）</summary>
        public sealed record IndexesFinished(int TrackNumber, IndexScan Scan) : PregapScanEvent;
    }

    /// <summary>ドライブの C2 対応状況から決めた、実際の読み方</summary>
    /// <param name="Mode">RipPlanner.EffectiveReadMode 適用済みの実行モード</param>
    public sealed record RipReadMethod(ReadMode Mode, bool IsC2Supported);

    /// <summary>リッピング中に起きたこと。値だけを持ち、文章は持たない</summary>
    public abstract record RipEvent
    {
        public sealed record SpinUpStarted : RipEvent;
        /// <summary>回し始める命令を終え、回転が安定するまで待つ</summary>
        /// <param name="Failure">成功なら null（失敗しても、読み出しで自動的に回ることがあるので同じだけ待って続ける）</param>
        public sealed record SpinUpFinished(DriveCommandFailure Failure, double WaitSeconds) : RipEvent;
        /// <summary>読み込み速度を設定できなかった（今の速度のまま続ける）</summary>
        public sealed record ReadSpeedNotSet(DriveCommandFailure Failure, int Speed) : RipEvent;
        public sealed record ReadMethodDecided(RipReadMethod Method) : RipEvent;
        /// <param name="Index">0 始まり</param>
        public sealed record TrackStarted(int Index, RipTrackPlan Plan) : RipEvent;
        /// <param name="Fraction">トラック内の進捗（0.0〜1.0）</param>
        public sealed record TrackProgress(int Index, double Fraction) : RipEvent;
        public sealed record TrackRead(int TrackNumber, TrackReadEvent Event) : RipEvent;
        public sealed record EncodingStarted(int PcmByteCount) : RipEvent;
        public sealed record EncodingFinished(double Seconds) : RipEvent;
        /// <param name="Result">読み込みに失敗し、ファイルを作らなかったら null</param>
        public sealed record TrackFinished(int Index, int TrackNumber, SavedTrack Result) : RipEvent;
    }

    /// <summary>保存できたトラックの結果</summary>
    public sealed record SavedTrack(IReadOnlyList<string> FileNames, TrackReadStats Stats, RipReadMethod Method);

    /// <summary>1回のリッピングで読むトラックと、読み方・出力先の指定</summary>
    public sealed class RipJob
    {
        public IReadOnlyList<RipTrackPlan> Tracks;
        public uint LeadOutLba;
        /// <summary>画面で選ばれた読み出しモード（実際のモードは、ドライブの C2 対応状況を調べてから決める）</summary>
        public ReadMode RequestedReadMode = ReadMode.Standard;
        /// <summary>読み込み速度（倍速数。0xFFFF は最大）</summary>
        public int ReadSpeed = 0xFFFF;
        public IAudioTrackEncoder Encoder;
        public string DestinationFolder;
        public TrackFileNaming FileNaming = new();
    }

    /// <summary>
    /// トラックを読んで検証し、ファイルに書き出す。CD スキャンの読み取りと、全トラックのギャップ解析も行う。
    /// 画面には触らず、進捗と起きたことの値だけを emit で通知する。
    /// どのメソッドも終わるまで戻らないので、画面のスレッド以外で呼ぶこと。中止されたら OperationCanceledException を投げる
    /// </summary>
    public static class CDReaderEngine
    {
        // MARK: - CD スキャン

        /// <summary>ドライブを開いて機種と TOC を読み、Q サブチャネルの読み方を調べて閉じる。開けなければ null を返す</summary>
        public static DiscScan ScanDisc(CDReaderBridge bridge, string driveName)
        {
            if (!bridge.OpenDrive(driveName)) return null;
            try
            {
                var scan = new DiscScan { DriveDetails = bridge.GetDriveDetails(), Toc = bridge.ReadToc() };
                if (scan.HasTracks) bridge.ProbeQSubchannelCapabilities();
                scan.QFormat = bridge.QFormat;
                scan.QScanMode = bridge.ScanMode;
                return scan;
            }
            finally
            {
                bridge.CloseDrive();
            }
        }

        public static List<string> DrivesWithDisc() =>
            CDReaderBridge.FindOpticalDrives().Where(d => d.HasDisc).Select(d => d.Name).ToList();

        /// <summary>
        /// 排他アクセスを手放したあとや、ドライブが接続し直されたあとに、Windows がディスクを認識し直すまで待つ（最長でおよそ15秒）。
        /// 接続し直されるとドライブ文字が変わることがあるので、otherDrives（もともと接続されていた別のドライブ）以外ならそのドライブとみなす
        /// </summary>
        /// <returns>ディスクが見えたドライブ。見つからなければ null</returns>
        public static string WaitForDisc(string driveName, IReadOnlyCollection<string> otherDrives, CancellationToken cancellation,
            int retryMilliseconds = 300, Func<List<string>> drivesWithDisc = null)
        {
            drivesWithDisc ??= DrivesWithDisc;
            for (int i = 0; i < 50; i++)
            {
                cancellation.ThrowIfCancellationRequested();
                var found = drivesWithDisc();
                if (found.Contains(driveName)) return driveName;
                if (otherDrives != null && found.FirstOrDefault(d => !otherDrives.Contains(d)) is string newName) return newName;
                cancellation.WaitHandle.WaitOne(retryMilliseconds);
            }
            return null;
        }

        // MARK: - イジェクト

        /// <summary>
        /// ディスクを出す。排他アクセスを持っていればドライブに直接命令し、持っていないか失敗したら Windows の機能で出す。
        /// 排他アクセスは、出せたかどうかに関わらず手放す。出せたら null を返す
        /// </summary>
        public static EjectFailure EjectDisc(CDReaderBridge bridge, string driveName, Func<string, int> ejectWithWindows = null)
        {
            DriveCommandFailure commandFailure = null;
            if (bridge.IsInExclusiveSession)
            {
                commandFailure = bridge.EjectExclusive();
                bridge.EndExclusiveSession();
                if (commandFailure == null) return null;
                // 排他アクセスを手放した直後は Windows がディスクを認識し直すので、少し待つ
                Thread.Sleep(500);
            }
            int error = (ejectWithWindows ?? CDReaderBridge.EjectWithWindows)(driveName);
            return error == 0 ? null : new EjectFailure(commandFailure, error);
        }

        // MARK: - ギャップ解析

        /// <summary>
        /// 全トラックのギャップを順に解析し、1トラックごとの結果を emit で通知する。
        /// 排他アクセスを持っていればそれを使い、持っていなければドライブを開いて読む。
        /// 読めないトラックがあっても次へ進む。中止されたら、読み取り中のトラックの結果は通知しない。
        /// トラックの中のインデックスは、トラックの終わり（次の曲のギャップの手前）が決まってから調べる
        /// </summary>
        public static void ScanPregaps(IReadOnlyList<uint> startLbas, uint leadOutLba, CDReaderBridge bridge, string driveName,
            Action<PregapScanEvent> emit, CancellationToken cancellation)
        {
            cancellation.ThrowIfCancellationRequested();
            bool usesExclusiveAccess = bridge.IsInExclusiveSession;
            if (!usesExclusiveAccess && !bridge.OpenDrive(driveName)) throw new CDReaderException(CDReaderError.CannotOpenDrive);
            try
            {
                if (usesExclusiveAccess)
                {
                    emit(new PregapScanEvent.SpinUpStarted());
                    // 読んでいる間に、ドライブ本体のボタンでディスクが出ないようにする
                    bridge.SetMediumRemovalPrevented(true);
                    var failure = bridge.SetMotorRunning(true);
                    bridge.ResetQSubchannelScanState();
                    cancellation.ThrowIfCancellationRequested();
                    emit(new PregapScanEvent.SpinUpFinished(failure));
                }

                void ScanIndexes(int trackNumber, uint endLba)
                {
                    var scan = IndexFinder.Find(trackNumber, startLbas[trackNumber - 1], endLba, lba =>
                    {
                        cancellation.ThrowIfCancellationRequested();
                        return QPosition.Parse(bridge.ReadQSubchannel(lba), bridge.QFormat?.IsBcd ?? true, lba);
                    });
                    cancellation.ThrowIfCancellationRequested();
                    emit(new PregapScanEvent.IndexesFinished(trackNumber, scan));
                }

                for (int i = 0; i < startLbas.Count; i++)
                {
                    cancellation.ThrowIfCancellationRequested();
                    int trackNumber = i + 1;
                    uint start = startLbas[i];
                    emit(new PregapScanEvent.TrackStarted(trackNumber, start));
                    var scan = bridge.DetectPregap(trackNumber, start);
                    // 読み取り中に中止されたら、このトラックの結果は使わない（最後のトラックでも完了扱いにしない）
                    cancellation.ThrowIfCancellationRequested();
                    var pregap = RipPlanner.ResolvePregap(trackNumber, scan);
                    emit(new PregapScanEvent.TrackFinished(trackNumber, pregap, scan));
                    if (i > 0) ScanIndexes(i, start >= pregap.Sectors ? start - pregap.Sectors : start);
                }
                if (startLbas.Count > 0) ScanIndexes(startLbas.Count, leadOutLba);
            }
            finally
            {
                if (usesExclusiveAccess) bridge.SetMediumRemovalPrevented(false);
                else bridge.CloseDrive();
            }
        }

        // MARK: - リッピング

        /// <summary>
        /// リッピングを準備から最後まで実行し、読み込みに失敗したトラック番号の一覧を返す。
        /// 排他アクセスを取ってから呼ぶこと。中止や失敗で抜けるときも、取り出しのロックは必ず外す
        /// </summary>
        /// <param name="spinUpWaitSeconds">回し始めてから回転が安定するまで待つ秒数（テストで短くするための引数）</param>
        public static List<int> Rip(RipJob job, CDReaderBridge bridge, Action<RipEvent> emit, CancellationToken cancellation, double spinUpWaitSeconds = 3)
        {
            cancellation.ThrowIfCancellationRequested();
            try
            {
                emit(new RipEvent.SpinUpStarted());
                // 読んでいる間に、ドライブ本体のボタンでディスクが出ないようにする
                bridge.SetMediumRemovalPrevented(true);
                emit(new RipEvent.SpinUpFinished(bridge.SetMotorRunning(true), spinUpWaitSeconds));
                cancellation.WaitHandle.WaitOne(TimeSpan.FromSeconds(spinUpWaitSeconds));
                cancellation.ThrowIfCancellationRequested();

                if (bridge.SetReadSpeed(job.ReadSpeed) is { } speedFailure) emit(new RipEvent.ReadSpeedNotSet(speedFailure, job.ReadSpeed));

                bool isC2Supported = bridge.CheckC2Support();
                var method = new RipReadMethod(RipPlanner.EffectiveReadMode(job.RequestedReadMode, isC2Supported), isC2Supported);
                emit(new RipEvent.ReadMethodDecided(method));
                return RipTracks(job, method, bridge, emit, cancellation);
            }
            finally
            {
                bridge.SetMediumRemovalPrevented(false);
            }
        }

        /// <summary>
        /// 決まった読み方で全トラックを読み出して保存する。
        /// ファイルは保存先の中の隠しフォルダに書き出し、トラックの分がすべて完成してから移す（同名のファイルがあれば置き換える）。
        /// 読み込みの失敗・中止・エンコード失敗のときは、保存先の同名のファイルに触らない
        /// </summary>
        public static List<int> RipTracks(RipJob job, RipReadMethod method, ISectorReader reader, Action<RipEvent> emit, CancellationToken cancellation)
        {
            var trackReader = TrackReader.Create(method.Mode, method.IsC2Supported);
            var failedTracks = new List<int>();

            for (int i = 0; i < job.Tracks.Count; i++)
            {
                cancellation.ThrowIfCancellationRequested();
                int index = i;
                var plan = job.Tracks[i];
                emit(new RipEvent.TrackStarted(index, plan));

                var stats = new TrackReadStats();
                var pcm = trackReader.ReadTrack(new TrackReadContext
                {
                    Plan = plan,
                    LeadOutLba = job.LeadOutLba,
                    Reader = reader,
                    Report = e => emit(new RipEvent.TrackRead(plan.TrackNumber, e)),
                    Progress = fraction => emit(new RipEvent.TrackProgress(index, fraction)),
                    Cancellation = cancellation
                }, stats);

                if (pcm == null)
                {
                    failedTracks.Add(plan.TrackNumber);
                    emit(new RipEvent.TrackProgress(index, 1));
                    emit(new RipEvent.TrackFinished(index, plan.TrackNumber, null));
                    continue;
                }

                emit(new RipEvent.EncodingStarted(pcm.Length));
                var stopwatch = Stopwatch.StartNew();
                var files = plan.OutputFiles(job.FileNaming, job.Encoder.FileExtension);
                SaveFiles(job, files, pcm, cancellation);
                emit(new RipEvent.EncodingFinished(stopwatch.Elapsed.TotalSeconds));
                emit(new RipEvent.TrackFinished(index, plan.TrackNumber, new SavedTrack(files.Select(f => f.Name).ToList(), stats, method)));
            }
            return failedTracks;
        }

        private static void SaveFiles(RipJob job, List<OutputFile> files, byte[] pcm, CancellationToken cancellation)
        {
            // 保存先と同じボリュームに作るので、完成したファイルの移動はすぐ終わる
            var workFolder = Directory.CreateDirectory(Path.Combine(job.DestinationFolder, ".SimpleDiscToFile-" + Guid.NewGuid().ToString("N")));
            try
            {
                workFolder.Attributes |= FileAttributes.Hidden;
                foreach (var file in files)
                {
                    cancellation.ThrowIfCancellationRequested();
                    var range = new ArraySegment<byte>(pcm, file.StartSector * RipPlanner.BytesPerSector, file.SectorCount * RipPlanner.BytesPerSector);
                    job.Encoder.Encode(range, Path.Combine(workFolder.FullName, file.Name), cancellation);
                }
                cancellation.ThrowIfCancellationRequested();
                foreach (var file in files)
                {
                    string destination = Path.Combine(job.DestinationFolder, file.Name);
                    if (!MoveFileEx(Path.Combine(workFolder.FullName, file.Name), destination, MoveFileReplaceExisting))
                        throw new IOException($"{new Win32Exception(Marshal.GetLastWin32Error()).Message} ({destination})");
                }
            }
            finally
            {
                try { workFolder.Delete(recursive: true); }
                catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Debug.WriteLine($"[CDReaderEngine] {e.Message}"); }
            }
        }

        private const uint MoveFileReplaceExisting = 1;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool MoveFileEx(string source, string destination, uint flags);
    }
}
