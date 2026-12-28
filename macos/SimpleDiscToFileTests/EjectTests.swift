//
//  EjectTests.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import XCTest
import CDReaderBridge
@testable import SimpleDiscToFile

/// 直接のイジェクト命令の結果を決められる偽のブリッジ（ドライブには触らない）
private final class FakeEjectBridge: CDReaderBridge {
    private(set) var isHolding: Bool
    private let isCommandSuccessful: Bool
    private(set) var commandCount = 0

    init(isHolding: Bool, isCommandSuccessful: Bool = true) {
        self.isHolding = isHolding
        self.isCommandSuccessful = isCommandSuccessful
        super.init()
    }

    override func isInExclusiveSession() -> Bool { isHolding }
    override func endExclusiveSession() { isHolding = false }

    override func ejectDriveExclusive(_ outFailure: AutoreleasingUnsafeMutablePointer<DriveCommandFailure?>!) -> Bool {
        commandCount += 1
        if isCommandSuccessful { return true }
        let failure = DriveCommandFailure()
        failure.stage = .execute
        outFailure?.pointee = failure
        return false
    }
}

/// ディスクを出す手順のテスト
final class EjectTests: XCTestCase {
    private var diskutilCount = 0
    private var wasHoldingAtDiskutil = false

    private func eject(_ bridge: FakeEjectBridge, diskutil result: DiskutilFailure? = nil) async -> EjectFailure? {
        await CDReaderEngine.ejectDisc(bridge: bridge, bsdName: "disk-test", ejectWithDiskutil: { _ in
            self.diskutilCount += 1
            self.wasHoldingAtDiskutil = bridge.isHolding
            return result
        })
    }

    func testEjectsDirectlyWhileHoldingAccess() async {
        let bridge = FakeEjectBridge(isHolding: true)
        let failure = await eject(bridge)
        XCTAssertNil(failure)
        XCTAssertEqual(bridge.commandCount, 1)
        XCTAssertEqual(diskutilCount, 0)
        XCTAssertFalse(bridge.isHolding)
    }

    func testFallsBackToDiskutilAfterReleasingAccess() async {
        let bridge = FakeEjectBridge(isHolding: true, isCommandSuccessful: false)
        let failure = await eject(bridge)
        XCTAssertNil(failure)
        XCTAssertEqual(diskutilCount, 1)
        XCTAssertFalse(wasHoldingAtDiskutil)
    }

    func testUsesDiskutilWithoutAccess() async {
        let bridge = FakeEjectBridge(isHolding: false)
        let failure = await eject(bridge)
        XCTAssertNil(failure)
        XCTAssertEqual(bridge.commandCount, 0)
        XCTAssertEqual(diskutilCount, 1)
    }

    func testReportsBothReasonsWhenNothingWorks() async {
        let bridge = FakeEjectBridge(isHolding: true, isCommandSuccessful: false)
        let diskutil = DiskutilFailure(status: 1, output: "busy")
        let failure = await eject(bridge, diskutil: diskutil)
        XCTAssertEqual(failure?.command?.stage, .execute)
        XCTAssertEqual(failure?.diskutil, diskutil)
        XCTAssertFalse(bridge.isHolding)
    }

    func testReportsOnlyDiskutilWithoutAccess() async {
        let diskutil = DiskutilFailure(status: 1, output: "busy")
        let failure = await eject(FakeEjectBridge(isHolding: false), diskutil: diskutil)
        XCTAssertNotNil(failure)
        XCTAssertNil(failure?.command)
    }
}
