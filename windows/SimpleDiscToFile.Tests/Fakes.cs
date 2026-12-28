//
//  Fakes.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using SimpleDiscToFile.Drive;
using SimpleDiscToFile.Encoders;
using SimpleDiscToFile.Engine;

[assembly: Parallelize(Scope = ExecutionScope.ClassLevel)]

namespace SimpleDiscToFile.Tests
{
    /// <summary>
    /// LBA ごとに「何回目の読み出しで何が返るか」を決められる偽ドライブ。
    /// 何も指定しない LBA は、LBA 番号で埋めた正常なセクタ（C2 なし）を返す
    /// </summary>
    internal sealed class FakeSectorReader : ISectorReader
    {
        public sealed record Response(byte[] Data, bool C2Error = false);

        private readonly Dictionary<uint, Response[]> _scripted = new();
        private readonly Dictionary<uint, int> _readCounts = new();
        public List<(uint Lba, int Count, bool C2)> Requests { get; } = new();
        /// <summary>false にすると、C2 を要求されても音声データだけを返す</summary>
        public bool ReturnsC2Info = true;
        public Action<uint> OnRead = _ => { };

        public static byte[] Sector(byte value) => Enumerable.Repeat(value, RipPlanner.BytesPerSector).ToArray();
        public static byte[] NormalSector(uint lba) => Sector((byte)lba);
        /// <summary>start から end の手前までの正しい音声</summary>
        public static byte[] Pcm(uint start, uint end) =>
            Enumerable.Range((int)start, (int)(end - start)).SelectMany(lba => NormalSector((uint)lba)).ToArray();

        public void Script(uint lba, params Response[] responses) => _scripted[lba] = responses;

        public SectorReadResult ReadSectors(uint lba, int count, bool c2)
        {
            OnRead(lba);
            Requests.Add((lba, count, c2));
            var data = new MemoryStream();
            var offsets = new SortedSet<int>();
            for (int i = 0; i < count; i++)
            {
                uint sector = lba + (uint)i;
                int n = _readCounts.GetValueOrDefault(sector);
                _readCounts[sector] = n + 1;
                var response = _scripted.TryGetValue(sector, out var list) ? list[Math.Min(n, list.Length - 1)] : new Response(NormalSector(sector));
                if (response.Data == null) return null;
                data.Write(response.Data);
                if (response.C2Error) offsets.Add(i);
            }
            if (c2 && !ReturnsC2Info) return new SectorReadResult(data.ToArray(), 0, Array.Empty<int>(), true);
            return new SectorReadResult(data.ToArray(), c2 ? offsets.Count : 0, c2 ? offsets : Array.Empty<int>(), false);
        }
    }

    /// <summary>渡された音声をそのまま書き、内容を記録するエンコーダ</summary>
    internal sealed class RecordingEncoder : IAudioTrackEncoder
    {
        public string FormatName => "TEST";
        public string FileExtension => "pcm";
        public List<(string Name, byte[] Pcm)> Encoded { get; } = new();
        /// <summary>名前にこの文字列が入っているファイルは、途中まで書いたところで失敗する</summary>
        public string FailsOn;

        public void Encode(ArraySegment<byte> pcm, string path, CancellationToken cancellation)
        {
            string name = Path.GetFileName(path);
            bool fails = FailsOn != null && name.Contains(FailsOn);
            File.WriteAllBytes(path, fails ? pcm.Take(10).ToArray() : pcm.ToArray());
            if (fails) throw new CDReaderException(CDReaderError.FlacEncodeFailed);
            Encoded.Add((name, pcm.ToArray()));
        }
    }

    /// <summary>テストの間だけ使うフォルダ</summary>
    internal sealed class TempFolder : IDisposable
    {
        public string Path { get; } = Directory.CreateTempSubdirectory("SimpleDiscToFileTests-").FullName;
        public string File(string name) => System.IO.Path.Combine(Path, name);
        public string[] Names => Directory.GetFileSystemEntries(Path).Select(System.IO.Path.GetFileName).OrderBy(n => n, StringComparer.Ordinal).ToArray();
        public void Dispose() => Directory.Delete(Path, true);
    }

    /// <summary>
    /// 作り物のディスクが入ったドライブ。Marks は、その位置から始まるトラック番号とインデックス。
    /// 読み方の選択とギャップの検出は、本物の CDReaderBridge の処理をそのまま使う
    /// </summary>
    internal class FakeDiscBridge : CDReaderBridge
    {
        public List<(uint Lba, int Track, int Index)> Marks = new();
        public uint LeadOut = 30000;
        public HashSet<uint> UnreadableQ = new();
        /// <summary>この方式だけで読める（null ならどの方式でも読める）</summary>
        public QScanMode? OnlyMode;
        public bool HasC2 = true;
        public uint? UnreadableAudio;
        public Action<uint> OnReadAudio = _ => { };
        public bool HasExclusiveAccess;
        public List<string> Steps { get; } = new();

        public static FakeDiscBridge ThreeTracks(bool hasIndexes = false)
        {
            var bridge = new FakeDiscBridge { HasExclusiveAccess = true };
            bridge.Marks.AddRange(new (uint, int, int)[] { (0, 1, 1), (9850, 2, 0), (10000, 2, 1) });
            if (hasIndexes) bridge.Marks.AddRange(new (uint, int, int)[] { (13000, 2, 2), (17000, 2, 3) });
            bridge.Marks.AddRange(new (uint, int, int)[] { (19850, 3, 0), (20000, 3, 1) });
            return bridge;
        }

        public override bool IsInExclusiveSession => HasExclusiveAccess;
        public override ExclusiveSessionFailure StartExclusiveSession(string driveName) { HasExclusiveAccess = true; return null; }
        public override void EndExclusiveSession() => HasExclusiveAccess = false;
        public override bool IsExclusiveSessionUsable() => HasExclusiveAccess;
        public override bool OpenDrive(string driveName) { Steps.Add("open"); return true; }
        public override void CloseDrive() { }
        public override DriveDetails GetDriveDetails() => new() { Vendor = "TEST", Product = "DRIVE", IsC2Supported = HasC2 };
        public override DiscToc ReadToc() => new()
        {
            Lbas = Marks.Where(m => m.Index == 1).Select(m => m.Lba).Append(LeadOut).ToList(),
            PreEmphasisFlags = Marks.Where(m => m.Index == 1).Select(m => m.Track == 2).ToList(),
            FormatEvidence = new TocFormatEvidence()
        };
        public override DriveCommandFailure SetMotorRunning(bool running) { Steps.Add(running ? "start" : "stop"); return null; }
        public override DriveCommandFailure SetReadSpeed(int multiplier) => null;
        public override DriveCommandFailure SetMediumRemovalPrevented(bool prevented) { Steps.Add(prevented ? "lock" : "unlock"); return null; }
        public override DriveCommandFailure EjectExclusive() { Steps.Add("eject"); return null; }
        public override MediaStatus PollExclusiveMediaStatus() => MediaStatus.Present;
        public override bool CheckC2Support() => HasC2;

        public override SectorReadResult ReadSectors(uint lba, int count, bool c2)
        {
            OnReadAudio(lba);
            if (UnreadableAudio is uint bad && lba <= bad && bad < lba + count) return null;
            return new SectorReadResult(FakeSectorReader.Pcm(lba, lba + (uint)count), 0, Array.Empty<int>(), false);
        }

        protected override byte[] ReadQ(QScanMode mode, uint lba)
        {
            if (UnreadableQ.Contains(lba) || (OnlyMode != null && mode != OnlyMode)) return null;
            static byte ToBcd(long value) => (byte)(((value / 10) << 4) | (value % 10));
            long time = lba + 150L;
            // 100 セクタに 1 つは、位置情報の代わりに MCN が入っている
            if (lba % 100 == 99) return new byte[] { 0x02, 0x12, 0x34, 0x56, 0, 0, 0, 0, 0, ToBcd(time % 75), 0, 0 };
            var (_, track, index) = Marks.Last(m => m.Lba <= lba);
            return new byte[] { 0x01, ToBcd(track), ToBcd(index), 0, 0, 0, 0, ToBcd(time / 4500), ToBcd(time % 4500 / 75), ToBcd(time % 75), 0, 0 };
        }
    }
}
