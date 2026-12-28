//
//  CDReaderEngine.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import Foundation
import CDReaderBridge

// CDReaderEngine: トラックを読んで検証し、ファイルに書き出す。CD スキャンの読み取りと、全トラックのギャップ解析も行う。
// 画面状態（@Published）には触らず、進捗と起きたことの値だけを RipEvent と PregapScanEvent で CDReaderViewModel へ渡す。
// 画面やログに出す文章は作らない（ログの文章は DriveLogText が作る）。

// MARK: - ドライブ読み出しの窓口

/// 1回のセクタ読み出し結果
struct SectorReadResult: Sendable, Equatable {
    /// 読み出した RAW データ（2352 バイト × セクタ数）
    let data: Data
    /// ドライブが報告した C2 エラー数（C2 監視なしの読み出しでは常に 0）
    let c2ErrorCount: Int
    /// C2 エラーが報告されたセクタの、読み出し先頭からのオフセット（空のときは位置不明）
    let c2ErrorOffsets: Set<Int>
    /// C2 情報を要求したのに取得できなかった（このとき c2ErrorCount は 0 だが、エラーがないという意味ではない）
    let isC2Unavailable: Bool

    init(data: Data, c2ErrorCount: Int = 0, c2ErrorOffsets: Set<Int> = [], isC2Unavailable: Bool = false) {
        self.data = data
        self.c2ErrorCount = c2ErrorCount
        self.c2ErrorOffsets = c2ErrorOffsets
        self.isC2Unavailable = isC2Unavailable
    }
}

/// リッピングエンジンがドライブからセクタを読むための窓口。
///
/// 実機では `BridgeSectorReader`（CDReaderBridge を包んだもの）、テストでは偽物の実装を渡す。
/// CDReaderBridge は排他まわり以外スレッド安全ではないため、
/// **リッピング中はエンジンだけがこの窓口を通してブリッジを触る**。
/// ViewModel 側のトレイ確認・挿抜ハンドラ・アイドルスピンダウンは `isRipping` を見て手を出さないこと。
protocol SectorReading: Sendable {
    /// `lba` から `count` セクタを読み出す。`c2` が true なら C2 エラー情報も取得する。
    /// 読み出しに失敗した場合は nil を返す。
    func readSectors(lba: UInt32, count: UInt32, c2: Bool) async -> SectorReadResult?
}

/// CDReaderBridge のセクタ読み出しを `SectorReading` として使えるようにする薄いラッパー。
///
/// ブリッジ呼び出しはブロッキング I/O なので、従来どおり detached タスクで実行する。
/// C2 エラー位置（`lastC2ErrorSectorOffsets`）は読み出し直後に同じタスク内で取り出し、
/// 他の読み出しと混ざらないようにしている。
final class BridgeSectorReader: SectorReading, @unchecked Sendable {
    private let bridge: CDReaderBridge

    init(bridge: CDReaderBridge) {
        self.bridge = bridge
    }

    func readSectors(lba: UInt32, count: UInt32, c2: Bool) async -> SectorReadResult? {
        let bridge = self.bridge
        return await Task.detached(priority: .userInitiated) { () -> SectorReadResult? in
            if c2 {
                var outC2: Int32 = 0
                guard let data = bridge.readSectors(lba, sectorCount: count, requestC2Checking: true, outC2ErrorsFound: &outC2) else {
                    return nil
                }
                if outC2 == CDReaderC2Unavailable {
                    return SectorReadResult(data: data, isC2Unavailable: true)
                }
                let offsets = Set((bridge.lastC2ErrorSectorOffsets ?? []).map { $0.intValue })
                return SectorReadResult(data: data, c2ErrorCount: Int(outC2), c2ErrorOffsets: offsets)
            } else {
                guard let data = bridge.readSectors(lba, sectorCount: count, requestC2Checking: false, outC2ErrorsFound: nil) else {
                    return nil
                }
                return SectorReadResult(data: data)
            }
        }.value
    }
}

// MARK: - ディスクの有無

extension CDReaderEngine {
    /// ディスクが入っているドライブの ID を返す。macOS に問い合わせるだけで、ドライブは動かさない。
    /// 排他アクセスを取っているドライブは、macOS からディスクが見えないため含まれない。
    static func drivesWithDisc() async -> [UInt64] {
        await Task.detached(priority: .userInitiated) {
            (CDReaderBridge.findOpticalDrives() ?? []).filter { $0.bsdName != nil }.map(\.registryEntryID)
        }.value
    }
}

// MARK: - CD スキャン

/// CD スキャンで読み取れた事実
struct DiscScan {
    let driveDetails: DriveDetails?
    let tocFormat: TOCFormatEvidence?
    let qFormat: QFormatEvidence?
    let qScanMode: QScanMode
    /// 各トラックの開始位置と、最後にリードアウトの位置（TOC を読めなければ空）
    let lbas: [UInt32]
    /// TOC に書かれた、トラックごとのプリエンファシスの有無
    let tocPreEmphasisFlags: [Bool]
}

extension CDReaderEngine {
    /// ドライブを開いて機種と TOC を読み、Q サブチャネルの読み方を調べて閉じる。開けなければ nil を返す。
    static func scanDisc(bridge: CDReaderBridge, bsdName: String) async -> DiscScan? {
        guard bridge.openDrive(bsdName) else { return nil }
        defer { bridge.closeDrive() }

        let driveDetails = bridge.getDriveDetails()
        let lbas = (bridge.readTOC() ?? []).map(\.uint32Value)
        let tocPreEmphasisFlags = (bridge.lastTOCTrackPreEmphasisFlags ?? []).map(\.boolValue)
        if lbas.count >= 2 {
            bridge.probeQSubchannelCapabilities()
        }
        return DiscScan(
            driveDetails: driveDetails,
            tocFormat: bridge.tocFormatEvidence,
            qFormat: bridge.qFormatEvidence,
            qScanMode: bridge.qScanMode,
            lbas: lbas,
            tocPreEmphasisFlags: tocPreEmphasisFlags
        )
    }

    /// 排他アクセスを手放したあと、macOS がそのドライブのディスクを認識し直すまで待つ（最長でおよそ15秒）。
    /// `retryInterval` と `drivesWithDisc` は、テストで差し替えるための引数。
    static func waitForDisc(
        inDrive driveID: UInt64,
        retryInterval: Double = 0.3,
        drivesWithDisc: () async -> [UInt64] = CDReaderEngine.drivesWithDisc
    ) async {
        for _ in 0..<50 {
            if Task.isCancelled { return }
            if await drivesWithDisc().contains(driveID) { return }
            try? await Task.sleep(nanoseconds: UInt64(retryInterval * 1_000_000_000))
        }
    }

    /// 接続し直されたドライブのディスクを macOS が認識するまで待ち、そのドライブの ID を返す（最長でおよそ15秒、見つからなければ nil）。
    /// 接続し直されると ID が変わることがあるので、`otherDriveIDs`（もともと接続されていた別のドライブ）以外ならそのドライブとみなす。
    static func waitForReconnectedDisc(
        previousDriveID: UInt64,
        otherDriveIDs: Set<UInt64>,
        retryInterval: Double = 0.3,
        drivesWithDisc: () async -> [UInt64] = CDReaderEngine.drivesWithDisc
    ) async -> UInt64? {
        for _ in 0..<50 {
            if Task.isCancelled { return nil }
            let found = await drivesWithDisc()
            if found.contains(previousDriveID) { return previousDriveID }
            if let newID = found.first(where: { !otherDriveIDs.contains($0) }) { return newID }
            try? await Task.sleep(nanoseconds: UInt64(retryInterval * 1_000_000_000))
        }
        return nil
    }
}

// MARK: - 排他アクセス

extension ExclusiveSessionFailure {
    /// ドライブは見つかったが、排他アクセスを認められなかったか
    var isAccessDenied: Bool {
        switch kind {
        case .mediaMounted, .inUse, .notPermitted, .accessFailed: return true
        default: return false
        }
    }

    /// ディスクをアンマウントすれば取得できる見込みがあるか。
    /// ドライブが見つからない・権限がない場合は、アンマウントしても結果は変わらない
    var mayRecoverByUnmounting: Bool {
        isAccessDenied && kind != .notPermitted
    }
}

/// diskutil が失敗したときの結果
struct DiskutilFailure: Sendable, Equatable {
    /// 終了コード（diskutil を実行できなかったときは nil）
    let status: Int32?
    let output: String
}

/// 排他アクセスを取れなかった理由
struct ExclusiveAccessFailure {
    let session: ExclusiveSessionFailure
    /// アンマウントにも失敗していたときだけ、その結果
    let unmount: DiskutilFailure?
    /// デバイスを開いているプロセス（lsof の出力の各行）
    let deviceUsers: [String]
}

enum ExclusiveAccessResult {
    case acquired
    case failed(ExclusiveAccessFailure)
    /// 取れる前に呼び出し元のタスクがキャンセルされた
    case cancelled
}

extension CDReaderEngine {
    /// ディスクをアンマウントして、ドライブの排他アクセスを取る。
    /// 外部で再マウントされていた等で取れなければ、もう一度アンマウントして1回だけやり直す。
    /// `unmount` と `listDeviceUsers` は、テストで差し替えるための引数。
    static func acquireExclusiveAccess(
        bridge: CDReaderBridge,
        bsdName: String,
        unmount: (String) async -> DiskutilFailure? = CDReaderEngine.unmountDisk,
        listDeviceUsers: (String) async -> [String] = CDReaderEngine.listDeviceUsers
    ) async -> ExclusiveAccessResult {
        func startSession() async -> ExclusiveSessionFailure? {
            await Task.detached(priority: .userInitiated) { bridge.startExclusiveSession(bsdName) }.value
        }
        /// アンマウントし、成功したら OS 側の完了を少し待つ
        func unmountAndSettle() async -> DiskutilFailure? {
            let failure = await unmount(bsdName)
            if failure == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
            return failure
        }

        var unmountFailure = await unmountAndSettle()
        if Task.isCancelled { return .cancelled }
        guard var sessionFailure = await startSession() else { return .acquired }

        if sessionFailure.mayRecoverByUnmounting && !Task.isCancelled {
            unmountFailure = await unmountAndSettle()
            if unmountFailure == nil && !Task.isCancelled {
                guard let retryFailure = await startSession() else { return .acquired }
                sessionFailure = retryFailure
            }
        }
        if Task.isCancelled { return .cancelled }

        let deviceUsers = sessionFailure.isAccessDenied ? await listDeviceUsers(bsdName) : []
        return .failed(ExclusiveAccessFailure(session: sessionFailure, unmount: unmountFailure, deviceUsers: deviceUsers))
    }

    private static func unmountDisk(bsdName: String) async -> DiskutilFailure? {
        await diskutil(["unmountDisk", "force", "/dev/\(bsdName)"])
    }

    private static func diskutil(_ arguments: [String]) async -> DiskutilFailure? {
        do {
            let (status, output) = try await run("/usr/sbin/diskutil", arguments)
            return status == 0 ? nil : DiskutilFailure(status: status, output: output)
        } catch {
            return DiskutilFailure(status: nil, output: error.localizedDescription)
        }
    }

    /// デバイスを開いているプロセスを lsof で調べ、出力の各行を返す
    private static func listDeviceUsers(bsdName: String) async -> [String] {
        let output = (try? await run("/usr/sbin/lsof", ["/dev/r\(bsdName)"]))?.output ?? ""
        return output.split(separator: "\n").map(String.init)
    }

    /// コマンドを実行し、終了コードと出力（標準エラーを含む）を返す
    private static func run(_ path: String, _ arguments: [String]) async throws -> (status: Int32, output: String) {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let output = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return (process.terminationStatus, output)
        }.value
    }
}

// MARK: - イジェクト

/// ディスクを出せなかった理由
struct EjectFailure {
    /// ドライブへの直接の命令が失敗した理由（排他アクセスを持っておらず、命令しなかったときは nil）
    let command: DriveCommandFailure?
    let diskutil: DiskutilFailure
}

extension CDReaderEngine {
    /// ディスクを出す。排他アクセスを持っていればドライブに直接命令し、持っていないか失敗したら diskutil で出す。
    /// 排他アクセスは、出せたかどうかに関わらず手放す。出せたら nil を返す。
    /// `ejectWithDiskutil` は、テストで差し替えるための引数。
    static func ejectDisc(
        bridge: CDReaderBridge,
        bsdName: String,
        ejectWithDiskutil: (String) async -> DiskutilFailure? = CDReaderEngine.ejectWithDiskutil
    ) async -> EjectFailure? {
        var commandFailure: DriveCommandFailure?
        if bridge.isInExclusiveSession() {
            let direct: (ok: Bool, failure: DriveCommandFailure?) = await Task.detached(priority: .userInitiated) {
                var failure: DriveCommandFailure?
                let ok = bridge.ejectDriveExclusive(&failure)
                bridge.endExclusiveSession()
                // 排他アクセスを手放した直後は macOS がディスクを認識し直すので、diskutil を使う前に少し待つ
                if !ok { try? await Task.sleep(nanoseconds: 500_000_000) }
                return (ok, failure)
            }.value
            if direct.ok { return nil }
            commandFailure = direct.failure
        }

        guard let diskutilFailure = await ejectWithDiskutil(bsdName) else { return nil }
        return EjectFailure(command: commandFailure, diskutil: diskutilFailure)
    }

    /// ioctl でのイジェクトは OS のマウントロック（EBUSY）で失敗しやすいため、アンマウントも一緒に行う diskutil を使う
    private static func ejectWithDiskutil(bsdName: String) async -> DiskutilFailure? {
        await diskutil(["eject", bsdName])
    }
}

// MARK: - 計算・判定（純粋関数）

/// 保存するファイルの名前の付け方（先頭の文字列＋トラック番号）
struct TrackFileNaming: Sendable, Equatable {
    /// 先頭の文字列とトラック番号のつなぎ方
    enum NumberStyle: String, CaseIterable, Identifiable, Sendable {
        case space = " "
        case plain = ""
        case hyphen = "-"
        case underscore = "_"

        var id: String { rawValue }
    }

    /// 先頭の文字列（画面で入力されたまま）
    var prefix: String = "Track"
    var numberStyle: NumberStyle = .space

    /// 拡張子を除いたファイル名。
    /// 先頭の文字列が空なら、つなぎの文字も付けず番号だけにする。ファイル名に使えない「/」と「:」は「-」に置き換える。
    func baseName(trackNumber: Int) -> String {
        let number = String(format: "%02d", trackNumber)
        guard !prefix.allSatisfy(\.isWhitespace) else { return number }
        let safePrefix = prefix
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        return safePrefix + numberStyle.rawValue + number
    }
}

/// リッピング対象トラック1本分の読み出し範囲
struct RipTrackPlan: Sendable, Equatable {
    let trackNumber: Int
    let startLBA: UInt32
    /// 読み出し終了 LBA（この LBA は含まない）
    let endLBA: UInt32
    /// 末尾から除く、次の曲のプレギャップ（除去しないモードと最後の曲は nil）
    var trailingPregap: TrailingPregap?
    /// ここに入れたインデックスごとにファイルを分けて保存する（空なら 1 つのファイルにする）
    var splitIndexes: [TrackIndex] = []

    var sectorCount: UInt32 { endLBA - startLBA }

    /// 保存するファイルと、そこに入れるセクタの範囲（トラックの先頭を 0 とする）。
    /// 分割しても音声は抜けも重なりもなく、最後のファイルはトラックの読み出し終了位置まで入る。
    func outputFiles(naming: TrackFileNaming, fileExtension: String) -> [(name: String, sectors: Range<Int>)] {
        let total = Int(sectorCount)
        let baseName = naming.baseName(trackNumber: trackNumber)
        guard !splitIndexes.isEmpty else {
            return [("\(baseName).\(fileExtension)", 0..<total)]
        }
        let starts = splitIndexes.map { Int($0.startLBA - startLBA) }
        return splitIndexes.enumerated().map { i, index in
            let end = i + 1 < starts.count ? starts[i + 1] : total
            return (baseName + String(format: "-%02d.", index.number) + fileExtension, starts[i]..<end)
        }
    }
}

/// トラックの末尾に入っている、次の曲のプレギャップ
struct TrailingPregap: Sendable, Equatable {
    /// 次の曲の開始位置（INDEX 01）
    let nextTrackStartLBA: UInt32
    /// プレギャップの長さ（ないときは 0）
    let sectorCount: UInt32
}

/// 1トラック分のギャップ解析で、ブリッジが読み取れた事実
struct PregapScan: Sendable, Equatable {
    /// 測れた INDEX 00 の長さ（見つからなければ 0）
    let sectorCount: UInt32
    /// INDEX 01（曲の開始点）を読み取れたか
    let isIndex01Found: Bool
    /// ギャップの可能性がある範囲で読めなかったセクタ数
    let unreadSectorCount: UInt32
}

extension PregapScan {
    init(_ result: PregapScanResult) {
        self.init(
            sectorCount: result.sectorCount,
            isIndex01Found: result.index01Found,
            unreadSectorCount: result.unreadSectorCount
        )
    }
}

/// ギャップ解析の結果から決めた、アプリで使うギャップの長さ
struct PregapLength: Sendable, Equatable {
    let sectors: UInt32
    /// ギャップの一部または全部を読み取れなかった（sectors は代わりの値）
    let isUnreadable: Bool
}

/// リッピングの判定・計算をまとめた純粋関数群（ドライブにも画面にも触らない）
enum RipPlanner {
    static let bytesPerSector = 2352

    /// ドライブの C2 対応状況から、実際に使う読み出しモードを決める
    static func effectiveReadMode(requested: ReadMode, isC2Supported: Bool) -> ReadMode {
        if isC2Supported {
            return (requested == .accurate) ? .accurate : .standard
        } else {
            return (requested == .quick) ? .quick : .standard
        }
    }

    /// 1曲目のギャップの規格最小値（2秒）
    static let minimumFirstTrackPregapSectors: UInt32 = 150

    /// ギャップ解析の結果から、アプリで使うギャップの長さを決める。
    /// 一部でも読めなければ全部読めなかった場合と同じ扱いにし、1曲目は規格最小値の2秒、それ以外は0（前の曲を削らない）とする。
    /// `scan` はドライブが開かれておらず解析できなかったとき nil。
    static func resolvePregap(trackNumber: Int, scan: PregapScan?) -> PregapLength {
        let isFirstTrack = trackNumber == 1
        // 2曲目以降は INDEX 01 が見つからなくても読み取り失敗とはしない（開始位置のセクタには、曲番号ではなく MCN や ISRC が入っていることがある）
        guard let scan, scan.unreadSectorCount == 0, scan.isIndex01Found || !isFirstTrack else {
            return PregapLength(sectors: isFirstTrack ? minimumFirstTrackPregapSectors : 0, isUnreadable: true)
        }
        let sectors = isFirstTrack ? max(scan.sectorCount, minimumFirstTrackPregapSectors) : scan.sectorCount
        return PregapLength(sectors: sectors, isUnreadable: false)
    }

    /// TOC の LBA 一覧（最後はリードアウト）と各トラックのプレギャップ長から、トラックごとの読み出し範囲を作る。
    /// `lbas.count` は `pregapSectors.count + 1` 以上であること。
    static func makeTrackPlans(lbas: [UInt32], pregapSectors: [UInt32], pregapMode: PregapMode) -> [RipTrackPlan] {
        let totalTracks = pregapSectors.count
        precondition(lbas.count >= totalTracks + 1, "lbas must have one more element than pregapSectors")

        return (0..<totalTracks).map { i in
            let trackNum = i + 1
            let startLBA = lbas[i]
            let endLBA = lbas[i + 1]

            switch pregapMode {
            case .removeAccurate where i < totalTracks - 1:
                let nextStart = lbas[i + 1]
                let nextTrackPregap = pregapSectors[i + 1]
                let targetEndLBA = (nextStart >= nextTrackPregap) ? max(startLBA, nextStart - nextTrackPregap) : startLBA
                return RipTrackPlan(
                    trackNumber: trackNum,
                    startLBA: startLBA,
                    endLBA: targetEndLBA,
                    trailingPregap: TrailingPregap(nextTrackStartLBA: nextStart, sectorCount: nextTrackPregap)
                )
            default:
                return RipTrackPlan(trackNumber: trackNum, startLBA: startLBA, endLBA: endLBA)
            }
        }
    }

    /// 3回分の読み出しで多数決をとる。2つ以上一致したデータを返し、すべて異なれば nil。
    static func majority(_ a: Data, _ b: Data, _ c: Data) -> Data? {
        if a == b || a == c { return a }
        if b == c { return b }
        return nil
    }

    /// C2 エラーが出たチャンクで、再読み込みが必要なセクタのオフセットを決める。
    /// ドライブが位置を報告しなかった場合はチャンク全体を疑う。
    static func c2SuspectOffsets(reported: Set<Int>, sectorCount: Int) -> Set<Int> {
        reported.isEmpty ? Set(0..<sectorCount) : reported
    }

    /// ドライブのオーディオキャッシュを回避するためにダミーリードする LBA を決める。
    /// ディスクが短すぎてダミーリード先がない場合は nil。
    static func cacheFlushLBA(around targetLBA: UInt32, leadOutLBA: UInt32, attempt: Int) -> UInt32? {
        let maxValidLBA = leadOutLBA > 1 ? leadOutLBA - 1 : 0
        if maxValidLBA == 0 { return nil }
        let jump: UInt32 = 15000 + UInt32(attempt) * 3000
        if targetLBA + jump <= maxValidLBA {
            return targetLBA + jump
        } else if targetLBA >= jump {
            return targetLBA - jump
        } else {
            let distToStart = targetLBA
            let distToEnd = maxValidLBA - targetLBA
            return (distToEnd >= distToStart) ? maxValidLBA : 0
        }
    }

    /// `data` の `offset` 番目のセクタを取り出す
    static func sector(_ data: Data, at offset: Int) -> Data {
        let start = data.startIndex + offset * bytesPerSector
        return data.subdata(in: start..<(start + bytesPerSector))
    }
}

// MARK: - 1トラックの読み出し方式

/// 1トラック読み出し中の統計（完了ログ用）
struct TrackReadStats: Sendable, Equatable {
    /// C2 監視モード: 再読み込みで C2=0 を確認して採用したセクタ数
    var c2ClearedCount = 0
    /// C2 監視・標準モード: C2 が消えず多数決で採用したセクタ数
    var c2MajorityCount = 0
    /// 2パス比較モード: 3回目の読み込みと多数決で確定したセクタ数
    var majorityRecoveredCount = 0
    /// C2 監視モード: ドライブから C2 情報を取得できない読み出しがあった
    var isC2Unavailable = false

    /// 読み方によらず、多数決で決めたセクタ数
    var majoritySectorCount: Int { c2MajorityCount + majorityRecoveredCount }
}

/// 1トラック読み出しの結果
enum TrackReadOutcome: Sendable, Equatable {
    case succeeded(pcm: Data, stats: TrackReadStats)
    /// 読み取りエラー・検証失敗。理由は TrackReadEvent で通知済み
    case failed
}

/// 1トラックの読み出し中に起きたこと
enum TrackReadEvent: Sendable, Equatable {
    /// `lba` からの読み出しに失敗した（`pass` は2パス比較のときだけ、何回目の読み込みか）。トラックは失敗
    case readFailed(lba: UInt32, pass: Int?)

    // 2パス比較
    /// トラック全体の `pass` 回目の読み込みを始めた
    case passStarted(pass: Int)
    /// 読み込んだデータの大きさが足りない。トラックは失敗
    case dataSizeMismatch
    /// 1回目と2回目が一致しなかったため、`lba` から `rereadCount` セクタの3回目を読み込む
    case passesDiffer(lba: UInt32, rereadCount: Int)
    /// 3回目のまとめ読みに失敗したため、`lba` だけを読み直す
    case batchRereadFailed(lba: UInt32, count: Int)
    /// 3回目の読み込みに失敗した。トラックは失敗
    case rereadFailed(lba: UInt32)
    /// 3回目と一致したデータを採用した
    case rereadMatched(lba: UInt32)
    /// 3回とも一致しなかった。トラックは失敗
    case rereadDiffers(lba: UInt32)

    // C2 監視
    /// C2 対応のはずのドライブから、C2 情報を取得できなかった（1トラックにつき1回）
    case c2Unavailable(lba: UInt32)
    /// C2 エラーを検出したため、`mode` の方法で読み直す
    case c2Detected(lbas: [UInt32], mode: ReadMode)
    /// 読み直しに失敗した。トラックは失敗
    case c2RetryFailed(lba: UInt32, attempt: Int, maxAttempts: Int, mode: ReadMode)
    /// 読み直しで C2 エラーが消えたデータを採用した
    case c2Cleared(lba: UInt32, attempt: Int, maxAttempts: Int, mode: ReadMode)
    /// 標準: C2 エラーは消えなかったが、3回のうち一致したデータを採用した
    case c2MajorityAdopted(lba: UInt32)
    /// 標準: C2 エラーが消えず、3回とも一致しなかった。トラックは失敗
    case c2MajorityFailed(lba: UInt32)
    /// 高精度: `attempts` 回読み直しても C2 エラーが消えなかった。トラックは失敗
    case c2NotCleared(lba: UInt32, attempts: Int)
}

/// 1トラック読み出しに必要な情報と、進捗・起きたことの通知先
struct TrackReadContext: Sendable {
    let plan: RipTrackPlan
    let leadOutLBA: UInt32
    let reader: any SectorReading
    /// 一度に読み出すセクタ数
    var chunkSize: UInt32 = 50
    /// 読み出し中に起きたことの通知
    let report: @Sendable (TrackReadEvent) -> Void
    /// トラック内の進捗（0.0〜1.0）
    let progress: @Sendable (Double) -> Void

    var startLBA: UInt32 { plan.startLBA }
    var endLBA: UInt32 { plan.endLBA }
    var totalSectors: UInt32 { plan.sectorCount }

    func fraction(at lba: UInt32) -> Double {
        Double(lba - startLBA) / Double(totalSectors)
    }

    /// ドライブのオーディオキャッシュを回避するため、離れた LBA のセクタをダミーリードする
    func flushAudioCache(around targetLBA: UInt32, attempt: Int) async {
        guard let flushLBA = RipPlanner.cacheFlushLBA(around: targetLBA, leadOutLBA: leadOutLBA, attempt: attempt) else { return }
        _ = await reader.readSectors(lba: flushLBA, count: 1, c2: false)
    }
}

/// 「1トラックを読んで検証し PCM を返す」読み出し方式
protocol TrackReadStrategy: Sendable {
    func readTrack(_ ctx: TrackReadContext) async throws -> TrackReadOutcome
}

enum TrackReadStrategies {
    /// 実行モードとドライブの C2 対応から読み出し方式を選ぶ。`mode` は `RipPlanner.effectiveReadMode` 適用済みのもの。
    static func make(mode: ReadMode, isC2Supported: Bool) -> any TrackReadStrategy {
        if !isC2Supported {
            return mode == .quick ? QuickTrackReader() : TwoPassTrackReader()
        }
        return C2VerifiedTrackReader(mode: mode == .accurate ? .accurate : .standard)
    }
}

// MARK: - C2 非対応 / クイック

/// 検証なしの1パス読み出し
struct QuickTrackReader: TrackReadStrategy {
    func readTrack(_ ctx: TrackReadContext) async throws -> TrackReadOutcome {
        var pcm = Data()
        var currentLBA = ctx.startLBA
        while currentLBA < ctx.endLBA {
            try Task.checkCancellation()
            let sectorsToRead = min(ctx.chunkSize, ctx.endLBA - currentLBA)
            guard let result = await ctx.reader.readSectors(lba: currentLBA, count: sectorsToRead, c2: false) else {
                ctx.report(.readFailed(lba: currentLBA, pass: nil))
                return .failed
            }
            pcm.append(result.data)
            currentLBA += sectorsToRead
            ctx.progress(ctx.fraction(at: currentLBA))
        }
        return .succeeded(pcm: pcm, stats: TrackReadStats())
    }
}

// MARK: - C2 非対応 / 標準

/// 2パス比較 + 不一致セクタのみ3回目を読んで多数決
struct TwoPassTrackReader: TrackReadStrategy {
    /// 3回目の読み込みをまとめて行うセクタ数
    var pass3BatchSize = 16

    func readTrack(_ ctx: TrackReadContext) async throws -> TrackReadOutcome {
        ctx.report(.passStarted(pass: 1))
        guard let pass1Data = try await readPass(ctx, passNumber: 1, progressBase: 0.0) else { return .failed }

        ctx.report(.passStarted(pass: 2))
        guard let pass2Data = try await readPass(ctx, passNumber: 2, progressBase: 0.5) else { return .failed }

        let totalSectors = Int(ctx.totalSectors)
        let expectedSize = totalSectors * RipPlanner.bytesPerSector
        if pass1Data.count != expectedSize || pass2Data.count != expectedSize {
            ctx.report(.dataSizeMismatch)
            return .failed
        }

        var pcm = Data()
        var stats = TrackReadStats()
        var pass3CachedStartOffset = -1
        var pass3CachedSectorCount = 0
        var pass3CachedData = Data()

        for offset in 0..<totalSectors {
            try Task.checkCancellation()
            let secA = RipPlanner.sector(pass1Data, at: offset)
            let secB = RipPlanner.sector(pass2Data, at: offset)

            if secA == secB {
                pcm.append(secA)
                continue
            }

            let targetSectorLBA = ctx.startLBA + UInt32(offset)
            let secC: Data
            if offset >= pass3CachedStartOffset && offset < pass3CachedStartOffset + pass3CachedSectorCount {
                secC = RipPlanner.sector(pass3CachedData, at: offset - pass3CachedStartOffset)
            } else {
                let batchCount = min(pass3BatchSize, totalSectors - offset)
                ctx.report(.passesDiffer(lba: targetSectorLBA, rereadCount: batchCount))
                await ctx.flushAudioCache(around: targetSectorLBA, attempt: 1)
                if let batch = await ctx.reader.readSectors(lba: targetSectorLBA, count: UInt32(batchCount), c2: false),
                   batch.data.count == batchCount * RipPlanner.bytesPerSector {
                    pass3CachedStartOffset = offset
                    pass3CachedSectorCount = batchCount
                    pass3CachedData = batch.data
                    secC = RipPlanner.sector(batch.data, at: 0)
                } else if batchCount > 1 {
                    ctx.report(.batchRereadFailed(lba: targetSectorLBA, count: batchCount))
                    await ctx.flushAudioCache(around: targetSectorLBA, attempt: 2)
                    guard let single = await ctx.reader.readSectors(lba: targetSectorLBA, count: 1, c2: false),
                          single.data.count == RipPlanner.bytesPerSector else {
                        ctx.report(.rereadFailed(lba: targetSectorLBA))
                        return .failed
                    }
                    secC = single.data
                } else {
                    ctx.report(.rereadFailed(lba: targetSectorLBA))
                    return .failed
                }
            }

            // secA != secB なので、多数決の結果は secC と一致したほう（= secC）になる
            if let adopted = RipPlanner.majority(secA, secB, secC) {
                pcm.append(adopted)
                stats.majorityRecoveredCount += 1
                ctx.report(.rereadMatched(lba: targetSectorLBA))
            } else {
                ctx.report(.rereadDiffers(lba: targetSectorLBA))
                return .failed
            }
        }
        return .succeeded(pcm: pcm, stats: stats)
    }

    /// トラック全体を1回読む。進捗はトラック全体の半分ぶん（progressBase〜+0.5）として通知する。
    private func readPass(_ ctx: TrackReadContext, passNumber: Int, progressBase: Double) async throws -> Data? {
        var data = Data()
        var currentLBA = ctx.startLBA
        while currentLBA < ctx.endLBA {
            try Task.checkCancellation()
            let sectorsToRead = min(ctx.chunkSize, ctx.endLBA - currentLBA)
            guard let result = await ctx.reader.readSectors(lba: currentLBA, count: sectorsToRead, c2: false) else {
                ctx.report(.readFailed(lba: currentLBA, pass: passNumber))
                return nil
            }
            data.append(result.data)
            currentLBA += sectorsToRead
            ctx.progress(progressBase + ctx.fraction(at: currentLBA) * 0.5)
        }
        return data
    }
}

// MARK: - C2 対応 / 標準・高精度

/// 1パス + C2 監視。C2 エラーのセクタだけキャッシュを回避して読み直す。
/// - 標準: 追加2回。C2=0 が出れば採用、出なければ3回の多数決。
/// - 高精度: 最大追加3回。C2=0 が出なければトラック失敗。
struct C2VerifiedTrackReader: TrackReadStrategy {
    enum Mode: Sendable {
        case standard
        case accurate

        var readMode: ReadMode { self == .standard ? .standard : .accurate }
    }

    let mode: Mode

    func readTrack(_ ctx: TrackReadContext) async throws -> TrackReadOutcome {
        var pcm = Data()
        var stats = TrackReadStats()
        var currentLBA = ctx.startLBA

        while currentLBA < ctx.endLBA {
            try Task.checkCancellation()
            let sectorsToRead = min(ctx.chunkSize, ctx.endLBA - currentLBA)
            guard let chunk = await ctx.reader.readSectors(lba: currentLBA, count: sectorsToRead, c2: true) else {
                ctx.report(.readFailed(lba: currentLBA, pass: nil))
                return .failed
            }

            if chunk.isC2Unavailable && !stats.isC2Unavailable {
                stats.isC2Unavailable = true
                ctx.report(.c2Unavailable(lba: currentLBA))
            }

            if chunk.c2ErrorCount == 0 {
                pcm.append(chunk.data)
            } else {
                let errorOffsets = RipPlanner.c2SuspectOffsets(reported: chunk.c2ErrorOffsets, sectorCount: Int(sectorsToRead))
                let errorLBAs = errorOffsets.sorted().map { currentLBA + UInt32($0) }
                ctx.report(.c2Detected(lbas: errorLBAs, mode: mode.readMode))

                for offset in 0..<Int(sectorsToRead) {
                    try Task.checkCancellation()
                    let firstData = RipPlanner.sector(chunk.data, at: offset)
                    if !errorOffsets.contains(offset) {
                        pcm.append(firstData)
                        continue
                    }
                    let targetSectorLBA = currentLBA + UInt32(offset)
                    let resolved: Data?
                    switch mode {
                    case .standard:
                        resolved = try await resolveStandard(ctx, lba: targetSectorLBA, firstData: firstData, stats: &stats)
                    case .accurate:
                        resolved = try await resolveAccurate(ctx, lba: targetSectorLBA, stats: &stats)
                    }
                    guard let adopted = resolved else { return .failed }
                    pcm.append(adopted)
                }
            }

            currentLBA += sectorsToRead
            ctx.progress(ctx.fraction(at: currentLBA))
        }
        return .succeeded(pcm: pcm, stats: stats)
    }

    /// 標準: 追加2回読み込み（C2=0 が出れば即採用、すべて C2>0 なら3回多数決）。失敗時は nil。
    private func resolveStandard(_ ctx: TrackReadContext, lba: UInt32, firstData: Data, stats: inout TrackReadStats) async throws -> Data? {
        let maxAdditionalRetries = 2
        var c2Reads: [Data] = [firstData]
        for attempt in 1...maxAdditionalRetries {
            try Task.checkCancellation()
            await ctx.flushAudioCache(around: lba, attempt: attempt)
            guard let retry = await ctx.reader.readSectors(lba: lba, count: 1, c2: true) else {
                ctx.report(.c2RetryFailed(lba: lba, attempt: attempt, maxAttempts: maxAdditionalRetries, mode: .standard))
                return nil
            }
            if retry.c2ErrorCount == 0 {
                stats.c2ClearedCount += 1
                ctx.report(.c2Cleared(lba: lba, attempt: attempt, maxAttempts: maxAdditionalRetries, mode: .standard))
                return retry.data
            }
            c2Reads.append(retry.data)
        }

        if let adopted = RipPlanner.majority(c2Reads[0], c2Reads[1], c2Reads[2]) {
            stats.c2MajorityCount += 1
            ctx.report(.c2MajorityAdopted(lba: lba))
            return adopted
        }
        ctx.report(.c2MajorityFailed(lba: lba))
        return nil
    }

    /// 高精度: 最大追加3回リトライし、C2=0 が得られなければ nil。
    private func resolveAccurate(_ ctx: TrackReadContext, lba: UInt32, stats: inout TrackReadStats) async throws -> Data? {
        let maxAdditionalRetries = 3
        for attempt in 1...maxAdditionalRetries {
            try Task.checkCancellation()
            await ctx.flushAudioCache(around: lba, attempt: attempt)
            guard let retry = await ctx.reader.readSectors(lba: lba, count: 1, c2: true) else {
                ctx.report(.c2RetryFailed(lba: lba, attempt: attempt, maxAttempts: maxAdditionalRetries, mode: .accurate))
                return nil
            }
            if retry.c2ErrorCount == 0 {
                stats.c2ClearedCount += 1
                ctx.report(.c2Cleared(lba: lba, attempt: attempt, maxAttempts: maxAdditionalRetries, mode: .accurate))
                return retry.data
            }
        }
        ctx.report(.c2NotCleared(lba: lba, attempts: maxAdditionalRetries))
        return nil
    }
}

// MARK: - ギャップ解析

/// ギャップ解析中に起きたこと。値だけを持ち、文章は持たない
enum PregapScanEvent {
    /// 排他アクセスを使って解析を始め、ディスクを回し始めた
    case spinUpStarted
    case spinUpSucceeded
    /// 回し始める命令が失敗した（読み出しで自動的に回ることがあるので、解析は続ける）
    case spinUpFailed(DriveCommandFailure?)
    case trackStarted(trackNumber: Int, startLBA: UInt32)
    case trackFinished(PregapTrackResult)
    /// トラックの中のインデックスを調べ終えた（トラックの終わりを決めるため、次のトラックの trackFinished より後に届く）
    case indexesFinished(IndexTrackResult)
}

/// 1トラック分のギャップ解析の結果
struct PregapTrackResult {
    let trackNumber: Int
    let pregap: PregapLength
    /// 読み取れた事実（ドライブが開かれておらず解析できなかったとき nil）
    let scan: PregapScanResult?
}

extension CDReaderEngine {
    /// 全トラックのギャップを順に解析し、1トラックごとの結果を `emit` で通知する。
    /// 排他アクセスを持っていればそれを使い、持っていなければデバイスファイルを開いて読む。
    /// 読めないトラックがあっても次へ進む。キャンセルされたら、読み取り中のトラックの結果は通知せずに例外を投げる。
    /// トラックの中のインデックスも調べる。トラックの終わり（次の曲のギャップの手前）が決まってから、1つ前のトラックを調べる。
    /// - Parameters:
    ///   - startLBAs: 各トラックの開始位置（1曲目から順に）
    ///   - leadOutLBA: リードアウトの位置（最後のトラックの終わり）
    static func scanPregaps(
        startLBAs: [UInt32],
        leadOutLBA: UInt32,
        bridge: CDReaderBridge,
        bsdName: String,
        emit: @Sendable (PregapScanEvent) -> Void
    ) async throws {
        try Task.checkCancellation()
        let usesExclusiveAccess = bridge.isInExclusiveSession()
        if !usesExclusiveAccess {
            guard bridge.openDrive(bsdName) else { throw CDReaderError.cannotOpenDrive }
        }
        defer {
            if usesExclusiveAccess {
                _ = bridge.setMediumRemovalPrevented(false, failure: nil)
            } else {
                bridge.closeDrive()
            }
        }

        if usesExclusiveAccess {
            emit(.spinUpStarted)
            // 読んでいる間に、ドライブ本体のボタンでディスクが出ないようにする
            _ = bridge.setMediumRemovalPrevented(true, failure: nil)
            var failure: DriveCommandFailure?
            let isSpinning = bridge.setMotorRunning(true, failure: &failure)
            bridge.resetQSubchannelScanState()
            try Task.checkCancellation()
            emit(isSpinning ? .spinUpSucceeded : .spinUpFailed(failure))
        }

        func scanIndexes(trackNumber: Int, endLBA: UInt32) throws {
            let scan = try IndexFinder.find(trackNumber: trackNumber, startLBA: startLBAs[trackNumber - 1], endLBA: endLBA) { lba in
                try Task.checkCancellation()
                guard let data = bridge.readQSubchannel(atLBA: lba) else { return nil }
                return QPosition(data, isBCD: bridge.qFormatEvidence?.isBCD ?? true, lba: lba)
            }
            try Task.checkCancellation()
            emit(.indexesFinished(IndexTrackResult(trackNumber: trackNumber, scan: scan)))
        }

        for (index, startLBA) in startLBAs.enumerated() {
            try Task.checkCancellation()
            let trackNumber = index + 1
            emit(.trackStarted(trackNumber: trackNumber, startLBA: startLBA))
            let scan = bridge.detectPregap(forTrack: UInt8(trackNumber), startLBA: startLBA)
            // 読み取り中に中止されたら、このトラックの結果は使わない（最後のトラックでも完了扱いにしない）
            try Task.checkCancellation()
            let pregap = RipPlanner.resolvePregap(trackNumber: trackNumber, scan: scan.map(PregapScan.init))
            emit(.trackFinished(PregapTrackResult(trackNumber: trackNumber, pregap: pregap, scan: scan)))
            if index > 0 {
                try scanIndexes(trackNumber: index, endLBA: startLBA >= pregap.sectors ? startLBA - pregap.sectors : startLBA)
            }
        }
        if !startLBAs.isEmpty {
            try scanIndexes(trackNumber: startLBAs.count, endLBA: leadOutLBA)
        }
    }
}

// MARK: - インデックスの検知

/// Q サブチャネルから読み取った、1セクタの位置情報
struct QPosition: Sendable, Equatable, Comparable {
    let track: Int
    let index: Int

    init(track: Int, index: Int) {
        self.track = track
        self.index = index
    }

    /// Q サブチャネルの12バイトから作る。位置情報でないセクタ（MCN や ISRC）と、値が壊れているセクタは nil
    init?(_ data: Data, isBCD: Bool, lba: UInt32) {
        let bytes = [UInt8](data.prefix(12))
        guard bytes.count == 12, bytes[0] & 0x0F == 1 else { return nil }
        func decode(_ value: UInt8) -> Int? {
            guard isBCD else { return Int(value) }
            guard value >> 4 <= 9, value & 0x0F <= 9 else { return nil }
            return Int(value >> 4) * 10 + Int(value & 0x0F)
        }
        guard let index = decode(bytes[2]), index <= 99,
              let minute = decode(bytes[7]), let second = decode(bytes[8]), let frame = decode(bytes[9]) else { return nil }
        // 絶対時間が読んだ位置から1秒以上離れていれば、値が壊れている（ドライブによる数フレームのずれは許す）
        guard abs((minute * 60 + second) * 75 + frame - (Int(lba) + 150)) < 75 else { return nil }
        if bytes[1] == 0xAA {
            // リードアウト（どのトラックよりも後ろ）
            self.init(track: Int.max, index: index)
        } else {
            guard let track = decode(bytes[1]), (1...99).contains(track) else { return nil }
            self.init(track: track, index: index)
        }
    }

    static func < (lhs: QPosition, rhs: QPosition) -> Bool {
        (lhs.track, lhs.index) < (rhs.track, rhs.index)
    }
}

/// トラックの中の、1つのインデックスの範囲
struct TrackIndex: Sendable, Equatable {
    let number: Int
    let startLBA: UInt32
    let sectorCount: UInt32
}

/// 1トラック分のインデックスを調べた結果
enum IndexScan: Sendable, Equatable {
    /// INDEX 01 だけで、分かれていない
    case single
    /// INDEX 02 以降がある（INDEX 01 から順に2つ以上）
    case divided([TrackIndex])
    /// Q サブチャネルを読み取れず、調べられなかった
    case unreadable
}

struct IndexTrackResult: Sendable, Equatable {
    let trackNumber: Int
    let scan: IndexScan
}

/// トラックの中のインデックスの切り替わり位置を探す（読み方は `read` に任せ、ドライブには触らない）。
///
/// トラック番号とインデックスはディスクの先頭から増える一方なので、トラックの末尾が INDEX 01 なら分かれていない。
/// 02 以上なら、範囲を半分ずつに絞って切り替わり位置を探す。
enum IndexFinder {
    /// 位置情報を読み取れるまで、続けて試すセクタ数（MCN や ISRC のセクタは飛び飛びに入る）
    private static let maxProbes: UInt32 = 12

    /// - Parameters:
    ///   - endLBA: トラックの終わり（この LBA は含まない。次の曲のギャップがあればその手前）
    ///   - read: 指定したセクタの位置情報を読む。読めなければ nil
    static func find(trackNumber: Int, startLBA: UInt32, endLBA: UInt32, read: (UInt32) throws -> QPosition?) throws -> IndexScan {
        guard endLBA > startLBA else { return .single }
        // 一度読んだ位置は、次の切り替わりを探すときに使い回す
        var known: [UInt32: QPosition] = [:]
        func position(_ lba: UInt32) throws -> QPosition? {
            if let position = known[lba] { return position }
            let position = try read(lba)
            known[lba] = position
            return position
        }
        /// `lbas` を順に読み、同じ位置情報が2つ続いたところの1つ目を返す（1セクタだけの読み誤りや、
        /// ドライブの位置ずれで末尾に混ざる次のトラックのセクタを避ける）
        func agreed(_ lbas: some Sequence<UInt32>) throws -> (lba: UInt32, position: QPosition)? {
            var first: (lba: UInt32, position: QPosition)?
            for lba in lbas {
                guard let position = try position(lba) else { continue }
                if let first, first.position == position { return first }
                first = (lba, position)
            }
            return nil
        }

        let lowest = endLBA - min(endLBA - startLBA, maxProbes)
        guard let last = try agreed((lowest..<endLBA).reversed()) else { return .unreadable }

        var starts: [(number: Int, lba: UInt32)] = [(1, startLBA)]
        var current = QPosition(track: trackNumber, index: 1)
        var low = startLBA
        while last.position > current {
            // すでに読んだ中で、今のインデックスより後ろだとわかっているいちばん手前から探す
            var high = known.filter { $0.key > low && $0.value > current }.keys.min() ?? last.lba
            var ceiling = high // ここから high の手前までは、位置情報を読めないセクタだけ
            while ceiling > low + 1 {
                let middle = low + (ceiling - low) / 2
                var probe = middle
                var found: QPosition?
                while probe < ceiling, probe - middle < maxProbes {
                    found = try position(probe)
                    if found != nil { break }
                    probe += 1
                }
                if let found {
                    if found > current {
                        high = probe
                        ceiling = middle
                    } else {
                        low = probe
                    }
                } else if probe == ceiling {
                    ceiling = middle
                } else {
                    return .unreadable
                }
            }

            // 切り替わりの前後2つずつが食い違えば、途中で読み誤っている
            guard let after = try agreed(high..<min(high + maxProbes, endLBA)), after.lba == high else { return .unreadable }
            if high > startLBA + 1 {
                let before = high - min(high - startLBA, maxProbes)
                guard let previous = try agreed((before..<high).reversed()), previous.position <= current else { return .unreadable }
            }
            // ギャップを読めなかったときは、範囲の末尾に次のトラックのギャップが入っている
            guard after.position.track == trackNumber else { break }
            starts.append((after.position.index, high))
            current = after.position
            low = high
        }
        guard starts.count > 1 else { return .single }

        return .divided(starts.enumerated().map { i, start in
            let end = i + 1 < starts.count ? starts[i + 1].lba : endLBA
            return TrackIndex(number: start.number, startLBA: start.lba, sectorCount: end - start.lba)
        })
    }
}

// MARK: - エンジン本体

/// エンジンから ViewModel へ通知するイベント。起きたことの値だけを持ち、文章は持たない。
/// エンジンは @Published を直接触らず、ViewModel がこれを受けて画面状態とログに反映する。
enum RipEvent: Equatable {
    /// 準備を始め、ディスクを回し始めた
    case spinUpStarted
    /// ディスクを回し始める命令が成功した。回転が安定するまで `waitSeconds` 秒待つ
    case spinUpSucceeded(waitSeconds: Double)
    /// 回し始める命令が失敗した（読み出しで自動的に回ることがあるので、同じだけ待って続ける）
    case spinUpFailed(DriveCommandFailure?, waitSeconds: Double)
    /// 読み込み速度を設定できなかった（今の速度のまま続ける）
    case readSpeedNotSet(DriveCommandFailure?, speed: UInt16)
    /// ドライブの C2 対応状況を調べ、読み方を決めた
    case readMethodDecided(RipReadMethod)
    /// トラックの処理を開始した（index は 0 始まり）
    case trackStarted(index: Int, plan: RipTrackPlan)
    /// トラック内の進捗（0.0〜1.0）
    case trackProgress(index: Int, fraction: Double)
    /// トラックの読み出し中に起きたこと（trackNumber は 1 始まり）
    case trackRead(trackNumber: Int, event: TrackReadEvent)
    /// 読み出したデータのエンコードを始めた
    case encodingStarted(pcmByteCount: Int)
    /// エンコードが終わった
    case encodingFinished(seconds: Double)
    /// トラックの処理が終わった
    case trackFinished(index: Int, trackNumber: Int, result: RipTrackResult)
}

/// 1トラックの処理結果
enum RipTrackResult: Sendable, Equatable {
    case saved(fileNames: [String], stats: TrackReadStats, method: RipReadMethod)
    /// 読み込みに失敗し、ファイルを作らなかった
    case failed
}

/// ドライブの C2 対応状況から決めた、実際の読み方
struct RipReadMethod: Sendable, Equatable {
    /// `RipPlanner.effectiveReadMode` 適用済みの実行モード
    let mode: ReadMode
    let isC2Supported: Bool
}

/// 1回のリッピングで読むトラックと、読み方・出力先の指定
struct RipJob: Sendable {
    let tracks: [RipTrackPlan]
    let leadOutLBA: UInt32
    /// 画面で選ばれた読み出しモード（実際のモードは、ドライブの C2 対応状況を調べてから決める）
    let requestedReadMode: ReadMode
    /// 読み込み速度（倍速数。0xFFFF は最大）
    let readSpeed: UInt16
    let encoder: any AudioTrackEncoder
    let destinationURL: URL
    var fileNaming = TrackFileNaming()
}

/// トラックを順に読み出して検証し、ファイルへ書き出すエンジン。
///
/// - 画面状態（@Published）には触らず、進捗と起きたことは `emit` で通知する。
/// - メインスレッドでは動かない（多数決比較などの重い処理もメインから外れる）。
/// - リッピング中にブリッジを触るのはこのエンジン（`reader`）だけ。
struct CDReaderEngine: Sendable {
    let reader: any SectorReading
    var chunkSize: UInt32 = 50

    /// リッピングを準備から最後まで実行し、読み込みに失敗したトラック番号の一覧を返す。
    /// 排他アクセスを取ってから呼ぶこと。キャンセルや失敗で抜けるときも、取り出しのロックは必ず外す。
    /// - Parameter spinUpWaitSeconds: 回し始めてから回転が安定するまで待つ秒数（テストで短くするための引数）
    static func rip(
        _ job: RipJob,
        bridge: CDReaderBridge,
        spinUpWaitSeconds: Double = 3.0,
        emit: @escaping @Sendable (RipEvent) -> Void
    ) async throws -> [Int] {
        try Task.checkCancellation()
        // 読んでいる間に、ドライブ本体のボタンでディスクが出ないようにする
        defer { _ = bridge.setMediumRemovalPrevented(false, failure: nil) }
        let method = try await prepareToRip(job, bridge: bridge, spinUpWaitSeconds: spinUpWaitSeconds, emit: emit)
        return try await CDReaderEngine(reader: BridgeSectorReader(bridge: bridge)).ripTracks(job, method: method, emit: emit)
    }

    /// 取り出しをロックしてディスクを回し、読み込み速度を設定して、ドライブの C2 対応状況から読み方を決める
    private static func prepareToRip(
        _ job: RipJob,
        bridge: CDReaderBridge,
        spinUpWaitSeconds: Double,
        emit: (RipEvent) -> Void
    ) async throws -> RipReadMethod {
        emit(.spinUpStarted)
        _ = bridge.setMediumRemovalPrevented(true, failure: nil)
        var spinUpFailure: DriveCommandFailure?
        let isSpinning = bridge.setMotorRunning(true, failure: &spinUpFailure)
        emit(isSpinning ? .spinUpSucceeded(waitSeconds: spinUpWaitSeconds) : .spinUpFailed(spinUpFailure, waitSeconds: spinUpWaitSeconds))
        try await Task.sleep(nanoseconds: UInt64(spinUpWaitSeconds * 1_000_000_000))
        try Task.checkCancellation()

        var speedFailure: DriveCommandFailure?
        if !bridge.setReadSpeedExclusive(job.readSpeed, failure: &speedFailure) {
            emit(.readSpeedNotSet(speedFailure, speed: job.readSpeed))
        }

        let isC2Supported = bridge.checkC2Support()
        let mode = RipPlanner.effectiveReadMode(requested: job.requestedReadMode, isC2Supported: isC2Supported)
        let method = RipReadMethod(mode: mode, isC2Supported: isC2Supported)
        emit(.readMethodDecided(method))
        return method
    }

    /// 決まった読み方で全トラックを読み出して保存し、読み込みに失敗したトラック番号の一覧を返す。
    /// ファイルは一時フォルダに書き出し、トラックの分がすべて完成してから保存先へ移す（同名のファイルがあれば置き換える）。
    /// 読み込みの失敗・キャンセル・エンコード失敗のときは、保存先の同名のファイルに触らない。
    func ripTracks(_ job: RipJob, method: RipReadMethod, emit: @escaping @Sendable (RipEvent) -> Void) async throws -> [Int] {
        let strategy = TrackReadStrategies.make(mode: method.mode, isC2Supported: method.isC2Supported)
        let encoder = job.encoder
        var failedTracks: [Int] = []

        for (index, plan) in job.tracks.enumerated() {
            try Task.checkCancellation()
            let trackNum = plan.trackNumber
            emit(.trackStarted(index: index, plan: plan))

            let context = TrackReadContext(
                plan: plan,
                leadOutLBA: job.leadOutLBA,
                reader: reader,
                chunkSize: chunkSize,
                report: { emit(.trackRead(trackNumber: trackNum, event: $0)) },
                progress: { emit(.trackProgress(index: index, fraction: $0)) }
            )

            switch try await strategy.readTrack(context) {
            case .failed:
                failedTracks.append(trackNum)
                emit(.trackProgress(index: index, fraction: 1.0))
                emit(.trackFinished(index: index, trackNumber: trackNum, result: .failed))

            case .succeeded(let pcm, let stats):
                emit(.encodingStarted(pcmByteCount: pcm.count))
                let encodeStartTime = Date()
                let files = plan.outputFiles(naming: job.fileNaming, fileExtension: encoder.fileExtension)
                // 保存先と同じボリュームに作られるので、完成したファイルの移動はすぐ終わる
                let workURL = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: job.destinationURL, create: true)
                defer { try? FileManager.default.removeItem(at: workURL) }

                for file in files {
                    try Task.checkCancellation()
                    let bytes = file.sectors.lowerBound * RipPlanner.bytesPerSector..<file.sectors.upperBound * RipPlanner.bytesPerSector
                    try await encoder.encode(pcmData: files.count == 1 ? pcm : pcm.subdata(in: bytes), to: workURL.appendingPathComponent(file.name))
                }
                try Task.checkCancellation()
                for file in files {
                    try Self.moveReplacing(workURL.appendingPathComponent(file.name), to: job.destinationURL.appendingPathComponent(file.name))
                }
                emit(.encodingFinished(seconds: Date().timeIntervalSince(encodeStartTime)))
                emit(.trackFinished(index: index, trackNumber: trackNum, result: .saved(fileNames: files.map(\.name), stats: stats, method: method)))
            }
        }
        return failedTracks
    }

    /// 完成したファイルを保存先へ移す。同名のファイルがあれば置き換える（作成日やタグは引き継がない）
    private static func moveReplacing(_ source: URL, to destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: source, options: .usingNewMetadataOnly)
        } else {
            try FileManager.default.moveItem(at: source, to: destination)
        }
    }
}
