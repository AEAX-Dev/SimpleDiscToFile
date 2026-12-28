//
//  TocParser.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Collections.Generic;
using System.Linq;

namespace SimpleDiscToFile.Drive
{
    /// <summary>READ TOC の応答を読み解く（ドライブには触らない）</summary>
    public static class TocParser
    {
        private struct Entry
        {
            public byte Control, Point, Min, Sec, Frame;
            public bool IsTrack => Point >= 1 && Point <= 0x99;
            public bool HasBcdTime => Bcd.IsValid(Min) && Bcd.IsValid(Sec) && Bcd.IsValid(Frame);
        }

        /// <summary>生の TOC (Format 2) を読み解く。値が BCD か Binary かは、ドライブによって違うので中身から判定する</summary>
        /// <param name="readQ">判定できないときに、指定した LBA の Q サブチャネルを実際に読むための関数</param>
        /// <returns>壊れていれば null</returns>
        public static DiscToc ParseRaw(byte[] buffer, Func<uint, byte[]> readQ)
        {
            if (buffer.Length < 4) return null;
            int dataLength = (buffer[0] << 8) | buffer[1];
            if (dataLength < 4) return null;

            // ヘッダ 4 バイトの後に 11 バイトのエントリが並ぶ
            var entries = new List<Entry>();
            for (int offset = 4; offset + 11 <= Math.Min(buffer.Length, dataLength + 2); offset += 11)
            {
                if (buffer[offset + 1] >> 4 != 1) continue; // ADR=1 (通常のトラック/リードアウト情報) のみを対象とする
                entries.Add(new Entry
                {
                    Control = (byte)(buffer[offset + 1] & 0x0F),
                    Point = buffer[offset + 3],
                    Min = buffer[offset + 8],
                    Sec = buffer[offset + 9],
                    Frame = buffer[offset + 10]
                });
            }

            var evidence = DetectFormat(entries, readQ);
            byte Decode(byte value) => Bcd.Decode(value, evidence.IsBcd);
            uint ToLba(Entry e) => MsfToLba(Decode(e.Min), Decode(e.Sec), Decode(e.Frame));

            int firstTrack = 1, lastTrack = 1;
            uint leadOut = 0;
            var tracks = new Dictionary<int, Entry>();
            foreach (var e in entries)
            {
                if (e.Point == 0xA0) firstTrack = Decode(e.Min);
                else if (e.Point == 0xA1) lastTrack = Decode(e.Min);
                else if (e.Point == 0xA2) leadOut = ToLba(e);
                else if (e.IsTrack && Decode(e.Point) is >= 1 and <= 99) tracks[Decode(e.Point)] = e;
            }

            var toc = new DiscToc { FormatEvidence = evidence };
            for (int t = firstTrack; t <= lastTrack; t++)
            {
                bool found = tracks.TryGetValue(t, out var e);
                toc.Lbas.Add(found ? ToLba(e) : 0);
                toc.PreEmphasisFlags.Add(found && HasPreEmphasis(e.Control));
            }
            toc.Lbas.Add(leadOut);
            return toc;
        }

        /// <summary>LBA 形式の TOC (Format 0) を読み解く。生の TOC に対応していないドライブで使う</summary>
        public static DiscToc ParseFormatted(byte[] buffer)
        {
            if (buffer.Length < 4) return null;
            int end = Math.Min(buffer.Length, ((buffer[0] << 8) | buffer[1]) + 2);
            var toc = new DiscToc { FormatEvidence = new TocFormatEvidence { Kind = TocFormatEvidenceKind.FormattedToc } };
            for (int offset = 4; offset + 8 <= end; offset += 8)
            {
                uint lba = ((uint)buffer[offset + 4] << 24) | ((uint)buffer[offset + 5] << 16) | ((uint)buffer[offset + 6] << 8) | buffer[offset + 7];
                toc.Lbas.Add(lba);
                if (buffer[offset + 2] == 0xAA) return toc;
                toc.PreEmphasisFlags.Add(HasPreEmphasis((byte)(buffer[offset + 1] & 0x0F)));
            }
            return null; // リードアウトがない
        }

        /// <summary>オーディオトラック (bit 2 == 0) で、プリエンファシス (bit 0 == 1) があるか</summary>
        public static bool HasPreEmphasis(int control) => (control & 0x04) == 0 && (control & 0x01) != 0;

        /// <summary>CD の開始位置 (00:02:00) が LBA 0 になる</summary>
        public static uint MsfToLba(byte minute, byte second, byte frame)
        {
            uint sectors = ((uint)minute * 60 + second) * 75 + frame;
            return sectors >= 150 ? sectors - 150 : 0;
        }

        private static TocFormatEvidence DetectFormat(List<Entry> entries, Func<uint, byte[]> readQ)
        {
            TocFormatEvidence Evidence(bool isBcd, TocFormatEvidenceKind kind, Entry e, bool includesTime = true) => new()
            {
                IsBcd = isBcd,
                Kind = kind,
                Point = e.Point,
                Minute = includesTime ? e.Min : (byte)0,
                Second = includesTime ? e.Sec : (byte)0,
                Frame = includesTime ? e.Frame : (byte)0
            };

            // チェックA: BCD にない値 (上位/下位 4 ビットに A〜F) が1つでもあれば Binary 確定
            foreach (var e in entries)
            {
                if (e.Point == 0xA0 || e.Point == 0xA1)
                {
                    if (!Bcd.IsValid(e.Min)) return Evidence(false, TocFormatEvidenceKind.NonBcdTrackCount, e);
                }
                else if (e.Point == 0xA2)
                {
                    if (!e.HasBcdTime) return Evidence(false, TocFormatEvidenceKind.NonBcdLeadOut, e);
                }
                else if (e.IsTrack)
                {
                    if (!Bcd.IsValid(e.Point)) return Evidence(false, TocFormatEvidenceKind.NonBcdTrackNumber, e, includesTime: false);
                    if (!e.HasBcdTime) return Evidence(false, TocFormatEvidenceKind.NonBcdTrackTime, e);
                }
            }

            // チェックB: Binary として読むと、トラック数・秒 (60 以上)・フレーム (75 以上) がおかしければ BCD 確定
            int trackCount = entries.Count(e => e.IsTrack);
            foreach (var e in entries.Where(e => e.Point == 0xA1))
            {
                if (trackCount > 0 && e.Min != trackCount && Bcd.ToDecimal(e.Min) == trackCount)
                {
                    var evidence = Evidence(true, TocFormatEvidenceKind.TrackCountMatchesBcd, e);
                    evidence.TrackCount = trackCount;
                    return evidence;
                }
            }
            foreach (var e in entries.Where(e => e.Point == 0xA2 || e.IsTrack))
            {
                if (e.Sec >= 60) return Evidence(true, TocFormatEvidenceKind.SecondOutOfRange, e);
                if (e.Frame >= 75) return Evidence(true, TocFormatEvidenceKind.FrameOutOfRange, e);
            }

            // チェックC: どちらともとれる値だけなら、トラック 2 の候補の位置を実際に読んで照合する
            foreach (var e in entries.Where(e => e.Point == 2).Take(1))
            {
                uint binaryLba = MsfToLba(e.Min, e.Sec, e.Frame);
                uint bcdLba = MsfToLba(Bcd.ToDecimal(e.Min), Bcd.ToDecimal(e.Sec), Bcd.ToDecimal(e.Frame));
                if (binaryLba == bcdLba) break;
                bool isBcd = IsTrack2Start(readQ(bcdLba)) && !IsTrack2Start(readQ(binaryLba));
                return new TocFormatEvidence
                {
                    IsBcd = isBcd,
                    Kind = isBcd ? TocFormatEvidenceKind.Track2MatchesBcd : TocFormatEvidenceKind.Track2AssumedBinary,
                    Lba = isBcd ? bcdLba : binaryLba
                };
            }
            return new TocFormatEvidence { Kind = TocFormatEvidenceKind.NoDifference };
        }

        /// <summary>トラック 2 の INDEX 01 の先頭（相対時間 00:00:00）か</summary>
        private static bool IsTrack2Start(byte[] q) =>
            q != null && q.Length >= 12 && (q[0] & 0x0F) == 1 && q[1] == 2 && q[2] == 1 && q[3] == 0 && q[4] == 0 && q[5] == 0;
    }

    public static class Bcd
    {
        /// <summary>上下 4 ビットがそれぞれ 0〜9 か</summary>
        public static bool IsValid(byte value) => value >> 4 <= 9 && (value & 0x0F) <= 9;
        public static byte ToDecimal(byte value) => (byte)((value >> 4) * 10 + (value & 0x0F));
        public static byte Decode(byte value, bool isBcd) => isBcd ? ToDecimal(value) : value;
    }
}
