//
//  PregapTests.cs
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
using SimpleDiscToFile.Drive;
using SimpleDiscToFile.Engine;

namespace SimpleDiscToFile.Tests
{
    /// <summary>ギャップの長さの測り方（1 曲目 LBA 0、2 曲目 10000、3 曲目 20000。2・3 曲目の前に 2 秒のギャップ）</summary>
    [TestClass]
    public class PregapDetectionTests
    {
        private static readonly uint[] Starts = { 0, 10000, 20000 };
        private readonly FakeDiscBridge _bridge = FakeDiscBridge.ThreeTracks();

        private PregapLength Resolve(int track) => RipPlanner.ResolvePregap(track, _bridge.DetectPregap(track, Starts[track - 1]));
        private void MakeUnreadable(int from, int to) => _bridge.UnreadableQ.UnionWith(Enumerable.Range(from, to - from).Select(i => (uint)i));

        [TestMethod]
        public void ReadablePregaps()
        {
            foreach (int track in new[] { 1, 2, 3 }) Assert.AreEqual(new PregapLength(150, false), Resolve(track));
            // 動作確認済みの、Q だけの読み方を最初に選ぶ
            Assert.AreEqual(QScanMode.QOnly, _bridge.ScanMode);
        }

        [TestMethod]
        [DataRow(QScanMode.UserQ)]
        [DataRow(QScanMode.QOnly)]
        [DataRow(QScanMode.Pack)]
        [DataRow(QScanMode.All)]
        public void FindsTheModeTheDriveSupports(QScanMode mode)
        {
            _bridge.OnlyMode = mode;
            foreach (int track in new[] { 1, 2, 3 }) Assert.AreEqual(new PregapLength(150, false), Resolve(track));
            Assert.AreEqual(mode, _bridge.ScanMode);
        }

        [TestMethod]
        [DataRow(9850, 10000)]
        [DataRow(9850, 9870)]
        [DataRow(9920, 9921)]
        [DataRow(9980, 10000)]
        public void PartlyUnreadablePregapIsTreatedAsUnreadable(int from, int to)
        {
            MakeUnreadable(from, to);
            Assert.AreEqual(new PregapLength(0, true), Resolve(2));
        }

        [TestMethod]
        public void CompletelyUnreadableDisc()
        {
            MakeUnreadable(0, 20000);
            Assert.AreEqual(new PregapLength(150, true), Resolve(1));
            Assert.AreEqual(new PregapLength(0, true), Resolve(2));
        }

        [TestMethod]
        public void UnreadableSectorsInPreviousTrackDoNotMatter()
        {
            MakeUnreadable(9750, 9840);
            Assert.AreEqual(new PregapLength(150, false), Resolve(2));
        }

        [TestMethod]
        public void NextTrackIsReadAgainAfterUnreadableTrack()
        {
            MakeUnreadable(9400, 10010);
            Assert.AreEqual(new PregapLength(150, false), Resolve(1));
            Assert.AreEqual(new PregapLength(0, true), Resolve(2));
            Assert.AreEqual(new PregapLength(150, false), Resolve(3));
        }

        [TestMethod]
        public void UnreadableScanStartDoesNotHideReadablePregap()
        {
            MakeUnreadable(9400, 9402);
            foreach (int track in new[] { 1, 2, 3 }) Assert.AreEqual(new PregapLength(150, false), Resolve(track));
        }

        [TestMethod]
        public void DriveNotOpen()
        {
            using var bridge = new CDReaderBridge();
            Assert.IsNull(bridge.DetectPregap(2, 10000));
            Assert.IsFalse(bridge.IsExclusiveSessionUsable());
        }
    }

    /// <summary>全トラックのギャップ解析の手順</summary>
    [TestClass]
    public class PregapScanSequenceTests
    {
        private sealed class StepBridge : CDReaderBridge
        {
            public bool IsHolding = true, CanOpen = true, CanSpinUp = true;
            public int[] UnreadableTracks = Array.Empty<int>();
            public Action<int> OnTrack = _ => { };
            public readonly List<string> Steps = new();

            public override bool IsInExclusiveSession => IsHolding;
            public override bool OpenDrive(string driveName) { Steps.Add($"open {driveName}"); return CanOpen; }
            public override void CloseDrive() => Steps.Add("close");
            public override void ResetQSubchannelScanState() => Steps.Add("reset");
            public override byte[] ReadQSubchannel(uint lba) => null;
            public override DriveCommandFailure SetMediumRemovalPrevented(bool prevented) { Steps.Add(prevented ? "lock" : "unlock"); return null; }
            public override DriveCommandFailure SetMotorRunning(bool running)
            {
                Steps.Add(running ? "start" : "stop");
                return CanSpinUp ? null : new DriveCommandFailure(DriveCommandFailureStage.Execute);
            }
            public override PregapScanResult DetectPregap(int track, uint startLba)
            {
                Steps.Add($"track {track}");
                OnTrack(track);
                return new PregapScanResult { TrackNumber = track, StartLba = startLba, Index01Found = true, SectorCount = 200 + (uint)track, UnreadSectorCount = UnreadableTracks.Contains(track) ? 1u : 0 };
            }
        }

        private readonly StepBridge _bridge = new();
        private readonly List<PregapScanEvent> _events = new();
        private readonly CancellationTokenSource _cancellation = new();
        private PregapLength[] Results => _events.OfType<PregapScanEvent.TrackFinished>().Select(e => e.Pregap).ToArray();

        private void Scan() => CDReaderEngine.ScanPregaps(new uint[] { 37, 10000, 20000 }, 30000, _bridge, "X:", _events.Add, _cancellation.Token);

        [TestMethod]
        public void ReadsAllTracksWhileLocked()
        {
            Scan();
            CollectionAssert.AreEqual(new[] { "lock", "start", "reset", "track 1", "track 2", "track 3", "unlock" }, _bridge.Steps);
            CollectionAssert.AreEqual(new uint[] { 201, 202, 203 }, Results.Select(r => r.Sectors).ToArray());
        }

        [TestMethod]
        public void ContinuesAfterUnreadableTracks()
        {
            _bridge.UnreadableTracks = new[] { 1, 2 };
            Scan();
            CollectionAssert.AreEqual(new PregapLength[] { new(150, true), new(0, true), new(203, false) }, Results);
        }

        [TestMethod]
        [DataRow(2)]
        [DataRow(3)]
        public void CancellationDropsTheTrackBeingReadAndUnlocks(int cancelledTrack)
        {
            _bridge.OnTrack = track => { if (track == cancelledTrack) _cancellation.Cancel(); };
            Assert.ThrowsExactly<OperationCanceledException>(Scan);
            Assert.HasCount(cancelledTrack - 1, Results);
            Assert.AreEqual("unlock", _bridge.Steps.Last());
        }

        [TestMethod]
        public void ContinuesWhenSpinUpFails()
        {
            _bridge.CanSpinUp = false;
            Scan();
            Assert.IsNotNull(_events.OfType<PregapScanEvent.SpinUpFinished>().Single().Failure);
            Assert.HasCount(3, Results);
        }

        [TestMethod]
        public void OpensDriveWithoutExclusiveAccess()
        {
            _bridge.IsHolding = false;
            Scan();
            CollectionAssert.AreEqual(new[] { "open X:", "track 1", "track 2", "track 3", "close" }, _bridge.Steps);
        }

        [TestMethod]
        public void ThrowsWhenDriveCannotBeOpened()
        {
            _bridge.IsHolding = false;
            _bridge.CanOpen = false;
            Assert.AreEqual(CDReaderError.CannotOpenDrive, Assert.ThrowsExactly<CDReaderException>(Scan).Error);
        }

        /// <summary>macOS 版のアプリが出すログと同じ文章か</summary>
        [TestMethod]
        public void EventText()
        {
            static string[] Text(PregapScanEvent e) => DriveLogText.PregapScan(e, 2).ToArray();
            CollectionAssert.AreEqual(new[] { "  └ [情報] ✓ スピンアップ完了。" }, Text(new PregapScanEvent.SpinUpFinished(null)));
            CollectionAssert.AreEqual(new[] { "トラック 1/2 のギャップをスキャン中... (LBA: 37)" }, Text(new PregapScanEvent.TrackStarted(1, 37)));
            var scan = new PregapScanResult { TrackNumber = 1, StartLba = 37 };
            Assert.AreEqual("  └ トラック 1 ギャップ確定: 2秒 37フレーム (187セクタ)", Text(new PregapScanEvent.TrackFinished(1, new(187, false), scan)).Last());
            Assert.AreEqual("  └ [警告] トラック 1: ギャップを読み取れませんでした。ギャップを 2 秒として扱います。", Text(new PregapScanEvent.TrackFinished(1, new(150, true), scan)).Last());
            CollectionAssert.AreEqual(new[] { "  └ [警告] トラック 2: ドライブが開かれていないため、ギャップを解析できませんでした。ギャップを 0 秒として扱います。" },
                Text(new PregapScanEvent.TrackFinished(2, new(0, true), null)));
        }
    }
}
