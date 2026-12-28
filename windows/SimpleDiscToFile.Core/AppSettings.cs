//
//  AppSettings.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Diagnostics;
using System.IO;
using System.Linq;

namespace SimpleDiscToFile
{
    /// <summary>次の起動でも使う設定（表示言語と、最後に選んだ保存先）。%APPDATA%\SimpleDiscToFile\settings.txt に入れる</summary>
    public static class AppSettings
    {
        private static readonly string FilePath = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "SimpleDiscToFile", "settings.txt");

        public static string LastFolder { get; set; } = "";

        public static void Load()
        {
            try
            {
                if (!File.Exists(FilePath)) return;
                var values = File.ReadAllLines(FilePath)
                    .Select(line => line.Split(new[] { '=' }, 2))
                    .Where(pair => pair.Length == 2)
                    .ToLookup(pair => pair[0], pair => pair[1]);
                if (Enum.TryParse(values["language"].FirstOrDefault(), out AppLanguage language)) Loc.Instance.Language = language;
                LastFolder = values["folder"].FirstOrDefault() ?? "";
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                Debug.WriteLine($"[AppSettings] {e.Message}");
            }
        }

        public static void Save()
        {
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(FilePath));
                File.WriteAllLines(FilePath, new[] { $"language={Loc.Instance.Language}", $"folder={LastFolder}" });
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                Debug.WriteLine($"[AppSettings] {e.Message}");
            }
        }
    }
}
