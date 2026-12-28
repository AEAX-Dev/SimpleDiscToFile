//
//  TrackReaders.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;

namespace SimpleDiscToFile.Engine
{
    /// <summary>1回のセクタ読み出し結果</summary>
    /// <param name="Data">読み出した RAW データ（2352 バイト × セクタ数）</param>
    /// <param name="C2ErrorCount">ドライブが報告した C2 エラー数（C2 監視なしの読み出しでは常に 0）</param>
    /// <param name="C2ErrorOffsets">C2 エラーが報告されたセクタの、読み出し先頭からのオフセット（空のときは位置不明）</param>
    /// <param name="IsC2Unavailable">C2 情報を要求したのに取得できなかった（エラーがないという意味ではない）</param>
    public sealed record SectorReadResult(byte[] Data, int C2ErrorCount, IReadOnlyCollection<int> C2ErrorOffsets, bool IsC2Unavailable);

    /// <summary>
    /// リッピングエンジンがドライブからセクタを読むための窓口。実機では CDReaderBridge、テストでは偽物を渡す。
    /// リッピング中はエンジンだけがドライブを触る（ViewModel 側のトレイ確認などは IsRipping を見て手を出さないこと）
    /// </summary>
    public interface ISectorReader
    {
        /// <summary>読み出しに失敗した場合は null を返す</summary>
        SectorReadResult ReadSectors(uint lba, int count, bool c2);
    }

    /// <summary>1トラック読み出し中の統計（完了ログ用）</summary>
    public sealed record TrackReadStats
    {
        /// <summary>C2 監視モード: 再読み込みで C2=0 を確認して採用したセクタ数</summary>
        public int C2ClearedCount { get; set; }
        /// <summary>C2 監視・標準モード: C2 が消えず多数決で採用したセクタ数</summary>
        public int C2MajorityCount { get; set; }
        /// <summary>2パス比較モード: 3回目の読み込みと多数決で確定したセクタ数</summary>
        public int MajorityRecoveredCount { get; set; }
        /// <summary>C2 監視モード: ドライブから C2 情報を取得できない読み出しがあった</summary>
        public bool IsC2Unavailable { get; set; }

        /// <summary>読み方によらず、多数決で決めたセクタ数</summary>
        public int MajoritySectorCount => C2MajorityCount + MajorityRecoveredCount;
    }

    /// <summary>1トラックの読み出し中に起きたこと。値だけを持ち、文章は持たない</summary>
    public abstract record TrackReadEvent
    {
        /// <summary>読み出しに失敗した（Pass は2パス比較のときだけ、何回目の読み込みか）。トラックは失敗</summary>
        public sealed record ReadFailed(uint Lba, int? Pass) : TrackReadEvent;
        /// <summary>読み込んだデータの大きさが足りない。トラックは失敗</summary>
        public sealed record DataSizeMismatch : TrackReadEvent;

        // 2パス比較
        public sealed record PassStarted(int Pass) : TrackReadEvent;
        /// <summary>1回目と2回目が一致しなかったため、Lba から RereadCount セクタの3回目を読み込む</summary>
        public sealed record PassesDiffer(uint Lba, int RereadCount) : TrackReadEvent;
        /// <summary>3回目のまとめ読みに失敗したため、Lba だけを読み直す</summary>
        public sealed record BatchRereadFailed(uint Lba, int Count) : TrackReadEvent;
        /// <summary>3回目の読み込みに失敗した。トラックは失敗</summary>
        public sealed record RereadFailed(uint Lba) : TrackReadEvent;
        public sealed record RereadMatched(uint Lba) : TrackReadEvent;
        /// <summary>3回とも一致しなかった。トラックは失敗</summary>
        public sealed record RereadDiffers(uint Lba) : TrackReadEvent;

        // C2 監視
        /// <summary>C2 対応のはずのドライブから、C2 情報を取得できなかった（1トラックにつき1回）</summary>
        public sealed record C2Unavailable(uint Lba) : TrackReadEvent;
        /// <param name="Lbas">エラーのあったセクタ（", " 区切り）</param>
        public sealed record C2Detected(string Lbas, ReadMode Mode) : TrackReadEvent;
        /// <summary>読み直しに失敗した。トラックは失敗</summary>
        public sealed record C2RetryFailed(uint Lba, int Attempt, int MaxAttempts, ReadMode Mode) : TrackReadEvent;
        /// <summary>読み直しで C2 エラーが消えたデータを採用した</summary>
        public sealed record C2Cleared(uint Lba, int Attempt, int MaxAttempts, ReadMode Mode) : TrackReadEvent;
        /// <summary>標準: C2 エラーは消えなかったが、3回のうち一致したデータを採用した</summary>
        public sealed record C2MajorityAdopted(uint Lba) : TrackReadEvent;
        /// <summary>標準: C2 エラーが消えず、3回とも一致しなかった。トラックは失敗</summary>
        public sealed record C2MajorityFailed(uint Lba) : TrackReadEvent;
        /// <summary>高精度: 読み直しても C2 エラーが消えなかった。トラックは失敗</summary>
        public sealed record C2NotCleared(uint Lba, int Attempts) : TrackReadEvent;
    }

    /// <summary>1トラック読み出しに必要な情報と、進捗・起きたことの通知先</summary>
    public sealed class TrackReadContext
    {
        public RipTrackPlan Plan;
        public uint LeadOutLba;
        public ISectorReader Reader;
        /// <summary>一度に読み出すセクタ数</summary>
        public int ChunkSize = 50;
        public Action<TrackReadEvent> Report = _ => { };
        /// <summary>トラック内の進捗（0.0〜1.0）</summary>
        public Action<double> Progress = _ => { };
        public CancellationToken Cancellation;

        public int TotalSectors => Plan.SectorCount;
        public uint LbaAt(int offset) => Plan.StartLba + (uint)offset;

        /// <summary>ドライブのオーディオキャッシュを回避するため、離れた LBA のセクタをダミーリードする</summary>
        public void FlushAudioCache(uint targetLba, int attempt)
        {
            if (RipPlanner.CacheFlushLba(targetLba, LeadOutLba, attempt) is uint lba) Reader.ReadSectors(lba, 1, false);
        }
    }

    /// <summary>「1トラックを読んで検証し PCM を返す」読み出し方式</summary>
    public abstract class TrackReader
    {
        protected const int SectorBytes = RipPlanner.BytesPerSector;

        /// <summary>読み取りエラー・検証失敗なら null を返す（理由は TrackReadEvent で通知済み）。中止されたら例外を投げる</summary>
        public abstract byte[] ReadTrack(TrackReadContext context, TrackReadStats stats);

        /// <param name="mode">RipPlanner.EffectiveReadMode 適用済みのもの</param>
        public static TrackReader Create(ReadMode mode, bool isC2Supported)
        {
            if (isC2Supported) return new C2VerifiedTrackReader(mode);
            return mode == ReadMode.Quick ? new QuickTrackReader() : new TwoPassTrackReader();
        }

        /// <summary>トラック全体を C2 監視なしで1回読む</summary>
        protected static byte[] ReadWhole(TrackReadContext context, int? pass, double progressBase, double progressScale)
        {
            int total = context.TotalSectors;
            var pcm = new byte[total * SectorBytes];
            for (int done = 0; done < total;)
            {
                context.Cancellation.ThrowIfCancellationRequested();
                int count = Math.Min(context.ChunkSize, total - done);
                var result = context.Reader.ReadSectors(context.LbaAt(done), count, false);
                if (result == null)
                {
                    context.Report(new TrackReadEvent.ReadFailed(context.LbaAt(done), pass));
                    return null;
                }
                if (result.Data.Length != count * SectorBytes)
                {
                    context.Report(new TrackReadEvent.DataSizeMismatch());
                    return null;
                }
                Buffer.BlockCopy(result.Data, 0, pcm, done * SectorBytes, result.Data.Length);
                done += count;
                context.Progress(progressBase + progressScale * done / total);
            }
            return pcm;
        }

        /// <summary>2つのセクタの中身が同じか</summary>
        protected static unsafe bool SectorsEqual(byte[] a, int sectorA, byte[] b, int sectorB)
        {
            fixed (byte* pa = &a[sectorA * SectorBytes])
            fixed (byte* pb = &b[sectorB * SectorBytes])
            {
                var x = (ulong*)pa;
                var y = (ulong*)pb;
                for (int i = 0; i < SectorBytes / 8; i++)
                    if (x[i] != y[i]) return false;
                return true;
            }
        }
    }

    /// <summary>C2 非対応 / クイック: 検証なしの1パス読み出し</summary>
    public sealed class QuickTrackReader : TrackReader
    {
        public override byte[] ReadTrack(TrackReadContext context, TrackReadStats stats) => ReadWhole(context, null, 0, 1);
    }

    /// <summary>C2 非対応 / 標準: 2パス比較 + 不一致セクタのみ3回目を読んで多数決</summary>
    public sealed class TwoPassTrackReader : TrackReader
    {
        /// <summary>3回目の読み込みをまとめて行うセクタ数</summary>
        private const int BatchSize = 16;

        public override byte[] ReadTrack(TrackReadContext context, TrackReadStats stats)
        {
            context.Report(new TrackReadEvent.PassStarted(1));
            var pass1 = ReadWhole(context, 1, 0, 0.5);
            if (pass1 == null) return null;
            context.Report(new TrackReadEvent.PassStarted(2));
            var pass2 = ReadWhole(context, 2, 0.5, 0.5);
            if (pass2 == null) return null;

            byte[] third = null;
            int thirdStart = 0, thirdCount = 0;
            for (int offset = 0; offset < context.TotalSectors; offset++)
            {
                if ((offset & 0xFF) == 0) context.Cancellation.ThrowIfCancellationRequested();
                if (SectorsEqual(pass1, offset, pass2, offset)) continue;

                uint lba = context.LbaAt(offset);
                if (third == null || offset >= thirdStart + thirdCount)
                {
                    context.Cancellation.ThrowIfCancellationRequested();
                    thirdStart = offset;
                    third = ReadThird(context, lba, Math.Min(BatchSize, context.TotalSectors - offset), out thirdCount);
                    if (third == null)
                    {
                        context.Report(new TrackReadEvent.RereadFailed(lba));
                        return null;
                    }
                }

                // 1回目と2回目が違うので、3回目と一致したほうが多数決の結果になる
                int inThird = offset - thirdStart;
                if (!SectorsEqual(third, inThird, pass1, offset) && !SectorsEqual(third, inThird, pass2, offset))
                {
                    context.Report(new TrackReadEvent.RereadDiffers(lba));
                    return null;
                }
                Buffer.BlockCopy(third, inThird * SectorBytes, pass1, offset * SectorBytes, SectorBytes);
                stats.MajorityRecoveredCount++;
                context.Report(new TrackReadEvent.RereadMatched(lba));
            }
            return pass1;
        }

        /// <summary>キャッシュを避けて3回目を読む。まとめて読めなければ、先頭の1セクタだけを読み直す</summary>
        private static byte[] ReadThird(TrackReadContext context, uint lba, int batchCount, out int count)
        {
            context.Report(new TrackReadEvent.PassesDiffer(lba, batchCount));
            context.FlushAudioCache(lba, 1);
            count = batchCount;
            var batch = context.Reader.ReadSectors(lba, batchCount, false);
            if (batch != null && batch.Data.Length == batchCount * SectorBytes) return batch.Data;
            if (batchCount == 1) return null;

            context.Report(new TrackReadEvent.BatchRereadFailed(lba, batchCount));
            context.FlushAudioCache(lba, 2);
            count = 1;
            var single = context.Reader.ReadSectors(lba, 1, false);
            return single != null && single.Data.Length == SectorBytes ? single.Data : null;
        }
    }

    /// <summary>
    /// C2 対応: 1パス + C2 監視。C2 エラーのセクタだけキャッシュを回避して読み直す。
    /// 標準は追加2回で、C2=0 が出れば採用、出なければ3回の多数決。
    /// 高精度は最大追加3回で、C2=0 が出なければトラック失敗
    /// </summary>
    public sealed class C2VerifiedTrackReader : TrackReader
    {
        private readonly ReadMode _mode;

        public C2VerifiedTrackReader(ReadMode mode) => _mode = mode == ReadMode.Accurate ? ReadMode.Accurate : ReadMode.Standard;

        public override byte[] ReadTrack(TrackReadContext context, TrackReadStats stats)
        {
            int total = context.TotalSectors;
            var pcm = new byte[total * SectorBytes];
            for (int done = 0; done < total;)
            {
                context.Cancellation.ThrowIfCancellationRequested();
                int count = Math.Min(context.ChunkSize, total - done);
                uint lba = context.LbaAt(done);
                var chunk = context.Reader.ReadSectors(lba, count, true);
                if (chunk == null)
                {
                    context.Report(new TrackReadEvent.ReadFailed(lba, null));
                    return null;
                }
                if (chunk.Data.Length != count * SectorBytes)
                {
                    context.Report(new TrackReadEvent.DataSizeMismatch());
                    return null;
                }
                if (chunk.IsC2Unavailable && !stats.IsC2Unavailable)
                {
                    stats.IsC2Unavailable = true;
                    context.Report(new TrackReadEvent.C2Unavailable(lba));
                }

                Buffer.BlockCopy(chunk.Data, 0, pcm, done * SectorBytes, chunk.Data.Length);
                if (chunk.C2ErrorCount > 0)
                {
                    var offsets = RipPlanner.C2SuspectOffsets(chunk.C2ErrorOffsets, count);
                    context.Report(new TrackReadEvent.C2Detected(string.Join(", ", offsets.Select(o => lba + (uint)o)), _mode));
                    foreach (int offset in offsets)
                    {
                        var resolved = Resolve(context, lba + (uint)offset, pcm, done + offset, stats);
                        if (resolved == null) return null;
                        Buffer.BlockCopy(resolved, 0, pcm, (done + offset) * SectorBytes, SectorBytes);
                    }
                }
                done += count;
                context.Progress((double)done / total);
            }
            return pcm;
        }

        /// <summary>C2 エラーのあったセクタを読み直して、採用するデータを返す。決められなければ null</summary>
        private byte[] Resolve(TrackReadContext context, uint lba, byte[] pcm, int sector, TrackReadStats stats)
        {
            int maxAttempts = _mode == ReadMode.Accurate ? 3 : 2;
            var reads = new List<byte[]>();
            for (int attempt = 1; attempt <= maxAttempts; attempt++)
            {
                context.Cancellation.ThrowIfCancellationRequested();
                context.FlushAudioCache(lba, attempt);
                var retry = context.Reader.ReadSectors(lba, 1, true);
                if (retry == null || retry.Data.Length != SectorBytes)
                {
                    context.Report(new TrackReadEvent.C2RetryFailed(lba, attempt, maxAttempts, _mode));
                    return null;
                }
                if (retry.C2ErrorCount == 0)
                {
                    stats.C2ClearedCount++;
                    context.Report(new TrackReadEvent.C2Cleared(lba, attempt, maxAttempts, _mode));
                    return retry.Data;
                }
                reads.Add(retry.Data);
            }

            if (_mode == ReadMode.Accurate)
            {
                context.Report(new TrackReadEvent.C2NotCleared(lba, maxAttempts));
                return null;
            }
            var adopted = reads.FirstOrDefault(r => SectorsEqual(r, 0, pcm, sector));
            if (adopted == null && SectorsEqual(reads[0], 0, reads[1], 0)) adopted = reads[0];
            if (adopted == null)
            {
                context.Report(new TrackReadEvent.C2MajorityFailed(lba));
                return null;
            }
            stats.C2MajorityCount++;
            context.Report(new TrackReadEvent.C2MajorityAdopted(lba));
            return adopted;
        }
    }
}
