//
//  Localization.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;

namespace SimpleDiscToFile
{
    public enum AppLanguage { Japanese, English }

    /// <summary>
    /// 画面の文言。日本語の文言をそのままキーにして、英語の対訳を引く（macOS 版の Localizable.xcstrings にあたる）。
    /// Language を変えると、画面の文言がその場で切り替わる
    /// </summary>
    public sealed class Loc : INotifyPropertyChanged
    {
        public static Loc Instance { get; } = new();

        public event PropertyChangedEventHandler PropertyChanged;

        private AppLanguage _language =
            CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "ja" ? AppLanguage.Japanese : AppLanguage.English;

        public AppLanguage Language
        {
            get => _language;
            set
            {
                if (_language == value) return;
                _language = value;
                PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(Language)));
            }
        }

        private Loc() { }

        /// <summary>選ばれている言語の文言を返す</summary>
        public static string T(string key, params object[] args)
        {
            string text = Instance.Language == AppLanguage.English && English.TryGetValue(key, out var english) ? english : key;
            return args.Length == 0 ? text : string.Format(CultureInfo.InvariantCulture, text, args);
        }

        public static bool HasEnglish(string key) => English.ContainsKey(key);

        private static readonly Dictionary<string, string> English = new()
        {
            ["(スペース)01, 02..."] = "(space)01, 02...",
            ["ALAC（Apple Lossless）エンコードに失敗しました。"] = "ALAC (Apple Lossless) encoding failed.",
            ["C2でも修復できないエラーが発生したかの情報の取得ができませんでした。"] = "Could not get C2 information, so errors that C2 could not repair may have gone undetected.",
            ["CDドライブをスキャン"] = "Scan CD Drive",
            ["CDの目次情報（TOC）を読み取れませんでした。ディスクが入っているか確認してください。"] = "The CD's table of contents (TOC) could not be read. Check that a disc is inserted.",
            ["FLAC エンコードに失敗しました。"] = "FLAC encoding failed.",
            ["あり"] = "Yes",
            ["イジェクト"] = "Eject",
            ["イジェクトに失敗しました。"] = "The disc could not be ejected.",
            ["インデックスに分割する"] = "Split by index",
            ["インデックスを表示する"] = "Show indexes",
            ["エラー"] = "Error",
            ["エラー時の処理:"] = "On read errors:",
            ["ギャップ"] = "Gap",
            ["ギャップの読み取れないトラックがありました"] = "The gap could not be read on some tracks",
            ["ギャップを読み取れませんでした"] = "The gap could not be read",
            ["ギャップ解析"] = "Analyze Gaps",
            ["キャンセル"] = "Cancel",
            ["クリックで閉じる"] = "Click to dismiss",
            ["ここに保存"] = "Save Here",
            ["データのチェック:"] = "Data check:",
            ["ディスクが入れ替わっていたため、読み込み直しました。トラックリストを確認して、もう一度実行してください。"] = "The disc was changed, so it has been rescanned. Check the track list and try again.",
            ["ディスクが挿入されていません"] = "No disc inserted",
            ["ディスクを読み込み中..."] = "Reading disc...",
            ["ドライブを開けませんでした（権限が不足しているか、他のアプリが使用中です）。"] = "The drive could not be opened. You may not have permission, or another app may be using it.",
            ["トラックリスト"] = "Tracks",
            ["なし"] = "No",
            ["ファイル名:"] = "File name:",
            ["プリエンファシス"] = "Pre-emphasis",
            ["プレギャップ:"] = "Pregap:",
            ["より多くリトライし、エラーなしで読めたデータのみ使う"] = "Retry more and use only data read without errors",
            ["リッピングが完了しました"] = "Ripping complete",
            ["リッピングデータの保存先を選択"] = "Choose where to save the ripped files",
            ["リッピング中..."] = "Ripping...",
            ["リッピング開始"] = "Start Ripping",
            ["リトライし、エラーが解消しなければ多く出たデータを使う"] = "Retry; if errors remain, use the most frequent data",
            ["ログクリア"] = "Clear Log",
            ["例: {0}"] = "Example: {0}",
            ["先頭セクタ"] = "First Sector",
            ["光学ドライブ"] = "Optical Drive",
            ["光学ドライブが検出されていません"] = "No optical drive detected",
            ["光学ドライブが見つかりませんでした。"] = "No optical drive was found.",
            ["再スキャン"] = "Rescan",
            ["再解析"] = "Reanalyze",
            ["完了しましたが、読み込めないトラックがありました"] = "Complete, but some tracks could not be read",
            ["最大"] = "Max",
            ["取得不可"] = "Unavailable",
            ["可逆圧縮で出力"] = "Use lossless compression",
            ["同じ名前のファイルがあります。置き換えますか？"] = "Files with the same names already exist. Replace them?",
            ["多数決で決めたセクタ数: {0}"] = "Sectors settled by majority vote: {0}",
            ["実行ログ"] = "Log",
            ["戻る"] = "Back",
            ["接続ドライブ:"] = "Drive:",
            ["既定に戻す"] = "Restore Defaults",
            ["検知できないドライブです"] = "This drive can't detect errors",
            ["未チェック"] = "Not checked",
            ["置き換える"] = "Replace",
            ["行う"] = "On",
            ["行わない"] = "Off",
            ["解析中"] = "Analyzing",
            ["解析中止"] = "Stop Analysis",
            ["言語"] = "Language",
            ["速度:"] = "Speed:",
            ["進行状況"] = "Progress",
            ["選択中のドライブ: {0}"] = "Selected drive: {0}",
            ["選択中のドライブ（{0}）にディスクが挿入されていません。"] = "There is no disc in the selected drive ({0}).",
            ["重複するファイル:"] = "Duplicate files:",
            ["長さ"] = "Length",
            ["開始位置"] = "Start",
            ["除去しない"] = "Keep",
            ["除去する"] = "Remove",

            // Windows 版だけの文言
            ["保存先:"] = "Save to:",
            ["参照..."] = "Browse...",
            ["保存先のフォルダが見つかりません。"] = "The destination folder was not found.",
            ["ログをコピー"] = "Copy Log",
        };
    }
}
