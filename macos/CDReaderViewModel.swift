//
//  CDReaderViewModel.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import Foundation
import CDReaderBridge

// プリエンファシス検出状態
enum PreEmphasisStatus: Equatable {
    case unchecked
    case present
    case absent
    case unavailable
    
    var displayText: String {
        switch self {
        case .unchecked: return localized("未チェック")
        case .present: return localized("あり")
        case .absent: return localized("なし")
        case .unavailable: return localized("取得不可")
        }
    }
}

// 読み込み処理中・ギャップ解析中のトラックごとの状態（画面はこれをそのまま表示する）
enum TrackProcessStatus: Equatable {
    /// 読み込み処理をしていない
    case idle
    /// ギャップ解析中
    case analyzing
    /// 読み込み処理の順番待ち
    case waiting
    /// 読み込み中（トラック内の進捗 0.0〜1.0）
    case reading(progress: Double)
    /// ファイルを書き出せた（majoritySectorCount は、そのうち多数決で決めたセクタ数）
    case done(majoritySectorCount: Int)
    /// 読み込みに失敗し、ファイルを作らなかった
    case failed
    
    init(result: RipTrackResult) {
        switch result {
        case .saved(_, let stats, _): self = .done(majoritySectorCount: stats.majoritySectorCount)
        case .failed: self = .failed
        }
    }
    
    /// 処理が終わり、結果の ✓ / ✗ を表示する状態か
    var isFinished: Bool {
        switch self {
        case .done, .failed: return true
        case .idle, .analyzing, .waiting, .reading: return false
        }
    }
}

// 最後まで終わったリッピングの結果（画面右下の完了表示に使う。中止・エラーで終わったときは作らない）
enum RipCompletion: Equatable {
    /// すべてのトラックを保存できた
    case allSaved
    /// 読み込みに失敗し、保存できなかったトラックがある
    case someFailed
    
    init(failedTracks: [Int]) {
        self = failedTracks.isEmpty ? .allSaved : .someFailed
    }
}

// トラック情報を表すSwiftモデル
struct TrackInfo: Identifiable, Equatable {
    let id = UUID()
    let trackNumber: Int
    let startLBA: UInt32
    let durationSeconds: Int // 全体時間（INDEX 01から次のINDEX 01開始LBAまでの全セクタ長）
    let pregapSectors: UInt32 // 検出されたこのトラック自身のプレギャップセクタ数 (INDEX 00)
    let trailingPregapSectors: UInt32 // 次のトラックのプレギャップセクタ数（このトラック末尾に含まれるギャップ）
    let isPregapUnreadable: Bool // ギャップ解析でこのトラックのギャップの一部または全部を読み取れなかった（pregapSectors は 1 曲目が 2 秒、それ以外は 0）
    let tocPreEmphasis: PreEmphasisStatus // TOCのプリエンファシスフラグ
    let firstSectorPreEmphasis: PreEmphasisStatus // 先頭セクタ(Qサブチャネル)のプリエンファシスフラグ
    var indexes: [TrackIndex] = [] // ギャップ解析で見つけた、トラックの中のインデックス（INDEX 01 だけのトラックでは空）
    
    // INDEX 00 (プレギャップ) の時間表示 (MM:SS 形式、未スキャン時は "--:--")
    var index00String: String {
        if pregapSectors == 0 {
            return "--:--"
        }
        let sec = Int(pregapSectors) / 75
        let minutes = sec / 60
        let seconds = sec % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
    
    // INDEX 01 (曲本編) の時間表示 (MM:SS)
    var index01String: String {
        let trailingSec = Int(trailingPregapSectors) / 75
        let netSeconds = max(0, durationSeconds - trailingSec)
        let minutes = netSeconds / 60
        let seconds = netSeconds % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

extension TrackIndex {
    // インデックスの長さの時間表示 (MM:SS)
    var durationString: String {
        let sec = Int(sectorCount) / 75
        return String(format: "%02d:%02d", sec / 60, sec % 60)
    }
    
    // トラックの INDEX 01 を 00:00 とした、インデックスの開始位置の時間表示 (MM:SS)
    func startString(from trackStartLBA: UInt32) -> String {
        let sec = (Int(startLBA) - Int(trackStartLBA)) / 75
        return String(format: "%02d:%02d", sec / 60, sec % 60)
    }
}

// 接続されている光学ドライブ情報（ディスク未挿入も含む）
struct OpticalDrive: Identifiable, Equatable, Hashable {
    let id: UInt64 // IOKit registryEntryID
    let vendor: String // メーカー名（取得できなければ空）
    let product: String // 製品名（取得できなければ空）
    let bsdName: String? // ディスク挿入中のみ BSD 名（例: "disk4"）
    
    /// 画面とログに出すドライブ名
    var displayName: String {
        let names = [vendor, product].filter { !$0.isEmpty }
        return names.isEmpty ? localized("光学ドライブ") : names.joined(separator: " ")
    }
    
    var hasDisc: Bool { bsdName != nil }
}

// ドライブの動作状態やエラーを定義
enum CDReaderError: LocalizedError {
    case noDriveFound
    case noDiscInSelectedDrive(driveName: String)
    case cannotOpenDrive
    case tocReadFailed
    case discChanged
    case ejectFailed
    case modeSelectUnsupported(modeName: String, details: String)
    
    var errorDescription: String? {
        switch self {
        case .noDriveFound:
            return localized("光学ドライブが見つかりませんでした。")
        case .noDiscInSelectedDrive(let driveName):
            return localized("選択中のドライブ（\(driveName)）にディスクが挿入されていません。")
        case .cannotOpenDrive:
            return localized("ドライブを開けませんでした（権限が不足しているか、他のアプリが使用中です）。")
        case .tocReadFailed:
            return localized("CDの目次情報（TOC）を読み取れませんでした。ディスクが入っているか確認してください。")
        case .discChanged:
            return localized("ディスクが入れ替わっていたため、読み込み直しました。トラックリストを確認して、もう一度実行してください。")
        case .ejectFailed:
            return localized("イジェクトに失敗しました。")
        case .modeSelectUnsupported(let modeName, _):
            return localized("お使いのドライブは \(modeName) での読み込みに非対応です")
        }
    }
    
    /// ダイアログの見出し。ディスクが入っていないだけのときは「エラー」と呼ばない
    var alertTitle: String {
        switch self {
        case .noDiscInSelectedDrive:
            return localized("ディスクがありません")
        default:
            return localized("エラー")
        }
    }
}

enum PregapMode: String, CaseIterable, Identifiable, Sendable {
    case removeAccurate = "除去する"
    case keep = "除去しない"
    
    var id: String { self.rawValue }
    
    /// 画面に出す名前
    var displayName: String {
        switch self {
        case .removeAccurate: return localized("除去する")
        case .keep: return localized("除去しない")
        }
    }
}

/// rawValue は実行ログに出す短い名前。画面に出す文言は `displayName`
enum ReadMode: String, CaseIterable, Identifiable, Sendable {
    case quick    = "クイック"
    case standard = "標準"
    case accurate = "高精度"
    
    var id: String { self.rawValue }
    
    /// 画面に出す名前。C2 対応のドライブでは「エラー時の処理:」、非対応のドライブでは「データのチェック:」の選択肢になる
    func displayName(isC2Supported: Bool) -> String {
        switch self {
        case .quick: return localized("行わない")
        case .standard:
            return isC2Supported ? localized("リトライし、エラーが解消しなければ多く出たデータを使う") : localized("行う")
        case .accurate: return localized("より多くリトライし、エラーなしで読めたデータのみ使う")
        }
    }
}

@MainActor
class CDReaderViewModel: ObservableObject {
    @Published var opticalDrives: [OpticalDrive] = []
    @Published var selectedDriveID: UInt64? = nil
    @Published var selectedDriveProductName: String? = nil
    @Published var isDriveC2Supported: Bool = false
    @Published var tracks: [TrackInfo] = [] {
        didSet {
            // ディスクがなくなったら、前のリッピングの結果（✓ / ✗）も消す
            if tracks.isEmpty {
                trackStatuses = [:]
                ripCompletion = nil
            }
        }
    }
    @Published var isDiskInserted: Bool = false
    @Published var isAutoScanning: Bool = false
    
    // MARK: - 画面の操作可否（View はこの値を見るだけにする）
    
    /// ドライブを使う処理（リッピング・ギャップ解析・スキャン）のどれかが動いている
    private var isBusy: Bool {
        isRipping || isScanningPregap || isAutoScanning
    }
    
    /// プレギャップ・読み出しモード・速度・圧縮出力の設定を変更できるか
    var canChangeSettings: Bool { !isBusy }
    
    /// 圧縮形式を選べるか（「可逆圧縮で出力」がオンのときだけ）
    var canChangeLosslessFormat: Bool { canChangeSettings && enableLosslessCompression }
    
    /// 使うドライブを切り替えられるか
    var canSelectDrive: Bool { !isBusy }
    
    /// ギャップ解析を開始できるか
    var canStartPregapScan: Bool { !isBusy && isDiskInserted }
    
    /// リッピングを開始できるか
    var canStartReading: Bool { !isBusy && isDiskInserted }
    
    /// 再スキャンできるか
    var canRescan: Bool { !isBusy }
    
    /// イジェクトできるか
    var canEject: Bool { !isBusy }
    
    /// ドライブ選択欄に表示するドライブの ID（未選択なら先頭のドライブ）
    var effectiveDriveID: UInt64 {
        selectedDriveID ?? opticalDrives.first?.id ?? 0
    }
    
    var selectedOpticalDrive: OpticalDrive? {
        guard let id = selectedDriveID else { return nil }
        return opticalDrives.first { $0.id == id }
    }
    
    var selectedDrive: String? {
        selectedOpticalDrive?.bsdName ?? (selectedDriveID == heldExclusiveDriveID ? heldExclusiveBSDName : nil)
    }
    
    var availableDrives: [String] {
        opticalDrives.compactMap { $0.bsdName }
    }
    
    var connectedOpticalDriveName: String? {
        selectedOpticalDrive?.displayName ?? opticalDrives.first?.displayName
    }
    
    // Picker 用の表示ラベル（同名ドライブが複数ある場合は番号を付与）
    func driveDisplayLabel(for drive: OpticalDrive) -> String {
        let sameNameDrives = opticalDrives.filter { $0.displayName == drive.displayName }
        if sameNameDrives.count > 1, let idx = sameNameDrives.firstIndex(where: { $0.id == drive.id }) {
            return "\(drive.displayName) #\(idx + 1)"
        }
        return drive.displayName
    }
    
    private func resetSelectedDriveCapabilities() {
        guard let opticalDrive = selectedOpticalDrive else {
            self.selectedDriveProductName = nil
            self.isDriveC2Supported = false
            syncReadModeWithDriveCapability()
            return
        }
        self.selectedDriveProductName = opticalDrive.displayName
        if !opticalDrive.hasDisc {
            self.isDriveC2Supported = false
            syncReadModeWithDriveCapability()
        }
    }
    
    // ユーザー操作によるドライブ切り替え（ディスク未挿入のドライブも選択可能）
    func selectDrive(_ driveID: UInt64) {
        guard canSelectDrive else { return }
        if selectedDriveID == driveID { return }
        guard let target = opticalDrives.first(where: { $0.id == driveID }) else { return }
        
        mediaInsertTask?.cancel()
        mediaInsertTask = nil
        cancelIdleSpinDown()
        releaseHeldExclusiveSession()
        
        self.tracks = []
        self.currentRippingTrack = 0
        self.isDiskInserted = false
        self.isPregapScanned = false
        self.pregapMode = .keep
        
        self.selectedDriveID = driveID
        self.selectedDriveProductName = target.displayName
        self.isDriveC2Supported = false
        syncReadModeWithDriveCapability()
        
        if target.hasDisc {
            addLog("ドライブを切り替えました: \(target.displayName) [\(target.bsdName!)]")
            Task { [weak self] in
                try? await self?.scanCD()
            }
        } else {
            addLog("ドライブを切り替えました: \(target.displayName) (ディスク未挿入)")
        }
    }
    
    // 読み込みモード
    @Published var readMode: ReadMode = .standard
    
    // ドライブの C2 対応状況に応じた利用可能な読み出しモード一覧
    var availableReadModes: [ReadMode] {
        isDriveC2Supported ? [.standard, .accurate] : [.quick, .standard]
    }
    
    private func syncReadModeWithDriveCapability() {
        if !availableReadModes.contains(readMode) {
            readMode = .standard
        }
    }
    
    // プレギャップ設定用
    @Published var pregapMode: PregapMode = .keep
    
    // ギャップ解析の状況に応じた選択可能なプレギャップ設定一覧
    var availablePregapModes: [PregapMode] {
        isPregapScanned ? [.removeAccurate, .keep] : [.keep]
    }
    
    /// ギャップを読み取れなかったトラックがあるか
    var hasUnreadablePregap: Bool {
        tracks.contains { $0.isPregapUnreadable }
    }
    
    /// ギャップ解析でインデックスが見つかったトラックがあるか（インデックスの設定は、あるときだけ画面に出す）
    var hasIndexes: Bool {
        tracks.contains { !$0.indexes.isEmpty }
    }
    
    /// トラックリストに、見つかったインデックスの行を並べるか
    @Published var showsIndexes: Bool = true
    /// リッピングで、インデックスのあるトラックをインデックスごとのファイルに分けて保存するか
    @Published var splitsByIndex: Bool = false
    
    // 可逆圧縮出力オプション用
    @Published var enableLosslessCompression: Bool = false
    @Published var losslessFormat: LosslessFormat = .alac
    
    private var selectedEncoder: any AudioTrackEncoder {
        enableLosslessCompression ? losslessFormat.makeEncoder() : WAVEncoder()
    }
    
    /// 保存するファイルの名前の付け方（保存先の選択画面で変える）
    @Published var fileNaming = TrackFileNaming()
    
    /// いまの設定で保存したときの、トラック 1 のファイル名
    var exampleFileName: String {
        "\(fileNaming.baseName(trackNumber: 1)).\(selectedEncoder.fileExtension)"
    }
    
    /// いまの設定で保存するファイルのうち、保存先にすでに同じ名前があるもの（トラック順）
    func existingFileNames(in destinationURL: URL) -> [String] {
        let fileExtension = selectedEncoder.fileExtension
        return makeTrackPlans()
            .flatMap { $0.outputFiles(naming: fileNaming, fileExtension: fileExtension).map(\.name) }
            .filter { FileManager.default.fileExists(atPath: destinationURL.appendingPathComponent($0).path) }
    }
    
    /// いまのトラックリストと設定から、トラックごとの読み出し範囲と分け方を決める
    private func makeTrackPlans() -> [RipTrackPlan] {
        guard !tracks.isEmpty else { return [] }
        var plans = RipPlanner.makeTrackPlans(
            lbas: tracks.map(\.startLBA) + [lastLeadOutLBA],
            pregapSectors: tracks.map(\.pregapSectors),
            pregapMode: pregapMode
        )
        if splitsByIndex {
            for i in plans.indices { plans[i].splitIndexes = tracks[i].indexes }
        }
        return plans
    }
    
    // 読み込み速度設定用
    @Published var readSpeed: Int = 0xFFFF
    @Published var supportedSpeeds: [Int] = [4, 8, 16, 24, 32, 40, 0xFFFF]
    
    /// 読み込み速度の表示名（画面とログで共通）
    func speedLabel(for speed: Int) -> String {
        speed == 0xFFFF ? localized("最大") : "\(speed) x"
    }
    
    // リッピング状態管理用
    @Published var isRipping: Bool = false
    @Published var rippingProgress: Double = 0.0
    @Published var currentTrackProgress: Double = 0.0
    @Published var currentRippingTrack: Int = 0
    /// トラック番号ごとの読み込み処理の状態（終わったあとは結果の ✓ / ✗ だけが、次のリッピングかスキャンまで残る）
    @Published private(set) var trackStatuses: [Int: TrackProcessStatus] = [:]
    
    /// 右下に出すリッピングの完了表示（クリックで閉じるか、次のリッピング・ギャップ解析・スキャンを始めるか、ディスクがなくなるまで残る）
    @Published private(set) var ripCompletion: RipCompletion? = nil
    
    func dismissRipCompletion() {
        ripCompletion = nil
    }
    
    /// 画面に表示するトラックの状態
    func trackStatus(for trackNumber: Int) -> TrackProcessStatus {
        if trackNumber == analyzingTrackNumber { return .analyzing }
        return trackStatuses[trackNumber] ?? .idle
    }
    
    /// 事前チェックでは C2 対応だったのに、リッピング中に C2 情報を取得できなかった（次のリッピング開始時と CD のスキャン時に消す）
    @Published private(set) var isC2InfoUnavailable: Bool = false
    
    // キャンセルタスク・エラー管理用
    private var rippingTask: Task<Void, Never>? = nil
    @Published private(set) var lastErrorMessage: String? = nil
    /// エラーダイアログの見出し（閉じる途中で見出しが変わらないよう、閉じても消さない）
    private(set) var lastErrorTitle: String = ""
    
    /// エラーダイアログを表示するか（閉じるとメッセージも消え、次に同じエラーが起きてもまた表示される）
    var isErrorPresented: Bool {
        get { lastErrorMessage != nil }
        set { if !newValue { lastErrorMessage = nil } }
    }
    
    private func presentError(_ error: Error) {
        lastErrorTitle = (error as? CDReaderError)?.alertTitle ?? localized("エラー")
        lastErrorMessage = error.localizedDescription
    }
    
    // 実行ログ管理用
    @Published var logEntries: [String] = []
    
    func addLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let timeStr = formatter.string(from: Date())
        let logLine = "[\(timeStr)] \(message)"
        
        if Thread.isMainThread {
            self.logEntries.append(logLine)
            if self.logEntries.count > 1000 {
                self.logEntries.removeFirst()
            }
        } else {
            DispatchQueue.main.async {
                self.logEntries.append(logLine)
                if self.logEntries.count > 1000 {
                    self.logEntries.removeFirst()
                }
            }
        }
    }
    
    func clearLogs() {
        self.logEntries.removeAll()
    }
    
    // プレギャップスキャン状態管理
    @Published var isPregapScanned: Bool = false
    @Published var isScanningPregap: Bool = false
    /// いまギャップを解析しているトラックの番号（リッピング結果の ✓ / ✗ を消さないよう、trackStatuses とは分けて持つ）
    @Published private var analyzingTrackNumber: Int? = nil
    private var pregapScanTask: Task<Void, Never>? = nil
    private var mediaInsertTask: Task<Void, Never>? = nil
    private var idleSpinDownTask: Task<Void, Never>? = nil
    private var exclusiveMediaPollTask: Task<Void, Never>? = nil
    private var heldExclusiveDriveID: UInt64? = nil
    private var heldExclusiveBSDName: String? = nil
    /// 排他アクセスを取りに行った回数（後から始まった取得の記録を、先の取得の失敗で消さないために使う）
    private var exclusiveAccessRequestCount = 0
    private var isReleasingExclusiveForRescan: Bool = false
    private var lastLeadOutLBA: UInt32 = 0
    
    private var isHoldingExclusiveSession: Bool {
        heldExclusiveDriveID != nil
    }
    
    // スピン制御の待機秒数
    private let autoSpinDownDelaySeconds: Double = 6.0
    
    private let bridge = CDReaderBridge()
    
    private func cancelExclusiveMediaPolling() {
        exclusiveMediaPollTask?.cancel()
        exclusiveMediaPollTask = nil
    }
    
    private func startExclusiveMediaPolling(bsdName: String, driveID: UInt64) {
        cancelExclusiveMediaPolling()
        let bridgeInstance = self.bridge
        exclusiveMediaPollTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 1_000_000_000) // 1秒間隔
                } catch {
                    return
                }
                guard let self = self, !Task.isCancelled else { return }
                if self.isRipping || self.isScanningPregap || self.isAutoScanning { continue }
                guard self.heldExclusiveDriveID == driveID && bridgeInstance.isInExclusiveSession() else { return }
                
                let status: Int32 = await Task.detached(priority: .utility) {
                    bridgeInstance.pollExclusiveMediaStatus()
                }.value
                
                if Task.isCancelled { return }
                guard !self.isRipping && !self.isScanningPregap && !self.isAutoScanning else { return }
                guard self.heldExclusiveDriveID == driveID else { return }
                
                if status == 1 {
                    // 物理的に取り出された／トレイが開いた
                    self.addLog("物理操作によるディスクの取り出しを検出しました。")
                    self.releaseHeldExclusiveSession()
                    self.tracks = []
                    self.isDiskInserted = false
                    self.isPregapScanned = false
                    self.pregapMode = .keep
                    await self.refreshDrivesAsync()
                    return
                } else if status == 2 {
                    // ドライブから Eject Request (物理イジェクトボタン押下) が通知された
                    self.addLog("ドライブの物理イジェクトボタン押下を検出しました。イジェクトを実行します...")
                    try? await self.eject()
                    return
                } else if status < 0 {
                    // GET EVENT STATUS NOTIFICATION 非対応ドライブの場合はポーリングを終了
                    return
                }
            }
        }
    }
    
    private func cancelIdleSpinDown() {
        idleSpinDownTask?.cancel()
        idleSpinDownTask = nil
        cancelExclusiveMediaPolling()
    }
    
    private func releaseHeldExclusiveSession() {
        cancelExclusiveMediaPolling()
        if bridge.isInExclusiveSession() {
            bridge.endExclusiveSession()
        }
        heldExclusiveDriveID = nil
        heldExclusiveBSDName = nil
    }
    
    /// アプリ終了時に実行中タスクを停止し、メディア取り出しロック解除と排他アクセス解放を同期実行する
    func prepareForTermination() {
        rippingTask?.cancel()
        rippingTask = nil
        pregapScanTask?.cancel()
        pregapScanTask = nil
        mediaInsertTask?.cancel()
        mediaInsertTask = nil
        cancelIdleSpinDown()
        
        bridge.stopMediaMonitoring()
        releaseHeldExclusiveSession()
        bridge.closeDrive()
    }
    
    // 再スキャンのため、保持中の排他アクセスを一時解放して IOCDMedia の復帰を待つ（ドライブ一覧は更新しない）
    private func releaseExclusiveAndWaitForMedia(driveID: UInt64) async {
        if !isHoldingExclusiveSession && !bridge.isInExclusiveSession() { return }
        
        isReleasingExclusiveForRescan = true
        defer { isReleasingExclusiveForRescan = false }
        
        addLog("排他アクセスを一時解放し、ドライブの再認識を待機しています...")
        releaseHeldExclusiveSession()
        
        await CDReaderEngine.waitForDisc(inDrive: driveID)
    }
    
    /// 保持中の排他アクセスが使えなくなっていたら（Mac のスリープなどでドライブが接続し直された場合）、手放してドライブを認識し直す。
    /// 同じディスクが入っていれば、トラックリストとギャップ解析の結果はそのまま使う。排他アクセスは取り直さないので、呼び出し側で取ること。
    private func recoverFromDriveReconnection() async throws {
        guard let previousID = heldExclusiveDriveID, bridge.isInExclusiveSession() else { return }
        let bridgeInstance = self.bridge
        let isUsable = await Task.detached(priority: .userInitiated) { bridgeInstance.isExclusiveSessionUsable() }.value
        if isUsable { return }
        
        addLog("  └ [情報] ドライブが接続し直されたため、認識し直しています...")
        releaseHeldExclusiveSession()
        let reconnectedID = await CDReaderEngine.waitForReconnectedDisc(
            previousDriveID: previousID,
            otherDriveIDs: Set(opticalDrives.map(\.id)).subtracting([previousID])
        )
        try Task.checkCancellation()
        if let reconnectedID { self.selectedDriveID = reconnectedID }
        await refreshDrivesAsync()
        
        guard reconnectedID != nil, let drive = selectedDrive else {
            clearDisc()
            guard let opticalDrive = selectedOpticalDrive else { throw CDReaderError.noDriveFound }
            throw CDReaderError.noDiscInSelectedDrive(driveName: opticalDrive.displayName)
        }
        guard let scan = await CDReaderEngine.scanDisc(bridge: bridge, bsdName: drive) else {
            throw CDReaderError.cannotOpenDrive
        }
        try Task.checkCancellation()
        guard scan.lbas.count >= 2 else { throw CDReaderError.tocReadFailed }
        if scan.lbas != tracks.map(\.startLBA) + [lastLeadOutLBA] {
            clearDisc()
            try await scanCD()
            throw CDReaderError.discChanged
        }
        addLog("  └ [情報] ✓ 同じディスクを確認しました。処理を続けます。")
    }
    
    /// 画面のディスクの情報を消す
    private func clearDisc() {
        self.tracks = []
        self.isDiskInserted = false
        self.isPregapScanned = false
        self.pregapMode = .keep
    }
    
    /// 指定ドライブの排他アクセスを取り、取れたら保持中として記録する
    private func holdExclusiveAccess(bsdName: String, driveID: UInt64?) async -> ExclusiveAccessResult {
        exclusiveAccessRequestCount += 1
        let request = exclusiveAccessRequestCount
        // 取得中は macOS が IOCDMedia を一時切り離すため、先に保持中フラグを立てて誤検知を防ぐ
        self.heldExclusiveDriveID = driveID
        self.heldExclusiveBSDName = bsdName
        
        let result = await CDReaderEngine.acquireExclusiveAccess(bridge: bridge, bsdName: bsdName)
        if case .acquired = result { return result }
        
        if request == exclusiveAccessRequestCount {
            self.heldExclusiveDriveID = nil
            self.heldExclusiveBSDName = nil
        }
        return result
    }
    
    /// 指定ドライブの排他アクセスをまだ保持していなければ取得する
    @discardableResult
    private func acquireExclusiveSessionIfNeeded(bsdName: String, driveID: UInt64) async -> Bool {
        let bridgeInstance = self.bridge
        if heldExclusiveDriveID == driveID && bridgeInstance.isInExclusiveSession() {
            return true
        }
        
        // 別ドライブの排他セッションが残っている場合は解放する
        if isHoldingExclusiveSession || bridgeInstance.isInExclusiveSession() {
            releaseHeldExclusiveSession()
        }
        
        switch await holdExclusiveAccess(bsdName: bsdName, driveID: driveID) {
        case .acquired:
            break
        case .failed(let failure):
            addLog("  └ [注意] 排他アクセスの事前取得をスキップしました: \(DriveLogText.exclusiveAccessFailure(failure, bsdName: bsdName))")
            return false
        case .cancelled:
            return false
        }
        
        let unlock: (ok: Bool, failure: DriveCommandFailure?) = await Task.detached(priority: .userInitiated) {
            var unlockFailure: DriveCommandFailure? = nil
            let ok = bridgeInstance.setMediumRemovalPrevented(false, failure: &unlockFailure)
            return (ok, unlockFailure)
        }.value
        if !unlock.ok {
            let detail = DriveLogText.commandFailure(unlock.failure, command: .allowMediumRemoval)
            addLog("  └ [注意] メディア取り出しロックの解除に失敗しました: \(detail)")
        }
        return true
    }
    
    private func scheduleIdleSpinDown(for bsdName: String, driveID: UInt64) {
        cancelIdleSpinDown()
        if heldExclusiveDriveID == driveID && bridge.isInExclusiveSession() {
            startExclusiveMediaPolling(bsdName: bsdName, driveID: driveID)
        }
        let delaySeconds = self.autoSpinDownDelaySeconds
        let delayNs = UInt64(delaySeconds * 1_000_000_000)
        
        idleSpinDownTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: delayNs)
            } catch {
                return
            }
            guard let self = self, !Task.isCancelled else { return }
            guard !self.isRipping && !self.isScanningPregap && !self.isAutoScanning else { return }
            guard self.isDiskInserted && self.selectedDriveID == driveID && self.selectedDrive == bsdName else { return }
            
            await self.performSpinDown(bsdName: bsdName, driveID: driveID)
        }
    }
    
    private func performSpinDown(bsdName: String, driveID: UInt64) async {
        addLog("アイドル状態のため、ドライブをスピンダウンします...")
        let bridgeInstance = self.bridge
        
        if !(heldExclusiveDriveID == driveID && bridgeInstance.isInExclusiveSession()) {
            switch await holdExclusiveAccess(bsdName: bsdName, driveID: driveID) {
            case .acquired:
                break
            case .failed:
                addLog("  └ [注意] スピンダウン用の排他アクセス取得をスキップしました。")
                return
            case .cancelled:
                return
            }
            if Task.isCancelled { return }
        }
        
        addLog("  └ [情報] スピンダウンコマンドを送信しています（回転停止を待機中...）")
        let motorResult: (ok: Bool, failure: DriveCommandFailure?, unlockOK: Bool, unlockFailure: DriveCommandFailure?) = await Task.detached(priority: .utility) {
            var motorFailure: DriveCommandFailure? = nil
            let ok = bridgeInstance.setMotorRunning(false, failure: &motorFailure)
            var unlockFailure: DriveCommandFailure? = nil
            let unlockOK = bridgeInstance.setMediumRemovalPrevented(false, failure: &unlockFailure)
            return (ok, motorFailure, unlockOK, unlockFailure)
        }.value
        
        if Task.isCancelled { return }
        if motorResult.ok {
            addLog("  └ [情報] ✓ ドライブの回転が停止しました。（排他アクセスを保持して待機）")
        } else {
            let detail = DriveLogText.commandFailure(motorResult.failure, command: .stopMotor)
            addLog("  └ [注意] スピンダウンを実行できませんでした（ドライブ非対応の可能性があります）: \(detail)")
        }
        if motorResult.unlockOK {
            addLog("  └ [情報] ✓ メディア取り出しロックを解除しました (PREVENT ALLOW MEDIUM REMOVAL: Allow)")
        } else {
            let detail = DriveLogText.commandFailure(motorResult.unlockFailure, command: .allowMediumRemoval)
            addLog("  └ [注意] メディア取り出しロックの解除に失敗しました: \(detail)")
        }
        startExclusiveMediaPolling(bsdName: bsdName, driveID: driveID)
    }

    private func formatSectors(_ sectors: UInt32) -> String {
        let totalSec = sectors / 75
        let min = totalSec / 60
        let sec = totalSec % 60
        let frames = sectors % 75
        return String(format: "%02d:%02d.%02d (%uセクタ)", min, sec, frames, sectors)
    }
    
    init() {
        startMediaMonitoring()
        self.isAutoScanning = true
        Task { [weak self] in
            guard let self = self else { return }
            defer { self.isAutoScanning = false }
            // ドライブ一覧は scanCD() が更新するので、スキャンしないときだけここで更新する
            if await CDReaderEngine.drivesWithDisc().isEmpty {
                await self.refreshDrivesAsync()
            } else {
                try? await self.scanCD()
            }
        }
    }
    
    // IOKit によるメディア挿抜・ドライブ接続変化の自動監視を開始
    private func startMediaMonitoring() {
        bridge.startMediaMonitoring(
            insertHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleMediaInserted()
                }
            },
            ejectHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleMediaEjected()
                }
            },
            driveChangeHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleDriveListChanged()
                }
            }
        )
    }
    
    nonisolated private static func fetchOpticalDrivesSync() -> [OpticalDrive] {
        let infos = CDReaderBridge.findOpticalDrives() ?? []
        return infos.map { info in
            OpticalDrive(
                id: info.registryEntryID,
                vendor: info.vendor,
                product: info.product,
                bsdName: info.bsdName
            )
        }
    }
    
    private func fetchOpticalDrivesAsync() async -> [OpticalDrive] {
        await Task.detached(priority: .userInitiated) {
            Self.fetchOpticalDrivesSync()
        }.value
    }
    
    private func handleMediaInserted() {
        if isRipping || isScanningPregap || isHoldingExclusiveSession || isReleasingExclusiveForRescan { return }
        cancelIdleSpinDown()
        
        let previousDiscDriveIDs = Set(opticalDrives.filter(\.hasDisc).map(\.id))
        
        mediaInsertTask?.cancel()
        mediaInsertTask = Task { [weak self] in
            guard let self = self else { return }
            let wasShowingDisc = self.isDiskInserted
            if !wasShowingDisc {
                self.isAutoScanning = true
            }
            defer { self.isAutoScanning = false }
            
            self.addLog("ディスクの挿入を検出しました。読み込みを準備しています...")
            
            // IOCDMedia の出現直後は BSD ノード割り当てや TOC 準備が数百ミリ秒遅れることがあるためリトライする
            var scanAttempts = 0
            for _ in 0..<15 {
                if Task.isCancelled { return }
                
                let discDriveIDs = await CDReaderEngine.drivesWithDisc()
                if Task.isCancelled { return }
                
                let newlyInsertedID = discDriveIDs.first { !previousDiscDriveIDs.contains($0) }
                let selectedNowHasDisc = self.selectedDriveID.map(discDriveIDs.contains) ?? false
                
                if newlyInsertedID != nil || (!self.isDiskInserted && selectedNowHasDisc) {
                    // すでに別のドライブのディスクを表示中なら、現在の選択は奪わず一覧更新のみ行う
                    if self.isDiskInserted {
                        await self.refreshDrivesAsync()
                        if let inserted = self.opticalDrives.first(where: { $0.id == newlyInsertedID }), inserted.id != self.selectedDriveID {
                            self.addLog("別のドライブ（\(inserted.displayName)）にディスクが挿入されました。ヘッダーのドライブ選択から切り替えできます。")
                        }
                        return
                    }
                    
                    // 選択中ドライブにディスクが入っていなければ、新しく挿入されたドライブへ切り替える（一覧は scanCD() が更新する）
                    if !selectedNowHasDisc, let newlyInsertedID {
                        self.selectedDriveID = newlyInsertedID
                        self.resetSelectedDriveCapabilities()
                    }
                    
                    do {
                        try await self.scanCD()
                        return
                    } catch {
                        scanAttempts += 1
                        if scanAttempts >= 5 {
                            self.addLog("自動スキャンを完了できませんでした。必要に応じて「CDドライブをスキャン」を実行してください。")
                            return
                        }
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        continue
                    }
                }
                
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }
    
    private func handleMediaEjected() {
        if isRipping || isScanningPregap || isHoldingExclusiveSession || isReleasingExclusiveForRescan { return }
        mediaInsertTask?.cancel()
        mediaInsertTask = nil
        cancelIdleSpinDown()
        
        let hadDisc = self.isDiskInserted
        Task { [weak self] in
            guard let self = self else { return }
            await self.refreshDrivesAsync()
            
            // 選択中ドライブのディスクがまだ残っている場合は別ドライブのイジェクトなので維持する
            if self.selectedDrive != nil {
                return
            }
            
            self.tracks = []
            self.isDiskInserted = false
            self.isPregapScanned = false
            self.pregapMode = .keep
            
            if hadDisc {
                self.addLog("ディスクが取り出されました。")
            }
        }
    }
    
    private func handleDriveListChanged() {
        if isRipping || isScanningPregap || isHoldingExclusiveSession || isReleasingExclusiveForRescan { return }
        cancelIdleSpinDown()
        let previousSelectedID = self.selectedDriveID
        Task { [weak self] in
            guard let self = self else { return }
            await self.refreshDrivesAsync()
            // 選択していたドライブ自体が切断された場合はディスク表示をクリアする
            if let prevID = previousSelectedID, prevID != self.selectedDriveID {
                self.tracks = []
                self.isDiskInserted = false
                self.isPregapScanned = false
                self.pregapMode = .keep
                if self.selectedDrive != nil {
                    try? await self.scanCD()
                }
            }
        }
    }
    
    private func applyRefreshedDrives(_ drives: [OpticalDrive]) {
        // 排他アクセス保持中のドライブは macOS 側で IOCDMedia が切り離されるため、BSD 名を補完してUI状態を維持する
        let adjustedDrives: [OpticalDrive] = drives.map { drive in
            if let heldID = heldExclusiveDriveID, let heldBSD = heldExclusiveBSDName,
               drive.id == heldID, drive.bsdName == nil {
                return OpticalDrive(id: drive.id, vendor: drive.vendor, product: drive.product, bsdName: heldBSD)
            }
            return drive
        }
        self.opticalDrives = adjustedDrives
        
        let previousSelectedID = self.selectedDriveID
        if let currentID = selectedDriveID, adjustedDrives.contains(where: { $0.id == currentID }) {
            // 選択中ドライブが接続されたままなら維持する
            self.selectedDriveID = currentID
        } else {
            // 未選択または切断された場合は、ディスク挿入中のドライブを優先し、なければ先頭を選択
            self.selectedDriveID = adjustedDrives.first(where: { $0.hasDisc })?.id ?? adjustedDrives.first?.id
        }
        
        if previousSelectedID != self.selectedDriveID || self.selectedDriveProductName == nil {
            resetSelectedDriveCapabilities()
        } else if let current = selectedOpticalDrive, !current.hasDisc {
            self.selectedDriveProductName = current.displayName
            self.isDriveC2Supported = false
            syncReadModeWithDriveCapability()
        }
        
        if !adjustedDrives.isEmpty {
            let summary = adjustedDrives.map { drive -> String in
                if let bsd = drive.bsdName {
                    return "\(drive.displayName) [\(bsd)]"
                } else {
                    return "\(drive.displayName) (ディスク未挿入)"
                }
            }.joined(separator: ", ")
            addLog("光学ドライブを検出 (\(adjustedDrives.count)台): \(summary)")
        } else {
            addLog("利用可能なCD/DVD/BDドライブが見つかりません。")
        }
    }
    
    func refreshDrivesAsync() async {
        let drives = await fetchOpticalDrivesAsync()
        applyRefreshedDrives(drives)
    }
    
    // CD情報のスキャン（ドライブからの読み取りは CDReaderEngine に任せ、結果を画面とログに反映する）
    func scanCD() async throws {
        cancelIdleSpinDown()
        self.ripCompletion = nil
        let wasAutoScanning = self.isAutoScanning
        if !wasAutoScanning {
            self.isAutoScanning = true
        }
        defer {
            if !wasAutoScanning {
                self.isAutoScanning = false
            }
        }
        
        // 排他アクセスを保持している場合は一時解放して IOCDMedia の復帰を待つ
        if isHoldingExclusiveSession || bridge.isInExclusiveSession(), let currentID = selectedDriveID {
            await releaseExclusiveAndWaitForMedia(driveID: currentID)
        }
        
        // 起動後にディスクを挿入した場合や、入れ替えでBSD名が変わった場合にも確実に検出する
        await refreshDrivesAsync()
        
        guard let opticalDrive = selectedOpticalDrive else {
            addLog("エラー: 選択されたドライブがありません。")
            throw CDReaderError.noDriveFound
        }
        
        guard let drive = opticalDrive.bsdName else {
            addLog("エラー: 選択中のドライブ（\(opticalDrive.displayName)）にディスクが挿入されていません。")
            throw CDReaderError.noDiscInSelectedDrive(driveName: opticalDrive.displayName)
        }
        
        let targetDriveID = opticalDrive.id
        addLog("CDスキャンを開始します... (ドライブ: \(opticalDrive.displayName) [\(drive)])")
        
        let scanResult = await CDReaderEngine.scanDisc(bridge: bridge, bsdName: drive)
        
        // スキャン中に別ドライブへ切り替えられた場合は古い結果を破棄する
        if self.selectedDriveID != targetDriveID {
            return
        }
        
        guard let scan = scanResult else {
            addLog("エラー: ドライブを開けませんでした。")
            throw CDReaderError.cannotOpenDrive
        }
        
        let details = scan.driveDetails
        let productName = (details?.failureKind == DriveDetailsFailureKind.none) ? "\(details?.vendor ?? "") \(details?.product ?? "")" : nil
        self.selectedDriveProductName = productName ?? opticalDrive.displayName
        self.isDriveC2Supported = details?.isC2Supported ?? false
        syncReadModeWithDriveCapability()
        
        guard scan.lbas.count >= 2 else {
            if let details {
                addLog("接続デバイス詳細: \(DriveLogText.driveDetails(details))")
            }
            addLog("エラー: TOC情報の読み込みに失敗しました。")
            throw CDReaderError.tocReadFailed
        }
        
        // ドライブ情報 & Capability サマリーを箇条書きで出力
        let deviceName = productName ?? drive
        let revision = details?.revision ?? ""
        let revPart = revision.isEmpty ? "" : " (Rev. \(revision))"
        let standards = DriveLogText.standards(details)
        let transfer = DriveLogText.transferCapabilities(details)
        let c2Str = DriveLogText.c2Support(details)
        let accurateStreamStr = (details?.isAccurateStreamSupported == true) ? "対応 (常に動作)" : "非対応"
        
        let tocFmt = DriveLogText.formatName(isBCD: scan.tocFormat?.isBCD ?? false)
        let tocReason = scan.tocFormat.map { " (\(DriveLogText.tocFormatReason($0)))" } ?? ""
        
        let qFmt = DriveLogText.formatName(isBCD: scan.qFormat?.isBCD ?? false)
        let qMode = DriveLogText.scanModeName(scan.qScanMode)
        let qReason = scan.qFormat.map { " (\(DriveLogText.qFormatReason($0)))" } ?? ""
        
        let modeNames = availableReadModes.map { $0.rawValue }.joined(separator: " / ")
        
        addLog("========================================")
        addLog("[ドライブ情報 & Capability]")
        addLog("  - デバイス: \(deviceName)\(revPart) [\(drive)]")
        addLog("  - 規格 / 転送: \(standards) | CDB 12 bytes | \(transfer)")
        addLog("  - C2 エラー検出: \(c2Str)")
        addLog("  - CD-DA Accurate Stream: \(accurateStreamStr)")
        addLog("  - TOC フォーマット: \(tocFmt)\(tocReason)")
        addLog("  - Q サブチャネル: \(qFmt) [方式: \(qMode)]\(qReason)")
        addLog("  - 利用可能な読み出しモード: \(modeNames)")
        addLog("========================================")
        
        if productName == nil, let details {
            addLog("[診断] デバイス詳細取得ログ: \(DriveLogText.driveDetails(details))")
        }
        
        let lbas = scan.lbas
        let tocPEFlags = scan.tocPreEmphasisFlags
        var tempTracks: [TrackInfo] = []
        
        // トラック時間の算出 (1秒 = 75セクタ)
        // 配列の最後はリードアウト（終了セクタ）のLBA
        for i in 0..<(lbas.count - 1) {
            let start = lbas[i]
            let end = lbas[i + 1]
            
            // 算術オーバーフロー（アンダーフロー）を完全に防止する安全ガード
            let sectorCount = (end >= start) ? (end - start) : 0
            let seconds = Int(sectorCount) / 75
            
            // スキャン前のデフォルト値として0秒(0セクタ)をセット
            let trackNum = i + 1
            let pregapSecs: UInt32 = 0
            let tocPE: PreEmphasisStatus = (i < tocPEFlags.count)
                ? (tocPEFlags[i] ? .present : .absent)
                : .unavailable
            
            tempTracks.append(TrackInfo(
                trackNumber: trackNum,
                startLBA: start,
                durationSeconds: seconds,
                pregapSectors: pregapSecs,
                trailingPregapSectors: 0,
                isPregapUnreadable: false,
                tocPreEmphasis: tocPE,
                firstSectorPreEmphasis: .unchecked
            ))
        }
        
        self.lastLeadOutLBA = lbas.last ?? 0
        self.tracks = tempTracks
        self.trackStatuses = [:]
        self.isDiskInserted = !tempTracks.isEmpty
        self.isC2InfoUnavailable = false
        self.isPregapScanned = false // 解析前の状態に戻す
        self.pregapMode = .keep
        addLog("CDスキャン成功: \(tempTracks.count)個のトラックを検出しました (Lead-Out LBA: \(self.lastLeadOutLBA), プレギャップスキャン未完了)。")
        addLog("[TOCトラック構成一覧]")
        for i in 0..<tempTracks.count {
            let start = lbas[i]
            let end = lbas[i + 1]
            let len = (end >= start) ? (end - start) : 0
            let tocPEStr = tempTracks[i].tocPreEmphasis.displayText
            addLog(String(format: "  Track %02d: LBA %6u 〜 %6u | 長さ: %@ | プリエンファシス(TOC): %@", i + 1, start, end, formatSectors(len), tocPEStr))
        }
        
        if self.isDiskInserted {
            _ = await acquireExclusiveSessionIfNeeded(bsdName: drive, driveID: targetDriveID)
            scheduleIdleSpinDown(for: drive, driveID: targetDriveID)
        }
    }
    
    // イジェクトの実行
    func eject() async throws {
        cancelIdleSpinDown()
        addLog("ディスクのイジェクトを要求しました。")
        
        guard let drive = selectedDrive else {
            addLog("エラー: 選択されたドライブがありません。")
            throw CDReaderError.noDriveFound
        }
        
        let failure = await CDReaderEngine.ejectDisc(bridge: bridge, bsdName: drive)
        releaseHeldExclusiveSession()
        if let failure {
            addLog("エラー: ディスクをイジェクトできませんでした: \(DriveLogText.ejectFailure(failure))")
            throw CDReaderError.ejectFailed
        }
        
        self.tracks = []
        self.currentRippingTrack = 0
        self.isDiskInserted = false
        self.isPregapScanned = false
        self.pregapMode = .keep
        await refreshDrivesAsync()
        addLog("ディスクをイジェクトしました。")
    }

    // MARK: - CDReaderEngine との連携
    //
    // リッピングでもギャップ解析でも、ViewModel は排他アクセスを取るだけで、
    // ドライブの準備から読み出し・後始末までを CDReaderEngine に任せる。
    // その間にブリッジを触るのはエンジンだけ（isRipping・isScanningPregap 中は他処理が手を出さない）。

    // 一括リッピング処理
    func ripTracks(to destinationURL: URL) async throws -> [Int] {
        cancelIdleSpinDown()
        self.isRipping = true
        self.ripCompletion = nil
        self.rippingProgress = 0.0
        self.currentTrackProgress = 0.0
        self.currentRippingTrack = 0
        self.isC2InfoUnavailable = false
        self.trackStatuses = Dictionary(uniqueKeysWithValues: tracks.map { ($0.trackNumber, TrackProcessStatus.waiting) })
        
        let startTime = Date()
        defer {
            self.isRipping = false
            self.currentTrackProgress = 0.0
            self.currentRippingTrack = 0
            // 結果の ✓ / ✗ は終わったあとも残し、順番待ちと読み込み中（中止・エラー時）だけ消す
            self.trackStatuses = self.trackStatuses.filter { $0.value.isFinished }
        }
        
        if tracks.isEmpty { return [] }
        try await recoverFromDriveReconnection()
        
        guard let drive = selectedDrive else {
            throw CDReaderError.noDriveFound
        }
        let targetDriveID = selectedDriveID
        
        if targetDriveID != nil && heldExclusiveDriveID == targetDriveID && bridge.isInExclusiveSession() {
            addLog("  └ [情報] 保持中の排他アクセスセッションを使用してリッピングを開始します。")
        } else {
            addLog("  └ [情報] ドライブの準備を開始します...")
            switch await holdExclusiveAccess(bsdName: drive, driveID: targetDriveID) {
            case .acquired:
                break
            case .failed(let failure):
                addLog("  └ [エラー] 排他アクセスセッションの開始に失敗しました。\n【詳細ログ】:\n\(DriveLogText.exclusiveAccessFailure(failure, bsdName: drive))")
                throw CDReaderError.cannotOpenDrive
            case .cancelled:
                if let driveID = targetDriveID, self.isDiskInserted {
                    self.scheduleIdleSpinDown(for: drive, driveID: driveID)
                }
                throw CancellationError()
            }
        }
        
        defer {
            // 排他セッションは保持したまま、数秒後に再スピンダウンする
            addLog("  └ [情報] リッピング処理を終了しました。（排他アクセスを保持して待機）")
            if let driveID = targetDriveID, self.isDiskInserted, self.selectedDrive == drive {
                self.scheduleIdleSpinDown(for: drive, driveID: driveID)
            }
        }
        
        let job = RipJob(
            tracks: makeTrackPlans(),
            leadOutLBA: lastLeadOutLBA,
            requestedReadMode: readMode,
            readSpeed: UInt16(readSpeed),
            encoder: selectedEncoder,
            destinationURL: destinationURL,
            fileNaming: fileNaming
        )
        let failedTracks = try await runEngine(apply: { self.applyRipEvent($0, job: job) }) { emit in
            try await CDReaderEngine.rip(job, bridge: bridge, emit: emit)
        }
        
        self.rippingProgress = 1.0
        self.currentTrackProgress = 1.0
        self.ripCompletion = RipCompletion(failedTracks: failedTracks)
        
        let elapsedTime = Date().timeIntervalSince(startTime)
        let minutes = Int(elapsedTime) / 60
        let seconds = Int(elapsedTime) % 60
        let timeString = minutes > 0 ? "\(minutes)分\(seconds)秒" : "\(seconds)秒"
        
        if failedTracks.isEmpty {
            addLog("CDリッピングが完了しました。 (総所要時間: \(timeString))")
        } else {
            let failedList = failedTracks.map { "Track \($0)" }.joined(separator: ", ")
            addLog("CDリッピングが完了しました。 (総所要時間: \(timeString))")
            addLog("⚠️ 以下のトラックは読み込みに失敗し、ファイルが作成されませんでした: \(failedList)")
        }
        return failedTracks
    }
    
    /// エンジンの処理（リッピングまたはギャップ解析）を実行し、通知されたイベントを順番どおりに画面状態へ反映する。
    /// エンジン本体はメインスレッド外で動き、@Published の更新はここ（メインアクター）だけで行う。
    private func runEngine<Event, Output>(
        apply: @escaping @MainActor (Event) -> Void,
        _ work: (@escaping @Sendable (Event) -> Void) async throws -> Output
    ) async throws -> Output {
        let (events, continuation) = AsyncStream<Event>.makeStream()
        let consumer = Task { @MainActor in
            for await event in events { apply(event) }
        }
        
        do {
            let output = try await work { continuation.yield($0) }
            continuation.finish()
            await consumer.value
            return output
        } catch {
            // 中断時もエンジンが送ったログを取りこぼさないよう、反映し終わるのを待ってから抜ける
            continuation.finish()
            await consumer.value
            throw error
        }
    }
    
    private func applyRipEvent(_ event: RipEvent, job: RipJob) {
        DriveLogText.rip(event, job: job).forEach(addLog)
        
        switch event {
        case .spinUpStarted, .spinUpSucceeded, .spinUpFailed, .readSpeedNotSet:
            break
        case .readMethodDecided(let method):
            self.isDriveC2Supported = method.isC2Supported
            syncReadModeWithDriveCapability()
        case .trackStarted(_, let plan):
            self.currentTrackProgress = 0.0
            self.currentRippingTrack = plan.trackNumber
            self.trackStatuses[plan.trackNumber] = .reading(progress: 0.0)
        case .trackProgress(let index, let fraction):
            self.currentTrackProgress = fraction
            self.rippingProgress = (Double(index) + fraction) / Double(job.tracks.count)
            if case .reading = self.trackStatuses[self.currentRippingTrack] {
                self.trackStatuses[self.currentRippingTrack] = .reading(progress: fraction)
            }
        case .trackRead(_, .c2Unavailable):
            self.isC2InfoUnavailable = true
        case .trackRead, .encodingStarted, .encodingFinished:
            break
        case .trackFinished(_, let trackNumber, let result):
            self.trackStatuses[trackNumber] = TrackProcessStatus(result: result)
        }
    }
    
    // MARK: - Scan / Eject Task Controllers
    
    /// ボタン操作による再スキャン。失敗したらエラーダイアログを出す
    func startScan() {
        self.lastErrorMessage = nil
        Task {
            do {
                try await scanCD()
            } catch {
                self.presentError(error)
            }
        }
    }
    
    /// ボタン操作によるイジェクト。失敗したらエラーダイアログを出す
    func startEject() {
        self.lastErrorMessage = nil
        Task {
            do {
                try await eject()
            } catch {
                self.presentError(error)
            }
        }
    }
    
    // MARK: - Ripping Task Controllers
    
    func startRipping(to destinationURL: URL) {
        self.lastErrorMessage = nil
        let formatStr = selectedEncoder.formatName
        addLog("リッピングを開始します (保存先: \(destinationURL.lastPathComponent), 出力: \(formatStr), 読み出し: \(readMode.rawValue), ギャップ: \(pregapMode.rawValue), 速度: \(speedLabel(for: readSpeed))\(hasIndexes && splitsByIndex ? ", インデックスに分割" : ""))")
        
        self.rippingTask = Task {
            do {
                let failedTracks = try await ripTracks(to: destinationURL)
                if failedTracks.isEmpty {
                    addLog("リッピング完了: すべてのトラックを正常に保存しました！")
                } else {
                    let failedStr = failedTracks.map { "Track \($0)" }.joined(separator: ", ")
                    addLog("リッピング完了: 一部のトラックの読み込みに失敗しました (未作成: \(failedStr))")
                }
            } catch is CancellationError {
                addLog("リッピングがユーザーによってキャンセルされました。")
                NSLog("[CDReader] Ripping task was cancelled by user.")
            } catch {
                addLog("リッピングエラー: \(error.localizedDescription)")
                self.presentError(error)
            }
            self.rippingTask = nil
        }
    }
    
    func cancelRipping() {
        addLog("キャンセル要求を送信しました...")
        rippingTask?.cancel()
        rippingTask = nil
    }
    
    // MARK: - Pregap Scan Task Controllers
    
    /// ギャップ解析の結果をすべて消し、全トラックを解析していない状態に戻す（解析の開始時・中止時・エラー時）
    private func resetPregapAnalysis() {
        self.isPregapScanned = false
        self.pregapMode = .keep
        self.tracks = self.tracks.map { track in
            TrackInfo(
                trackNumber: track.trackNumber,
                startLBA: track.startLBA,
                durationSeconds: track.durationSeconds,
                pregapSectors: 0,
                trailingPregapSectors: 0,
                isPregapUnreadable: false,
                tocPreEmphasis: track.tocPreEmphasis,
                firstSectorPreEmphasis: .unchecked
            )
        }
    }
    
    func startPregapScan() {
        cancelIdleSpinDown()
        self.isScanningPregap = true
        self.ripCompletion = nil
        self.lastErrorMessage = nil
        resetPregapAnalysis()
        
        self.pregapScanTask = Task {
            do {
                try await performPregapScan()
                
                self.isPregapScanned = true
                self.pregapMode = .removeAccurate
                self.addLog("プレギャップの精密解析が正常に完了しました。プレギャップ設定を「正確に除去」に自動設定しました。")
            } catch is CancellationError {
                self.resetPregapAnalysis()
                self.addLog("プレギャップ解析がユーザーによってキャンセルされました。")
            } catch {
                self.resetPregapAnalysis()
                self.addLog("プレギャップ解析エラー: \(error.localizedDescription)")
                self.presentError(error)
            }
            self.isScanningPregap = false
            self.analyzingTrackNumber = nil
            self.pregapScanTask = nil
            if self.isDiskInserted, let drive = self.selectedDrive, let driveID = self.selectedDriveID {
                self.scheduleIdleSpinDown(for: drive, driveID: driveID)
            }
        }
    }
    
    func cancelPregapScan() {
        addLog("プレギャップ解析のキャンセル要求を送信しました...")
        // 読み取り中のトラックが終わるまでは解析中のままにし、後始末は startPregapScan() のタスクに任せる
        pregapScanTask?.cancel()
    }
    
    /// 排他アクセスを取り、全トラックのギャップ解析をエンジンに任せる
    private func performPregapScan() async throws {
        if tracks.isEmpty { return }
        try await recoverFromDriveReconnection()
        guard let drive = selectedDrive, let driveID = selectedDriveID else {
            throw CDReaderError.noDriveFound
        }
        
        // 取れなくても、エンジンがデバイスファイルを開いて解析する
        await acquireExclusiveSessionIfNeeded(bsdName: drive, driveID: driveID)
        
        let startLBAs = tracks.map(\.startLBA)
        let leadOutLBA = lastLeadOutLBA
        try await runEngine(apply: { self.applyPregapScanEvent($0) }) { emit in
            try await CDReaderEngine.scanPregaps(startLBAs: startLBAs, leadOutLBA: leadOutLBA, bridge: bridge, bsdName: drive, emit: emit)
        }
        logPregapSummary()
    }
    
    private func applyPregapScanEvent(_ event: PregapScanEvent) {
        DriveLogText.pregapScan(event, trackCount: tracks.count).forEach(addLog)
        
        if case .trackStarted(let trackNumber, _) = event {
            self.analyzingTrackNumber = trackNumber
        }
        if case .indexesFinished(let result) = event, case .divided(let indexes) = result.scan {
            self.tracks[result.trackNumber - 1].indexes = indexes
        }
        guard case .trackFinished(let result) = event else { return }
        let i = result.trackNumber - 1
        var currentTracks = self.tracks
        let track = currentTracks[i]
        let firstSectorPE: PreEmphasisStatus = result.scan?.firstSectorPreEmphasis.map { $0.boolValue ? .present : .absent } ?? .unavailable
        currentTracks[i] = TrackInfo(
            trackNumber: track.trackNumber,
            startLBA: track.startLBA,
            durationSeconds: track.durationSeconds,
            pregapSectors: result.pregap.sectors,
            trailingPregapSectors: track.trailingPregapSectors,
            isPregapUnreadable: result.pregap.isUnreadable,
            tocPreEmphasis: track.tocPreEmphasis,
            firstSectorPreEmphasis: firstSectorPE,
            indexes: track.indexes
        )
        // 前のトラックの末尾に含まれるギャップ長(次トラックのpregapSectors)を反映
        if i > 0 {
            let prev = currentTracks[i - 1]
            currentTracks[i - 1] = TrackInfo(
                trackNumber: prev.trackNumber,
                startLBA: prev.startLBA,
                durationSeconds: prev.durationSeconds,
                pregapSectors: prev.pregapSectors,
                trailingPregapSectors: result.pregap.sectors,
                isPregapUnreadable: prev.isPregapUnreadable,
                tocPreEmphasis: prev.tocPreEmphasis,
                firstSectorPreEmphasis: prev.firstSectorPreEmphasis,
                indexes: prev.indexes
            )
        }
        self.tracks = currentTracks
    }
    
    /// 全トラックのトラック＆ギャップ構成サマリーをログに出す
    private func logPregapSummary() {
        addLog("========================================")
        addLog("[トラック＆ギャップ構成サマリー] (全\(self.tracks.count)トラック / Lead-Out LBA: \(self.lastLeadOutLBA))")
        for i in 0..<self.tracks.count {
            let t = self.tracks[i]
            let endLBA: UInt32 = (i + 1 < self.tracks.count) ? self.tracks[i + 1].startLBA : self.lastLeadOutLBA
            let totalSectors = (endLBA >= t.startLBA) ? (endLBA - t.startLBA) : 0
            let nextPregap: UInt32 = t.trailingPregapSectors
            let ripEnd = (i + 1 < self.tracks.count && endLBA >= nextPregap) ? (endLBA - nextPregap) : endLBA
            
            let ownGapRange: String
            if t.trackNumber == 1 {
                ownGapRange = "LBA 0 手前(00:00:00〜00:02:00相当)"
            } else if t.pregapSectors > 0 && t.startLBA >= t.pregapSectors {
                ownGapRange = "LBA \(t.startLBA - t.pregapSectors)〜\(t.startLBA - 1)"
            } else {
                ownGapRange = "なし"
            }
            
            addLog(String(format: "Track %02d: TOC=[%u..%u] (%@)",
                          t.trackNumber, t.startLBA, endLBA, formatSectors(totalSectors)))
            addLog(String(format: "  - 自身Index00: %uセクタ (%@)",
                          t.pregapSectors, ownGapRange))
            addLog(String(format: "  - 次Track Index00: %uセクタ / 除去時切出=[%u..%u]",
                          nextPregap, t.startLBA, ripEnd))
            addLog(String(format: "  - プリエンファシス: TOC=%@, 先頭セクタ=%@",
                          t.tocPreEmphasis.displayText, t.firstSectorPreEmphasis.displayText))
            addLog(String(format: "  - UI表示: 本編=%@, ギャップ=%@",
                          t.index01String, t.index00String))
            if !t.indexes.isEmpty {
                addLog("  - インデックス: " + t.indexes.map { String(format: "%02d=LBA %u (%@)", $0.number, $0.startLBA, $0.durationString) }.joined(separator: ", "))
            }
        }
        addLog("========================================")
    }
}
