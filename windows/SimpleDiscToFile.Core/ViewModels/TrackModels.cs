//
//  TrackModels.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Linq;
using SimpleDiscToFile.Engine;

namespace SimpleDiscToFile.ViewModels
{
    /// <summary>接続されている光学ドライブ（ディスク未挿入も含む）</summary>
    /// <param name="Name">"E:" の形のドライブ名</param>
    public sealed record OpticalDrive(string Name, string Vendor, string Product, bool HasDisc)
    {
        /// <summary>画面とログに出すドライブ名</summary>
        public string DisplayName
        {
            get
            {
                string names = string.Join(" ", new[] { Vendor, Product }.Where(n => n != ""));
                return $"{(names == "" ? Loc.T("光学ドライブ") : names)} ({Name})";
            }
        }
    }

    /// <summary>
    /// 実行ログの 1 行。文字列のまま ListView に渡すと、同じ文章の行があるときに、読み上げソフトなどから調べられた画面が固まる。
    /// そのため、同じ文章でも別々のものとして扱われるクラスにする
    /// </summary>
    public sealed class LogEntry
    {
        public string Text { get; }
        public LogEntry(string text) => Text = text;
    }

    public enum PreEmphasisStatus { Unchecked, Present, Absent, Unavailable }

    public static class PreEmphasisStatuses
    {
        public static PreEmphasisStatus From(bool? value) =>
            value == null ? PreEmphasisStatus.Unavailable : value.Value ? PreEmphasisStatus.Present : PreEmphasisStatus.Absent;

        public static string DisplayText(this PreEmphasisStatus status) => status switch
        {
            PreEmphasisStatus.Unchecked => Loc.T("未チェック"),
            PreEmphasisStatus.Present => Loc.T("あり"),
            PreEmphasisStatus.Absent => Loc.T("なし"),
            _ => Loc.T("取得不可")
        };
    }

    public enum TrackProcessKind { Idle, Analyzing, Waiting, Reading, Done, Failed }

    /// <summary>読み込み処理中・ギャップ解析中のトラックごとの状態（画面はこれをそのまま表示する）</summary>
    /// <param name="Progress">Reading: トラック内の進捗（0.0〜1.0）</param>
    /// <param name="MajoritySectorCount">Done: 多数決で決めたセクタ数</param>
    public sealed record TrackProcessStatus(TrackProcessKind Kind, double Progress = 0, int MajoritySectorCount = 0)
    {
        public static readonly TrackProcessStatus Idle = new(TrackProcessKind.Idle);

        /// <param name="saved">読み込みに失敗したら null</param>
        public static TrackProcessStatus FromResult(SavedTrack saved) =>
            saved == null ? new(TrackProcessKind.Failed) : new(TrackProcessKind.Done, 1, saved.Stats.MajoritySectorCount);

        /// <summary>処理が終わり、結果の ✓ / ✗ を表示する状態か</summary>
        public bool IsFinished => Kind is TrackProcessKind.Done or TrackProcessKind.Failed;
    }

    /// <summary>トラック1つ分の情報</summary>
    public sealed record TrackInfo(int TrackNumber, uint StartLba, uint SectorCount, PreEmphasisStatus TocPreEmphasis)
    {
        /// <summary>このトラック自身のプレギャップ (INDEX 00) の長さ</summary>
        public uint PregapSectors { get; init; }
        /// <summary>次のトラックのプレギャップの長さ（このトラックの末尾に含まれる）</summary>
        public uint TrailingPregapSectors { get; init; }
        /// <summary>ギャップの一部または全部を読み取れなかった（PregapSectors は 1 曲目が 2 秒、それ以外は 0）</summary>
        public bool IsPregapUnreadable { get; init; }
        public PreEmphasisStatus FirstSectorPreEmphasis { get; init; } = PreEmphasisStatus.Unchecked;
        /// <summary>トラックの中のインデックス（INDEX 01 だけのトラックでは空）</summary>
        public IReadOnlyList<TrackIndex> Indexes { get; init; } = Array.Empty<TrackIndex>();

        /// <summary>ギャップ解析の結果をすべて消したもの</summary>
        public TrackInfo WithoutPregapAnalysis() => new(TrackNumber, StartLba, SectorCount, TocPreEmphasis);

        /// <summary>INDEX 00 の長さ（なければ "--:--"）</summary>
        public string Index00Text => PregapSectors == 0 ? "--:--" : $"{PregapSectors / 75 / 60}:{PregapSectors / 75 % 60:00}";

        /// <summary>INDEX 01（曲本編）の長さ</summary>
        public string Index01Text => TimeText(Math.Max(0, (int)(SectorCount / 75) - (int)(TrailingPregapSectors / 75)));

        public static string TimeText(long seconds) => $"{seconds / 60:00}:{seconds % 60:00}";
    }

    // MARK: - トラックリストの行

    /// <summary>トラックリストの1行。TableView の列にはテンプレートを1つしか指定できないため、トラックとインデックスで同じ型を使う</summary>
    public abstract class TrackListRow : INotifyPropertyChanged
    {
        public event PropertyChangedEventHandler PropertyChanged;
        /// <summary>行の中のすべての表示を更新する</summary>
        public void Refresh() => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(""));

        /// <summary>トラックの行か（インデックスの行なら false）</summary>
        public abstract bool IsTrack { get; }
        public bool IsIndex => !IsTrack;
        public abstract string Name { get; }
        public abstract string LengthText { get; }

        public virtual string GapText => "";
        public virtual bool IsGapUnreadable => false;
        public virtual string TocPreEmphasisText => "";
        public virtual bool HasTocPreEmphasis => false;
        public virtual string FirstSectorPreEmphasisText => "";
        public virtual bool HasFirstSectorPreEmphasis => false;

        public virtual bool IsAnalyzing => false;
        public virtual bool IsReading => false;
        public virtual double Progress => 0;
        public virtual bool IsDone => false;
        public virtual bool IsDoneByMajority => false;
        public virtual bool IsFailed => false;
        public virtual string MajorityText => "";

        public string AnalyzingText => Loc.T("解析中");
        public string GapUnreadableText => Loc.T("ギャップを読み取れませんでした");
        public bool HasNoTocPreEmphasis => !HasTocPreEmphasis;
        public bool HasNoFirstSectorPreEmphasis => !HasFirstSectorPreEmphasis;
    }

    public sealed class TrackRow : TrackListRow
    {
        public TrackInfo Track { get; private set; }
        public TrackProcessStatus Status { get; private set; } = TrackProcessStatus.Idle;

        public TrackRow(TrackInfo track) => Track = track;

        public void Update(TrackInfo track, TrackProcessStatus status)
        {
            if (Track == track && Status == status) return;
            Track = track;
            Status = status;
            Refresh();
        }

        public override bool IsTrack => true;
        public override string Name => $"Track {Track.TrackNumber:00}";
        public override string LengthText => Track.Index01Text;
        public override string GapText => Track.Index00Text;
        public override bool IsGapUnreadable => Track.IsPregapUnreadable;
        public override string TocPreEmphasisText => Track.TocPreEmphasis.DisplayText();
        public override bool HasTocPreEmphasis => Track.TocPreEmphasis == PreEmphasisStatus.Present;
        public override string FirstSectorPreEmphasisText => Track.FirstSectorPreEmphasis.DisplayText();
        public override bool HasFirstSectorPreEmphasis => Track.FirstSectorPreEmphasis == PreEmphasisStatus.Present;

        public override bool IsAnalyzing => Status.Kind == TrackProcessKind.Analyzing;
        public override bool IsReading => Status.Kind == TrackProcessKind.Reading;
        public override double Progress => Status.Progress;
        public override bool IsDone => Status.Kind == TrackProcessKind.Done && Status.MajoritySectorCount == 0;
        public override bool IsDoneByMajority => Status.Kind == TrackProcessKind.Done && Status.MajoritySectorCount > 0;
        public override bool IsFailed => Status.Kind == TrackProcessKind.Failed;
        public override string MajorityText => Loc.T("多数決で決めたセクタ数: {0}", Status.MajoritySectorCount);
    }

    /// <summary>トラックの中のインデックス1つ分の行</summary>
    public sealed class IndexRow : TrackListRow
    {
        private readonly TrackIndex _index;
        private readonly uint _trackStartLba;

        public IndexRow(TrackIndex index, uint trackStartLba)
        {
            _index = index;
            _trackStartLba = trackStartLba;
        }

        public override bool IsTrack => false;
        /// <summary>開始位置は、トラックの INDEX 01 を 00:00 としたもの</summary>
        public override string Name => $"index {_index.Number:00}  ({Loc.T("開始位置")} {TrackInfo.TimeText((_index.StartLba - _trackStartLba) / 75)})";
        public override string LengthText => TrackInfo.TimeText(_index.SectorCount / 75);
    }
}
