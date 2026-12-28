//
//  PregapAnalysisTests.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import XCTest
import CDReaderBridge
@testable import SimpleDiscToFile

/// 全トラックのギャップ解析で呼ばれた命令を記録する偽のブリッジ（ドライブには触らない）
private final class FakePregapBridge: CDReaderBridge {
    var isHolding = true
    var canOpen = true
    var canSpinUp = true
    /// 読み取れないトラック
    var unreadableTracks: Set<Int> = []
    /// このトラックを読んでいる間に「解析中止」が押されたことにする
    var cancelDuringTrack: Int?
    private(set) var steps: [String] = []

    override func isInExclusiveSession() -> Bool { isHolding }

    override func openDrive(_ bsdName: String!) -> Bool {
        steps.append("open \(bsdName!)")
        return canOpen
    }

    override func closeDrive() { steps.append("close") }
    override func resetQSubchannelScanState() { steps.append("reset") }

    override func setMediumRemovalPrevented(_ prevented: Bool, failure: AutoreleasingUnsafeMutablePointer<DriveCommandFailure?>!) -> Bool {
        steps.append(prevented ? "lock" : "unlock")
        return true
    }

    override func setMotorRunning(_ running: Bool, failure: AutoreleasingUnsafeMutablePointer<DriveCommandFailure?>!) -> Bool {
        steps.append(running ? "start" : "stop")
        return canSpinUp
    }

    override func detectPregap(forTrack trackNumber: UInt8, startLBA: UInt32) -> PregapScanResult? {
        steps.append("track \(trackNumber)")
        if cancelDuringTrack == Int(trackNumber) { withUnsafeCurrentTask { $0?.cancel() } }
        let result = PregapScanResult()
        result.trackNumber = trackNumber
        result.startLBA = startLBA
        result.index01Found = true
        result.sectorCount = 200 + UInt32(trackNumber)
        result.unreadSectorCount = unreadableTracks.contains(Int(trackNumber)) ? 1 : 0
        return result
    }
}

private final class PregapEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [PregapScanEvent] = []
    var events: [PregapScanEvent] { lock.withLock { recorded } }
    func record(_ event: PregapScanEvent) { lock.withLock { recorded.append(event) } }

    var results: [PregapTrackResult] {
        events.compactMap { if case .trackFinished(let result) = $0 { return result } else { return nil } }
    }
    var startedTracks: [Int] {
        events.compactMap { if case .trackStarted(let trackNumber, _) = $0 { return trackNumber } else { return nil } }
    }
}

final class PregapAnalysisTests: XCTestCase {
    private let recorder = PregapEventRecorder()

    /// 別のタスクで解析し、投げられたエラーを返す（テスト自体のタスクはキャンセルしない）
    private func scan(_ bridge: FakePregapBridge) async -> Error? {
        let recorder = self.recorder
        let task = Task { () -> Error? in
            do {
                try await CDReaderEngine.scanPregaps(
                    startLBAs: [37, 10000, 20000], leadOutLBA: 30000, bridge: bridge, bsdName: "disk-test"
                ) { recorder.record($0) }
                return nil
            } catch {
                return error
            }
        }
        return await task.value
    }

    func testReadsAllTracksWhileLocked() async {
        let bridge = FakePregapBridge()
        let error = await scan(bridge)
        XCTAssertNil(error)
        XCTAssertEqual(bridge.steps, ["lock", "start", "reset", "track 1", "track 2", "track 3", "unlock"])
        XCTAssertEqual(recorder.results.map(\.trackNumber), [1, 2, 3])
        XCTAssertEqual(recorder.results.map(\.pregap.sectors), [201, 202, 203])
    }

    func testContinuesAfterUnreadableTrack() async {
        let bridge = FakePregapBridge()
        bridge.unreadableTracks = [1, 2]
        let error = await scan(bridge)
        XCTAssertNil(error)
        XCTAssertEqual(recorder.results.map(\.pregap), [
            PregapLength(sectors: 150, isUnreadable: true),
            PregapLength(sectors: 0, isUnreadable: true),
            PregapLength(sectors: 203, isUnreadable: false)
        ])
    }

    func testCancellationDropsTheTrackBeingReadAndUnlocks() async {
        let bridge = FakePregapBridge()
        bridge.cancelDuringTrack = 2
        let error = await scan(bridge)
        XCTAssertTrue(error is CancellationError)
        XCTAssertEqual(recorder.startedTracks, [1, 2])
        XCTAssertEqual(recorder.results.map(\.trackNumber), [1])
        XCTAssertEqual(bridge.steps.last, "unlock")
    }

    func testCancellationDuringLastTrackIsNotCompletion() async {
        let bridge = FakePregapBridge()
        bridge.cancelDuringTrack = 3
        let error = await scan(bridge)
        XCTAssertTrue(error is CancellationError)
        XCTAssertEqual(recorder.results.map(\.trackNumber), [1, 2])
    }

    func testContinuesWhenSpinUpFails() async {
        let bridge = FakePregapBridge()
        bridge.canSpinUp = false
        let error = await scan(bridge)
        XCTAssertNil(error)
        guard case .spinUpFailed = recorder.events[1] else { return XCTFail("\(recorder.events[1])") }
        XCTAssertEqual(recorder.results.count, 3)
    }

    func testOpensDeviceWithoutExclusiveAccess() async {
        let bridge = FakePregapBridge()
        bridge.isHolding = false
        let error = await scan(bridge)
        XCTAssertNil(error)
        XCTAssertEqual(bridge.steps, ["open disk-test", "track 1", "track 2", "track 3", "close"])
    }

    func testThrowsWhenDeviceCannotBeOpened() async {
        let bridge = FakePregapBridge()
        bridge.isHolding = false
        bridge.canOpen = false
        let error = await scan(bridge)
        guard case CDReaderError.cannotOpenDrive? = error else { return XCTFail("\(String(describing: error))") }
        XCTAssertEqual(bridge.steps, ["open disk-test"])
    }

    /// 変更前のアプリが実際に出していた文章と同じか
    func testEventText() {
        func text(_ event: PregapScanEvent) -> [String] { DriveLogText.pregapScan(event, trackCount: 2) }
        XCTAssertEqual(text(.spinUpStarted), [
            "  └ [情報] 保持中の排他アクセスセッションを使用してプレギャップ解析を開始します。",
            "  └ [情報] ドライブをスピンアップしています..."
        ])
        XCTAssertEqual(text(.spinUpSucceeded), ["  └ [情報] ✓ スピンアップ完了。"])
        XCTAssertEqual(text(.spinUpFailed(nil)), ["  └ [注意] スピンアップコマンドが失敗しました（読み出しで自動起動を試みます）: 不明なエラー"])
        XCTAssertEqual(text(.trackStarted(trackNumber: 1, startLBA: 37)), ["トラック 1/2 のギャップをスキャン中... (LBA: 37)"])

        let scan = PregapScanResult()
        scan.trackNumber = 1
        scan.startLBA = 37
        func finished(_ track: Int, _ sectors: UInt32, unreadable: Bool = false, scan: PregapScanResult?) -> [String] {
            text(.trackFinished(PregapTrackResult(
                trackNumber: track, pregap: PregapLength(sectors: sectors, isUnreadable: unreadable), scan: scan
            )))
        }
        let lines = finished(1, 187, scan: scan)
        XCTAssertEqual(lines.last, "  └ トラック 1 ギャップ確定: 2秒 37フレーム (187セクタ)")
        XCTAssertEqual(Array(lines.dropLast()), DriveLogText.pregapScan(scan).map { "  └ [診断] \($0)" })
        XCTAssertEqual(finished(1, 150, unreadable: true, scan: scan).last, "  └ [警告] トラック 1: ギャップを読み取れませんでした。ギャップを 2 秒として扱います。")
        XCTAssertEqual(finished(2, 0, unreadable: true, scan: nil), ["  └ [警告] トラック 2: ドライブが開かれていないため、ギャップを解析できませんでした。ギャップを 0 秒として扱います。"])
    }
}
