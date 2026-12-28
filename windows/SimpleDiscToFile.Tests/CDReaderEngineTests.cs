//
//  CDReaderEngineTests.cs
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
using System.Threading.Tasks;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using SimpleDiscToFile.Drive;
using SimpleDiscToFile.Engine;

namespace SimpleDiscToFile.Tests
{
    [TestClass]
    public sealed class CDReaderEngineTests : IDisposable
    {
        private readonly TempFolder _folder = new();
        private readonly FakeSectorReader _reader = new();
        private readonly RecordingEncoder _encoder = new();
        private readonly List<RipEvent> _events = new();
        private static readonly RipReadMethod Quick = new(ReadMode.Quick, false);
        private static readonly RipReadMethod StandardC2 = new(ReadMode.Standard, true);
        private static readonly RipTrackPlan[] ThreeTracks = { new(1, 0, 100), new(2, 100, 200), new(3, 200, 260) };

        public void Dispose() => _folder.Dispose();

        private RipJob Job(params RipTrackPlan[] plans) => new() { Tracks = plans, LeadOutLba = 300_000, Encoder = _encoder, DestinationFolder = _folder.Path };

        private List<int> Rip(RipReadMethod method, params RipTrackPlan[] plans) =>
            CDReaderEngine.RipTracks(Job(plans), method, _reader, _events.Add, CancellationToken.None);

        [TestMethod]
        public void RipsAllTracksAndSkipsFailedOnes()
        {
            _reader.Script(120, new FakeSectorReader.Response(null)); // Track 2 だけ読めない
            CollectionAssert.AreEqual(new[] { 2 }, Rip(Quick, ThreeTracks));
            CollectionAssert.AreEqual(new[] { "Track 01.pcm", "Track 03.pcm" }, _folder.Names);
            CollectionAssert.AreEqual(FakeSectorReader.Pcm(200, 260), File.ReadAllBytes(_folder.File("Track 03.pcm")));
            CollectionAssert.Contains(_events, new RipEvent.TrackProgress(1, 1));
            CollectionAssert.AreEqual(new[] { true, false, true }, _events.OfType<RipEvent.TrackFinished>().Select(e => e.Result != null).ToArray());
        }

        [TestMethod]
        public void SplitsTrackByIndex()
        {
            // 最後のインデックスの後ろに、除去しなかったギャップ (180〜199) が続いている
            var split = new RipTrackPlan(1, 10, 200) { SplitIndexes = new TrackIndex[] { new(1, 10, 60), new(2, 70, 1), new(3, 71, 109) } };
            Rip(Quick, split, new RipTrackPlan(2, 200, 260));
            CollectionAssert.AreEqual(new[] { "Track 01-01.pcm", "Track 01-02.pcm", "Track 01-03.pcm", "Track 02.pcm" }, _folder.Names);
            CollectionAssert.AreEqual(FakeSectorReader.Pcm(10, 260), _encoder.Encoded.SelectMany(e => e.Pcm).ToArray());
            CollectionAssert.AreEqual(new[] { "Track 1 保存完了: Track 01-01.pcm, Track 01-02.pcm, Track 01-03.pcm (クイック1パス)" },
                DriveLogText.Rip(_events.OfType<RipEvent.TrackFinished>().First(), Job()).ToArray());
        }

        [TestMethod]
        public void FailedSplitLeavesNoFiles()
        {
            _encoder.FailsOn = "-02";
            var plan = new RipTrackPlan(1, 0, 100) { SplitIndexes = new TrackIndex[] { new(1, 0, 50), new(2, 50, 50) } };
            Assert.ThrowsExactly<CDReaderException>(() => Rip(Quick, plan));
            Assert.IsEmpty(_folder.Names);
        }

        [TestMethod]
        public void ReportsOncePerTrackWhenC2InfoIsUnavailable()
        {
            _reader.ReturnsC2Info = false;
            Assert.IsEmpty(Rip(StandardC2, new(1, 0, 120), new(2, 120, 200)));
            CollectionAssert.AreEqual(new[] { (1, 0u), (2, 120u) },
                _events.OfType<RipEvent.TrackRead>().Select(e => (e.TrackNumber, ((TrackReadEvent.C2Unavailable)e.Event).Lba)).ToArray());
            Assert.IsTrue(_events.OfType<RipEvent.TrackFinished>().All(e => e.Result.Stats.IsC2Unavailable));
        }

        [TestMethod]
        public void DoesNotRequestC2WhenUnsupported()
        {
            Rip(Quick, ThreeTracks);
            Rip(new RipReadMethod(ReadMode.Standard, false), ThreeTracks);
            Assert.IsTrue(_reader.Requests.All(r => !r.C2));
        }

        [TestMethod]
        public void CancellationKeepsExistingFile()
        {
            File.WriteAllBytes(_folder.File("Track 01.pcm"), new byte[] { 1, 2, 3 });
            using var cancellation = new CancellationTokenSource();
            _reader.OnRead = lba => { if (lba >= 1000) cancellation.Cancel(); };
            Assert.ThrowsExactly<OperationCanceledException>(() =>
                CDReaderEngine.RipTracks(Job(new RipTrackPlan(1, 0, 5000)), Quick, _reader, _events.Add, cancellation.Token));
            CollectionAssert.AreEqual(new byte[] { 1, 2, 3 }, File.ReadAllBytes(_folder.File("Track 01.pcm")));
            Assert.HasCount(1, _folder.Names);
        }

        [TestMethod]
        public void ReplacesExistingFilesOnlyForSavedTracks()
        {
            var old = new byte[] { 1, 2, 3 };
            File.WriteAllBytes(_folder.File("Track 01.pcm"), old);
            File.WriteAllBytes(_folder.File("Track 02.pcm"), old);
            _reader.Script(120, new FakeSectorReader.Response(null));
            Rip(Quick, ThreeTracks);
            CollectionAssert.AreEqual(FakeSectorReader.Pcm(0, 100), File.ReadAllBytes(_folder.File("Track 01.pcm")));
            CollectionAssert.AreEqual(old, File.ReadAllBytes(_folder.File("Track 02.pcm")));
            Assert.HasCount(3, _folder.Names);
        }

        [TestMethod]
        public void EncodeFailureKeepsExistingFile()
        {
            File.WriteAllBytes(_folder.File("Track 01.pcm"), new byte[] { 1, 2, 3 });
            _encoder.FailsOn = "Track";
            Assert.ThrowsExactly<CDReaderException>(() => Rip(Quick, new RipTrackPlan(1, 0, 100)));
            CollectionAssert.AreEqual(new byte[] { 1, 2, 3 }, File.ReadAllBytes(_folder.File("Track 01.pcm")));
        }
    }

    /// <summary>ドライブの準備からロックの解除までの手順</summary>
    [TestClass]
    public sealed class RipSequenceTests : IDisposable
    {
        private sealed class StepBridge : CDReaderBridge
        {
            public readonly List<string> Steps = new();
            public bool HasC2 = true, FailsCommands;
            public uint? Unreadable;
            public Action<uint> OnRead = _ => { };
            private DriveCommandFailure Failure => FailsCommands ? new DriveCommandFailure(DriveCommandFailureStage.Execute) : null;

            public override bool IsInExclusiveSession => true;
            public override DriveCommandFailure SetMediumRemovalPrevented(bool prevented) { Steps.Add(prevented ? "lock" : "unlock"); return null; }
            public override DriveCommandFailure SetMotorRunning(bool running) { Steps.Add(running ? "start" : "stop"); return Failure; }
            public override DriveCommandFailure SetReadSpeed(int multiplier) { Steps.Add($"speed {multiplier}"); return Failure; }
            public override bool CheckC2Support() { Steps.Add("c2"); return HasC2; }
            public override SectorReadResult ReadSectors(uint lba, int count, bool c2)
            {
                if (Steps.Last() != "read") Steps.Add("read");
                OnRead(lba);
                if (Unreadable is uint bad && lba <= bad && bad < lba + count) return null;
                return new SectorReadResult(new byte[count * 2352], 0, Array.Empty<int>(), false);
            }
        }

        private readonly TempFolder _folder = new();
        private readonly RecordingEncoder _encoder = new();
        private readonly StepBridge _bridge = new();
        private readonly List<RipEvent> _events = new();
        private readonly CancellationTokenSource _cancellation = new();

        public void Dispose() => _folder.Dispose();

        private List<int> Rip(ReadMode mode = ReadMode.Standard, double wait = 0) => CDReaderEngine.Rip(new RipJob
        {
            Tracks = new RipTrackPlan[] { new(1, 0, 100), new(2, 100, 200) },
            LeadOutLba = 200, RequestedReadMode = mode, ReadSpeed = 8, Encoder = _encoder, DestinationFolder = _folder.Path
        }, _bridge, e => { lock (_events) _events.Add(e); }, _cancellation.Token, wait);

        [TestMethod]
        public void PreparesReadsAndUnlocks()
        {
            Assert.IsEmpty(Rip());
            CollectionAssert.AreEqual(new[] { "lock", "start", "speed 8", "c2", "read", "unlock" }, _bridge.Steps);
            Assert.HasCount(2, _encoder.Encoded);
        }

        [TestMethod]
        public void DecidesModeFromC2Support()
        {
            _bridge.HasC2 = false;
            Rip(ReadMode.Accurate);
            CollectionAssert.Contains(_events, new RipEvent.ReadMethodDecided(new RipReadMethod(ReadMode.Standard, false)));
        }

        [TestMethod]
        public void ContinuesWhenSpinUpAndSpeedFail()
        {
            _bridge.FailsCommands = true;
            Assert.IsEmpty(Rip());
            Assert.IsNotNull(_events.OfType<RipEvent.SpinUpFinished>().Single().Failure);
            Assert.HasCount(1, _events.OfType<RipEvent.ReadSpeedNotSet>().ToList());
        }

        [TestMethod]
        public void ContinuesAfterUnreadableTrackAndUnlocks()
        {
            _bridge.Unreadable = 50;
            CollectionAssert.AreEqual(new[] { 1 }, Rip());
            CollectionAssert.AreEqual(new[] { "Track 02.pcm" }, _folder.Names);
            Assert.AreEqual("unlock", _bridge.Steps.Last());
        }

        [TestMethod]
        [Timeout(20_000, CooperativeCancellation = true)]
        public async Task CancellationWhileWaitingForSpinUp()
        {
            var task = Task.Run(() => Rip(wait: 60));
            while (true)
            {
                lock (_events) if (_events.OfType<RipEvent.SpinUpFinished>().Any()) break;
                await Task.Delay(5);
            }
            _cancellation.Cancel();
            await Assert.ThrowsAsync<OperationCanceledException>(() => task);
            CollectionAssert.AreEqual(new[] { "lock", "start", "unlock" }, _bridge.Steps);
        }

        [TestMethod]
        public void CancellationWhileReadingUnlocks()
        {
            _bridge.OnRead = lba => { if (lba == 100) _cancellation.Cancel(); };
            Assert.ThrowsExactly<OperationCanceledException>(() => Rip());
            CollectionAssert.AreEqual(new[] { "Track 01.pcm" }, _folder.Names);
            Assert.AreEqual("unlock", _bridge.Steps.Last());
        }
    }
}
