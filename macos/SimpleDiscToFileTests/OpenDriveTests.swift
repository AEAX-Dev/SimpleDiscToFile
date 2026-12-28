//
//  OpenDriveTests.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import XCTest
import CDReaderBridge

/// 決めた理由でデバイスファイルを開けないブリッジ（ドライブには触らず、成功したときは /dev/null を開く）
private final class FakeOpenBridge: CDReaderBridge {
    /// 開こうとするたびに先頭から使う失敗の理由。なくなったら開ける
    var failures: [Int32] = []
    private(set) var openCount = 0

    /// CDReaderBridge.m 内の、デバイスファイルを 1 回開くメソッドを置き換える
    @objc(openDeviceFile:)
    func fakeOpenDeviceFile(_ path: String) -> Int32 {
        openCount += 1
        if failures.isEmpty { return open("/dev/null", O_RDONLY) }
        errno = failures.removeFirst()
        return -1
    }
}

final class OpenDriveTests: XCTestCase {
    /// 「再スキャン」の直後など、macOS がまだ読み取りを許可していないときは、少し待って開き直す
    func testRetriesUntilPermissionIsGranted() {
        let bridge = FakeOpenBridge()
        bridge.failures = [EACCES, EBUSY, EACCES]
        XCTAssertTrue(bridge.openDrive("disk-test"))
        XCTAssertEqual(bridge.openCount, 4)
        bridge.closeDrive()
    }

    func testGivesUpWhenPermissionIsNeverGranted() {
        let bridge = FakeOpenBridge()
        bridge.failures = Array(repeating: EACCES, count: 100)
        XCTAssertFalse(bridge.openDrive("disk-test"))
        XCTAssertEqual(bridge.openCount, 15)
    }

    func testDoesNotRetryWhenDeviceIsGone() {
        let bridge = FakeOpenBridge()
        bridge.failures = [ENOENT]
        XCTAssertFalse(bridge.openDrive("disk-test"))
        XCTAssertEqual(bridge.openCount, 1)
    }
}
