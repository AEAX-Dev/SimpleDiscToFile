//
//  DriveTypes.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System.Collections.Generic;

namespace SimpleDiscToFile.Drive
{
    // CDReaderBridge が返す、ドライブから読み取れた値と失敗の種類。画面やログに出す文章は呼び出し側が作る。

    /// <summary>接続されている光学ドライブ（ディスク未挿入も含む）</summary>
    /// <param name="Name">"E:" の形のドライブ名</param>
    public sealed record OpticalDriveInfo(string Name, string Vendor, string Product, bool HasDisc);

    /// <summary>SCSI コマンドが失敗した段階</summary>
    public enum DriveCommandFailureStage
    {
        /// <summary>ドライブを開いていないか、排他アクセスを取っていない</summary>
        NoSession,
        /// <summary>コマンドをドライブに送れなかった</summary>
        Send,
        /// <summary>ドライブがコマンドの失敗を返した（または、データが足りない）</summary>
        Execute
    }

    /// <summary>SCSI コマンドの失敗内容</summary>
    public sealed record DriveCommandFailure(DriveCommandFailureStage Stage)
    {
        public int Win32Error { get; init; }
        public byte ScsiStatus { get; init; }
        public byte SenseKey { get; init; }
        public byte Asc { get; init; }
        public byte Ascq { get; init; }
        public int TransferredBytes { get; init; }
        public int ExpectedBytes { get; init; }

        public static DriveCommandFailure From(ScsiResult result, int expectedBytes = 0) =>
            new(result.Win32Error != 0 ? DriveCommandFailureStage.Send : DriveCommandFailureStage.Execute)
            {
                Win32Error = result.Win32Error,
                ScsiStatus = result.ScsiStatus,
                SenseKey = result.SenseKey,
                Asc = result.Asc,
                Ascq = result.Ascq,
                TransferredBytes = result.Transferred,
                ExpectedBytes = expectedBytes
            };
    }

    /// <summary>排他アクセスを取得できなかった理由</summary>
    public enum ExclusiveSessionFailureKind
    {
        DriveNotFound,
        /// <summary>ドライブを開く権限がない</summary>
        NotPermitted,
        /// <summary>他のアプリが使用中</summary>
        InUse,
        AccessFailed
    }

    public sealed record ExclusiveSessionFailure(ExclusiveSessionFailureKind Kind, int Win32Error)
    {
        /// <summary>試した回数ごとの Win32 エラー</summary>
        public IReadOnlyList<int> AttemptErrors { get; init; } = new int[0];
        /// <summary>排他アクセス中のアプリの名前（わかったときだけ）</summary>
        public string Owner { get; init; }
    }

    /// <summary>排他アクセス中に確認した、メディアの状態</summary>
    public enum MediaStatus
    {
        Unavailable,
        Present,
        /// <summary>取り出された、またはトレイが開いた</summary>
        Removed,
        /// <summary>ドライブ本体のイジェクトボタンが押された</summary>
        EjectRequested
    }

    /// <summary>Mode Page 0x2A (CD/DVD Capabilities) を読めたか</summary>
    public enum DriveCapabilityPageState { NotRead, Read, UnexpectedPage, CommandFailed }

    public sealed class DriveDetails
    {
        /// <summary>INQUIRY に失敗したときだけ、その理由</summary>
        public DriveCommandFailure Failure;
        public string Vendor = "";
        public string Product = "";
        public string Revision = "";
        /// <summary>INQUIRY の Byte 7（転送方式）</summary>
        public byte InquiryFlags;
        /// <summary>INQUIRY の Byte 58-73（準拠規格、0 を除く）</summary>
        public List<ushort> VersionDescriptors = new();
        public DriveCapabilityPageState CapabilityPageState;
        /// <summary>Read: Byte 5、UnexpectedPage: 返されたページコード、CommandFailed: SCSI Status</summary>
        public byte CapabilityPageValue;
        public bool IsC2Supported;
        public bool IsAccurateStreamSupported;
    }

    /// <summary>TOC の値が BCD か Binary かを決めた根拠</summary>
    public enum TocFormatEvidenceKind
    {
        /// <summary>A0/A1 のトラック番号が BCD にない値</summary>
        NonBcdTrackCount,
        NonBcdLeadOut,
        NonBcdTrackNumber,
        NonBcdTrackTime,
        /// <summary>最終トラック番号が BCD なら実トラック数と一致する</summary>
        TrackCountMatchesBcd,
        /// <summary>Binary なら秒が 60 以上</summary>
        SecondOutOfRange,
        /// <summary>Binary ならフレームが 75 以上</summary>
        FrameOutOfRange,
        /// <summary>どちらで読んでも同じ値</summary>
        NoDifference,
        /// <summary>トラック 2 の位置を実際に読むと BCD で一致した</summary>
        Track2MatchesBcd,
        /// <summary>トラック 2 の位置を実際に読んでも BCD と言えなかった</summary>
        Track2AssumedBinary,
        /// <summary>生の TOC を読めず、LBA 形式の TOC を使った（形式の判定は不要）</summary>
        FormattedToc
    }

    public sealed class TocFormatEvidence
    {
        public bool IsBcd;
        public TocFormatEvidenceKind Kind;
        /// <summary>根拠になったエントリの番号</summary>
        public byte Point;
        /// <summary>根拠になったエントリの生の値（トラック番号が根拠ならその値）</summary>
        public byte Minute;
        public byte Second;
        public byte Frame;
        public int TrackCount;
        /// <summary>照合したトラック 2 の候補 LBA</summary>
        public uint Lba;
    }

    /// <summary>TOC（目次）から読み取れた値</summary>
    public sealed class DiscToc
    {
        /// <summary>各トラックの開始 LBA。最後の要素はリードアウト（終了位置）</summary>
        public List<uint> Lbas = new();
        public List<bool> PreEmphasisFlags = new();
        public TocFormatEvidence FormatEvidence;
    }

    /// <summary>Q サブチャネルの読み出し方式</summary>
    public enum QScanMode
    {
        Undetermined,
        /// <summary>音声 + Q (2368 bytes)</summary>
        UserQ,
        /// <summary>Q だけ (16 bytes)</summary>
        QOnly,
        /// <summary>RAW P-W だけ (96 bytes)</summary>
        Pack,
        /// <summary>音声 + RAW P-W (2448 bytes)</summary>
        All,
        /// <summary>解析中のトラックの読み始めでは、どの方式でも読めなかった（次のトラックで改めて判定する）</summary>
        NotFound
    }

    /// <summary>Q サブチャネルの値が BCD か Binary かを決めた根拠</summary>
    public enum QFormatEvidenceKind
    {
        /// <summary>RAW P-W から取り出した値なので必ず BCD</summary>
        RawPW,
        MatchedBinary,
        MatchedBcd,
        /// <summary>照合できなかった（BCD とみなす）</summary>
        Undetermined
    }

    /// <param name="Lba">照合したセクタ</param>
    /// <param name="Frame">照合したセクタの生のフレーム値</param>
    public sealed record QFormatEvidence(QFormatEvidenceKind Kind, bool IsBcd, uint Lba, byte Frame);

    /// <summary>1 セクタ分の Q サブチャネル（読めなければ Data は null）</summary>
    public sealed record QSubchannelSample(uint Lba, byte[] Data);

    /// <summary>Q サブチャネルを読めなかった 1 回分の記録</summary>
    public sealed record QReadFailure(QScanMode Mode, uint Lba, DriveCommandFailure CommandFailure);

    /// <summary>1トラック分のギャップ解析で読み取れた事実。代わりの長さや表示をどうするかは呼び出し側が決める</summary>
    public sealed class PregapScanResult
    {
        /// <summary>測れた INDEX 00 の長さ（見つからなければ 0）</summary>
        public uint SectorCount;
        /// <summary>INDEX 01（曲の開始点）を読み取れたか</summary>
        public bool Index01Found;
        /// <summary>ギャップの可能性がある範囲（前の曲だと確認できた最後のセクタより後ろ）で読めなかったセクタ数</summary>
        public uint UnreadSectorCount;
        /// <summary>先頭セクタのプリエンファシス（読めなければ null）</summary>
        public bool? FirstSectorPreEmphasis;

        // 以下は診断ログ用
        public int TrackNumber;
        public uint StartLba;
        public uint ScanStartLba;
        /// <summary>前回の解析より後に読み出し方式を選んだときだけ、その方式</summary>
        public QScanMode SelectedScanMode;
        public QFormatEvidence FormatEvidence;
        public bool IsFormatNewlyDetermined;
        public QSubchannelSample StartSample;
        public uint ReadOkCount;
        public uint ReadFailureCount;
        /// <summary>位置情報 (ADR=1) ではなかったセクタ数</summary>
        public uint NonPositionCount;
        public uint Index00Count;
        public uint IgnoredGlitchCount;
        public int FinalState;
        /// <summary>トラック番号か INDEX が変わった所の、直前と直後の組</summary>
        public List<QSubchannelSample> TransitionSamples = new();
        /// <summary>開始位置の前後</summary>
        public List<QSubchannelSample> BoundarySamples = new();
        public QSubchannelSample Index01Sample;
        public bool HasPreEmphasis;
        public bool AnySectorRead;
        /// <summary>先頭の一部だけ</summary>
        public List<QReadFailure> ReadFailures = new();
    }
}
