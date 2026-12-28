//
//  SaveDialog.xaml.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.IO;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Windows.Storage.Pickers;
using SimpleDiscToFile.Engine;
using SimpleDiscToFile.ViewModels;

namespace SimpleDiscToFile.Views
{
    /// <summary>保存先のフォルダと、ファイル名の付け方を選ぶ画面</summary>
    public sealed partial class SaveDialog : ContentDialog
    {
        private readonly CDReaderViewModel _reader;
        private readonly WindowId _windowId;

        /// <summary>選ばれたフォルダ（「ここに保存」で閉じたときに使う）</summary>
        public string Folder { get; private set; }

        public SaveDialog(CDReaderViewModel reader, WindowId windowId)
        {
            _reader = reader;
            _windowId = windowId;
            InitializeComponent();
            Title = Loc.T("リッピングデータの保存先を選択");
            PrimaryButtonText = Loc.T("ここに保存");
            CloseButtonText = Loc.T("キャンセル");
            FolderBox.Text = Directory.Exists(AppSettings.LastFolder)
                ? AppSettings.LastFolder
                : Environment.GetFolderPath(Environment.SpecialFolder.MyMusic);
            StylePicker.Picked += _ => UpdateExample();
            ShowNaming(reader.FileNaming);
        }

        private TrackFileNaming Naming => new(PrefixBox.Text, StylePicker.Selected is NumberStyle style ? style : NumberStyle.Space);

        private void ShowNaming(TrackFileNaming naming)
        {
            StylePicker.Show(new Option[]
            {
                new(NumberStyle.Space, Loc.T("(スペース)01, 02...")),
                new(NumberStyle.Plain, "01, 02..."),
                new(NumberStyle.Hyphen, "-01, -02..."),
                new(NumberStyle.Underscore, "_01, _02...")
            }, naming.NumberStyle);
            PrefixBox.Text = naming.Prefix;
            UpdateExample();
        }

        private void UpdateExample()
        {
            ExampleText.Text = Loc.T("例: {0}", _reader.ExampleFileName(Naming));
            RestoreButton.IsEnabled = Naming != new TrackFileNaming();
        }

        private void PrefixBox_TextChanged(object sender, TextChangedEventArgs e) => UpdateExample();

        private void Restore_Click(object sender, RoutedEventArgs e) => ShowNaming(new TrackFileNaming());

        private async void Browse_Click(object sender, RoutedEventArgs e)
        {
            var picker = new FolderPicker(_windowId);
            if (Directory.Exists(FolderBox.Text)) picker.SuggestedStartFolder = FolderBox.Text;
            var result = await picker.PickSingleFolderAsync();
            if (result == null) return;
            FolderBox.Text = result.Path;
            FolderError.IsOpen = false;
        }

        private void Save_Click(ContentDialog sender, ContentDialogButtonClickEventArgs args)
        {
            string folder = FolderBox.Text.Trim();
            if (!Path.IsPathFullyQualified(folder) || !Directory.Exists(folder))
            {
                FolderError.IsOpen = true;
                args.Cancel = true;
                return;
            }
            Folder = folder;
            _reader.FileNaming = Naming;
            AppSettings.LastFolder = folder;
            AppSettings.Save();
        }
    }
}
