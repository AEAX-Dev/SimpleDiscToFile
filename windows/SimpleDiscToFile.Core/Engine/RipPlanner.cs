//
//  RipPlanner.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Collections.Generic;
using System.Linq;
using SimpleDiscToFile.Drive;

namespace SimpleDiscToFile.Engine
{
    public enum PregapMode { Remove, Keep }

    public enum ReadMode { Quick, Standard, Accurate }

    /// <summary>先頭の文字列とトラック番号のつなぎ方</summary>
    public enum NumberStyle { Space, Plain, Hyphen, Underscore }

    /// <summary>保存するファイルの名前の付け方（先頭の文字列＋トラック番号）</summary>
    public sealed record TrackFileNaming(string Prefix = "Track", NumberStyle NumberStyle = NumberStyle.Space)
    {
        private const string InvalidCharacters = "\\/:*?\"<>|";

        /// <summary>
        /// 拡張子を除いたファイル名。先頭の文字列が空なら、つなぎの文字も付けず番号だけにする。
        /// Windows のファイル名に使えない文字は「-」に置き換える
        /// </summary>
        public string BaseName(int trackNumber)
        {
            string number = trackNumber.ToString("00");
            if (string.IsNullOrWhiteSpace(Prefix)) return number;
            string safePrefix = new(Prefix.Select(c => c < ' ' || InvalidCharacters.IndexOf(c) >= 0 ? '-' : c).ToArray());
            string separator = NumberStyle switch
            {
                NumberStyle.Space => " ",
                NumberStyle.Hyphen => "-",
                NumberStyle.Underscore => "_",
                _ => ""
            };
            return safePrefix + separator + number;
        }
    }

    /// <summary>トラックの中の、1つのインデックスの範囲</summary>
    public sealed record TrackIndex(int Number, uint StartLba, uint SectorCount);

    /// <summary>トラックの末尾に入っている、次の曲のプレギャップ</summary>
    /// <param name="NextTrackStartLba">次の曲の開始位置（INDEX 01）</param>
    /// <param name="SectorCount">プレギャップの長さ（ないときは 0）</param>
    public sealed record TrailingPregap(uint NextTrackStartLba, uint SectorCount);

    /// <summary>保存するファイルと、そこに入れるセクタの範囲（トラックの先頭を 0 とする）</summary>
    public sealed record OutputFile(string Name, int StartSector, int SectorCount);

    /// <summary>リッピング対象トラック1本分の読み出し範囲</summary>
    /// <param name="EndLba">読み出し終了 LBA（この LBA は含まない）</param>
    public sealed record RipTrackPlan(int TrackNumber, uint StartLba, uint EndLba)
    {
        /// <summary>末尾から除く、次の曲のプレギャップ（除去しないモードと最後の曲は null）</summary>
        public TrailingPregap TrailingPregap { get; init; }
        /// <summary>ここに入れたインデックスごとにファイルを分けて保存する（空なら 1 つのファイルにする）</summary>
        public IReadOnlyList<TrackIndex> SplitIndexes { get; init; } = Array.Empty<TrackIndex>();

        public int SectorCount => (int)(EndLba - StartLba);

        /// <summary>分割しても音声は抜けも重なりもなく、最後のファイルはトラックの読み出し終了位置まで入る</summary>
        public List<OutputFile> OutputFiles(TrackFileNaming naming, string fileExtension)
        {
            string baseName = naming.BaseName(TrackNumber);
            if (SplitIndexes.Count == 0) return new() { new($"{baseName}.{fileExtension}", 0, SectorCount) };
            return SplitIndexes.Select((index, i) =>
            {
                int start = (int)(index.StartLba - StartLba);
                int end = i + 1 < SplitIndexes.Count ? (int)(SplitIndexes[i + 1].StartLba - StartLba) : SectorCount;
                return new OutputFile($"{baseName}-{index.Number:00}.{fileExtension}", start, end - start);
            }).ToList();
        }
    }

    /// <summary>ギャップ解析の結果から決めた、アプリで使うギャップの長さ</summary>
    /// <param name="IsUnreadable">ギャップの一部または全部を読み取れなかった（Sectors は代わりの値）</param>
    public sealed record PregapLength(uint Sectors, bool IsUnreadable);

    /// <summary>リッピングの判定・計算をまとめた純粋関数群（ドライブにも画面にも触らない）</summary>
    public static class RipPlanner
    {
        public const int BytesPerSector = 2352;

        /// <summary>1曲目のギャップの規格最小値（2秒）</summary>
        public const uint MinimumFirstTrackPregapSectors = 150;

        /// <summary>ドライブの C2 対応状況から、実際に使う読み出しモードを決める</summary>
        public static ReadMode EffectiveReadMode(ReadMode requested, bool isC2Supported)
        {
            var allowed = isC2Supported ? ReadMode.Accurate : ReadMode.Quick;
            return requested == allowed ? requested : ReadMode.Standard;
        }

        /// <summary>
        /// ギャップ解析の結果から、アプリで使うギャップの長さを決める。
        /// 一部でも読めなければ全部読めなかった場合と同じ扱いにし、1曲目は規格最小値の2秒、それ以外は0（前の曲を削らない）とする
        /// </summary>
        /// <param name="scan">ドライブが開かれておらず解析できなかったとき null</param>
        public static PregapLength ResolvePregap(int trackNumber, PregapScanResult scan)
        {
            bool isFirstTrack = trackNumber == 1;
            // 2曲目以降は INDEX 01 が見つからなくても読み取り失敗とはしない（開始位置のセクタには、曲番号ではなく MCN や ISRC が入っていることがある）
            if (scan == null || scan.UnreadSectorCount != 0 || (isFirstTrack && !scan.Index01Found))
                return new PregapLength(isFirstTrack ? MinimumFirstTrackPregapSectors : 0, true);
            return new PregapLength(isFirstTrack ? Math.Max(scan.SectorCount, MinimumFirstTrackPregapSectors) : scan.SectorCount, false);
        }

        /// <summary>トラックごとの読み出し範囲を作る</summary>
        /// <param name="lbas">各トラックの開始 LBA と、最後にリードアウト</param>
        public static List<RipTrackPlan> MakeTrackPlans(IReadOnlyList<uint> lbas, IReadOnlyList<uint> pregapSectors, PregapMode pregapMode)
        {
            int count = pregapSectors.Count;
            if (lbas.Count < count + 1) throw new ArgumentException("lbas must have one more element than pregapSectors");
            return Enumerable.Range(0, count).Select(i =>
            {
                uint start = lbas[i], next = lbas[i + 1];
                if (pregapMode == PregapMode.Keep || i == count - 1) return new RipTrackPlan(i + 1, start, next);
                uint pregap = pregapSectors[i + 1];
                uint end = next >= pregap ? Math.Max(start, next - pregap) : start;
                return new RipTrackPlan(i + 1, start, end) { TrailingPregap = new TrailingPregap(next, pregap) };
            }).ToList();
        }

        /// <summary>
        /// C2 エラーが出たチャンクで、再読み込みが必要なセクタのオフセットを決める。
        /// ドライブが位置を報告しなかった場合はチャンク全体を疑う
        /// </summary>
        public static SortedSet<int> C2SuspectOffsets(IEnumerable<int> reported, int sectorCount)
        {
            var offsets = new SortedSet<int>(reported);
            return offsets.Count > 0 ? offsets : new SortedSet<int>(Enumerable.Range(0, sectorCount));
        }

        /// <summary>
        /// ドライブのオーディオキャッシュを回避するためにダミーリードする LBA を決める。
        /// ディスクが短すぎてダミーリード先がない場合は null
        /// </summary>
        public static uint? CacheFlushLba(uint targetLba, uint leadOutLba, int attempt)
        {
            uint last = leadOutLba > 1 ? leadOutLba - 1 : 0;
            if (last == 0) return null;
            uint jump = 15000 + (uint)attempt * 3000;
            if (targetLba + jump <= last) return targetLba + jump;
            if (targetLba >= jump) return targetLba - jump;
            return (long)last - targetLba >= targetLba ? last : 0;
        }
    }
}
