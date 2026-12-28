//
//  DriveLogTextTests.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import XCTest
import CDReaderBridge
@testable import SimpleDiscToFile

/// ブリッジが返した値から作るログの文章と、失敗の種類ごとの対応のテスト
final class DriveLogTextTests: XCTestCase {
    private func sessionFailure(_ kind: ExclusiveSessionFailureKind, code: UInt32 = 0) -> ExclusiveSessionFailure {
        let failure = ExclusiveSessionFailure()
        failure.kind = kind
        failure.resultCode = code
        failure.parentClassNames = ["IOCDBlockStorageDriver", "IOCompactDiscServices"]
        failure.accessResultCodes = []
        return failure
    }

    private func accessText(_ session: ExclusiveSessionFailure, unmount: DiskutilFailure? = nil, deviceUsers: [String] = []) -> String {
        DriveLogText.exclusiveAccessFailure(ExclusiveAccessFailure(session: session, unmount: unmount, deviceUsers: deviceUsers), bsdName: "disk4")
    }

    private func commandFailure(_ stage: DriveCommandFailureStage, code: UInt32 = 0) -> DriveCommandFailure {
        let failure = DriveCommandFailure()
        failure.stage = stage
        failure.resultCode = code
        return failure
    }

    // MARK: - 排他アクセス

    func testUnmountRetryDependsOnFailureKind() {
        let recoverable: [ExclusiveSessionFailureKind] = [.mediaMounted, .inUse, .accessFailed]
        let notRecoverable: [ExclusiveSessionFailureKind] = [
            .driveNotFound, .plugInUnavailable, .mmcInterfaceUnavailable, .taskInterfaceUnavailable, .notPermitted
        ]
        for kind in recoverable { XCTAssertTrue(sessionFailure(kind).mayRecoverByUnmounting, "\(kind.rawValue)") }
        for kind in notRecoverable { XCTAssertFalse(sessionFailure(kind).mayRecoverByUnmounting, "\(kind.rawValue)") }
        XCTAssertTrue(sessionFailure(.notPermitted).isAccessDenied)
        XCTAssertFalse(sessionFailure(.driveNotFound).isAccessDenied)
    }

    func testEjectFailureText() {
        let diskutil = DiskutilFailure(status: 1, output: "busy")
        XCTAssertEqual(
            DriveLogText.ejectFailure(EjectFailure(command: nil, diskutil: diskutil)),
            "diskutil: status: 1, output: busy"
        )
        XCTAssertEqual(
            DriveLogText.ejectFailure(EjectFailure(command: commandFailure(.createTask), diskutil: diskutil)),
            "SCSITaskの作成に失敗しました。 / diskutil: status: 1, output: busy"
        )
    }

    func testMissingDriveIsReportedByKind() {
        let failure = CDReaderBridge().startExclusiveSession("disk-none")
        XCTAssertEqual(failure?.kind, .driveNotFound)
    }

    func testExclusiveSessionFailureText() {
        let inUse = sessionFailure(.inUse, code: 0xe00002c5)
        inUse.accessResultCodes = [NSNumber(value: 0xe00002d5 as UInt32), NSNumber(value: 0xe00002c5 as UInt32)]
        inUse.maxAccessAttempts = 20
        XCTAssertEqual(
            accessText(inUse, deviceUsers: ["COMMAND PID", "Music 123"]),
            """
            [排他セッション開始ログ (デバイス: disk4)]
              ├ 親レベル1: IOCDBlockStorageDriver
              ├ 親レベル2: IOCompactDiscServices (MMC対応)
              ├ SCSITaskDeviceInterface 取得成功 (MMCブリッジ経由)
              ├ ObtainExclusiveAccess 試行 1/20 結果: 0xe00002d5
              ├ ObtainExclusiveAccess 試行 2/20 結果: 0xe00002c5
              └ [診断] 排他アクセス競合プロセス診断:
                COMMAND PID
                Music 123
            [エラー] ドライブの排他アクセスの取得に失敗しました (kr: 0xe00002c5)
            """
        )

        let lastLine = { (failure: ExclusiveSessionFailure) in
            self.accessText(failure).components(separatedBy: "\n").last
        }
        XCTAssertEqual(lastLine(sessionFailure(.driveNotFound)), "[エラー] 指定されたBSD名 disk4 に対するIOKitサービスが見つかりませんでした。")
        XCTAssertEqual(lastLine(sessionFailure(.plugInUnavailable, code: 0xe00002c0)), "[エラー] MMCプラグインの生成に失敗しました (kr: 0xe00002c0)")
        XCTAssertEqual(lastLine(sessionFailure(.mmcInterfaceUnavailable, code: 0x80000004)), "[エラー] QueryInterfaceでのMMCDeviceInterface取得に失敗しました (res: 0x80000004)")
        XCTAssertEqual(lastLine(sessionFailure(.taskInterfaceUnavailable)), "[エラー] MMCDeviceInterfaceからSCSITaskDeviceInterfaceの取得に失敗しました")

        // アンマウントにも失敗していたら、その結果を先頭に載せる
        let firstLine = { (unmount: DiskutilFailure) in
            self.accessText(inUse, unmount: unmount).components(separatedBy: "\n").first
        }
        XCTAssertEqual(firstLine(DiskutilFailure(status: 1, output: "failed")), "アンマウント結果: status: 1, output: failed")
        XCTAssertEqual(firstLine(DiskutilFailure(status: nil, output: "not found")), "アンマウント結果: 実行失敗: not found")
    }

    // MARK: - コマンドの失敗

    func testCommandFailureText() {
        let executed = commandFailure(.execute)
        executed.scsiStatus = 0x02
        executed.senseKey = 0x05
        executed.asc = 0x20
        executed.ascq = 0x01
        let result = "失敗 (kr=0x00000000, SCSI Status=0x02, SenseKey=0x05, ASC=0x20, ASCQ=0x01)"
        XCTAssertEqual(DriveLogText.commandFailure(executed, command: .startMotor), "START STOP UNIT(Start) \(result)")
        XCTAssertEqual(DriveLogText.commandFailure(executed, command: .stopMotor), "START STOP UNIT(Stop) \(result)")
        XCTAssertEqual(DriveLogText.commandFailure(executed, command: .eject), "START STOP UNIT(Eject) \(result)")
        XCTAssertEqual(DriveLogText.commandFailure(executed, command: .setSpeed(24)), "SET CD SPEED(24x) \(result)")
        XCTAssertEqual(DriveLogText.commandFailure(executed, command: .preventMediumRemoval), "PREVENT ALLOW MEDIUM REMOVAL(Prevent) \(result)")
        XCTAssertEqual(DriveLogText.commandFailure(executed, command: .allowMediumRemoval), "PREVENT ALLOW MEDIUM REMOVAL(Allow) \(result)")

        let setUp = commandFailure(.setUp, code: 0xe00002c2)
        XCTAssertEqual(DriveLogText.commandFailure(setUp, command: .stopMotor), "START STOP UNIT(Stop) タスク設定失敗 (kr=0xe00002c2)")
        XCTAssertEqual(DriveLogText.commandFailure(setUp, command: .setSpeed(24)), "SET CD SPEED タスク設定失敗 (kr=0xe00002c2)")
        XCTAssertEqual(DriveLogText.commandFailure(setUp, command: .allowMediumRemoval), "PREVENT ALLOW MEDIUM REMOVAL タスク設定失敗 (kr=0xe00002c2)")

        XCTAssertEqual(DriveLogText.commandFailure(commandFailure(.noSession), command: .eject), "排他セッションが開始されていません。")
        XCTAssertEqual(DriveLogText.commandFailure(commandFailure(.createTask), command: .eject), "SCSITaskの作成に失敗しました。")
        XCTAssertEqual(DriveLogText.commandFailure(nil, command: .eject), "不明なエラー")
    }

    // MARK: - ドライブ情報

    func testDriveDetailsText() {
        let details = DriveDetails()
        details.vendor = "PLEXTOR"
        details.product = "CD-R   PREMIUM"
        details.revision = "1.07"
        XCTAssertEqual(DriveLogText.standards(details), "MMC / ATAPI")
        XCTAssertEqual(DriveLogText.transferCapabilities(details), "Standard PIO/DMA")

        details.versionDescriptors = [0x0240, 0x1234, 0x0240, 0x0960]
        details.inquiryFlags = 0x12
        XCTAssertEqual(DriveLogText.driveDetails(details), """

              Vendor:   PLEXTOR
              Product:  CD-R   PREMIUM
              Revision: 1.07
              CDB Command Size: 12 bytes (ATAPI CD-ROM Standard)
              Supported Standards: MMC-3, ATA/ATAPI-6
              Transfer Capabilities: Synchronous Transfer (同期転送), Command Queuing (コマンドキューイング)
            """)
    }

    func testC2SupportText() {
        let details = DriveDetails()
        XCTAssertEqual(DriveLogText.c2Support(details), "取得不可 (MMC非対応またはModeSense失敗)")

        details.capabilityPageState = .read
        details.capabilityPageValue = 0x1F
        details.isC2Supported = true
        XCTAssertEqual(DriveLogText.c2Support(details), "対応 (Page 0x2A Byte5=0x1F)")
        details.capabilityPageValue = 0x03
        details.isC2Supported = false
        XCTAssertEqual(DriveLogText.c2Support(details), "非対応 (Page 0x2A Byte5=0x03)")

        details.capabilityPageState = .unexpectedPage
        details.capabilityPageValue = 0xFF
        XCTAssertEqual(DriveLogText.c2Support(details), "取得不可 (Page 0x2A パース失敗: code=0xFF)")
        details.capabilityPageState = .commandFailed
        details.capabilityPageValue = 0x02
        XCTAssertEqual(DriveLogText.c2Support(details), "取得不可 (MODE SENSE 0x2A 失敗: status=0x02)")
    }

    // MARK: - ギャップ解析

    func testPregapScanText() throws {
        let bridge = FakeQBridge()
        let first = DriveLogText.pregapScan(try XCTUnwrap(bridge.detectPregap(forTrack: 1, startLBA: 0)))
        XCTAssertEqual(first, [
            "[Q サブチャネル BCDチェック] LBA 10 (期待Abs=00:02:10) の実測フレーム=0x10 (BCD=10) -> BCD",
            "[トラック 1 プレギャップ解析]",
            "  └ TOC上の開始LBA(0)は Index 01 (曲の開始点) を指しています。",
            "  └ トラック1の開始位置より手前のLBA領域に、トラック1の Index 00 (プレギャップ) がないかを確認します。",
            "  └ [開始点Q] LBA 0: ADR=1 CTRL=0x0 TNO=01(0x01) IDX=01(0x01) Rel=00:00:00 Abs=00:02:00 [01 01 01 00 00 00 00 00 02 00 00 00]",
            "  └ [境界付近Q実測]",
            "      LBA 0: ADR=1 CTRL=0x0 TNO=01(0x01) IDX=01(0x01) Rel=00:00:00 Abs=00:02:00 [01 01 01 00 00 00 00 00 02 00 00 00] <-- TOC startLBA",
            "      LBA 1: ADR=1 CTRL=0x0 TNO=01(0x01) IDX=01(0x01) Rel=00:00:00 Abs=00:02:01 [01 01 01 00 00 00 00 00 02 01 00 00]",
            "  └ トラック1の物理本編開始位置(LBA 0)のQコード絶対時間(00:02:00)から、その手前に存在する Index 00 の長さが 2.00秒 (150セクタ) であることを確認しました。"
        ])

        let second = DriveLogText.pregapScan(try XCTUnwrap(bridge.detectPregap(forTrack: 2, startLBA: 10000)))
        XCTAssertEqual(Array(second.prefix(2)), ["ネゴシエーション結果: USER_Q_CDDA", "[トラック 2 プレギャップ解析]"])
        XCTAssertTrue(second.contains("  └ トラック 2 の Index 00 (プレギャップ) が検出されました。長さは 2.00秒 (150セクタ) です。"))
        XCTAssertEqual(second.last?.hasPrefix("パースしたQコード(12B): 01 02 01 "), true)

        // 方式と形式は、決まったときの 1 回だけ出す
        let third = DriveLogText.pregapScan(try XCTUnwrap(bridge.detectPregap(forTrack: 3, startLBA: 20000)))
        XCTAssertEqual(third.first, "[トラック 3 プレギャップ解析]")
    }

    func testUnreadablePregapScanText() {
        let read = QReadFailure()
        read.mode = .QCDDA
        read.lba = 123
        read.usedExclusiveSession = true
        let command = commandFailure(.execute)
        command.scsiStatus = 0x02
        command.senseKey = 0x03
        command.asc = 0x11
        command.ascq = 0x05
        command.expectedBytes = 16
        read.commandFailure = command

        let scan = PregapScanResult()
        scan.trackNumber = 2
        scan.startLBA = 10000
        scan.scanStartLBA = 9400
        scan.unreadSectorCount = 600
        scan.readFailures = [read]
        XCTAssertEqual(Array(DriveLogText.pregapScan(scan).suffix(9)), [
            "  └ トラック 2 の Index 01 (本編開始点) を検出できませんでした。",
            "  └ [警告] ギャップの可能性がある範囲で 600 セクタを読み取れませんでした。",
            "  └ [警告] すべての読み込み要求が失敗しました。",
            "  └ [低レベル読み出し診断]",
            "[Q_CDDA_EXCLUSIVE_DIAG] failed: READ CD コマンド実行エラー (LBA: 123, セクタ数: 1)",
            "  ├ IOReturn: 0x00000000",
            "  ├ SCSI Status: 0x02",
            "  └ 転送完了バイト数: 0 (期待値: 16)",
            "  └ SCSI CHECK CONDITION: SenseKey=0x03, ASC=0x11, ASCQ=0x05"
        ])
    }
}

/// エンジンが送ったイベントから作る「実行ログ」の文章のテスト
final class RipLogTextTests: XCTestCase {
    private func job() -> RipJob {
        let plan = RipTrackPlan(trackNumber: 1, startLBA: 0, endLBA: 100)
        return RipJob(tracks: [plan, plan, plan], leadOutLBA: 300, requestedReadMode: .standard, readSpeed: 0xFFFF,
                      encoder: RecordingEncoder(), destinationURL: URL(fileURLWithPath: "/"))
    }

    func testTrackReadText() {
        let expected: [(TrackReadEvent, String)] = [
            (.readFailed(lba: 150, pass: nil), "[エラー] トラック 2 (LBA: 150) で読み取りエラーが発生しました。トラック 2 を失敗扱いにします。"),
            (.readFailed(lba: 150, pass: 1), "[エラー] トラック 2 パス1 (LBA: 150) で読み取りエラーが発生しました。トラック 2 を失敗扱いにします。"),
            (.passStarted(pass: 1), "[情報] パス1 (1回目の読み込み) を開始します..."),
            (.passStarted(pass: 2), "[情報] パス2 (2回目の読み込み) を開始します..."),
            (.dataSizeMismatch, "[エラー] トラック 2: データサイズが期待値と一致しません。トラック 2 を失敗扱いにします。"),
            (.passesDiffer(lba: 30, rereadCount: 16), "[不一致] LBA 30: パス1/2が不一致のため3回目をまとめて読み込みます (LBA 30〜45, 16セクタ)。"),
            (.passesDiffer(lba: 99, rereadCount: 1), "[不一致] LBA 99: パス1/2が不一致のため3回目を読み込み多数決を行います。"),
            (.batchRereadFailed(lba: 30, count: 16), "[注意] LBA 30〜45: まとめ読み込みに失敗したため、LBA 30 を1セクタ単位で再試行します。"),
            (.rereadFailed(lba: 30), "[エラー] LBA 30: 3回目の読み取りエラーが発生しました。トラック 2 を失敗扱いにします。"),
            (.rereadMatched(lba: 30), "[多数決確定] LBA 30: 3回目と一致したデータを採用しました。"),
            (.rereadDiffers(lba: 59), "[エラー] LBA 59: 3回ともデータが一致しませんでした。トラック 2 を失敗扱いにします。"),
            (.c2Unavailable(lba: 0), "[注意] トラック 2 (LBA: 0): ドライブから C2 情報を取得できませんでした。"),
            (.c2Detected(lbas: [10, 12], mode: .standard), "[C2検出] LBA 10, 12 で C2エラーを検出 (標準モードのリトライを実行)。"),
            (.c2Detected(lbas: [10], mode: .accurate), "[C2検出] LBA 10 で C2エラーを検出 (高精度モードのリトライを実行)。"),
            (.c2RetryFailed(lba: 10, attempt: 1, maxAttempts: 2, mode: .standard), "[エラー] LBA 10: リトライ 1/2 で読み取りエラーが発生しました。トラック 2 を失敗扱いにします。"),
            (.c2RetryFailed(lba: 10, attempt: 1, maxAttempts: 3, mode: .accurate), "[エラー] LBA 10: 追加リトライ 1/3 で読み取りエラーが発生しました。トラック 2 を失敗扱いにします。"),
            (.c2Cleared(lba: 10, attempt: 2, maxAttempts: 2, mode: .standard), "[C2修復] LBA 10: 追加 2 回目で C2エラーなしを確認し採用しました。"),
            (.c2Cleared(lba: 10, attempt: 2, maxAttempts: 3, mode: .accurate), "[C2修復] LBA 10: 追加 2/3 回目で C2エラーなしを確認し採用しました。"),
            (.c2MajorityAdopted(lba: 10), "[多数決採用] LBA 10: C2残存のため3回多数決で一致データを採用しました。"),
            (.c2MajorityFailed(lba: 10), "[エラー] LBA 10: C2エラーが消えず、3回のデータもすべて不一致でした。トラック 2 を失敗扱いにします。"),
            (.c2NotCleared(lba: 10, attempts: 3), "[エラー] LBA 10: 追加 3 回のリトライでも C2エラーが消えませんでした。トラック 2 を失敗扱いにします。"),
        ]
        for (event, text) in expected {
            XCTAssertEqual(DriveLogText.rip(.trackRead(trackNumber: 2, event: event), job: job()), ["  └ " + text])
        }
    }

    func testTrackStartAndEncodingText() {
        let start = { (pregap: TrailingPregap?) in
            DriveLogText.rip(.trackStarted(index: 0, plan: RipTrackPlan(trackNumber: 1, startLBA: 0, endLBA: 850, trailingPregap: pregap)), job: self.job())
        }
        let header = "Track 1/3 の処理中... (セクタ: 0 - 850)"
        XCTAssertEqual(start(nil), [header])
        XCTAssertEqual(start(TrailingPregap(nextTrackStartLBA: 1000, sectorCount: 150)),
                       [header, "  └ [情報] プレギャップ除去 (正確): 次トラック(Track 2)の Index 00 (150セクタ) を末尾から除去 -> 終了LBA: 1000 → 850"])
        XCTAssertEqual(start(TrailingPregap(nextTrackStartLBA: 850, sectorCount: 0)),
                       [header, "  └ [情報] プレギャップ除去 (正確): 次トラック(Track 2)に Index 00 がないため除去なし (終了LBA: 850)"])

        XCTAssertEqual(DriveLogText.rip(.trackProgress(index: 0, fraction: 0.5), job: job()), [])
        XCTAssertEqual(DriveLogText.rip(.encodingStarted(pcmByteCount: 2352), job: job()), ["  └ [書き出し] TEST へエンコード開始 (PCM: 2352 bytes)..."])
        XCTAssertEqual(DriveLogText.rip(.encodingFinished(seconds: 1.234), job: job()), ["  └ [書き出し] TEST エンコード完了 (1.23秒)"])
    }

    /// 変更前のアプリが実際に出していた文章と同じか
    func testPreparationText() {
        func text(_ event: RipEvent) -> [String] { DriveLogText.rip(event, job: job()) }
        XCTAssertEqual(text(.spinUpStarted), ["  └ [情報] ドライブをスピンアップしています..."])
        XCTAssertEqual(text(.spinUpSucceeded(waitSeconds: 3)), ["  └ [情報] ✓ スピンアップ完了。回転安定のため 3 秒待機します..."])
        XCTAssertEqual(text(.spinUpFailed(nil, waitSeconds: 3)), ["  └ [注意] スピンアップコマンドが失敗しました（読み出しで自動起動を試みます / 3 秒待機）: 不明なエラー"])
        XCTAssertEqual(text(.readSpeedNotSet(nil, speed: 8)), ["  └ [注意] 読み込み速度の設定をスキップしました: 不明なエラー"])
        XCTAssertEqual(text(.readMethodDecided(RipReadMethod(mode: .standard, isC2Supported: true))),
                       ["  └ [情報] C2 エラー検出: 対応 / 実行モード: \(ReadMode.standard.rawValue) (補完設定はドライブ規定値)"])
        XCTAssertEqual(text(.readMethodDecided(RipReadMethod(mode: .quick, isC2Supported: false))),
                       ["  └ [情報] C2 エラー検出: 非対応 / 実行モード: \(ReadMode.quick.rawValue) (補完設定はドライブ規定値)"])
    }

    func testTrackFinishedText() {
        func text(_ method: RipReadMethod, cleared: Int = 0, c2Majority: Int = 0, majority: Int = 0, c2Unavailable: Bool = false) -> [String] {
            let stats = TrackReadStats(c2ClearedCount: cleared, c2MajorityCount: c2Majority, majorityRecoveredCount: majority, isC2Unavailable: c2Unavailable)
            return DriveLogText.rip(.trackFinished(index: 0, trackNumber: 1, result: .saved(fileNames: ["f"], stats: stats, method: method)), job: job())
        }
        let c2 = RipReadMethod(mode: .standard, isC2Supported: true)
        let twoPass = RipReadMethod(mode: .standard, isC2Supported: false)
        XCTAssertEqual(text(c2), ["Track 1 保存完了: f (C2エラーなし)"])
        XCTAssertEqual(text(c2, cleared: 2), ["Track 1 保存完了: f (C2修復: 2セクタ)"])
        XCTAssertEqual(text(c2, cleared: 2, c2Majority: 1), ["Track 1 保存完了: f (C2修復: 2セクタ, 多数決救済: 1セクタ)"])
        XCTAssertEqual(text(c2, c2Unavailable: true), ["Track 1 保存完了: f (C2情報を取得できず)"])
        XCTAssertEqual(text(RipReadMethod(mode: .quick, isC2Supported: false)), ["Track 1 保存完了: f (クイック1パス)"])
        XCTAssertEqual(text(twoPass), ["Track 1 保存完了: f (2パス完全一致)"])
        XCTAssertEqual(text(twoPass, majority: 3), ["Track 1 保存完了: f (2パス比較完了 / 3回目多数決: 3セクタ)"])
        XCTAssertEqual(DriveLogText.rip(.trackFinished(index: 0, trackNumber: 1, result: .failed), job: job()),
                       ["⚠️ Track 1: 読み込み失敗 - ファイルは作成されませんでした。"])
    }
}
