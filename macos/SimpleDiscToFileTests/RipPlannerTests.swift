//
//  RipPlannerTests.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import XCTest
@testable import SimpleDiscToFile

final class RipPlannerTests: XCTestCase {

    // MARK: - effectiveReadMode

    func testEffectiveReadModeWithC2() {
        XCTAssertEqual(RipPlanner.effectiveReadMode(requested: .accurate, isC2Supported: true), .accurate)
        XCTAssertEqual(RipPlanner.effectiveReadMode(requested: .standard, isC2Supported: true), .standard)
        // C2 対応ドライブではクイックは選べないので標準に落とす
        XCTAssertEqual(RipPlanner.effectiveReadMode(requested: .quick, isC2Supported: true), .standard)
    }

    func testEffectiveReadModeWithoutC2() {
        XCTAssertEqual(RipPlanner.effectiveReadMode(requested: .quick, isC2Supported: false), .quick)
        XCTAssertEqual(RipPlanner.effectiveReadMode(requested: .standard, isC2Supported: false), .standard)
        // C2 非対応ドライブでは高精度は選べないので標準に落とす
        XCTAssertEqual(RipPlanner.effectiveReadMode(requested: .accurate, isC2Supported: false), .standard)
    }

    // MARK: - majority

    func testMajority() {
        let a = Data([1]), b = Data([2]), c = Data([3])
        XCTAssertEqual(RipPlanner.majority(a, a, b), a)
        XCTAssertEqual(RipPlanner.majority(a, b, a), a)
        XCTAssertEqual(RipPlanner.majority(b, a, a), a)
        XCTAssertNil(RipPlanner.majority(a, b, c))
    }

    // MARK: - c2SuspectOffsets

    func testC2SuspectOffsetsUsesReportedPositions() {
        XCTAssertEqual(RipPlanner.c2SuspectOffsets(reported: [3, 7], sectorCount: 50), [3, 7])
    }

    func testC2SuspectOffsetsFallsBackToWholeChunk() {
        XCTAssertEqual(RipPlanner.c2SuspectOffsets(reported: [], sectorCount: 4), [0, 1, 2, 3])
    }

    // MARK: - cacheFlushLBA

    func testCacheFlushJumpsForwardWhenRoomAhead() {
        // attempt 1 → 18000 セクタ先
        XCTAssertEqual(RipPlanner.cacheFlushLBA(around: 1000, leadOutLBA: 300_000, attempt: 1), 19_000)
        XCTAssertEqual(RipPlanner.cacheFlushLBA(around: 1000, leadOutLBA: 300_000, attempt: 2), 22_000)
    }

    func testCacheFlushJumpsBackwardNearEnd() {
        XCTAssertEqual(RipPlanner.cacheFlushLBA(around: 290_000, leadOutLBA: 300_000, attempt: 1), 272_000)
    }

    func testCacheFlushOnShortDiscPicksFartherEnd() {
        // 前にも後ろにも 18000 セクタ跳べない短いディスク
        XCTAssertEqual(RipPlanner.cacheFlushLBA(around: 1000, leadOutLBA: 10_001, attempt: 1), 10_000)
        XCTAssertEqual(RipPlanner.cacheFlushLBA(around: 9000, leadOutLBA: 10_001, attempt: 1), 0)
    }

    func testCacheFlushWithoutValidLeadOut() {
        XCTAssertNil(RipPlanner.cacheFlushLBA(around: 0, leadOutLBA: 0, attempt: 1))
        XCTAssertNil(RipPlanner.cacheFlushLBA(around: 0, leadOutLBA: 1, attempt: 1))
    }

    // MARK: - makeTrackPlans

    func testFileNames() {
        func name(_ prefix: String, _ style: TrackFileNaming.NumberStyle) -> String {
            TrackFileNaming(prefix: prefix, numberStyle: style).baseName(trackNumber: 1)
        }
        XCTAssertEqual(TrackFileNaming().baseName(trackNumber: 12), "Track 12")
        XCTAssertEqual(name("Track", .plain), "Track01")
        XCTAssertEqual(name("マーラー3番", .hyphen), "マーラー3番-01")
        XCTAssertEqual(name("Track", .underscore), "Track_01")
        XCTAssertEqual(name("AC/DC: Live", .space), "AC-DC- Live 01")
        // 先頭の文字列が空なら、どのつなぎ方でも番号だけにする
        for style in TrackFileNaming.NumberStyle.allCases {
            XCTAssertEqual(name("", style), "01")
        }
    }

    func testSplitFileNamesEndWithIndexNumber() {
        var plan = RipTrackPlan(trackNumber: 1, startLBA: 0, endLBA: 100)
        plan.splitIndexes = [TrackIndex(number: 1, startLBA: 0, sectorCount: 50), TrackIndex(number: 2, startLBA: 50, sectorCount: 50)]
        let files = plan.outputFiles(naming: TrackFileNaming(prefix: "", numberStyle: .hyphen), fileExtension: "wav")
        XCTAssertEqual(files.map(\.name), ["01-01.wav", "01-02.wav"])
    }

    func testTrackPlansKeepPregap() {
        let plans = RipPlanner.makeTrackPlans(lbas: [0, 1000, 2500, 4000], pregapSectors: [0, 150, 0], pregapMode: .keep)
        XCTAssertEqual(plans.map(\.startLBA), [0, 1000, 2500])
        XCTAssertEqual(plans.map(\.endLBA), [1000, 2500, 4000])
        XCTAssertEqual(plans.map(\.trackNumber), [1, 2, 3])
        XCTAssertTrue(plans.allSatisfy { $0.trailingPregap == nil })
    }

    func testTrackPlansRemovePregap() {
        let plans = RipPlanner.makeTrackPlans(lbas: [0, 1000, 2500, 4000], pregapSectors: [0, 150, 0], pregapMode: .removeAccurate)
        // Track 1 の末尾から Track 2 の INDEX 00 (150) を除く。Track 2 は次に INDEX 00 がないのでそのまま。最終トラックは常にリードアウトまで
        XCTAssertEqual(plans.map(\.endLBA), [850, 2500, 4000])
        XCTAssertEqual(plans[0].trailingPregap, TrailingPregap(nextTrackStartLBA: 1000, sectorCount: 150))
        XCTAssertEqual(plans[1].trailingPregap, TrailingPregap(nextTrackStartLBA: 2500, sectorCount: 0))
        XCTAssertNil(plans[2].trailingPregap)
    }

    func testTrackPlansNeverEndBeforeStart() {
        // プレギャップがトラック長より長い異常値でも、終了 LBA は開始 LBA を下回らない
        let plans = RipPlanner.makeTrackPlans(lbas: [500, 600, 900], pregapSectors: [0, 200], pregapMode: .removeAccurate)
        XCTAssertEqual(plans[0].endLBA, 500)
        XCTAssertEqual(plans[0].sectorCount, 0)
    }
}
