//
//  ExclusiveAccessTests.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import XCTest
import CDReaderBridge
@testable import SimpleDiscToFile

/// 排他アクセスの取得結果を順番に返す偽のブリッジ（ドライブには触らない）
private final class FakeSessionBridge: CDReaderBridge {
    /// 取得のたびに先頭から使う結果（nil は成功）
    var results: [ExclusiveSessionFailureKind?] = []
    let steps: StepRecorder

    init(_ results: [ExclusiveSessionFailureKind?], steps: StepRecorder) {
        self.results = results
        self.steps = steps
        super.init()
    }

    override func startExclusiveSession(_ bsdName: String!) -> ExclusiveSessionFailure? {
        steps.add("acquire")
        guard let kind = results.removeFirst() else { return nil }
        let failure = ExclusiveSessionFailure()
        failure.kind = kind
        return failure
    }
}

private final class StepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var steps: [String] { lock.withLock { recorded } }
    func add(_ step: String) { lock.withLock { recorded.append(step) } }
}

/// 排他アクセスを取る手順のテスト
final class ExclusiveAccessTests: XCTestCase {
    private let steps = StepRecorder()

    /// - Parameter unmounts: アンマウントのたびに先頭から使う結果（足りなければ成功）
    private func acquire(_ results: [ExclusiveSessionFailureKind?], unmounts: [DiskutilFailure?] = []) async -> ExclusiveAccessResult {
        var unmounts = unmounts
        return await CDReaderEngine.acquireExclusiveAccess(
            bridge: FakeSessionBridge(results, steps: steps),
            bsdName: "disk-test",
            unmount: { _ in
                self.steps.add("unmount")
                return unmounts.isEmpty ? nil : unmounts.removeFirst()
            },
            listDeviceUsers: { _ in
                self.steps.add("lsof")
                return ["Music 123"]
            }
        )
    }

    private func failure(_ result: ExclusiveAccessResult, file: StaticString = #filePath, line: UInt = #line) throws -> ExclusiveAccessFailure {
        guard case .failed(let failure) = result else {
            XCTFail("失敗するはず: \(result)", file: file, line: line)
            throw CancellationError()
        }
        return failure
    }

    func testAcquiresAfterUnmounting() async {
        guard case .acquired = await acquire([nil]) else { return XCTFail("取れるはず") }
        XCTAssertEqual(steps.steps, ["unmount", "acquire"])
    }

    func testUnmountsAgainAndRetriesOnce() async {
        guard case .acquired = await acquire([.mediaMounted, nil]) else { return XCTFail("取れるはず") }
        XCTAssertEqual(steps.steps, ["unmount", "acquire", "unmount", "acquire"])
    }

    func testReportsReasonWhenRetryAlsoFails() async throws {
        let failure = try failure(await acquire([.mediaMounted, .inUse]))
        XCTAssertEqual(steps.steps, ["unmount", "acquire", "unmount", "acquire", "lsof"])
        XCTAssertEqual(failure.session.kind, .inUse)
        XCTAssertEqual(failure.deviceUsers, ["Music 123"])
        XCTAssertNil(failure.unmount)
    }

    func testDoesNotRetryWhenUnmountingCannotHelp() async throws {
        let notFound = try failure(await acquire([.driveNotFound]))
        XCTAssertEqual(steps.steps, ["unmount", "acquire"])
        XCTAssertEqual(notFound.session.kind, .driveNotFound)
        XCTAssertEqual(notFound.deviceUsers, [])
    }

    func testDoesNotRetryWhenNotPermitted() async throws {
        _ = try failure(await acquire([.notPermitted]))
        XCTAssertEqual(steps.steps, ["unmount", "acquire", "lsof"])
    }

    func testDoesNotRetryWhenSecondUnmountFails() async throws {
        let unmount = DiskutilFailure(status: 1, output: "busy")
        let failure = try failure(await acquire([.mediaMounted], unmounts: [unmount, unmount]))
        XCTAssertEqual(steps.steps, ["unmount", "acquire", "unmount", "lsof"])
        XCTAssertEqual(failure.unmount, unmount)
    }

    func testTriesToAcquireEvenIfFirstUnmountFails() async {
        guard case .acquired = await acquire([nil], unmounts: [DiskutilFailure(status: 1, output: "")]) else { return XCTFail("取れるはず") }
        XCTAssertEqual(steps.steps, ["unmount", "acquire"])
    }

    func testDoesNotAcquireAfterCancellation() async {
        let task = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            if case .cancelled = await self.acquire([nil]) { return true }
            return false
        }
        let isCancelled = await task.value
        XCTAssertTrue(isCancelled)
        XCTAssertEqual(steps.steps, ["unmount"])
    }
}
