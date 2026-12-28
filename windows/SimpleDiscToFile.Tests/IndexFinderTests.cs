//
//  IndexFinderTests.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using SimpleDiscToFile.Engine;

namespace SimpleDiscToFile.Tests
{
    [TestClass]
    public class IndexFinderTests
    {
        private sealed class FakeDisc
        {
            public List<(uint Lba, int Track, int Index)> Marks = new() { (0, 1, 1), (10000, 2, 1), (13000, 2, 2), (17000, 2, 3), (19850, 3, 0), (20000, 3, 1) };
            public Func<uint, bool> IsUnreadable = _ => false;
            public Dictionary<uint, QPosition> Glitches = new();
            /// <summary>Q サブチャネルが実際より何セクタ先を指すか（ドライブによるずれ）</summary>
            public int Shift;
            public int ReadCount;

            public IndexScan Find(int track, uint start, uint end) => IndexFinder.Find(track, start, end, lba =>
            {
                ReadCount++;
                if (IsUnreadable(lba)) return null;
                if (Glitches.TryGetValue(lba, out var glitch)) return glitch;
                var mark = Marks.Last(m => m.Lba <= lba + Shift);
                return new QPosition(mark.Track, mark.Index);
            });
        }

        private readonly FakeDisc _disc = new();
        private static readonly TrackIndex[] Expected = { new(1, 10000, 3000), new(2, 13000, 4000), new(3, 17000, 2850) };
        private static uint[] Starts(IndexScan scan) => scan.Indexes.Select(i => i.StartLba).ToArray();
        private static void AssertSingle(IndexScan scan) => Assert.IsTrue(scan.IsReadable && scan.Indexes.Count == 0);

        [TestMethod]
        public void TrackWithoutIndexesReadsOnlyItsEnd()
        {
            AssertSingle(_disc.Find(1, 0, 10000));
            Assert.AreEqual(2, _disc.ReadCount);
        }

        [TestMethod]
        public void FindsEveryIndex()
        {
            CollectionAssert.AreEqual(Expected, _disc.Find(2, 10000, 19850).Indexes.ToArray());
            Assert.IsLessThan(60, _disc.ReadCount);
        }

        [TestMethod]
        public void UnreadableGapInsideTheRange()
        {
            // ギャップを読めなかったトラックの手前は、次のトラックの開始位置までを範囲にする
            CollectionAssert.AreEqual(new uint[] { 10000, 13000, 17000 }, Starts(_disc.Find(2, 10000, 20000)));
            _disc.Marks = new() { (0, 1, 1), (9850, 2, 0), (10000, 2, 1) };
            AssertSingle(_disc.Find(1, 0, 10000));
        }

        [TestMethod]
        [DataRow(-3)]
        [DataRow(-2)]
        [DataRow(-1)]
        [DataRow(1)]
        [DataRow(2)]
        [DataRow(3)]
        public void ShiftedSubchannel(int shift)
        {
            _disc.Shift = shift;
            AssertSingle(_disc.Find(1, 0, 10000));
            CollectionAssert.AreEqual(new uint[] { 10000, (uint)(13000 - shift), (uint)(17000 - shift) }, Starts(_disc.Find(2, 10000, 19850)));
        }

        [TestMethod]
        public void SkipsSectorsWithoutPosition()
        {
            _disc.IsUnreadable = lba => lba % 7 == 3;
            // 切り替わりのセクタそのものを読めなければ、次に読めたセクタになる
            CollectionAssert.AreEqual(new uint[] { 10000, 13000, 17000 }.Select(l => l != 10000 && l % 7 == 3 ? l + 1 : l).ToArray(), Starts(_disc.Find(2, 10000, 19850)));
        }

        [TestMethod]
        public void UnreadableOrWrongValuesAreNotShownAsIndexes()
        {
            Assert.IsFalse(new FakeDisc { IsUnreadable = _ => true }.Find(2, 10000, 19850).IsReadable);
            // 末尾の 1 セクタだけが INDEX 05 に化けても、インデックスありにしない
            _disc.Glitches[9999] = new QPosition(1, 5);
            AssertSingle(_disc.Find(1, 0, 10000));
            // 絞り込みの途中の読み誤りで、間違った位置を出さない
            foreach (uint lba in new uint[] { 14924, 14925 })
            {
                var scan = new FakeDisc { Glitches = { [lba] = new QPosition(2, 1) } }.Find(2, 10000, 19850);
                Assert.IsTrue(!scan.IsReadable || scan.Indexes.SequenceEqual(Expected));
            }
        }

        [TestMethod]
        public void PositionFromQData()
        {
            static byte[] Q(byte control, byte track, byte index, byte second) => new byte[] { control, track, index, 0, 0, 0, 0, 0, second, 0, 0, 0 };
            // 00:14:00 = LBA 900
            Assert.AreEqual(new QPosition(12, 10), QPosition.Parse(Q(1, 0x12, 0x10, 0x14), true, 900));
            Assert.AreEqual(new QPosition(12, 10), QPosition.Parse(Q(1, 12, 10, 14), false, 900));
            Assert.IsNull(QPosition.Parse(Q(1, 0x12, 0x10, 0x14), true, 5000), "絶対時間が合わない");
            Assert.IsNull(QPosition.Parse(Q(2, 0x12, 0x10, 0x14), true, 900), "位置情報ではない");
            Assert.IsNull(QPosition.Parse(Q(1, 0x1F, 0x10, 0x14), true, 900), "BCD ではない");
            Assert.IsGreaterThan(0, QPosition.Parse(Q(1, 0xAA, 0x01, 0x14), true, 900).CompareTo(new QPosition(99, 99)));
        }

        /// <summary>ギャップ解析の流れの中で、本物の Q サブチャネルの読み方を通して見つかるか</summary>
        [TestMethod]
        public void FoundDuringPregapScan()
        {
            var events = new List<PregapScanEvent>();
            CDReaderEngine.ScanPregaps(new uint[] { 0, 10000, 20000 }, 30000, FakeDiscBridge.ThreeTracks(hasIndexes: true), "X:", events.Add, CancellationToken.None);
            var results = events.OfType<PregapScanEvent.IndexesFinished>().ToArray();
            CollectionAssert.AreEqual(new[] { 0, 3, 0 }, results.Select(r => r.Scan.Indexes.Count).ToArray());
            CollectionAssert.AreEqual(Expected, results[1].Scan.Indexes.ToArray());
            CollectionAssert.AreEqual(new[]
            {
                "  └ トラック 2 インデックス検出: 3個に分かれています。",
                "      INDEX 01: LBA 10000 〜 12999 (3000セクタ)",
                "      INDEX 02: LBA 13000 〜 16999 (4000セクタ)",
                "      INDEX 03: LBA 17000 〜 19849 (2850セクタ)"
            }, DriveLogText.PregapScan(results[1], 3).ToArray());
        }
    }
}
