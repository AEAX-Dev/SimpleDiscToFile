//
//  TrackReaderTests.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System.Collections.Generic;
using System.Linq;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using SimpleDiscToFile.Engine;
using SimpleDiscToFile.ViewModels;
using Response = SimpleDiscToFile.Tests.FakeSectorReader.Response;

namespace SimpleDiscToFile.Tests
{
    [TestClass]
    public class TrackReaderTests
    {
        private readonly FakeSectorReader _reader = new();
        private readonly List<TrackReadEvent> _events = new();
        private readonly List<double> _progress = new();
        private readonly TrackReadStats _stats = new();

        private byte[] Read(TrackReader trackReader, uint start, uint end) => trackReader.ReadTrack(new TrackReadContext
        {
            Plan = new RipTrackPlan(1, start, end),
            LeadOutLba = 300_000,
            Reader = _reader,
            Report = _events.Add,
            Progress = _progress.Add
        }, _stats);

        private static Response Bad(byte value, bool c2 = false) => new(FakeSectorReader.Sector(value), c2);

        [TestMethod]
        public void QuickReadsInChunksAndReportsProgress()
        {
            CollectionAssert.AreEqual(FakeSectorReader.Pcm(100, 220), Read(new QuickTrackReader(), 100, 220));
            CollectionAssert.AreEqual(new[] { 50, 50, 20 }, _reader.Requests.Select(r => r.Count).ToArray());
            Assert.AreEqual(1.0, _progress.Last());
        }

        [TestMethod]
        public void QuickFailsOnReadError()
        {
            _reader.Script(160, new Response(null));
            Assert.IsNull(Read(new QuickTrackReader(), 100, 220));
            CollectionAssert.AreEqual(new TrackReadEvent[] { new TrackReadEvent.ReadFailed(150, null) }, _events);
        }

        [TestMethod]
        public void ShortDataIsAFailure()
        {
            foreach (var trackReader in new TrackReader[] { new QuickTrackReader(), new TwoPassTrackReader(), new C2VerifiedTrackReader(ReadMode.Standard) })
            {
                _reader.Script(20, new Response(new byte[100]));
                Assert.IsNull(Read(trackReader, 0, 50));
                Assert.AreEqual(new TrackReadEvent.DataSizeMismatch(), _events.Last());
            }
        }

        [TestMethod]
        public void TwoPassAllMatch()
        {
            CollectionAssert.AreEqual(FakeSectorReader.Pcm(0, 60), Read(new TwoPassTrackReader(), 0, 60));
            Assert.AreEqual(new TrackReadStats(), _stats);
        }

        [TestMethod]
        public void TwoPassResolvesMismatchByThirdRead()
        {
            _reader.Script(30, Bad(0xEE), new Response(FakeSectorReader.NormalSector(30)));
            CollectionAssert.AreEqual(FakeSectorReader.Pcm(0, 60), Read(new TwoPassTrackReader(), 0, 60));
            Assert.AreEqual(1, _stats.MajorityRecoveredCount);
            CollectionAssert.AreEqual(new TrackReadEvent[]
            {
                new TrackReadEvent.PassStarted(1), new TrackReadEvent.PassStarted(2),
                new TrackReadEvent.PassesDiffer(30, 16), new TrackReadEvent.RereadMatched(30)
            }, _events);
        }

        [TestMethod]
        public void TwoPassFailsWhenAllThreeDiffer()
        {
            _reader.Script(59, Bad(1), Bad(2), Bad(3));
            Assert.IsNull(Read(new TwoPassTrackReader(), 0, 60));
            Assert.AreEqual(new TrackReadEvent.RereadDiffers(59), _events.Last());
        }

        [TestMethod]
        public void TwoPassFallsBackToSingleSector()
        {
            // まとめ読みの範囲に読めないセクタがあっても、食い違ったセクタだけを読み直す
            var good = new Response(FakeSectorReader.NormalSector(35));
            _reader.Script(30, Bad(0xEE), new Response(FakeSectorReader.NormalSector(30)));
            _reader.Script(35, good, good, new Response(null));
            CollectionAssert.AreEqual(FakeSectorReader.Pcm(0, 60), Read(new TwoPassTrackReader(), 0, 60));
            CollectionAssert.Contains(_events, new TrackReadEvent.BatchRereadFailed(30, 16));
        }

        [TestMethod]
        public void C2StandardAdoptsCleanRetry()
        {
            _reader.Script(10, Bad(0xEE, true), new Response(FakeSectorReader.NormalSector(10)));
            CollectionAssert.AreEqual(FakeSectorReader.Pcm(0, 50), Read(new C2VerifiedTrackReader(ReadMode.Standard), 0, 50));
            Assert.AreEqual(1, _stats.C2ClearedCount);
        }

        [TestMethod]
        [DataRow((byte)0xAA, (byte)0xBB, (byte)0xAA)]
        [DataRow((byte)0xAA, (byte)0xAA, (byte)0xBB)]
        [DataRow((byte)0xBB, (byte)0xAA, (byte)0xAA)]
        public void C2StandardFallsBackToMajority(byte first, byte second, byte third)
        {
            _reader.Script(10, Bad(first, true), Bad(second, true), Bad(third, true));
            var pcm = Read(new C2VerifiedTrackReader(ReadMode.Standard), 0, 50);
            Assert.AreEqual(1, _stats.C2MajorityCount);
            CollectionAssert.AreEqual(FakeSectorReader.Sector(0xAA), pcm.Skip(10 * 2352).Take(2352).ToArray());
        }

        [TestMethod]
        public void C2StandardFailsWhenAllThreeDiffer()
        {
            _reader.Script(10, Bad(1, true), Bad(2, true), Bad(3, true));
            Assert.IsNull(Read(new C2VerifiedTrackReader(ReadMode.Standard), 0, 50));
            Assert.AreEqual(new TrackReadEvent.C2MajorityFailed(10), _events.Last());
        }

        [TestMethod]
        public void C2AccurateFailsWhenC2NeverClears()
        {
            _reader.Script(10, Bad(0xEE, true));
            Assert.IsNull(Read(new C2VerifiedTrackReader(ReadMode.Accurate), 0, 50));
            CollectionAssert.AreEqual(new TrackReadEvent[] { new TrackReadEvent.C2Detected("10", ReadMode.Accurate), new TrackReadEvent.C2NotCleared(10, 3) }, _events);
            Assert.AreEqual(3, _reader.Requests.Count(r => r.Lba == 10));
        }

        [TestMethod]
        public void StatusCountsOnlyMajoritySectors()
        {
            static TrackProcessStatus Status(TrackReadStats stats) =>
                TrackProcessStatus.FromResult(new SavedTrack(new[] { "Track 01.wav" }, stats, new RipReadMethod(ReadMode.Standard, true)));
            Assert.AreEqual(2, Status(new TrackReadStats { C2ClearedCount = 5, C2MajorityCount = 2 }).MajoritySectorCount);
            Assert.AreEqual(3, Status(new TrackReadStats { MajorityRecoveredCount = 3 }).MajoritySectorCount);
            Assert.AreEqual(0, Status(new TrackReadStats { C2ClearedCount = 5 }).MajoritySectorCount);
            Assert.IsTrue(TrackProcessStatus.FromResult(null).IsFinished);
            Assert.IsFalse(new TrackProcessStatus(TrackProcessKind.Reading, 0.5).IsFinished);
        }
    }
}
