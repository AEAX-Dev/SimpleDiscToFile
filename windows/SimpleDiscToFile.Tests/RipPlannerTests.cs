//
//  RipPlannerTests.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Linq;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using SimpleDiscToFile.Engine;

namespace SimpleDiscToFile.Tests
{
    [TestClass]
    public class RipPlannerTests
    {
        [TestMethod]
        [DataRow(ReadMode.Accurate, true, ReadMode.Accurate)]
        [DataRow(ReadMode.Standard, true, ReadMode.Standard)]
        [DataRow(ReadMode.Quick, true, ReadMode.Standard)]
        [DataRow(ReadMode.Quick, false, ReadMode.Quick)]
        [DataRow(ReadMode.Standard, false, ReadMode.Standard)]
        [DataRow(ReadMode.Accurate, false, ReadMode.Standard)]
        public void EffectiveReadMode(ReadMode requested, bool isC2Supported, ReadMode expected) =>
            Assert.AreEqual(expected, RipPlanner.EffectiveReadMode(requested, isC2Supported));

        [TestMethod]
        public void C2SuspectOffsets()
        {
            CollectionAssert.AreEqual(new[] { 3, 7 }, RipPlanner.C2SuspectOffsets(new[] { 7, 3 }, 50).ToArray());
            CollectionAssert.AreEqual(new[] { 0, 1, 2, 3 }, RipPlanner.C2SuspectOffsets(Array.Empty<int>(), 4).ToArray());
        }

        [TestMethod]
        [DataRow(1000u, 300_000u, 1, 19_000u)]
        [DataRow(1000u, 300_000u, 2, 22_000u)]
        [DataRow(290_000u, 300_000u, 1, 272_000u)]
        // 前にも後ろにも 18000 セクタ跳べない短いディスク
        [DataRow(1000u, 10_001u, 1, 10_000u)]
        [DataRow(9000u, 10_001u, 1, 0u)]
        public void CacheFlush(uint target, uint leadOut, int attempt, uint expected) =>
            Assert.AreEqual(expected, RipPlanner.CacheFlushLba(target, leadOut, attempt));

        [TestMethod]
        public void CacheFlushWithoutValidLeadOut()
        {
            Assert.IsNull(RipPlanner.CacheFlushLba(0, 0, 1));
            Assert.IsNull(RipPlanner.CacheFlushLba(0, 1, 1));
        }

        [TestMethod]
        public void FileNames()
        {
            static string Name(string prefix, NumberStyle style) => new TrackFileNaming(prefix, style).BaseName(1);
            Assert.AreEqual("Track 12", new TrackFileNaming().BaseName(12));
            Assert.AreEqual("Track01", Name("Track", NumberStyle.Plain));
            Assert.AreEqual("マーラー3番-01", Name("マーラー3番", NumberStyle.Hyphen));
            Assert.AreEqual("Track_01", Name("Track", NumberStyle.Underscore));
            Assert.AreEqual("AC-DC- Live 01", Name("AC/DC: Live", NumberStyle.Space));
            // Windows で使えない文字
            Assert.AreEqual("a-b-c-d-e-f-g-01", Name("a\\b*c?d\"e<f>g|", NumberStyle.Plain));
            // 先頭の文字列が空なら、どのつなぎ方でも番号だけにする
            foreach (var style in Enum.GetValues<NumberStyle>()) Assert.AreEqual("01", Name("", style));
        }

        [TestMethod]
        public void SplitFileNamesEndWithIndexNumber()
        {
            var plan = new RipTrackPlan(1, 0, 100) { SplitIndexes = new TrackIndex[] { new(1, 0, 50), new(2, 50, 50) } };
            var files = plan.OutputFiles(new TrackFileNaming("", NumberStyle.Hyphen), "wav");
            CollectionAssert.AreEqual(new[] { "01-01.wav", "01-02.wav" }, files.Select(f => f.Name).ToArray());
        }

        [TestMethod]
        public void TrackPlansKeepPregap()
        {
            var plans = RipPlanner.MakeTrackPlans(new uint[] { 0, 1000, 2500, 4000 }, new uint[] { 0, 150, 0 }, PregapMode.Keep);
            CollectionAssert.AreEqual(new RipTrackPlan[] { new(1, 0, 1000), new(2, 1000, 2500), new(3, 2500, 4000) }, plans);
        }

        [TestMethod]
        public void TrackPlansRemovePregap()
        {
            var plans = RipPlanner.MakeTrackPlans(new uint[] { 0, 1000, 2500, 4000 }, new uint[] { 0, 150, 0 }, PregapMode.Remove);
            CollectionAssert.AreEqual(new uint[] { 850, 2500, 4000 }, plans.Select(p => p.EndLba).ToArray());
            Assert.AreEqual(new TrailingPregap(1000, 150), plans[0].TrailingPregap);
            Assert.AreEqual(new TrailingPregap(2500, 0), plans[1].TrailingPregap);
            Assert.IsNull(plans[2].TrailingPregap);
        }

        [TestMethod]
        public void TrackPlansNeverEndBeforeStart()
        {
            var plans = RipPlanner.MakeTrackPlans(new uint[] { 500, 600, 900 }, new uint[] { 0, 200 }, PregapMode.Remove);
            Assert.AreEqual(500u, plans[0].EndLba);
            Assert.AreEqual(0, plans[0].SectorCount);
        }

        [TestMethod]
        public void FirstTrackPregapRules()
        {
            Assert.AreEqual(new PregapLength(183, false), RipPlanner.ResolvePregap(1, new() { SectorCount = 183, Index01Found = true }));
            Assert.AreEqual(new PregapLength(150, true), RipPlanner.ResolvePregap(1, new() { SectorCount = 0 }));
            Assert.AreEqual(new PregapLength(150, true), RipPlanner.ResolvePregap(1, null));
            Assert.AreEqual(new PregapLength(0, true), RipPlanner.ResolvePregap(2, null));
        }
    }
}
