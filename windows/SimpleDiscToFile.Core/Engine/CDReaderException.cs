//
//  CDReaderException.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;

namespace SimpleDiscToFile.Engine
{
    public enum CDReaderError
    {
        NoDriveFound,
        NoDiscInSelectedDrive,
        CannotOpenDrive,
        TocReadFailed,
        DiscChanged,
        EjectFailed,
        AlacEncodeFailed,
        FlacEncodeFailed
    }

    /// <summary>画面にそのまま出せる文章を持つエラー（文章は表示言語に合わせる）</summary>
    public sealed class CDReaderException : Exception
    {
        public CDReaderError Error { get; }
        private readonly string _driveName;

        public CDReaderException(CDReaderError error, string driveName = "", Exception inner = null) : base(error.ToString(), inner)
        {
            Error = error;
            _driveName = driveName;
        }

        public override string Message => Error switch
        {
            CDReaderError.NoDriveFound => Loc.T("光学ドライブが見つかりませんでした。"),
            CDReaderError.NoDiscInSelectedDrive => Loc.T("選択中のドライブ（{0}）にディスクが挿入されていません。", _driveName),
            CDReaderError.CannotOpenDrive => Loc.T("ドライブを開けませんでした（権限が不足しているか、他のアプリが使用中です）。"),
            CDReaderError.TocReadFailed => Loc.T("CDの目次情報（TOC）を読み取れませんでした。ディスクが入っているか確認してください。"),
            CDReaderError.DiscChanged => Loc.T("ディスクが入れ替わっていたため、読み込み直しました。トラックリストを確認して、もう一度実行してください。"),
            CDReaderError.EjectFailed => Loc.T("イジェクトに失敗しました。"),
            CDReaderError.AlacEncodeFailed => Loc.T("ALAC（Apple Lossless）エンコードに失敗しました。"),
            CDReaderError.FlacEncodeFailed => Loc.T("FLAC エンコードに失敗しました。"),
            _ => base.Message
        };
    }
}
