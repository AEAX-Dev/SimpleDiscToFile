//
//  IndexFinder.cs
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
    /// <summary>Q サブチャネルから読み取った、1セクタの位置情報（ディスクの先頭から増える一方の値）</summary>
    public sealed record QPosition(int Track, int Index) : IComparable<QPosition>
    {
        /// <summary>リードアウト（どのトラックよりも後ろ）</summary>
        public const int LeadOutTrack = int.MaxValue;

        /// <summary>Q サブチャネルの12バイトから作る。位置情報でないセクタ（MCN や ISRC）と、値が壊れているセクタは null</summary>
        public static QPosition Parse(byte[] q, bool isBcd, uint lba)
        {
            if (q == null || q.Length < 12 || (q[0] & 0x0F) != 1) return null;
            if (isBcd && new[] { q[2], q[7], q[8], q[9] }.Any(b => !Bcd.IsValid(b))) return null;
            int Decode(int i) => Bcd.Decode(q[i], isBcd);

            if (Decode(2) > 99) return null;
            // 絶対時間が読んだ位置から1秒以上離れていれば、値が壊れている（ドライブによる数フレームのずれは許す）
            long time = (Decode(7) * 60 + Decode(8)) * 75 + Decode(9);
            if (Math.Abs(time - (lba + 150L)) >= 75) return null;
            if (q[1] == 0xAA) return new QPosition(LeadOutTrack, Decode(2));
            if (isBcd && !Bcd.IsValid(q[1])) return null;
            return Decode(1) is >= 1 and <= 99 ? new QPosition(Decode(1), Decode(2)) : null;
        }

        public int CompareTo(QPosition other) => Track != other.Track ? Track.CompareTo(other.Track) : Index.CompareTo(other.Index);
    }

    /// <summary>1トラック分のインデックスを調べた結果</summary>
    /// <param name="IsReadable">Q サブチャネルを読み取れて、調べられたか</param>
    /// <param name="Indexes">INDEX 02 以降があるときだけ、INDEX 01 から順に2つ以上</param>
    public sealed record IndexScan(bool IsReadable, IReadOnlyList<TrackIndex> Indexes)
    {
        public static readonly IndexScan Single = new(true, Array.Empty<TrackIndex>());
        public static readonly IndexScan Unreadable = new(false, Array.Empty<TrackIndex>());
    }

    /// <summary>
    /// トラックの中のインデックスの切り替わり位置を探す（読み方は read に任せ、ドライブには触らない）。
    /// トラック番号とインデックスはディスクの先頭から増える一方なので、トラックの末尾が INDEX 01 なら分かれていない。
    /// 02 以上なら、範囲を半分ずつに絞って切り替わり位置を探す
    /// </summary>
    public static class IndexFinder
    {
        /// <summary>位置情報を読み取れるまで、続けて試すセクタ数（MCN や ISRC のセクタは飛び飛びに入る）</summary>
        private const uint MaxProbes = 12;

        /// <param name="endLba">トラックの終わり（この LBA は含まない。次の曲のギャップがあればその手前）</param>
        /// <param name="read">指定したセクタの位置情報を読む。読めなければ null</param>
        public static IndexScan Find(int trackNumber, uint startLba, uint endLba, Func<uint, QPosition> read)
        {
            if (endLba <= startLba) return IndexScan.Single;

            // 一度読んだ位置は、次の切り替わりを探すときに使い回す
            var known = new Dictionary<uint, QPosition>();
            QPosition Position(uint lba)
            {
                if (known.TryGetValue(lba, out var position)) return position;
                position = read(lba);
                if (position != null) known[lba] = position;
                return position;
            }
            // from から count セクタを step の向きに読み、同じ位置情報が2つ続いたところの1つ目を返す（1セクタだけの読み誤りや、
            // ドライブの位置ずれで末尾に混ざる次のトラックのセクタを避ける）
            (uint Lba, QPosition Position)? Agreed(uint from, uint count, int step)
            {
                (uint Lba, QPosition Position)? first = null;
                for (uint i = 0; i < count; i++)
                {
                    uint lba = (uint)(from + i * step);
                    var position = Position(lba);
                    if (position == null) continue;
                    if (first?.Position == position) return first;
                    first = (lba, position);
                }
                return null;
            }

            if (Agreed(endLba - 1, Math.Min(endLba - startLba, MaxProbes), -1) is not { } last) return IndexScan.Unreadable;

            var starts = new List<(int Number, uint Lba)> { (1, startLba) };
            var current = new QPosition(trackNumber, 1);
            uint low = startLba;
            while (last.Position.CompareTo(current) > 0)
            {
                // すでに読んだ中で、今のインデックスより後ろだとわかっているいちばん手前から探す
                uint high = known.Where(k => k.Key > low && k.Value.CompareTo(current) > 0).Select(k => k.Key).DefaultIfEmpty(last.Lba).Min();
                uint ceiling = high; // ここから high の手前までは、位置情報を読めないセクタだけ
                while (ceiling > low + 1)
                {
                    uint middle = low + (ceiling - low) / 2;
                    uint probe = middle;
                    QPosition found = null;
                    while (probe < ceiling && probe - middle < MaxProbes)
                    {
                        found = Position(probe);
                        if (found != null) break;
                        probe++;
                    }
                    if (found != null)
                    {
                        if (found.CompareTo(current) > 0)
                        {
                            high = probe;
                            ceiling = middle;
                        }
                        else
                        {
                            low = probe;
                        }
                    }
                    else if (probe == ceiling)
                    {
                        ceiling = middle;
                    }
                    else
                    {
                        return IndexScan.Unreadable;
                    }
                }

                // 切り替わりの前後2つずつが食い違えば、途中で読み誤っている
                if (Agreed(high, Math.Min(MaxProbes, endLba - high), 1) is not { } after || after.Lba != high) return IndexScan.Unreadable;
                if (high > startLba + 1)
                {
                    if (Agreed(high - 1, Math.Min(high - startLba, MaxProbes), -1) is not { } before || before.Position.CompareTo(current) > 0)
                        return IndexScan.Unreadable;
                }
                // ギャップを読めなかったときは、範囲の末尾に次のトラックのギャップが入っている
                if (after.Position.Track != trackNumber) break;
                starts.Add((after.Position.Index, high));
                current = after.Position;
                low = high;
            }
            if (starts.Count < 2) return IndexScan.Single;

            return new IndexScan(true, starts.Select((start, i) =>
            {
                uint end = i + 1 < starts.Count ? starts[i + 1].Lba : endLba;
                return new TrackIndex(start.Number, start.Lba, end - start.Lba);
            }).ToList());
        }
    }
}
