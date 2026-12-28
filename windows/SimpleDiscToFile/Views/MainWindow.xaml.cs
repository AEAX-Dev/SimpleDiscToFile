//
//  MainWindow.xaml.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using SimpleDiscToFile.Controls;
using SimpleDiscToFile.Encoders;
using SimpleDiscToFile.Engine;
using SimpleDiscToFile.ViewModels;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics;

namespace SimpleDiscToFile.Views
{
    public sealed partial class MainWindow : Window
    {
#if DEBUG
        private static readonly bool ShowsLog = true;
#else
        private static readonly bool ShowsLog = false;
#endif

        public CDReaderViewModel Reader { get; } = new();

        private readonly DeviceChangeWatcher _deviceWatcher;
        private bool _isDialogOpen;

        public MainWindow()
        {
            InitializeComponent();
            SetUpWindow();

            DrivePicker.Picked += value => Reader.SelectedDriveName = (string)value;
            PregapPicker.Picked += value => Reader.PregapMode = (PregapMode)value;
            SpeedPicker.Picked += value => Reader.ReadSpeed = (int)value;
            LosslessPicker.Picked += value => Reader.LosslessFormat = (LosslessFormat)value;
            ReadModePicker.Picked += value => Reader.ReadMode = (ReadMode)value;
            // どの言語で表示中でも読めるよう、その言語自身の表記にする
            LanguagePicker.Show(new Option[] { new(AppLanguage.Japanese, "日本語"), new(AppLanguage.English, "English") }, Loc.Instance.Language);
            LanguagePicker.Picked += value =>
            {
                Loc.Instance.Language = (AppLanguage)value;
                AppSettings.Save();
            };

            Reader.PropertyChanged += (_, _) => Refresh();
            Loc.Instance.PropertyChanged += (_, _) => Refresh();
            Reader.ErrorOccurred += message => _ = ShowErrorAsync(message);
            Refresh();

            if (ShowsLog)
            {
                LogPanel.Visibility = Visibility.Visible;
                Reader.LogEntries.CollectionChanged += (_, _) => DispatcherQueue.TryEnqueue(() =>
                {
                    if (Reader.LogEntries.Count > 0) LogList.ScrollIntoView(Reader.LogEntries[^1]);
                });
            }

            _deviceWatcher = new DeviceChangeWatcher(WinRT.Interop.WindowNative.GetWindowHandle(this));
            // 通知の処理を待たせないよう、あとで行う
            _deviceWatcher.MediaInserted += () => DispatcherQueue.TryEnqueue(Reader.HandleMediaInserted);
            _deviceWatcher.MediaRemoved += () => DispatcherQueue.TryEnqueue(Reader.HandleMediaRemoved);
            _deviceWatcher.DrivesChanged += () => DispatcherQueue.TryEnqueue(Reader.HandleDrivesChanged);

            AppWindow.Closing += (_, _) => Reader.PrepareForTermination();
            Root.Loaded += (_, _) => Reader.Start();
        }

        private void SetUpWindow()
        {
            AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico"));
            double scale = GetDpiForWindow(WinRT.Interop.WindowNative.GetWindowHandle(this)) / 96.0;
            var screen = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Nearest).WorkArea;
            var size = new SizeInt32(Math.Min((int)(1120 * scale), screen.Width), Math.Min((int)(820 * scale), screen.Height));
            AppWindow.MoveAndResize(new RectInt32(screen.X + (screen.Width - size.Width) / 2, screen.Y + (screen.Height - size.Height) / 2, size.Width, size.Height));
            if (AppWindow.Presenter is OverlappedPresenter presenter)
            {
                presenter.PreferredMinimumWidth = Math.Min((int)(960 * scale), screen.Width);
                presenter.PreferredMinimumHeight = Math.Min((int)(640 * scale), screen.Height);
            }
        }

        [DllImport("user32.dll")]
        private static extern uint GetDpiForWindow(IntPtr window);

        /// <summary>x:Bind で書けない表示（選択肢・見出し・状態で変わる文言）を、いまの状態に合わせる</summary>
        private void Refresh()
        {
            DrivePicker.Show(Reader.DriveOptions, Reader.SelectedDriveName);
            PregapPicker.Show(Reader.PregapOptions, Reader.PregapMode);
            SpeedPicker.Show(Reader.SpeedOptions, Reader.ReadSpeed);
            LosslessPicker.Show(Reader.LosslessOptions, Reader.LosslessFormat);
            ReadModePicker.Show(Reader.ReadModeOptions, Reader.ReadMode);

            MissingDiscText.Text = Loc.T(Reader.IsAutoScanning ? "ディスクを読み込み中..." : "ディスクが挿入されていません");
            PregapScanButton.Content = Loc.T(Reader.IsPregapScanned ? "再解析" : "ギャップ解析");
            RipButtonText.Text = Loc.T(Reader.IsRipping ? "リッピング中..." : "リッピング開始");

            SetHeader(NameColumn, Loc.T("トラックリスト"));
            SetHeader(ProgressColumn, Loc.T("進行状況"));
            SetHeader(LengthColumn, Loc.T("長さ"));
            SetHeader(GapColumn, Loc.T("ギャップ"));
            SetHeader(TocPreEmphasisColumn, $"{Loc.T("プリエンファシス")} (TOC)");
            SetHeader(SectorPreEmphasisColumn, $"{Loc.T("プリエンファシス")} ({Loc.T("先頭セクタ")})");

            CompletionBar.IsOpen = Reader.RipCompletedWithFailure != null;
            CompletionBar.Severity = Reader.RipCompletedWithFailure == true ? InfoBarSeverity.Warning : InfoBarSeverity.Success;
            CompletionBar.Message = Loc.T(Reader.RipCompletedWithFailure == true ? "完了しましたが、読み込めないトラックがありました" : "リッピングが完了しました");
            ToolTipService.SetToolTip(CompletionBar, Loc.T("クリックで閉じる"));
        }

        private static void SetHeader(Microsoft.UI.Xaml.Controls.Tabular.TableViewColumn column, string text)
        {
            if (!Equals(column.Header, text)) column.Header = text;
        }

        // MARK: - 操作

        private void Scan_Click(object sender, RoutedEventArgs e) => Reader.StartScan();
        private void Eject_Click(object sender, RoutedEventArgs e) => Reader.StartEject();
        private void PregapScan_Click(object sender, RoutedEventArgs e) => Reader.StartPregapScan();
        private void CancelPregapScan_Click(object sender, RoutedEventArgs e) => Reader.CancelPregapScan();
        private void CancelRip_Click(object sender, RoutedEventArgs e) => Reader.CancelRipping();
        private void CompletionBar_Tapped(object sender, TappedRoutedEventArgs e) => Reader.DismissRipCompletion();
        private void CompletionBar_CloseClick(InfoBar sender, object args) => Reader.DismissRipCompletion();
        private void ClearLog_Click(object sender, RoutedEventArgs e) => Reader.LogEntries.Clear();

        private void CopyLog_Click(object sender, RoutedEventArgs e)
        {
            var package = new DataPackage();
            package.SetText(string.Join(Environment.NewLine, Reader.LogEntries.Select(entry => entry.Text)));
            try { Clipboard.SetContent(package); }
            catch (COMException) { } // 他のアプリがクリップボードを使用中
        }

        /// <summary>保存先を選んでもらい、リッピングを始める。同じ名前のファイルがあれば、始める前に確認する</summary>
        private async void Rip_Click(object sender, RoutedEventArgs e)
        {
            while (true)
            {
                var dialog = new SaveDialog(Reader, AppWindow.Id);
                if (await ShowDialogAsync(dialog) != ContentDialogResult.Primary) return;
                var existing = Reader.ExistingFileNames(dialog.Folder);
                // 「戻る」なら、同じフォルダのまま保存先の選択画面に戻る
                if (existing.Count == 0 || await ConfirmReplaceAsync(existing))
                {
                    Reader.StartRipping(dialog.Folder);
                    return;
                }
            }
        }

        // MARK: - ダイアログ

        private async Task<bool> ConfirmReplaceAsync(IReadOnlyList<string> fileNames)
        {
            var content = new StackPanel { Spacing = 8 };
            content.Children.Add(new TextBlock { Text = Loc.T("重複するファイル:") });
            content.Children.Add(new ListView { ItemsSource = fileNames, SelectionMode = ListViewSelectionMode.None, MaxHeight = 220 });
            return await ShowDialogAsync(new ContentDialog
            {
                Title = Loc.T("同じ名前のファイルがあります。置き換えますか？"),
                Content = content,
                PrimaryButtonText = Loc.T("置き換える"),
                CloseButtonText = Loc.T("戻る"),
                DefaultButton = ContentDialogButton.Close // Enter キーでうっかり置き換えないようにする
            }) == ContentDialogResult.Primary;
        }

        private Task ShowErrorAsync(string message) => ShowDialogAsync(new ContentDialog
        {
            Title = Loc.T("エラー"),
            Content = message,
            CloseButtonText = "OK",
            DefaultButton = ContentDialogButton.Close
        });

        /// <summary>ダイアログは同時に1つしか出せないので、前のものが閉じるまで待ってから出す</summary>
        private async Task<ContentDialogResult> ShowDialogAsync(ContentDialog dialog)
        {
            while (_isDialogOpen) await Task.Delay(100);
            _isDialogOpen = true;
            try
            {
                dialog.XamlRoot = Root.XamlRoot;
                return await dialog.ShowAsync();
            }
            finally
            {
                _isDialogOpen = false;
            }
        }
    }
}
