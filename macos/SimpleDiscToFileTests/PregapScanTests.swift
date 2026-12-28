//
//  PregapScanTests.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import XCTest
import CDReaderBridge
@testable import SimpleDiscToFile

/// 作り物の Q データを返すブリッジ。1 曲目は LBA 0、2 曲目は LBA 10000、3 曲目は LBA 20000 から始まり、2・3 曲目の前に 2 秒のギャップがある。
/// 読み出し方式の選択とギャップの長さを測る処理は、本物の CDReaderBridge をそのまま使う。
final class FakeQBridge: CDReaderBridge {
    static let trackStarts: [UInt32] = [0, 10000, 20000]
    static let track2Start = trackStarts[1]
    static let gapSectors: UInt32 = 150

    /// 読み取りに失敗させる LBA
    var unreadable = IndexSet()

    override func isInExclusiveSession() -> Bool { true }

    /// CDReaderBridge.m 内の、方式を指定して 1 セクタ読むメソッドを置き換える（どの方式でも同じ結果を返す）
    @objc(readQSubchannelWithMode:atLBA:)
    func fakeReadQSubchannel(mode: Int, lba: UInt32) -> Data? {
        if unreadable.contains(Int(lba)) { return nil }
        let track = UInt32(Self.trackStarts.filter { $0 == 0 || lba >= $0 - Self.gapSectors }.count)
        let index: UInt32 = lba < Self.trackStarts[Int(track) - 1] ? 0 : 1
        let absolute = lba + 150
        let bcd = { (value: UInt32) in UInt8((value / 10) << 4 | value % 10) }
        return Data([0x01, bcd(track), bcd(index), 0, 0, 0, 0,
                     bcd(absolute / 4500), bcd(absolute % 4500 / 75), bcd(absolute % 75), 0, 0])
    }

    func resolved(track: Int) -> PregapLength {
        let result = detectPregap(forTrack: UInt8(track), startLBA: Self.trackStarts[track - 1])
        return RipPlanner.resolvePregap(trackNumber: track, scan: result.map(PregapScan.init))
    }
}

final class PregapScanTests: XCTestCase {
    private let gap = Int(FakeQBridge.track2Start - FakeQBridge.gapSectors)..<Int(FakeQBridge.track2Start)

    private func resolve(track: Int, unreadable: IndexSet) -> PregapLength {
        let bridge = FakeQBridge()
        bridge.unreadable = unreadable
        return bridge.resolved(track: track)
    }

    func testReadablePregap() {
        XCTAssertEqual(resolve(track: 1, unreadable: []), PregapLength(sectors: 150, isUnreadable: false))
        XCTAssertEqual(resolve(track: 2, unreadable: []), PregapLength(sectors: 150, isUnreadable: false))
    }

    func testPartlyUnreadablePregapIsTreatedAsUnreadable() {
        let unreadable = PregapLength(sectors: 0, isUnreadable: true)
        // ギャップ全体・先頭だけ・途中だけ・末尾だけ、どれも同じ扱い
        XCTAssertEqual(resolve(track: 2, unreadable: IndexSet(integersIn: gap)), unreadable)
        XCTAssertEqual(resolve(track: 2, unreadable: IndexSet(integersIn: gap.lowerBound..<gap.lowerBound + 20)), unreadable)
        XCTAssertEqual(resolve(track: 2, unreadable: IndexSet(integer: gap.lowerBound + 70)), unreadable)
        XCTAssertEqual(resolve(track: 2, unreadable: IndexSet(integersIn: gap.upperBound - 20..<gap.upperBound)), unreadable)
    }

    func testCompletelyUnreadablePregap() {
        let all = IndexSet(integersIn: 0..<20000)
        XCTAssertEqual(resolve(track: 1, unreadable: all), PregapLength(sectors: 150, isUnreadable: true))
        XCTAssertEqual(resolve(track: 2, unreadable: all), PregapLength(sectors: 0, isUnreadable: true))
    }

    func testUnreadableSectorsInPreviousTrackDoNotMatter() {
        // 前の曲の中だけが読めず、ギャップの手前からは読めていれば、長さは正しく測れている
        let previousTrack = IndexSet(integersIn: gap.lowerBound - 100..<gap.lowerBound - 10)
        XCTAssertEqual(resolve(track: 2, unreadable: previousTrack), PregapLength(sectors: 150, isUnreadable: false))
    }

    func testNextTrackIsReadAgainAfterUnreadableTrack() {
        // 2 曲目を調べる範囲がすべて読めなくても、3 曲目は改めて読む
        let bridge = FakeQBridge()
        bridge.unreadable = IndexSet(integersIn: gap.upperBound - 600..<gap.upperBound + 10)
        XCTAssertEqual((1...3).map(bridge.resolved(track:)), [
            PregapLength(sectors: 150, isUnreadable: false),
            PregapLength(sectors: 0, isUnreadable: true),
            PregapLength(sectors: 150, isUnreadable: false),
        ])
    }

    func testUnreadableScanStartDoesNotHideReadablePregap() {
        // 2 曲目の調べ始め（前の曲の中）だけが読めず、ギャップは読めるなら、2 曲目も 3 曲目も測れる
        let bridge = FakeQBridge()
        bridge.unreadable = IndexSet(integersIn: gap.upperBound - 600..<gap.upperBound - 598)
        XCTAssertEqual((1...3).map(bridge.resolved(track:)), Array(repeating: PregapLength(sectors: 150, isUnreadable: false), count: 3))
    }

    func testBridgeReportsFactsOnly() throws {
        let bridge = FakeQBridge()
        bridge.unreadable = IndexSet(integersIn: gap)
        let result = try XCTUnwrap(bridge.detectPregap(forTrack: 2, startLBA: FakeQBridge.track2Start))
        XCTAssertEqual(result.sectorCount, 0)
        XCTAssertTrue(result.index01Found)
        XCTAssertEqual(result.unreadSectorCount, 150)
    }

    func testDriveNotOpen() {
        XCTAssertNil(CDReaderBridge().detectPregap(forTrack: 2, startLBA: 10000))
        XCTAssertEqual(RipPlanner.resolvePregap(trackNumber: 1, scan: nil), PregapLength(sectors: 150, isUnreadable: true))
        XCTAssertEqual(RipPlanner.resolvePregap(trackNumber: 2, scan: nil), PregapLength(sectors: 0, isUnreadable: true))
    }

    func testFirstTrackPregapRules() {
        // 2 秒より長ければ測った長さをそのまま使い、INDEX 01 が見つからなければ読み取れなかった扱い
        XCTAssertEqual(RipPlanner.resolvePregap(trackNumber: 1, scan: PregapScan(sectorCount: 183, isIndex01Found: true, unreadSectorCount: 0)),
                       PregapLength(sectors: 183, isUnreadable: false))
        XCTAssertEqual(RipPlanner.resolvePregap(trackNumber: 1, scan: PregapScan(sectorCount: 0, isIndex01Found: false, unreadSectorCount: 0)),
                       PregapLength(sectors: 150, isUnreadable: true))
    }
}
