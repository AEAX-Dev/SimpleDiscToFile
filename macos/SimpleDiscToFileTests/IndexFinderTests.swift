//
//  IndexFinderTests.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import XCTest
import CDReaderBridge
@testable import SimpleDiscToFile

/// 作り物のディスク。`marks` は、その位置から始まるトラック番号とインデックス
private final class FakeDisc {
    var marks: [(lba: UInt32, track: Int, index: Int)]
    var unreadable = IndexSet()
    var glitches: [UInt32: QPosition] = [:]
    /// Q サブチャネルが実際より何セクタ先を指すか（ドライブによるずれ）
    var shift = 0
    private(set) var readCount = 0

    init(_ marks: [(UInt32, Int, Int)]) {
        self.marks = marks.map { (lba: $0.0, track: $0.1, index: $0.2) }
    }

    func read(_ lba: UInt32) -> QPosition? {
        readCount += 1
        if unreadable.contains(Int(lba)) { return nil }
        if let glitch = glitches[lba] { return glitch }
        let mark = marks.last { Int($0.lba) <= Int(lba) + shift }!
        return QPosition(track: mark.track, index: mark.index)
    }

    func find(track: Int, _ start: UInt32, _ end: UInt32) throws -> IndexScan {
        try IndexFinder.find(trackNumber: track, startLBA: start, endLBA: end, read: read)
    }
}

/// インデックス入りの 2 曲目を持つディスクの Q データを返すブリッジ。読み方の選択とギャップの検出は本物の処理を使う
private final class IndexedQBridge: CDReaderBridge {
    let disc = FakeDisc([(0, 1, 1), (9850, 2, 0), (10000, 2, 1), (13000, 2, 2), (17000, 2, 3), (19850, 3, 0), (20000, 3, 1)])
    override func isInExclusiveSession() -> Bool { true }
    override func setMediumRemovalPrevented(_ prevented: Bool, failure: AutoreleasingUnsafeMutablePointer<DriveCommandFailure?>!) -> Bool { true }
    override func setMotorRunning(_ running: Bool, failure: AutoreleasingUnsafeMutablePointer<DriveCommandFailure?>!) -> Bool { true }

    @objc(readQSubchannelWithMode:atLBA:)
    func fakeReadQSubchannel(mode: Int, lba: UInt32) -> Data? {
        let position = disc.read(lba)!
        let bcd = { (value: Int) in UInt8((value / 10) << 4 | value % 10) }
        let time = Int(lba) + 150
        // 100 セクタに 1 つは、位置情報の代わりに MCN が入っている
        if lba % 100 == 99 { return Data([0x02, 0x12, 0x34, 0x56, 0, 0, 0, 0, 0, bcd(time % 75), 0, 0]) }
        return Data([0x01, bcd(position.track), bcd(position.index), 0, 0, 0, 0, bcd(time / 4500), bcd(time % 4500 / 75), bcd(time % 75), 0, 0])
    }
}

final class IndexFinderTests: XCTestCase {
    private func indexedDisc() -> FakeDisc {
        FakeDisc([(0, 1, 1), (10000, 2, 1), (13000, 2, 2), (17000, 2, 3), (19850, 3, 0), (20000, 3, 1)])
    }
    private let expected = IndexScan.divided([
        TrackIndex(number: 1, startLBA: 10000, sectorCount: 3000),
        TrackIndex(number: 2, startLBA: 13000, sectorCount: 4000),
        TrackIndex(number: 3, startLBA: 17000, sectorCount: 2850)
    ])

    func testTrackWithoutIndexesReadsOnlyItsEnd() throws {
        let disc = indexedDisc()
        XCTAssertEqual(try disc.find(track: 1, 0, 10000), .single)
        XCTAssertEqual(disc.readCount, 2)
    }

    func testFindsEveryIndex() throws {
        let disc = indexedDisc()
        XCTAssertEqual(try disc.find(track: 2, 10000, 19850), expected)
        XCTAssertLessThan(disc.readCount, 60)
    }

    func testIndexStartIsCountedFromTheTrackStart() throws {
        guard case .divided(let indexes) = expected else { return XCTFail() }
        XCTAssertEqual(indexes.map { $0.startString(from: 10000) }, ["00:00", "00:40", "01:33"])
    }

    func testUnreadableGapInsideTheRange() throws {
        // ギャップを読めなかったトラックの手前は、次のトラックの開始位置までを範囲にする
        guard case .divided(let indexes) = try indexedDisc().find(track: 2, 10000, 20000) else { return XCTFail() }
        XCTAssertEqual(indexes.map(\.startLBA), [10000, 13000, 17000])
        let disc = FakeDisc([(0, 1, 1), (9850, 2, 0), (10000, 2, 1)])
        XCTAssertEqual(try disc.find(track: 1, 0, 10000), .single)
    }

    func testShiftedSubchannel() throws {
        for shift in [-3, -2, -1, 1, 2, 3] {
            let disc = indexedDisc()
            disc.shift = shift
            XCTAssertEqual(try disc.find(track: 1, 0, 10000), .single, "\(shift)")
            guard case .divided(let indexes) = try disc.find(track: 2, 10000, 19850) else { return XCTFail("\(shift)") }
            XCTAssertEqual(indexes.map { Int($0.startLBA) }, [10000, 13000 - shift, 17000 - shift], "\(shift)")
        }
    }

    func testSkipsSectorsWithoutPosition() throws {
        let disc = indexedDisc()
        disc.unreadable = IndexSet((0..<20000).filter { $0 % 7 == 3 })
        guard case .divided(let indexes) = try disc.find(track: 2, 10000, 19850) else { return XCTFail() }
        // 切り替わりのセクタそのものを読めなければ、次に読めたセクタになる
        XCTAssertEqual(indexes.map(\.startLBA), [10000, 13000, 17000].map { $0 % 7 == 3 ? $0 + 1 : $0 })
    }

    func testUnreadableOrWrongValuesAreNotShownAsIndexes() throws {
        let unreadable = indexedDisc()
        unreadable.unreadable = IndexSet(integersIn: 0..<20000)
        XCTAssertEqual(try unreadable.find(track: 2, 10000, 19850), .unreadable)

        // 末尾の 1 セクタだけが INDEX 05 に化けても、インデックスありにしない
        let glitch = indexedDisc()
        glitch.glitches[9999] = QPosition(track: 1, index: 5)
        XCTAssertEqual(try glitch.find(track: 1, 0, 10000), .single)

        // 絞り込みの途中の読み誤りで、間違った位置を出さない
        for lba: UInt32 in [14924, 14925] {
            let middle = indexedDisc()
            middle.glitches[lba] = QPosition(track: 2, index: 1)
            let scan = try middle.find(track: 2, 10000, 19850)
            XCTAssertTrue(scan == .unreadable || scan == expected, "\(scan)")
        }
    }

    func testPositionFromQData() {
        func position(_ bytes: [UInt8], isBCD: Bool = true, lba: UInt32) -> QPosition? { QPosition(Data(bytes), isBCD: isBCD, lba: lba) }
        // 00:14:00 = LBA 900
        XCTAssertEqual(position([1, 0x12, 0x10, 0, 0, 0, 0, 0, 0x14, 0, 0, 0], lba: 900), QPosition(track: 12, index: 10))
        XCTAssertEqual(position([1, 12, 10, 0, 0, 0, 0, 0, 14, 0, 0, 0], isBCD: false, lba: 900), QPosition(track: 12, index: 10))
        XCTAssertNil(position([1, 0x12, 0x10, 0, 0, 0, 0, 0, 0x14, 0, 0, 0], lba: 5000), "絶対時間が合わない")
        XCTAssertNil(position([2, 0x12, 0x10, 0, 0, 0, 0, 0, 0x14, 0, 0, 0], lba: 900), "位置情報ではない")
        XCTAssertNil(position([1, 0x1F, 0x10, 0, 0, 0, 0, 0, 0x14, 0, 0, 0], lba: 900), "BCD ではない")
        XCTAssertGreaterThan(position([1, 0xAA, 0x01, 0, 0, 0, 0, 0, 0x14, 0, 0, 0], lba: 900)!, QPosition(track: 99, index: 99))
    }

    /// ギャップ解析の流れの中で、本物の Q サブチャネルの読み方を通して見つかるか
    func testFoundDuringPregapScan() async throws {
        let events = EventBox()
        try await CDReaderEngine.scanPregaps(startLBAs: [0, 10000, 20000], leadOutLBA: 30000, bridge: IndexedQBridge(), bsdName: "disk-test") { events.append($0) }
        let results = events.all.compactMap { if case .indexesFinished(let result) = $0 { return result } else { return nil } }
        XCTAssertEqual(results, [
            IndexTrackResult(trackNumber: 1, scan: .single),
            IndexTrackResult(trackNumber: 2, scan: expected),
            IndexTrackResult(trackNumber: 3, scan: .single)
        ])
        let pregaps = events.all.compactMap { if case .trackFinished(let result) = $0 { return result.pregap.sectors } else { return nil } }
        XCTAssertEqual(pregaps, [150, 150, 150])
        XCTAssertEqual(DriveLogText.pregapScan(.indexesFinished(results[1]), trackCount: 3), [
            "  └ トラック 2 インデックス検出: 3個に分かれています。",
            "      INDEX 01: LBA 10000 〜 12999 (3000セクタ)",
            "      INDEX 02: LBA 13000 〜 16999 (4000セクタ)",
            "      INDEX 03: LBA 17000 〜 19849 (2850セクタ)"
        ])
    }
}

private final class EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [PregapScanEvent] = []
    var all: [PregapScanEvent] { lock.withLock { events } }
    func append(_ event: PregapScanEvent) { lock.withLock { events.append(event) } }
}
