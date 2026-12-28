//
//  DriveTests.cs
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
    [TestClass]
    public class TocParserTests
    {
        /// <summary>生の TOC (Format 2) の応答を作る</summary>
        private static byte[] Raw(bool isBcd, int firstTrack, int lastTrack, uint leadOut, params (int Track, uint Lba, byte Control)[] tracks)
        {
            byte E(uint v) => (byte)(isBcd ? ((v / 10) << 4) | (v % 10) : v);
            var body = new List<byte>();
            void Add(byte control, byte point, byte m, byte s, byte f) => body.AddRange(new byte[] { 1, (byte)(0x10 | control), 0, point, 0, 0, 0, 0, m, s, f });
            void AddTime(byte control, byte point, uint lba) => Add(control, point, E((lba + 150) / 4500), E((lba + 150) / 75 % 60), E((lba + 150) % 75));
            Add(0, 0xA0, E((uint)firstTrack), 0, 0);
            Add(0, 0xA1, E((uint)lastTrack), 0, 0);
            AddTime(0, 0xA2, leadOut);
            foreach (var t in tracks) AddTime(t.Control, E((uint)t.Track), t.Lba);
            int length = body.Count + 2;
            return new byte[] { (byte)(length >> 8), (byte)length, 1, 1 }.Concat(body).ToArray();
        }

        [TestMethod]
        [DataRow(true)]
        [DataRow(false)]
        public void ParsesBothFormats(bool isBcd)
        {
            var tracks = Enumerable.Range(1, 12).Select(t => (t, (uint)((t - 1) * 15000), (byte)(t == 2 ? 1 : 0))).ToArray();
            var toc = TocParser.ParseRaw(Raw(isBcd, 1, 12, 200_000, tracks), _ => null);
            CollectionAssert.AreEqual(tracks.Select(t => t.Item2).Append(200_000u).ToArray(), toc.Lbas);
            CollectionAssert.AreEqual(Enumerable.Range(1, 12).Select(t => t == 2).ToArray(), toc.PreEmphasisFlags);
            Assert.AreEqual(isBcd, toc.FormatEvidence.IsBcd);
        }

        /// <summary>LBA 形式 (Format 0) の TOC</summary>
        [TestMethod]
        public void ParsesFormattedToc()
        {
            var data = new byte[]
            {
                0, 26, 1, 2,
                0, 0x10, 1, 0, 0, 0, 0, 37,
                0, 0x11, 2, 0, 0, 0, 0x27, 0x10,
                0, 0x10, 0xAA, 0, 0, 1, 0, 0
            };
            var toc = TocParser.ParseFormatted(data);
            CollectionAssert.AreEqual(new uint[] { 37, 10000, 65536 }, toc.Lbas);
            CollectionAssert.AreEqual(new[] { false, true }, toc.PreEmphasisFlags);
        }

        [TestMethod]
        public void RejectsBrokenData()
        {
            Assert.IsNull(TocParser.ParseRaw(new byte[2], _ => null));
            Assert.IsNull(TocParser.ParseFormatted(new byte[] { 0, 2, 1, 1 }));
        }

        /// <summary>データトラックでは、同じビットが別の意味になるのでプリエンファシスとしない</summary>
        [TestMethod]
        public void PreEmphasisFlag()
        {
            Assert.IsTrue(TocParser.HasPreEmphasis(1));
            Assert.IsTrue(TocParser.HasPreEmphasis(3));
            Assert.IsFalse(TocParser.HasPreEmphasis(0));
            Assert.IsFalse(TocParser.HasPreEmphasis(5));
        }

        [TestMethod]
        public void ExtractsQFromRawSubchannel()
        {
            var q = Enumerable.Range(1, 12).Select(i => (byte)(i * 19)).ToArray();
            var raw = new byte[100];
            for (int i = 0; i < 96; i++) raw[4 + i] = (byte)(0xBF | ((q[i / 8] >> (7 - i % 8)) & 1) << 6);
            var result = new byte[12];
            CDReaderBridge.ExtractQ(raw, 4, result);
            CollectionAssert.AreEqual(q, result);
        }

        [TestMethod]
        public void ParsesMediaStatus()
        {
            static MediaStatus Parse(byte header, byte mediaEvent, byte status) => CDReaderBridge.ParseMediaStatus(new byte[] { 0, 6, header, 0x10, mediaEvent, status, 0, 0 });
            Assert.AreEqual(MediaStatus.Present, Parse(0x04, 0, 0x02));
            Assert.AreEqual(MediaStatus.Removed, Parse(0x04, 0, 0x01));
            Assert.AreEqual(MediaStatus.EjectRequested, Parse(0x04, 1, 0x02));
            Assert.AreEqual(MediaStatus.Present, Parse(0x80, 0, 0));
        }
    }

    [TestClass]
    public class DiscScanTests
    {
        private sealed class ScanBridge : CDReaderBridge
        {
            public bool CanOpen = true, HasToc = true;
            public readonly List<string> Steps = new();
            public override bool OpenDrive(string driveName) { Steps.Add($"open {driveName}"); return CanOpen; }
            public override void CloseDrive() => Steps.Add("close");
            public override DriveDetails GetDriveDetails() { Steps.Add("details"); return new DriveDetails { Product = "TEST" }; }
            public override DiscToc ReadToc() { Steps.Add("toc"); return HasToc ? new DiscToc { Lbas = { 37, 10000, 20000 }, PreEmphasisFlags = { false, true } } : null; }
            public override void ProbeQSubchannelCapabilities() => Steps.Add("probe");
        }

        [TestMethod]
        public void ReadsDriveAndTocThenCloses()
        {
            var bridge = new ScanBridge();
            var scan = CDReaderEngine.ScanDisc(bridge, "X:");
            Assert.AreEqual("TEST", scan.DriveDetails.Product);
            Assert.IsTrue(scan.HasTracks);
            CollectionAssert.AreEqual(new[] { "open X:", "details", "toc", "probe", "close" }, bridge.Steps);
        }

        [TestMethod]
        public void UnreadableTocStillReturnsDriveDetails()
        {
            var bridge = new ScanBridge { HasToc = false };
            var scan = CDReaderEngine.ScanDisc(bridge, "X:");
            Assert.IsFalse(scan.HasTracks);
            Assert.AreEqual("TEST", scan.DriveDetails.Product);
            CollectionAssert.AreEqual(new[] { "open X:", "details", "toc", "close" }, bridge.Steps);
        }

        [TestMethod]
        public void DriveCannotBeOpened() => Assert.IsNull(CDReaderEngine.ScanDisc(new ScanBridge { CanOpen = false }, "X:"));

        private static string Wait(string drive, string[] others, params string[][] answers)
        {
            int i = 0;
            return CDReaderEngine.WaitForDisc(drive, others, CancellationToken.None, 0, () => answers[Math.Min(i++, answers.Length - 1)].ToList());
        }

        [TestMethod]
        public void WaitsForTheDisc()
        {
            Assert.AreEqual("E:", Wait("E:", null, new string[0], new[] { "F:" }, new[] { "F:", "E:" }));
            // 接続し直されて文字が変わったドライブを見つける（もともとある別のドライブは選ばない）
            Assert.AreEqual("H:", Wait("E:", new[] { "F:" }, new string[0], new[] { "F:" }, new[] { "F:", "H:" }));
            Assert.AreEqual("E:", Wait("E:", new string[0], new[] { "H:", "E:" }));
            Assert.IsNull(Wait("E:", new[] { "F:" }, new[] { "F:" }));
        }
    }

    [TestClass]
    public class EjectTests
    {
        private sealed class EjectBridge : CDReaderBridge
        {
            public bool IsHolding = true, Succeeds = true;
            public int Commands;
            public override bool IsInExclusiveSession => IsHolding;
            public override void EndExclusiveSession() => IsHolding = false;
            public override DriveCommandFailure EjectExclusive() { Commands++; return Succeeds ? null : new DriveCommandFailure(DriveCommandFailureStage.Execute); }
        }

        private int _windowsCount;
        private bool _wasHolding;

        private EjectFailure Eject(EjectBridge bridge, int windowsError = 0) => CDReaderEngine.EjectDisc(bridge, "X:", _ =>
        {
            _windowsCount++;
            _wasHolding = bridge.IsHolding;
            return windowsError;
        });

        [TestMethod]
        public void EjectsDirectlyWhileHoldingAccess()
        {
            var bridge = new EjectBridge();
            Assert.IsNull(Eject(bridge));
            Assert.AreEqual((1, 0, false), (bridge.Commands, _windowsCount, bridge.IsHolding));
        }

        [TestMethod]
        public void FallsBackToWindowsAfterReleasingAccess()
        {
            Assert.IsNull(Eject(new EjectBridge { Succeeds = false }));
            Assert.AreEqual((1, false), (_windowsCount, _wasHolding));
        }

        [TestMethod]
        public void ReportsReasons()
        {
            var both = Eject(new EjectBridge { Succeeds = false }, 5);
            Assert.AreEqual((DriveCommandFailureStage.Execute, 5), (both.Command.Stage, both.WindowsError));
            var windowsOnly = Eject(new EjectBridge { IsHolding = false }, 5);
            Assert.IsNull(windowsOnly.Command);
            StringAssert.StartsWith(DriveLogText.EjectFailure(windowsOnly), "Windows: ");
        }
    }
}
