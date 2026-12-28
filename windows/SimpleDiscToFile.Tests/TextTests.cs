//
//  TextTests.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using SimpleDiscToFile.Drive;
using SimpleDiscToFile.Engine;

namespace SimpleDiscToFile.Tests
{
    [TestClass]
    [DoNotParallelize]
    public class LocalizationTests
    {
        private static string ProjectFolder([CallerFilePath] string path = "") => Path.GetDirectoryName(Path.GetDirectoryName(path));

        /// <summary>画面で使っている文言には、すべて英語の訳がある</summary>
        [TestMethod]
        public void EveryTextHasEnglish()
        {
            var keys = new HashSet<string>();
            foreach (string project in new[] { "SimpleDiscToFile", "SimpleDiscToFile.Core" })
            foreach (string file in Directory.EnumerateFiles(Path.Combine(ProjectFolder(), project), "*.*", SearchOption.AllDirectories))
            {
                if (Regex.IsMatch(file, @"\\(obj|bin)\\")) continue;
                string pattern = Path.GetExtension(file) switch
                {
                    ".cs" => @"\bT\(\s*""((?:[^""\\]|\\.)*)""",
                    ".xaml" => @"Localize\.\w+=""([^""]*)""",
                    _ => null
                };
                if (pattern == null) continue;
                foreach (Match match in Regex.Matches(File.ReadAllText(file), pattern)) keys.Add(Regex.Unescape(match.Groups[1].Value));
            }
            Assert.IsGreaterThan(40, keys.Count);
            var missing = keys.Where(key => !Loc.HasEnglish(key)).ToArray();
            Assert.IsEmpty(missing, string.Join("\n", missing));
        }

        [TestMethod]
        public void SwitchesLanguage()
        {
            var original = Loc.Instance.Language;
            try
            {
                Loc.Instance.Language = AppLanguage.English;
                Assert.AreEqual("Eject", Loc.T("イジェクト"));
                Loc.Instance.Language = AppLanguage.Japanese;
                Assert.AreEqual("イジェクト", Loc.T("イジェクト"));
            }
            finally
            {
                Loc.Instance.Language = original;
            }
        }
    }

    [TestClass]
    public class DriveLogTextTests
    {
        [TestMethod]
        public void MissingDriveIsReportedByKind()
        {
            using var bridge = new CDReaderBridge();
            // 光学ドライブに使われることのない名前
            Assert.AreEqual(ExclusiveSessionFailureKind.DriveNotFound, bridge.StartExclusiveSession("NoSuchDrive:").Kind);
            Assert.IsFalse(bridge.IsInExclusiveSession);
        }

        /// <summary>どの失敗でも、文章を作るところで例外にならない</summary>
        [TestMethod]
        public void EveryFailureHasText()
        {
            foreach (var kind in Enum.GetValues<ExclusiveSessionFailureKind>())
                Assert.IsFalse(string.IsNullOrWhiteSpace(DriveLogText.ExclusiveSessionFailure(new(kind, 5) { AttemptErrors = new[] { 5 }, Owner = "app" }, "X:")));
            foreach (var stage in Enum.GetValues<DriveCommandFailureStage>())
                Assert.IsFalse(string.IsNullOrWhiteSpace(DriveLogText.CommandFailure(new(stage), DriveLogText.StopMotor)));
            StringAssert.Contains(DriveLogText.CommandFailure(
                new(DriveCommandFailureStage.Execute) { ScsiStatus = 2, SenseKey = 5, Asc = 0x20, Ascq = 1 }, DriveLogText.StopMotor), "SenseKey=0x05, ASC=0x20, ASCQ=0x01");
        }
    }
}
