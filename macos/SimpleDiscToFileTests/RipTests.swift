//
//  RipTests.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import XCTest
import CDReaderBridge
@testable import SimpleDiscToFile

/// リッピングで呼ばれた命令を記録する偽のブリッジ（ドライブには触らない）
private final class FakeRipBridge: CDReaderBridge, @unchecked Sendable {
    var isC2Supported = true
    var canSpinUp = true
    var canSetSpeed = true
    /// 読み取りに失敗させる LBA
    var unreadableLBA: UInt32?
    /// この LBA を読み始めたときに呼ぶ
    var onRead: (lba: UInt32, action: () -> Void)?
    private(set) var steps: [String] = []

    override func isInExclusiveSession() -> Bool { true }

    override func setMediumRemovalPrevented(_ prevented: Bool, failure: AutoreleasingUnsafeMutablePointer<DriveCommandFailure?>!) -> Bool {
        steps.append(prevented ? "lock" : "unlock")
        return true
    }

    override func setMotorRunning(_ running: Bool, failure: AutoreleasingUnsafeMutablePointer<DriveCommandFailure?>!) -> Bool {
        steps.append(running ? "start" : "stop")
        return canSpinUp
    }

    override func setReadSpeedExclusive(_ multiplier: UInt16, failure: AutoreleasingUnsafeMutablePointer<DriveCommandFailure?>!) -> Bool {
        steps.append("speed \(multiplier)")
        return canSetSpeed
    }

    override func checkC2Support() -> Bool {
        steps.append("c2")
        return isC2Supported
    }

    override func readSectors(_ startLBA: UInt32, sectorCount: UInt32, requestC2Checking: Bool, outC2ErrorsFound: UnsafeMutablePointer<Int32>!) -> Data? {
        if steps.last != "read" { steps.append("read") }
        if let onRead, onRead.lba == startLBA { onRead.action() }
        if let unreadableLBA, (startLBA..<startLBA + sectorCount).contains(unreadableLBA) { return nil }
        return Data(count: Int(sectorCount) * RipPlanner.bytesPerSector)
    }
}

final class RipTests: XCTestCase {
    private let recorder = EventRecorder()
    private let encoder = RecordingEncoder()
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// 2 曲のリッピングを別のタスクで始める
    private func start(_ bridge: FakeRipBridge, mode: ReadMode = .standard, wait: Double = 0) -> Task<[Int], Error> {
        let job = RipJob(
            tracks: [RipTrackPlan(trackNumber: 1, startLBA: 0, endLBA: 100), RipTrackPlan(trackNumber: 2, startLBA: 100, endLBA: 200)],
            leadOutLBA: 200, requestedReadMode: mode, readSpeed: 8, encoder: encoder, destinationURL: tempDir
        )
        let recorder = self.recorder
        return Task {
            try await CDReaderEngine.rip(job, bridge: bridge, spinUpWaitSeconds: wait) { recorder.record($0) }
        }
    }

    private func assertCancelled(_ task: Task<[Int], Error>) async {
        do {
            _ = try await task.value
            XCTFail("キャンセルされるはず")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testPreparesReadsAndUnlocks() async throws {
        let bridge = FakeRipBridge()
        let failed = try await start(bridge).value
        XCTAssertEqual(failed, [])
        XCTAssertEqual(bridge.steps, ["lock", "start", "speed 8", "c2", "read", "unlock"])
        XCTAssertEqual(Array(recorder.events.prefix(3)), [
            .spinUpStarted, .spinUpSucceeded(waitSeconds: 0), .readMethodDecided(RipReadMethod(mode: .standard, isC2Supported: true))
        ])
        XCTAssertEqual(encoder.encoded.count, 2)
    }

    /// C2 に対応していないドライブでは、高精度を選んでいても標準で読む
    func testDecidesModeFromC2Support() async throws {
        let bridge = FakeRipBridge()
        bridge.isC2Supported = false
        _ = try await start(bridge, mode: .accurate).value
        XCTAssertTrue(recorder.events.contains(.readMethodDecided(RipReadMethod(mode: .standard, isC2Supported: false))))
    }

    func testContinuesWhenSpinUpAndSpeedFail() async throws {
        let bridge = FakeRipBridge()
        bridge.canSpinUp = false
        bridge.canSetSpeed = false
        let failed = try await start(bridge).value
        XCTAssertEqual(failed, [])
        XCTAssertTrue(recorder.events.contains(.spinUpFailed(nil, waitSeconds: 0)))
        XCTAssertTrue(recorder.events.contains(.readSpeedNotSet(nil, speed: 8)))
        XCTAssertEqual(encoder.encoded.count, 2)
    }

    func testContinuesAfterUnreadableTrackAndUnlocks() async throws {
        let bridge = FakeRipBridge()
        bridge.unreadableLBA = 50
        let failed = try await start(bridge).value
        XCTAssertEqual(failed, [1])
        XCTAssertEqual(encoder.encoded.map(\.url.lastPathComponent), ["Track 02.pcm"])
        XCTAssertEqual(bridge.steps.last, "unlock")
    }

    /// 回転が安定するのを待っている間に「キャンセル」を押すと、待ち終わるのを待たずに止まり、ロックも外れる
    func testCancellationWhileWaitingForSpinUp() async {
        let bridge = FakeRipBridge()
        let task = start(bridge, wait: 60)
        while !recorder.events.contains(.spinUpSucceeded(waitSeconds: 60)) { await Task.yield() }
        task.cancel()
        await assertCancelled(task)
        XCTAssertEqual(bridge.steps, ["lock", "start", "unlock"])
    }

    func testCancellationWhileReadingUnlocks() async {
        let bridge = FakeRipBridge()
        var task: Task<[Int], Error>?
        // 準備の待ち時間のうちに task が代入されるので、読み始めには必ず入っている
        bridge.onRead = (100, { task?.cancel() })
        task = start(bridge, wait: 0.2)
        await assertCancelled(task!)
        XCTAssertEqual(encoder.encoded.map(\.url.lastPathComponent), ["Track 01.pcm"])
        XCTAssertEqual(bridge.steps.last, "unlock")
    }
}
