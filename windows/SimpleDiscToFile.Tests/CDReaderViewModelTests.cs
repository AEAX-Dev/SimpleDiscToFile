//
//  CDReaderViewModelTests.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Threading;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using SimpleDiscToFile.Drive;
using SimpleDiscToFile.Engine;
using SimpleDiscToFile.ViewModels;

namespace SimpleDiscToFile.Tests
{
    /// <summary>作り物のディスクで、起動からスキャン・ギャップ解析・リッピング・イジェクトまでを通す</summary>
    [TestClass]
    public sealed class CDReaderViewModelTests : IDisposable
    {
        /// <summary>画面のスレッドの代わり。届いた処理を、テストのスレッドで順番に動かす</summary>
        private sealed class TestContext : SynchronizationContext
        {
            private readonly BlockingCollection<(SendOrPostCallback Work, object State)> _queue = new();
            public override void Post(SendOrPostCallback work, object state) => _queue.Add((work, state));

            public void RunUntil(Func<bool> condition)
            {
                var stopwatch = Stopwatch.StartNew();
                while (!condition())
                {
                    if (stopwatch.Elapsed.TotalSeconds > 20) Assert.Fail("終わらない");
                    if (_queue.TryTake(out var item, 50)) item.Work(item.State);
                }
            }
        }

        private readonly TempFolder _folder = new();
        private readonly TestContext _context = new();
        private readonly SynchronizationContext _original = SynchronizationContext.Current;
        private readonly FakeDiscBridge _bridge = FakeDiscBridge.ThreeTracks(hasIndexes: true);
        private readonly List<string> _errors = new();
        private bool _hasDisc = true;
        private readonly CDReaderViewModel _reader;

        public CDReaderViewModelTests()
        {
            SynchronizationContext.SetSynchronizationContext(_context);
            _bridge.HasExclusiveAccess = false;
            // リッピングを短く終わらせるため、曲を短くする
            _bridge.Marks = new() { (0, 1, 1), (1850, 2, 0), (2000, 2, 1), (3000, 2, 2), (4850, 3, 0), (5000, 3, 1) };
            _bridge.LeadOut = 6000;
            _reader = new CDReaderViewModel(_bridge, () => new() { new OpticalDriveInfo("X:", "TEST", "DRIVE", _hasDisc) });
            _reader.ErrorOccurred += _errors.Add;
        }

        public void Dispose()
        {
            _reader.PrepareForTermination();
            SynchronizationContext.SetSynchronizationContext(_original);
            _folder.Dispose();
        }

        private void Start()
        {
            _reader.Start();
            _context.RunUntil(() => _reader.CanOperate);
        }

        private void Analyze()
        {
            _reader.StartPregapScan();
            _context.RunUntil(() => _reader.CanOperate);
        }

        private void Rip()
        {
            _reader.StartRipping(_folder.Path);
            _context.RunUntil(() => _reader.CanOperate);
        }

        [TestMethod]
        public void StartsWithoutDisc()
        {
            _hasDisc = false;
            Start();
            Assert.IsTrue(_reader.HasDrives);
            Assert.IsFalse(_reader.CanStart);
            Assert.IsEmpty(_errors);
        }

        [TestMethod]
        public void ScansDiscAtStart()
        {
            Start();
            Assert.IsTrue(_reader.CanStart);
            CollectionAssert.AreEqual(new[] { "Track 01", "Track 02", "Track 03" }, _reader.Rows.Select(r => r.Name).ToArray());
            CollectionAssert.AreEqual(new[] { false, true, false }, _reader.Rows.Select(r => r.HasTocPreEmphasis).ToArray());
            Assert.IsTrue(_bridge.HasExclusiveAccess);
        }

        [TestMethod]
        public void AnalyzesGapsAndShowsIndexes()
        {
            Start();
            var track1 = _reader.Rows[0];
            Analyze();
            Assert.AreEqual(PregapMode.Remove, _reader.PregapMode);
            Assert.AreEqual(5, _reader.Rows.Count);
            CollectionAssert.AreEqual(new[] { true, true, false, false, true }, _reader.Rows.Select(r => r.IsTrack).ToArray());
            Assert.AreEqual("0:02", _reader.Rows[1].GapText);
            _reader.ShowsIndexes = false;
            Assert.AreEqual(3, _reader.Rows.Count);
            Assert.AreEqual(track1.Name, _reader.Rows[0].Name);
        }

        [TestMethod]
        public void RipsWithoutGapsAndSplitsByIndex()
        {
            Start();
            Analyze();
            _reader.SplitsByIndex = true;
            Rip();
            CollectionAssert.AreEqual(new[] { "Track 01.wav", "Track 02-01.wav", "Track 02-02.wav", "Track 03.wav" }, _folder.Names);
            // 1 曲目は、2 曲目の前のギャップの手前まで
            CollectionAssert.AreEqual(FakeSectorReader.Pcm(0, 1850), System.IO.File.ReadAllBytes(_folder.File("Track 01.wav")).Skip(44).ToArray());
            CollectionAssert.AreEqual(FakeSectorReader.Pcm(3000, 4850), System.IO.File.ReadAllBytes(_folder.File("Track 02-02.wav")).Skip(44).ToArray());
            Assert.IsFalse(_reader.RipCompletedWithFailure);
            Assert.IsTrue(_reader.Rows.Where(r => r.IsTrack).All(r => r.IsDone));
            Assert.HasCount(4, _reader.ExistingFileNames(_folder.Path));
            Assert.IsEmpty(_errors);
        }

        [TestMethod]
        public void ShowsFailedTrack()
        {
            Start();
            _bridge.UnreadableAudio = 2500;
            Rip();
            Assert.IsTrue(_reader.RipCompletedWithFailure);
            CollectionAssert.AreEqual(new[] { false, true, false }, _reader.Rows.Select(r => r.IsFailed).ToArray());
            CollectionAssert.AreEqual(new[] { "Track 01.wav", "Track 03.wav" }, _folder.Names);
        }

        [TestMethod]
        public void CancelsRipping()
        {
            Start();
            bool hasStarted = false;
            _bridge.OnReadAudio = _ => hasStarted = true;
            _reader.StartRipping(_folder.Path);
            _context.RunUntil(() => hasStarted);
            _reader.CancelRipping();
            _context.RunUntil(() => _reader.CanOperate);
            Assert.IsNull(_reader.RipCompletedWithFailure);
            Assert.IsEmpty(_errors);
            Assert.AreEqual("unlock", _bridge.Steps.Last(s => s.EndsWith("lock")));
        }

        [TestMethod]
        public void Ejects()
        {
            Start();
            _hasDisc = false;
            _reader.StartEject();
            _context.RunUntil(() => _reader.CanOperate);
            CollectionAssert.Contains(_bridge.Steps, "eject");
            Assert.IsFalse(_reader.IsDiskInserted);
            Assert.AreEqual(0, _reader.Rows.Count);
            Assert.IsFalse(_bridge.HasExclusiveAccess);
        }

        [TestMethod]
        public void InsertsAndRemovesDisc()
        {
            _hasDisc = false;
            Start();
            _hasDisc = true;
            _reader.HandleMediaInserted();
            _context.RunUntil(() => _reader.CanStart);
            Assert.AreEqual(3, _reader.Rows.Count);
        }
    }
}
