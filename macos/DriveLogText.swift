//
//  DriveLogText.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import Foundation
import CDReaderBridge

/// CDReaderBridge と CDReaderEngine が返した値から、ログに出す文章を作る
enum DriveLogText {
    // MARK: - SCSI コマンドの失敗

    enum Command {
        case startMotor
        case stopMotor
        case eject
        case setSpeed(UInt16)
        case preventMediumRemoval
        case allowMediumRemoval

        fileprivate var name: String {
            switch self {
            case .startMotor: return "START STOP UNIT(Start)"
            case .stopMotor: return "START STOP UNIT(Stop)"
            case .eject: return "START STOP UNIT(Eject)"
            case .setSpeed(let multiplier): return "SET CD SPEED(\(multiplier)x)"
            case .preventMediumRemoval: return "PREVENT ALLOW MEDIUM REMOVAL(Prevent)"
            case .allowMediumRemoval: return "PREVENT ALLOW MEDIUM REMOVAL(Allow)"
            }
        }

        fileprivate var setUpName: String {
            switch self {
            case .startMotor, .stopMotor, .eject: return name
            case .setSpeed: return "SET CD SPEED"
            case .preventMediumRemoval, .allowMediumRemoval: return "PREVENT ALLOW MEDIUM REMOVAL"
            }
        }
    }

    static func commandFailure(_ failure: DriveCommandFailure?, command: Command) -> String {
        guard let failure else { return "不明なエラー" }
        if let text = preparationFailure(failure) { return text }
        guard failure.stage == .execute else {
            return "\(command.setUpName) タスク設定失敗 (kr=\(hex32(failure.resultCode)))"
        }
        return "\(command.name) 失敗 (kr=\(hex32(failure.resultCode)), SCSI Status=\(hex8(failure.scsiStatus)), \(sense(failure)))"
    }

    /// Q サブチャネル用の READ CD の失敗
    private static func readCDFailure(_ failure: DriveCommandFailure, lba: UInt32, sectorCount: UInt32) -> String {
        if let text = preparationFailure(failure) { return text }
        var text = "READ CD コマンド実行エラー (LBA: \(lba), セクタ数: \(sectorCount))\n"
        text += "  ├ IOReturn: \(hex32(failure.resultCode))\n"
        text += "  ├ SCSI Status: \(hex8(failure.scsiStatus))\n"
        text += "  └ 転送完了バイト数: \(failure.transferredBytes) (期待値: \(failure.expectedBytes))\n"
        if failure.scsiStatus == 0x02 {
            text += "  └ SCSI CHECK CONDITION: \(sense(failure))"
        }
        return text
    }

    /// コマンドを送る前の失敗（どのコマンドでも同じ文章になるもの）
    private static func preparationFailure(_ failure: DriveCommandFailure) -> String? {
        switch failure.stage {
        case .noSession: return "排他セッションが開始されていません。"
        case .createTask: return "SCSITaskの作成に失敗しました。"
        case .allocateBuffer: return "バッファメモリの確保に失敗しました。"
        case .setCommand: return "CDBの設定に失敗しました (kr: \(hex32(failure.resultCode)))"
        case .setBuffer: return "SGエントリの設定に失敗しました (kr: \(hex32(failure.resultCode)))"
        default: return nil
        }
    }

    private static func sense(_ failure: DriveCommandFailure) -> String {
        "SenseKey=\(hex8(failure.senseKey)), ASC=\(hex8(failure.asc)), ASCQ=\(hex8(failure.ascq))"
    }

    // MARK: - 排他アクセスの取得失敗

    static func exclusiveAccessFailure(_ failure: ExclusiveAccessFailure, bsdName: String) -> String {
        let text = exclusiveSessionFailure(failure.session, bsdName: bsdName, deviceUsers: failure.deviceUsers)
        guard let unmount = failure.unmount else { return text }
        return "アンマウント結果: \(diskutilFailure(unmount))\n\(text)"
    }

    private static func diskutilFailure(_ failure: DiskutilFailure) -> String {
        failure.status.map { "status: \($0), output: \(failure.output)" } ?? "実行失敗: \(failure.output)"
    }

    static func ejectFailure(_ failure: EjectFailure) -> String {
        let diskutil = "diskutil: \(diskutilFailure(failure.diskutil))"
        guard let command = failure.command else { return diskutil }
        return "\(commandFailure(command, command: .eject)) / \(diskutil)"
    }

    private static func exclusiveSessionFailure(_ failure: ExclusiveSessionFailure, bsdName: String, deviceUsers: [String]) -> String {
        let mmcServices: Set<String> = ["IOCompactDiscServices", "IODVDServices", "IOBDServices"]
        var text = "[排他セッション開始ログ (デバイス: \(bsdName))]"
        for (i, name) in (failure.parentClassNames ?? []).enumerated() {
            text += "\n  ├ 親レベル\(i + 1): \(name)" + (mmcServices.contains(name) ? " (MMC対応)" : "")
        }

        let code = hex32(failure.resultCode)
        switch failure.kind {
        case .driveNotFound:
            return text + "\n[エラー] 指定されたBSD名 \(bsdName) に対するIOKitサービスが見つかりませんでした。"
        case .plugInUnavailable:
            return text + "\n[エラー] MMCプラグインの生成に失敗しました (kr: \(code))"
        case .mmcInterfaceUnavailable:
            return text + "\n[エラー] QueryInterfaceでのMMCDeviceInterface取得に失敗しました (res: \(code))"
        case .taskInterfaceUnavailable:
            return text + "\n[エラー] MMCDeviceInterfaceからSCSITaskDeviceInterfaceの取得に失敗しました"
        case .mediaMounted, .inUse, .notPermitted, .accessFailed:
            break
        @unknown default:
            break
        }

        text += "\n  ├ SCSITaskDeviceInterface 取得成功 (MMCブリッジ経由)"
        for (i, result) in (failure.accessResultCodes ?? []).enumerated() {
            text += "\n  ├ ObtainExclusiveAccess 試行 \(i + 1)/\(failure.maxAccessAttempts) 結果: \(hex32(result.uint32Value))"
        }
        text += "\n  └ [診断] 排他アクセス競合プロセス診断:"
        for line in deviceUsers {
            text += "\n    \(line)"
        }
        return text + "\n[エラー] ドライブの排他アクセスの取得に失敗しました (kr: \(code))"
    }

    // MARK: - ドライブ情報

    static func standards(_ details: DriveDetails?) -> String {
        var names: [String] = []
        for descriptor in details?.versionDescriptors ?? [] {
            if let name = standardName(descriptor.uint16Value), !names.contains(name) {
                names.append(name)
            }
        }
        return names.isEmpty ? "MMC / ATAPI" : names.joined(separator: ", ")
    }

    private static func standardName(_ descriptor: UInt16) -> String? {
        switch descriptor {
        case 0x011c: return "SPC (SCSI Primary Commands)"
        case 0x013c: return "SPC-2"
        case 0x030c: return "SPC-3"
        case 0x0220: return "MMC-2 (Multimedia Commands)"
        case 0x0240: return "MMC-3"
        case 0x0260: return "MMC-4"
        case 0x02a0: return "MMC-5"
        case 0x0940: return "ATA/ATAPI-5"
        case 0x0960: return "ATA/ATAPI-6"
        case 0x0980: return "ATA/ATAPI-7"
        case 0x09a0: return "ATA/ATAPI-8"
        default: return nil
        }
    }

    static func transferCapabilities(_ details: DriveDetails?) -> String {
        let flags = details?.inquiryFlags ?? 0
        let names: [(mask: UInt8, name: String)] = [
            (0x10, "Synchronous Transfer (同期転送)"),
            (0x20, "Wide Bus 16-bit (16ビットワイド転送)"),
            (0x40, "Wide Bus 32-bit (32ビットワイド転送)"),
            (0x02, "Command Queuing (コマンドキューイング)"),
            (0x08, "Linked Commands (リンクコマンド)")
        ]
        let supported = names.filter { flags & $0.mask != 0 }.map(\.name)
        return supported.isEmpty ? "Standard PIO/DMA" : supported.joined(separator: ", ")
    }

    static func c2Support(_ details: DriveDetails?) -> String {
        guard let details else { return "非対応" }
        let value = String(format: "0x%02X", details.capabilityPageValue)
        switch details.capabilityPageState {
        case .read:
            return "\(details.isC2Supported ? "対応" : "非対応") (Page 0x2A Byte5=\(value))"
        case .unexpectedPage:
            return "取得不可 (Page 0x2A パース失敗: code=\(value))"
        case .commandFailed:
            return "取得不可 (MODE SENSE 0x2A 失敗: status=\(value))"
        default:
            return "取得不可 (MMC非対応またはModeSense失敗)"
        }
    }

    /// 製品名を取得できなかったときや TOC を読めなかったときに出す詳細
    static func driveDetails(_ details: DriveDetails) -> String {
        let code = hex32(details.failureCode)
        switch details.failureKind {
        case .none:
            return "\n  Vendor:   \(details.vendor ?? "")"
                + "\n  Product:  \(details.product ?? "")"
                + "\n  Revision: \(details.revision ?? "")"
                + "\n  CDB Command Size: 12 bytes (ATAPI CD-ROM Standard)"
                + "\n  Supported Standards: \(standards(details))"
                + "\n  Transfer Capabilities: \(transferCapabilities(details))"
        case .driveNotOpen:
            return "ドライブがオープンされていません。"
        case .matchingFailed:
            return "BSDデバイスマッチングに失敗しました。"
        case .serviceNotFound:
            return "デバイスサービスが見つかりませんでした。"
        case .plugInNotFound:
            return serviceTree(details) + "\n  [エラー] 適合するSCSI/MMCデバイスプラグインを作れる親オブジェクトが見つかりませんでした。"
        case .interfaceQueryFailed:
            return serviceTree(details) + "\n  [エラー] デバイスインターフェースのクエリに失敗しました (HRESULT=\(code))"
        case .inquiryFailed:
            return serviceTree(details) + "\n  [エラー] MMC Inquiryコマンドの実行に失敗しました (kr=\(code))"
        case .taskCreationFailed:
            return serviceTree(details) + "\n  [エラー] SCSIタスクの生成に失敗しました。排他的アクセス(ObtainExclusiveAccess)が取得できていない可能性があります。"
        case .taskFailed:
            return serviceTree(details) + "\n  [エラー] SCSIタスクコマンドの実行に失敗しました (kr=\(code))"
        @unknown default:
            return serviceTree(details)
        }
    }

    private static func serviceTree(_ details: DriveDetails) -> String {
        var text = "\n[診断] デバイス階層の探索ログ:"
        if let name = details.serviceClassName {
            text += "\n  └ レベル0 (サービス): \(name)"
        }
        for (i, node) in (details.parentNodes ?? []).enumerated() {
            if let name = node.className {
                text += "\n  └ レベル\(i + 1) (親): \(name)"
            }
            switch node.plugInKind {
            case .MMC: text += " -> MMCプラグイン生成: 成功"
            case .SCSI: text += " -> SCSIプラグイン生成: 成功"
            default: text += " -> プラグイン生成結果: \(hex32(node.plugInResultCode)) (非サポート)"
            }
        }
        return text
    }

    // MARK: - TOC・Q サブチャネルの形式

    static func formatName(isBCD: Bool) -> String {
        isBCD ? "BCD" : "非BCD (Binary)"
    }

    static func tocFormatReason(_ evidence: TOCFormatEvidence) -> String {
        let point = String(format: "0x%02X", evidence.point)
        let msf = String(format: "%02X:%02X:%02X", evidence.minute, evidence.second, evidence.frame)
        let minute = String(format: "0x%02X", evidence.minute)
        switch evidence.kind {
        case .nonBCDTrackCount:
            return "エントリ \(point) のトラック番号に非BCD値 \(minute) を検知したため 非BCD (Binary)"
        case .nonBCDLeadOut:
            return "Lead-Out MSF (\(msf)) に非BCD値を検知したため 非BCD (Binary)"
        case .nonBCDTrackNumber:
            return "トラック番号に非BCD値 \(point) (\(evidence.point)) を検知したため 非BCD (Binary)"
        case .nonBCDTrackTime:
            return "Track \(point) のMSF (\(msf)) に非BCD値を検知したため 非BCD (Binary)"
        case .trackCountMatchesBCD:
            return "最終トラック \(minute) (Binary=\(evidence.minute), BCD=\(decode(evidence.minute, isBCD: true))) が実トラック数 \(evidence.trackCount) とBCDで一致したため BCD"
        case .secondOutOfRange:
            return "エントリ \(point) の秒に \(String(format: "0x%02X", evidence.second)) (Binary=\(evidence.second) >= 60) を検知したため BCD"
        case .frameOutOfRange:
            return "エントリ \(point) のフレームに \(String(format: "0x%02X", evidence.frame)) (Binary=\(evidence.frame) >= 75) を検知したため BCD"
        case .noDifference:
            return "全値が0〜9相当でBCD/Binaryの差がないため 非BCD (Binary) 扱い"
        case .track2MatchesBCD:
            return "Track 2 候補LBA実測照合で BCD候補(LBA \(evidence.lba)) が INDEX 01 開始点と一致したため BCD"
        case .track2AssumedBinary:
            return "Track 2 候補LBA実測照合で Binary候補(LBA \(evidence.lba)) を採用 (非BCD)"
        @unknown default:
            return ""
        }
    }

    static func scanModeName(_ mode: QScanMode) -> String {
        switch mode {
        case .userQCDDA: return "USER_Q_CDDA"
        case .QCDDA: return "Q_CDDA"
        case .qUnknown: return "Q_UNKNOWN"
        case .packCDDA: return "PACK_CDDA"
        case .allCDDA: return "ALL_CDDA"
        case .notFound: return "NOT_FOUND"
        default: return "未判定"
        }
    }

    /// ドライブ情報の一覧に出す、Q サブチャネルの形式を決めた理由
    static func qFormatReason(_ evidence: QFormatEvidence) -> String {
        switch evidence.kind {
        case .rawPW:
            return "RAW P-W モードのため BCD 確定"
        case .matchedBinary, .matchedBCD:
            return "LBA \(evidence.lba) 実測フレーム=\(matchedFrame(evidence))"
        default:
            return "LBA 10〜15 の照合で確定不可のためデフォルト BCD 扱い"
        }
    }

    /// ギャップ解析のログに出す、Q サブチャネルの形式を決めた理由
    private static func qFormatCheck(_ evidence: QFormatEvidence) -> String {
        let header = "[Q サブチャネル BCDチェック] "
        switch evidence.kind {
        case .rawPW:
            return header + "RAW P-W モードのため BCD 確定"
        case .matchedBinary, .matchedBCD:
            let sectors = evidence.lba + 150
            let expected = String(format: "%02u:%02u:%02u", sectors / 4500, sectors % 4500 / 75, sectors % 75)
            return header + "LBA \(evidence.lba) (期待Abs=\(expected)) の実測フレーム=\(matchedFrame(evidence)) -> \(formatName(isBCD: evidence.isBCD))"
        default:
            return header + "LBA 10〜15 の照合で確定できなかったためデフォルト BCD 扱い"
        }
    }

    private static func matchedFrame(_ evidence: QFormatEvidence) -> String {
        let decoded = decode(evidence.frame, isBCD: evidence.isBCD)
        return String(format: "0x%02X", evidence.frame) + (evidence.isBCD ? " (BCD=\(decoded))" : " (\(decoded))")
    }

    // MARK: - ギャップ解析

    /// ギャップ解析中のログ（1 要素が 1 行）
    static func pregapScan(_ event: PregapScanEvent, trackCount: Int) -> [String] {
        switch event {
        case .spinUpStarted:
            return [
                "  └ [情報] 保持中の排他アクセスセッションを使用してプレギャップ解析を開始します。",
                "  └ [情報] ドライブをスピンアップしています..."
            ]
        case .spinUpSucceeded:
            return ["  └ [情報] ✓ スピンアップ完了。"]
        case .spinUpFailed(let failure):
            return ["  └ [注意] スピンアップコマンドが失敗しました（読み出しで自動起動を試みます）: \(commandFailure(failure, command: .startMotor))"]
        case .trackStarted(let trackNumber, let startLBA):
            return ["トラック \(trackNumber)/\(trackCount) のギャップをスキャン中... (LBA: \(startLBA))"]
        case .trackFinished(let result):
            let diagnostics = result.scan.map(pregapScan) ?? []
            return diagnostics.map { "  └ [診断] \($0)" } + [pregapConclusion(result)]
        case .indexesFinished(let result):
            return indexScan(result)
        }
    }

    private static func indexScan(_ result: IndexTrackResult) -> [String] {
        switch result.scan {
        case .single:
            return ["  └ トラック \(result.trackNumber) インデックス: 01 のみ"]
        case .unreadable:
            return ["  └ [注意] トラック \(result.trackNumber): Q サブチャネルを正しく読み取れず、インデックスを調べられませんでした。"]
        case .divided(let indexes):
            return ["  └ トラック \(result.trackNumber) インデックス検出: \(indexes.count)個に分かれています。"] + indexes.map {
                String(format: "      INDEX %02d: LBA %u 〜 %u (%uセクタ)", $0.number, $0.startLBA, $0.startLBA + $0.sectorCount - 1, $0.sectorCount)
            }
        }
    }

    private static func pregapConclusion(_ result: PregapTrackResult) -> String {
        let sectors = result.pregap.sectors
        guard result.pregap.isUnreadable else {
            return "  └ トラック \(result.trackNumber) ギャップ確定: \(sectors / 75)秒 \(sectors % 75)フレーム (\(sectors)セクタ)"
        }
        let reason = (result.scan == nil) ? "ドライブが開かれていないため、ギャップを解析できませんでした" : "ギャップを読み取れませんでした"
        return "  └ [警告] トラック \(result.trackNumber): \(reason)。ギャップを \(sectors / 75) 秒として扱います。"
    }

    /// 1 トラック分のギャップ解析の診断ログ（1 要素が 1 行）
    static func pregapScan(_ scan: PregapScanResult) -> [String] {
        let track = scan.trackNumber
        let isBCD = scan.formatEvidence?.isBCD ?? true
        let hasSearchRange = scan.startLBA > scan.scanStartLBA
        var lines: [String] = []

        // 方式と形式は、新しく決まったときだけ出す
        if scan.selectedScanMode != .undetermined {
            lines.append("ネゴシエーション結果: \(scanModeName(scan.selectedScanMode))")
        }
        if scan.isFormatNewlyDetermined, let evidence = scan.formatEvidence {
            lines.append(qFormatCheck(evidence))
        }

        lines.append("[トラック \(track) プレギャップ解析]")
        lines.append("  └ TOC上の開始LBA(\(scan.startLBA))は Index 01 (曲の開始点) を指しています。")
        if track == 1 {
            lines.append("  └ トラック1の開始位置より手前のLBA領域に、トラック1の Index 00 (プレギャップ) がないかを確認します。")
        } else if hasSearchRange {
            lines.append("  └ その手前のLBA領域（LBA \(scan.scanStartLBA) 〜 \(scan.startLBA - 1), \(scan.startLBA - scan.scanStartLBA)セクタ）に、トラック \(track) の Index 00 (プレギャップ) がないかを確認します。")
        }
        if let sample = scan.startSample {
            lines.append("  └ [開始点Q] \(qSample(sample, isBCD: isBCD))")
        }

        if hasSearchRange {
            lines.append("  └ [スキャン統計] 成功=\(scan.readOKCount), 失敗=\(scan.readFailureCount), ADR!=1=\(scan.nonPositionCount), INDEX00検出数=\(scan.index00Count), 単発ノイズ無視=\(scan.ignoredGlitchCount), 最終state=\(scan.finalState)")
        }
        let transitions = scan.transitionSamples ?? []
        if !transitions.isEmpty {
            lines.append("  └ [TNO/INDEX変化点]")
            for (i, sample) in transitions.enumerated() {
                lines.append("      \(i % 2 == 0 ? "遷移前" : "遷移後"): \(qSample(sample, isBCD: isBCD))")
            }
        } else if hasSearchRange {
            lines.append("  └ [TNO/INDEX変化点] スキャン範囲内で変化なし")
        }

        lines.append("  └ [境界付近Q実測]")
        for sample in scan.boundarySamples ?? [] {
            lines.append("      \(qSample(sample, isBCD: isBCD))\(sample.lba == scan.startLBA ? " <-- TOC startLBA" : "")")
        }

        if scan.index01Found {
            let length = String(format: "%0.2f秒 (%uセクタ)", Double(scan.sectorCount) / 75.0, scan.sectorCount)
            if track == 1 {
                if let sample = scan.index01Sample, let data = sample.data {
                    let time = [UInt8](data)[7...9].map { String(format: "%02u", decode($0, isBCD: isBCD)) }.joined(separator: ":")
                    lines.append("  └ トラック1の物理本編開始位置(LBA \(sample.lba))のQコード絶対時間(\(time))から、その手前に存在する Index 00 の長さが \(length) であることを確認しました。")
                }
            } else if scan.sectorCount > 0 {
                lines.append("  └ トラック \(track) の Index 00 (プレギャップ) が検出されました。長さは \(length) です。")
            } else if scan.unreadSectorCount == 0 {
                lines.append("  └ トラック \(track) の Index 00 (プレギャップ) は見つかりませんでした。除去すべきギャップはありません。")
            }
        } else {
            lines.append("  └ トラック \(track) の Index 01 (本編開始点) を検出できませんでした。")
        }

        if scan.hasPreEmphasis {
            lines.append("  └ [診断] Qサブチャネルから Pre-emphasis フラグを検出しました。")
        }
        if scan.unreadSectorCount > 0 {
            lines.append("  └ [警告] ギャップの可能性がある範囲で \(scan.unreadSectorCount) セクタを読み取れませんでした。")
        }
        if !scan.anySectorRead {
            lines.append("  └ [警告] すべての読み込み要求が失敗しました。")
            let failures = (scan.readFailures ?? []).map(qReadFailure).joined() as NSString
            if failures.length > 0 {
                lines.append("  └ [低レベル読み出し診断]")
                let text = failures.length > 1000 ? failures.substring(to: 1000) + "\n...(省略)" : failures as String
                lines += text.components(separatedBy: "\n").filter { !$0.isEmpty }
            }
        }
        if let data = scan.lastQData {
            lines.append("パースしたQコード(12B): " + data.prefix(12).map { String(format: "%02X ", $0) }.joined())
        }
        return lines
    }

    private static func qSample(_ sample: QSubchannelSample, isBCD: Bool) -> String {
        guard let data = sample.data, data.count >= 12 else {
            return "LBA \(sample.lba): <読取失敗/空>"
        }
        let b = [UInt8](data.prefix(12))
        let dump = b.map { String(format: "%02X", $0) }.joined(separator: " ")
        let head = "LBA \(sample.lba): ADR=\(b[0] & 0x0F) CTRL=\(String(format: "0x%X", b[0] >> 4))"
        guard b[0] & 0x0F == 1 else {
            return "\(head) (非位置情報) [\(dump)]"
        }
        let number = { (i: Int) in String(format: "%02u", decode(b[i], isBCD: isBCD)) }
        let raw = { (i: Int) in String(format: "0x%02X", b[i]) }
        return "\(head) TNO=\(number(1))(\(raw(1))) IDX=\(number(2))(\(raw(2)))"
            + " Rel=\(number(3)):\(number(4)):\(number(5)) Abs=\(number(7)):\(number(8)):\(number(9)) [\(dump)]"
    }

    private static func qReadFailure(_ failure: QReadFailure) -> String {
        let name: String
        let area: String
        switch failure.mode {
        case .userQCDDA: (name, area) = ("USER_Q", "0x14")
        case .QCDDA: (name, area) = ("Q_CDDA", "0x04")
        case .qUnknown: (name, area) = ("Q_UNK", "0x04")
        case .packCDDA: (name, area) = ("PACK", "0x01")
        default: (name, area) = ("ALL", "0x11")
        }
        if failure.usedExclusiveSession {
            let detail = failure.commandFailure.map { readCDFailure($0, lba: failure.lba, sectorCount: 1) } ?? "(null)"
            return "[\(name)_EXCLUSIVE_DIAG] failed: \(detail)\n"
        }
        return "[\(name)_DIAG(\(area))] failed: ret=\(failure.ioctlResult), err=\(failure.ioctlErrno)\n"
    }

    // MARK: - リッピング

    /// リッピング中のイベントのログ（1 要素が 1 行。ログに出さないイベントは空）
    static func rip(_ event: RipEvent, job: RipJob) -> [String] {
        switch event {
        case .spinUpStarted:
            return ["  └ [情報] ドライブをスピンアップしています..."]
        case .spinUpSucceeded(let waitSeconds):
            return [String(format: "  └ [情報] ✓ スピンアップ完了。回転安定のため %.0f 秒待機します...", waitSeconds)]
        case .spinUpFailed(let failure, let waitSeconds):
            return [String(format: "  └ [注意] スピンアップコマンドが失敗しました（読み出しで自動起動を試みます / %.0f 秒待機）: ", waitSeconds)
                + commandFailure(failure, command: .startMotor)]
        case .readSpeedNotSet(let failure, let speed):
            return ["  └ [注意] 読み込み速度の設定をスキップしました: \(commandFailure(failure, command: .setSpeed(speed)))"]
        case .readMethodDecided(let method):
            return ["  └ [情報] C2 エラー検出: \(method.isC2Supported ? "対応" : "非対応") / 実行モード: \(method.mode.rawValue) (補完設定はドライブ規定値)"]
        case .trackStarted(_, let plan):
            let header = "Track \(plan.trackNumber)/\(job.tracks.count) の処理中... (セクタ: \(plan.startLBA) - \(plan.endLBA))"
            return [header] + (plan.trailingPregap.map { [pregapRemoval($0, plan: plan)] } ?? [])
        case .trackProgress:
            return []
        case .trackRead(let trackNumber, let event):
            return ["  └ " + trackRead(event, trackNumber: trackNumber)]
        case .encodingStarted(let pcmByteCount):
            return ["  └ [書き出し] \(job.encoder.formatName) へエンコード開始 (PCM: \(pcmByteCount) bytes)..."]
        case .encodingFinished(let seconds):
            return ["  └ [書き出し] \(job.encoder.formatName) エンコード完了 (\(String(format: "%.2f", seconds))秒)"]
        case .trackFinished(_, let trackNumber, .failed):
            return ["⚠️ Track \(trackNumber): 読み込み失敗 - ファイルは作成されませんでした。"]
        case .trackFinished(_, let trackNumber, .saved(let fileNames, let stats, let method)):
            return ["Track \(trackNumber) 保存完了: \(fileNames.joined(separator: ", ")) (\(verification(stats, method: method)))"]
        }
    }

    private static func pregapRemoval(_ pregap: TrailingPregap, plan: RipTrackPlan) -> String {
        let header = "  └ [情報] プレギャップ除去 (正確): 次トラック(Track \(plan.trackNumber + 1))"
        if pregap.sectorCount > 0 {
            return header + "の Index 00 (\(pregap.sectorCount)セクタ) を末尾から除去 -> 終了LBA: \(pregap.nextTrackStartLBA) → \(plan.endLBA)"
        }
        return header + "に Index 00 がないため除去なし (終了LBA: \(plan.endLBA))"
    }

    private static func trackRead(_ event: TrackReadEvent, trackNumber: Int) -> String {
        let trackFails = "トラック \(trackNumber) を失敗扱いにします。"
        switch event {
        case .readFailed(let lba, let pass):
            let passText = pass.map { " パス\($0)" } ?? ""
            return "[エラー] トラック \(trackNumber)\(passText) (LBA: \(lba)) で読み取りエラーが発生しました。\(trackFails)"

        case .passStarted(let pass):
            return "[情報] パス\(pass) (\(pass)回目の読み込み) を開始します..."
        case .dataSizeMismatch:
            return "[エラー] トラック \(trackNumber): データサイズが期待値と一致しません。\(trackFails)"
        case .passesDiffer(let lba, let count) where count > 1:
            return "[不一致] LBA \(lba): パス1/2が不一致のため3回目をまとめて読み込みます (LBA \(lba)〜\(lba + UInt32(count) - 1), \(count)セクタ)。"
        case .passesDiffer(let lba, _):
            return "[不一致] LBA \(lba): パス1/2が不一致のため3回目を読み込み多数決を行います。"
        case .batchRereadFailed(let lba, let count):
            return "[注意] LBA \(lba)〜\(lba + UInt32(count) - 1): まとめ読み込みに失敗したため、LBA \(lba) を1セクタ単位で再試行します。"
        case .rereadFailed(let lba):
            return "[エラー] LBA \(lba): 3回目の読み取りエラーが発生しました。\(trackFails)"
        case .rereadMatched(let lba):
            return "[多数決確定] LBA \(lba): 3回目と一致したデータを採用しました。"
        case .rereadDiffers(let lba):
            return "[エラー] LBA \(lba): 3回ともデータが一致しませんでした。\(trackFails)"

        case .c2Unavailable(let lba):
            return "[注意] トラック \(trackNumber) (LBA: \(lba)): ドライブから C2 情報を取得できませんでした。"
        case .c2Detected(let lbas, let mode):
            return "[C2検出] LBA \(lbas.map(String.init).joined(separator: ", ")) で C2エラーを検出 (\(mode.rawValue)モードのリトライを実行)。"
        case .c2RetryFailed(let lba, let attempt, let maxAttempts, let mode):
            let name = mode == .accurate ? "追加リトライ" : "リトライ"
            return "[エラー] LBA \(lba): \(name) \(attempt)/\(maxAttempts) で読み取りエラーが発生しました。\(trackFails)"
        case .c2Cleared(let lba, let attempt, let maxAttempts, let mode):
            let count = mode == .accurate ? "\(attempt)/\(maxAttempts)" : "\(attempt)"
            return "[C2修復] LBA \(lba): 追加 \(count) 回目で C2エラーなしを確認し採用しました。"
        case .c2MajorityAdopted(let lba):
            return "[多数決採用] LBA \(lba): C2残存のため3回多数決で一致データを採用しました。"
        case .c2MajorityFailed(let lba):
            return "[エラー] LBA \(lba): C2エラーが消えず、3回のデータもすべて不一致でした。\(trackFails)"
        case .c2NotCleared(let lba, let attempts):
            return "[エラー] LBA \(lba): 追加 \(attempts) 回のリトライでも C2エラーが消えませんでした。\(trackFails)"
        }
    }

    /// 保存したトラックを、どう確かめたか
    private static func verification(_ stats: TrackReadStats, method: RipReadMethod) -> String {
        if method.isC2Supported {
            if stats.isC2Unavailable { return "C2情報を取得できず" }
            if stats.c2ClearedCount == 0 && stats.c2MajorityCount == 0 { return "C2エラーなし" }
            let cleared = "C2修復: \(stats.c2ClearedCount)セクタ"
            return stats.c2MajorityCount == 0 ? cleared : "\(cleared), 多数決救済: \(stats.c2MajorityCount)セクタ"
        }
        if method.mode == .quick { return "クイック1パス" }
        if stats.majorityRecoveredCount == 0 { return "2パス完全一致" }
        return "2パス比較完了 / 3回目多数決: \(stats.majorityRecoveredCount)セクタ"
    }

    // MARK: - 共通

    private static func decode(_ value: UInt8, isBCD: Bool) -> UInt8 {
        isBCD ? (value >> 4) &* 10 &+ (value & 0x0F) : value
    }

    private static func hex32(_ value: UInt32) -> String { String(format: "0x%08x", value) }
    private static func hex8(_ value: UInt8) -> String { String(format: "0x%02x", value) }
}
