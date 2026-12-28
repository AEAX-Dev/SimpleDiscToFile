//
//  DiscScanTests.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import XCTest
import CDReaderBridge
@testable import SimpleDiscToFile

/// CD スキャンで呼ばれた命令を記録する偽のブリッジ（ドライブには触らない）
private final class FakeScanBridge: CDReaderBridge {
    var canOpen = true
    var toc: [NSNumber]? = [37, 10000, 20000]
    private(set) var steps: [String] = []

    override func openDrive(_ bsdName: String!) -> Bool {
        steps.append("open \(bsdName!)")
        return canOpen
    }

    override func closeDrive() { steps.append("close") }

    override func getDriveDetails() -> DriveDetails! {
        steps.append("details")
        let details = DriveDetails()
        details.product = "TEST"
        return details
    }

    override func readTOC() -> [NSNumber]! {
        steps.append("toc")
        lastTOCTrackPreEmphasisFlags = toc == nil ? [] : [false, true]
        return toc
    }

    override func probeQSubchannelCapabilities() { steps.append("probe") }
}

final class DiscScanTests: XCTestCase {
    func testReadsDriveAndTOCThenCloses() async throws {
        let bridge = FakeScanBridge()
        let result = await CDReaderEngine.scanDisc(bridge: bridge, bsdName: "disk-test")
        let scan = try XCTUnwrap(result)
        XCTAssertEqual(scan.driveDetails?.product, "TEST")
        XCTAssertEqual(scan.lbas, [37, 10000, 20000])
        XCTAssertEqual(scan.tocPreEmphasisFlags, [false, true])
        XCTAssertEqual(bridge.steps, ["open disk-test", "details", "toc", "probe", "close"])
    }

    /// 曲の位置を読めなくても、機種の情報は返し、ドライブは閉じる
    func testUnreadableTOC() async throws {
        let bridge = FakeScanBridge()
        bridge.toc = nil
        let result = await CDReaderEngine.scanDisc(bridge: bridge, bsdName: "disk-test")
        let scan = try XCTUnwrap(result)
        XCTAssertEqual(scan.driveDetails?.product, "TEST")
        XCTAssertEqual(scan.lbas, [])
        XCTAssertEqual(bridge.steps, ["open disk-test", "details", "toc", "close"])
    }

    func testDriveCannotBeOpened() async {
        let bridge = FakeScanBridge()
        bridge.canOpen = false
        let result = await CDReaderEngine.scanDisc(bridge: bridge, bsdName: "disk-test")
        XCTAssertNil(result)
        XCTAssertEqual(bridge.steps, ["open disk-test"])
    }

    /// ほかのドライブのディスクが見えても待ち続け、目的のドライブのディスクが見えたら待つのをやめる
    func testWaitsUntilDiscAppearsInTheDrive() async {
        var answers: [[UInt64]] = [[], [2], [2, 1], [1]]
        await CDReaderEngine.waitForDisc(inDrive: 1, retryInterval: 0) { answers.removeFirst() }
        XCTAssertEqual(answers, [[1]])
    }

    func testGivesUpWhenDiscDoesNotAppear() async {
        var count = 0
        await CDReaderEngine.waitForDisc(inDrive: 1, retryInterval: 0) { count += 1; return [] }
        XCTAssertEqual(count, 50)
    }

    /// 接続し直されて ID が変わったドライブを見つける（もともとある別のドライブは選ばない）
    func testFindsReconnectedDriveWithNewID() async {
        var answers: [[UInt64]] = [[], [2], [2, 9]]
        let found = await CDReaderEngine.waitForReconnectedDisc(previousDriveID: 1, otherDriveIDs: [2], retryInterval: 0) { answers.removeFirst() }
        XCTAssertEqual(found, 9)
    }

    func testPrefersPreviousIDWhenDriveKeptIt() async {
        let found = await CDReaderEngine.waitForReconnectedDisc(previousDriveID: 1, otherDriveIDs: [], retryInterval: 0) { [9, 1] }
        XCTAssertEqual(found, 1)
    }

    func testReturnsNilWhenReconnectedDiscDoesNotAppear() async {
        let found = await CDReaderEngine.waitForReconnectedDisc(previousDriveID: 1, otherDriveIDs: [2], retryInterval: 0) { [2] }
        XCTAssertNil(found)
    }

    func testSessionIsNotUsableWithoutExclusiveAccess() {
        XCTAssertFalse(CDReaderBridge().isExclusiveSessionUsable())
    }
}
