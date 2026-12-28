//
//  DriveLogText.cs
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

using System;
using System.Collections.Generic;
using System.Linq;
using SimpleDiscToFile.Drive;

namespace SimpleDiscToFile.Engine
{
    /// <summary>CDReaderBridge と CDReaderEngine が返した値から、ログに出す文章を作る（ログは日本語だけ）</summary>
    public static class DriveLogText
    {
        // MARK: - SCSI コマンドの失敗

        public static string CommandFailure(DriveCommandFailure failure, string command)
        {
            if (failure == null) return "不明なエラー";
            return failure.Stage switch
            {
                DriveCommandFailureStage.NoSession => "排他セッションが開始されていません。",
                DriveCommandFailureStage.Send => $"{command} を送信できませんでした: {ScsiDevice.ErrorText(failure.Win32Error)}",
                _ => $"{command} 失敗 (SCSI Status=0x{failure.ScsiStatus:x2}, {Sense(failure)})"
            };
        }

        public const string StartMotor = "START STOP UNIT(Start)";
        public const string StopMotor = "START STOP UNIT(Stop)";
        public const string Eject = "START STOP UNIT(Eject)";

        private static string Sense(DriveCommandFailure failure) =>
            $"SenseKey=0x{failure.SenseKey:x2}, ASC=0x{failure.Asc:x2}, ASCQ=0x{failure.Ascq:x2}";

        // MARK: - 排他アクセス・イジェクト

        public static string ExclusiveSessionFailure(ExclusiveSessionFailure failure, string driveName)
        {
            string reason = failure.Kind switch
            {
                ExclusiveSessionFailureKind.DriveNotFound => "ドライブが見つかりませんでした",
                ExclusiveSessionFailureKind.NotPermitted => "ドライブを開く権限がありません",
                ExclusiveSessionFailureKind.InUse => "他のアプリが使用中です" + (string.IsNullOrEmpty(failure.Owner) ? "" : $"（{failure.Owner}）"),
                _ => "排他アクセスを取得できませんでした"
            };
            return $"{reason} [{driveName}] ({failure.AttemptErrors.Count}回試行, {ScsiDevice.ErrorText(failure.Win32Error)})";
        }

        public static string EjectFailure(EjectFailure failure)
        {
            string windows = $"Windows: {ScsiDevice.ErrorText(failure.WindowsError)}";
            return failure.Command == null ? windows : $"{CommandFailure(failure.Command, Eject)} / {windows}";
        }

        // MARK: - ドライブ情報

        public static string Standards(DriveDetails details)
        {
            var names = details.VersionDescriptors.Select(StandardName).Where(n => n != null).Distinct().ToList();
            return names.Count == 0 ? "MMC / ATAPI" : string.Join(", ", names);
        }

        private static string StandardName(ushort descriptor) => descriptor switch
        {
            0x011c => "SPC (SCSI Primary Commands)",
            0x013c => "SPC-2",
            0x030c => "SPC-3",
            0x0220 => "MMC-2 (Multimedia Commands)",
            0x0240 => "MMC-3",
            0x0260 => "MMC-4",
            0x02a0 => "MMC-5",
            0x0940 => "ATA/ATAPI-5",
            0x0960 => "ATA/ATAPI-6",
            0x0980 => "ATA/ATAPI-7",
            0x09a0 => "ATA/ATAPI-8",
            _ => null
        };

        public static string C2Support(DriveDetails details)
        {
            string value = $"0x{details.CapabilityPageValue:X2}";
            return details.CapabilityPageState switch
            {
                DriveCapabilityPageState.Read => $"{Supported(details.IsC2Supported)} (Page 0x2A Byte5={value})",
                DriveCapabilityPageState.UnexpectedPage => $"取得不可 (Page 0x2A パース失敗: code={value})",
                DriveCapabilityPageState.CommandFailed => $"取得不可 (MODE SENSE 0x2A 失敗: status={value})",
                _ => "取得不可"
            };
        }

        private static string Supported(bool isSupported) => isSupported ? "対応" : "非対応";

        /// <summary>CD スキャンで調べたドライブの情報</summary>
        public static List<string> DriveSummary(DiscScan scan, string deviceName, string driveName, IEnumerable<ReadMode> readModes)
        {
            var details = scan.DriveDetails;
            var lines = new List<string>
            {
                "========================================",
                "[ドライブ情報 & Capability]",
                $"  - デバイス: {deviceName}{(details.Revision == "" ? "" : $" (Rev. {details.Revision})")} [{driveName}]",
                $"  - 規格: {Standards(details)}",
                $"  - C2 エラー検出: {C2Support(details)}",
                $"  - CD-DA Accurate Stream: {(details.IsAccurateStreamSupported ? "対応 (常に動作)" : "非対応")}",
                $"  - TOC フォーマット: {TocFormat(scan.Toc.FormatEvidence)}",
                $"  - Q サブチャネル: {(scan.QFormat == null ? "未判定" : $"{FormatName(scan.QFormat.IsBcd)} [方式: {ScanModeName(scan.QScanMode)}] ({QFormatReason(scan.QFormat)})")}",
                $"  - 利用可能な読み出しモード: {string.Join(" / ", readModes.Select(ReadModeName))}",
                "========================================"
            };
            if (details.Failure != null) lines.Add($"[診断] デバイス詳細を取得できませんでした: {CommandFailure(details.Failure, "INQUIRY")}");
            return lines;
        }

        public static string ReadModeName(ReadMode mode) => mode switch
        {
            ReadMode.Quick => "クイック",
            ReadMode.Accurate => "高精度",
            _ => "標準"
        };

        // MARK: - TOC・Q サブチャネルの形式

        public static string FormatName(bool isBcd) => isBcd ? "BCD" : "非BCD (Binary)";

        public static string TocFormat(TocFormatEvidence e)
        {
            string point = $"0x{e.Point:X2}";
            string msf = $"{e.Minute:X2}:{e.Second:X2}:{e.Frame:X2}";
            string reason = e.Kind switch
            {
                TocFormatEvidenceKind.NonBcdTrackCount => $"エントリ {point} のトラック番号に非BCD値 0x{e.Minute:X2} を検知",
                TocFormatEvidenceKind.NonBcdLeadOut => $"Lead-Out MSF ({msf}) に非BCD値を検知",
                TocFormatEvidenceKind.NonBcdTrackNumber => $"トラック番号に非BCD値 {point} ({e.Point}) を検知",
                TocFormatEvidenceKind.NonBcdTrackTime => $"Track {point} のMSF ({msf}) に非BCD値を検知",
                TocFormatEvidenceKind.TrackCountMatchesBcd => $"最終トラック 0x{e.Minute:X2} が実トラック数 {e.TrackCount} とBCDで一致",
                TocFormatEvidenceKind.SecondOutOfRange => $"エントリ {point} の秒 0x{e.Second:X2} が Binary では 60 以上",
                TocFormatEvidenceKind.FrameOutOfRange => $"エントリ {point} のフレーム 0x{e.Frame:X2} が Binary では 75 以上",
                TocFormatEvidenceKind.NoDifference => "BCD/Binaryの差がない",
                TocFormatEvidenceKind.Track2MatchesBcd => $"Track 2 の実測照合で BCD候補(LBA {e.Lba}) が開始点と一致",
                TocFormatEvidenceKind.Track2AssumedBinary => $"Track 2 の実測照合で Binary候補(LBA {e.Lba}) を採用",
                _ => "生の TOC を読めないため LBA 形式を使用"
            };
            return $"{FormatName(e.IsBcd)} ({reason})";
        }

        public static string ScanModeName(QScanMode mode) => mode switch
        {
            QScanMode.UserQ => "USER_Q",
            QScanMode.QOnly => "Q_ONLY",
            QScanMode.Pack => "PACK",
            QScanMode.All => "ALL",
            QScanMode.NotFound => "NOT_FOUND",
            _ => "未判定"
        };

        public static string QFormatReason(QFormatEvidence e) => e.Kind switch
        {
            QFormatEvidenceKind.RawPW => "RAW P-W モードのため BCD 確定",
            QFormatEvidenceKind.Undetermined => "LBA 10〜15 の照合で確定不可のためデフォルト BCD 扱い",
            _ => $"LBA {e.Lba} 実測フレーム=0x{e.Frame:X2} ({Bcd.Decode(e.Frame, e.IsBcd)})"
        };

        // MARK: - ギャップ解析

        /// <summary>ギャップ解析中のログ（1 要素が 1 行）</summary>
        public static IEnumerable<string> PregapScan(PregapScanEvent e, int trackCount)
        {
            switch (e)
            {
                case PregapScanEvent.SpinUpStarted:
                    return new[]
                    {
                        "  └ [情報] 保持中の排他アクセスセッションを使用してプレギャップ解析を開始します。",
                        "  └ [情報] ドライブをスピンアップしています..."
                    };
                case PregapScanEvent.SpinUpFinished { Failure: null }:
                    return new[] { "  └ [情報] ✓ スピンアップ完了。" };
                case PregapScanEvent.SpinUpFinished s:
                    return new[] { $"  └ [注意] スピンアップコマンドが失敗しました（読み出しで自動起動を試みます）: {CommandFailure(s.Failure, StartMotor)}" };
                case PregapScanEvent.TrackStarted t:
                    return new[] { $"トラック {t.TrackNumber}/{trackCount} のギャップをスキャン中... (LBA: {t.StartLba})" };
                case PregapScanEvent.TrackFinished t:
                    var diagnostics = t.Scan == null ? new List<string>() : PregapDiagnostics(t.Scan);
                    return diagnostics.Select(line => $"  └ [診断] {line}").Append(PregapConclusion(t));
                case PregapScanEvent.IndexesFinished i:
                    return IndexScanLines(i);
                default:
                    return Array.Empty<string>();
            }
        }

        private static IEnumerable<string> IndexScanLines(PregapScanEvent.IndexesFinished e)
        {
            if (!e.Scan.IsReadable)
                return new[] { $"  └ [注意] トラック {e.TrackNumber}: Q サブチャネルを正しく読み取れず、インデックスを調べられませんでした。" };
            if (e.Scan.Indexes.Count == 0) return new[] { $"  └ トラック {e.TrackNumber} インデックス: 01 のみ" };
            return new[] { $"  └ トラック {e.TrackNumber} インデックス検出: {e.Scan.Indexes.Count}個に分かれています。" }
                .Concat(e.Scan.Indexes.Select(i => $"      INDEX {i.Number:00}: LBA {i.StartLba} 〜 {i.StartLba + i.SectorCount - 1} ({i.SectorCount}セクタ)"));
        }

        private static string PregapConclusion(PregapScanEvent.TrackFinished e)
        {
            uint sectors = e.Pregap.Sectors;
            if (!e.Pregap.IsUnreadable) return $"  └ トラック {e.TrackNumber} ギャップ確定: {sectors / 75}秒 {sectors % 75}フレーム ({sectors}セクタ)";
            string reason = e.Scan == null ? "ドライブが開かれていないため、ギャップを解析できませんでした" : "ギャップを読み取れませんでした";
            return $"  └ [警告] トラック {e.TrackNumber}: {reason}。ギャップを {sectors / 75} 秒として扱います。";
        }

        private static List<string> PregapDiagnostics(PregapScanResult scan)
        {
            int track = scan.TrackNumber;
            bool isBcd = scan.FormatEvidence?.IsBcd ?? true;
            bool hasSearchRange = scan.StartLba > scan.ScanStartLba;
            var lines = new List<string>();

            // 方式と形式は、新しく決まったときだけ出す
            if (scan.SelectedScanMode != QScanMode.Undetermined) lines.Add($"ネゴシエーション結果: {ScanModeName(scan.SelectedScanMode)}");
            if (scan.IsFormatNewlyDetermined && scan.FormatEvidence != null)
                lines.Add($"[Q サブチャネル BCDチェック] {QFormatReason(scan.FormatEvidence)} -> {FormatName(isBcd)}");

            lines.Add($"[トラック {track} プレギャップ解析] TOC上の開始LBA: {scan.StartLba}");
            if (hasSearchRange) lines.Add($"  └ 調べた範囲: LBA {scan.ScanStartLba} 〜 {scan.StartLba - 1} ({scan.StartLba - scan.ScanStartLba}セクタ)");
            if (scan.StartSample != null) lines.Add($"  └ [開始点Q] {QSample(scan.StartSample, isBcd)}");
            if (hasSearchRange)
                lines.Add($"  └ [スキャン統計] 成功={scan.ReadOkCount}, 失敗={scan.ReadFailureCount}, ADR!=1={scan.NonPositionCount}, INDEX00検出数={scan.Index00Count}, 単発ノイズ無視={scan.IgnoredGlitchCount}, 最終state={scan.FinalState}");

            if (scan.TransitionSamples.Count > 0)
            {
                lines.Add("  └ [TNO/INDEX変化点]");
                lines.AddRange(scan.TransitionSamples.Select((s, i) => $"      {(i % 2 == 0 ? "遷移前" : "遷移後")}: {QSample(s, isBcd)}"));
            }
            else if (hasSearchRange)
            {
                lines.Add("  └ [TNO/INDEX変化点] スキャン範囲内で変化なし");
            }
            lines.Add("  └ [境界付近Q実測]");
            lines.AddRange(scan.BoundarySamples.Select(s => $"      {QSample(s, isBcd)}{(s.Lba == scan.StartLba ? " <-- TOC startLBA" : "")}"));

            if (!scan.Index01Found) lines.Add($"  └ トラック {track} の Index 01 (本編開始点) を検出できませんでした。");
            else if (scan.SectorCount > 0) lines.Add($"  └ トラック {track} の Index 00 (プレギャップ) の長さは {scan.SectorCount / 75.0:0.00}秒 ({scan.SectorCount}セクタ) です。");
            else if (scan.UnreadSectorCount == 0) lines.Add($"  └ トラック {track} の Index 00 (プレギャップ) は見つかりませんでした。除去すべきギャップはありません。");

            if (scan.HasPreEmphasis) lines.Add("  └ Qサブチャネルから Pre-emphasis フラグを検出しました。");
            if (scan.UnreadSectorCount > 0) lines.Add($"  └ [警告] ギャップの可能性がある範囲で {scan.UnreadSectorCount} セクタを読み取れませんでした。");
            if (!scan.AnySectorRead)
            {
                lines.Add("  └ [警告] すべての読み込み要求が失敗しました。");
                lines.AddRange(scan.ReadFailures.Take(8).Select(f => $"      LBA {f.Lba} [{ScanModeName(f.Mode)}]: {CommandFailure(f.CommandFailure, "READ CD")} 転送 {f.CommandFailure.TransferredBytes}/{f.CommandFailure.ExpectedBytes} bytes"));
            }
            return lines;
        }

        private static string QSample(QSubchannelSample sample, bool isBcd)
        {
            var b = sample.Data;
            if (b == null) return $"LBA {sample.Lba}: <読取失敗/空>";
            string dump = string.Join(" ", b.Select(x => x.ToString("X2")));
            string head = $"LBA {sample.Lba}: ADR={b[0] & 0x0F} CTRL=0x{b[0] >> 4:X}";
            if ((b[0] & 0x0F) != 1) return $"{head} (非位置情報) [{dump}]";
            string N(int i) => Bcd.Decode(b[i], isBcd).ToString("00");
            return $"{head} TNO={N(1)} IDX={N(2)} Rel={N(3)}:{N(4)}:{N(5)} Abs={N(7)}:{N(8)}:{N(9)} [{dump}]";
        }

        // MARK: - リッピング

        /// <summary>リッピング中のイベントのログ（1 要素が 1 行。ログに出さないイベントは空）</summary>
        public static IEnumerable<string> Rip(RipEvent e, RipJob job)
        {
            switch (e)
            {
                case RipEvent.SpinUpStarted:
                    yield return "  └ [情報] ドライブをスピンアップしています...";
                    break;
                case RipEvent.SpinUpFinished s:
                    yield return s.Failure == null
                        ? $"  └ [情報] ✓ スピンアップ完了。回転安定のため {s.WaitSeconds:0} 秒待機します..."
                        : $"  └ [注意] スピンアップコマンドが失敗しました（読み出しで自動起動を試みます / {s.WaitSeconds:0} 秒待機）: {CommandFailure(s.Failure, StartMotor)}";
                    break;
                case RipEvent.ReadSpeedNotSet s:
                    yield return $"  └ [注意] 読み込み速度の設定をスキップしました: {CommandFailure(s.Failure, $"SET CD SPEED({s.Speed}x)")}";
                    break;
                case RipEvent.ReadMethodDecided d:
                    yield return $"  └ [情報] C2 エラー検出: {Supported(d.Method.IsC2Supported)} / 実行モード: {ReadModeName(d.Method.Mode)}";
                    break;
                case RipEvent.TrackStarted t:
                    yield return $"Track {t.Plan.TrackNumber}/{job.Tracks.Count} の処理中... (セクタ: {t.Plan.StartLba} - {t.Plan.EndLba})";
                    if (t.Plan.TrailingPregap is { } pregap)
                    {
                        string next = $"  └ [情報] プレギャップ除去 (正確): 次トラック(Track {t.Plan.TrackNumber + 1})";
                        yield return pregap.SectorCount > 0
                            ? $"{next}の Index 00 ({pregap.SectorCount}セクタ) を末尾から除去 -> 終了LBA: {pregap.NextTrackStartLba} → {t.Plan.EndLba}"
                            : $"{next}に Index 00 がないため除去なし (終了LBA: {t.Plan.EndLba})";
                    }
                    break;
                case RipEvent.TrackRead r:
                    yield return "  └ " + TrackRead(r.Event, r.TrackNumber);
                    break;
                case RipEvent.EncodingStarted s:
                    yield return $"  └ [書き出し] {job.Encoder.FormatName} へエンコード開始 (PCM: {s.PcmByteCount} bytes)...";
                    break;
                case RipEvent.EncodingFinished f:
                    yield return $"  └ [書き出し] {job.Encoder.FormatName} エンコード完了 ({f.Seconds:0.00}秒)";
                    break;
                case RipEvent.TrackFinished { Result: null } f:
                    yield return $"⚠️ Track {f.TrackNumber}: 読み込み失敗 - ファイルは作成されませんでした。";
                    break;
                case RipEvent.TrackFinished f:
                    yield return $"Track {f.TrackNumber} 保存完了: {string.Join(", ", f.Result.FileNames)} ({Verification(f.Result.Stats, f.Result.Method)})";
                    break;
            }
        }

        private static string TrackRead(TrackReadEvent e, int trackNumber)
        {
            string trackFails = $"トラック {trackNumber} を失敗扱いにします。";
            switch (e)
            {
                case TrackReadEvent.ReadFailed r:
                    return $"[エラー] トラック {trackNumber}{(r.Pass is int pass ? $" パス{pass}" : "")} (LBA: {r.Lba}) で読み取りエラーが発生しました。{trackFails}";
                case TrackReadEvent.DataSizeMismatch:
                    return $"[エラー] トラック {trackNumber}: データサイズが期待値と一致しません。{trackFails}";
                case TrackReadEvent.PassStarted p:
                    return $"[情報] パス{p.Pass} ({p.Pass}回目の読み込み) を開始します...";
                case TrackReadEvent.PassesDiffer d:
                    return $"[不一致] LBA {d.Lba}: パス1/2が不一致のため3回目を読み込みます (LBA {d.Lba}〜{d.Lba + d.RereadCount - 1}, {d.RereadCount}セクタ)。";
                case TrackReadEvent.BatchRereadFailed b:
                    return $"[注意] LBA {b.Lba}〜{b.Lba + b.Count - 1}: まとめ読み込みに失敗したため、LBA {b.Lba} を1セクタ単位で再試行します。";
                case TrackReadEvent.RereadFailed r:
                    return $"[エラー] LBA {r.Lba}: 3回目の読み取りエラーが発生しました。{trackFails}";
                case TrackReadEvent.RereadMatched r:
                    return $"[多数決確定] LBA {r.Lba}: 3回目と一致したデータを採用しました。";
                case TrackReadEvent.RereadDiffers r:
                    return $"[エラー] LBA {r.Lba}: 3回ともデータが一致しませんでした。{trackFails}";
                case TrackReadEvent.C2Unavailable c:
                    return $"[注意] トラック {trackNumber} (LBA: {c.Lba}): ドライブから C2 情報を取得できませんでした。";
                case TrackReadEvent.C2Detected c:
                    return $"[C2検出] LBA {c.Lbas} で C2エラーを検出 ({ReadModeName(c.Mode)}モードのリトライを実行)。";
                case TrackReadEvent.C2RetryFailed c:
                    return $"[エラー] LBA {c.Lba}: リトライ {c.Attempt}/{c.MaxAttempts} で読み取りエラーが発生しました。{trackFails}";
                case TrackReadEvent.C2Cleared c:
                    return $"[C2修復] LBA {c.Lba}: 追加 {c.Attempt}/{c.MaxAttempts} 回目で C2エラーなしを確認し採用しました。";
                case TrackReadEvent.C2MajorityAdopted c:
                    return $"[多数決採用] LBA {c.Lba}: C2残存のため3回多数決で一致データを採用しました。";
                case TrackReadEvent.C2MajorityFailed c:
                    return $"[エラー] LBA {c.Lba}: C2エラーが消えず、3回のデータもすべて不一致でした。{trackFails}";
                case TrackReadEvent.C2NotCleared c:
                    return $"[エラー] LBA {c.Lba}: 追加 {c.Attempts} 回のリトライでも C2エラーが消えませんでした。{trackFails}";
                default:
                    return e.ToString();
            }
        }

        /// <summary>保存したトラックを、どう確かめたか</summary>
        private static string Verification(TrackReadStats stats, RipReadMethod method)
        {
            if (method.IsC2Supported)
            {
                if (stats.IsC2Unavailable) return "C2情報を取得できず";
                if (stats.C2ClearedCount == 0 && stats.C2MajorityCount == 0) return "C2エラーなし";
                string cleared = $"C2修復: {stats.C2ClearedCount}セクタ";
                return stats.C2MajorityCount == 0 ? cleared : $"{cleared}, 多数決救済: {stats.C2MajorityCount}セクタ";
            }
            if (method.Mode == ReadMode.Quick) return "クイック1パス";
            return stats.MajorityRecoveredCount == 0 ? "2パス完全一致" : $"2パス比較完了 / 3回目多数決: {stats.MajorityRecoveredCount}セクタ";
        }
    }
}
