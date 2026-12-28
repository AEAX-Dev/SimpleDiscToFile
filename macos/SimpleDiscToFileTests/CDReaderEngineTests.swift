//
//  CDReaderEngineTests.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import XCTest
@testable import SimpleDiscToFile

// MARK: - テスト用の偽ドライブ

/// LBA ごとに「何回目の読み出しで何が返るか」を決められる偽ドライブ。
/// 何も指定しない LBA は、LBA 番号で埋めた正常なセクタ（C2 なし）を返す。
final class FakeSectorReader: SectorReading, @unchecked Sendable {
    struct SectorResponse {
        var data: Data?
        var c2Error = false
    }

    private let lock = NSLock()
    /// LBA → 読み出し回数ごとの応答（回数が足りなければ最後の応答を繰り返す）
    private var scripted: [UInt32: [SectorResponse]] = [:]
    private var readCounts: [UInt32: Int] = [:]
    private(set) var requests: [(lba: UInt32, count: UInt32, c2: Bool)] = []
    /// false にすると、C2 を要求されても音声データだけを返す（C2 情報を取得できないドライブ）
    var returnsC2Info = true

    static func sector(_ byte: UInt8) -> Data { Data(repeating: byte, count: RipPlanner.bytesPerSector) }
    static func normalSector(lba: UInt32) -> Data { sector(UInt8(truncatingIfNeeded: lba)) }

    func script(lba: UInt32, _ responses: [SectorResponse]) {
        lock.lock(); defer { lock.unlock() }
        scripted[lba] = responses
    }

    func readSectors(lba: UInt32, count: UInt32, c2: Bool) async -> SectorReadResult? {
        lock.lock(); defer { lock.unlock() }
        requests.append((lba, count, c2))
        var data = Data()
        var c2Offsets = Set<Int>()
        for offset in 0..<Int(count) {
            let sectorLBA = lba + UInt32(offset)
            let n = readCounts[sectorLBA, default: 0]
            readCounts[sectorLBA] = n + 1
            let response: SectorResponse
            if let list = scripted[sectorLBA], !list.isEmpty {
                response = list[min(n, list.count - 1)]
            } else {
                response = SectorResponse(data: Self.normalSector(lba: sectorLBA))
            }
            guard let sectorData = response.data else { return nil }
            data.append(sectorData)
            if response.c2Error { c2Offsets.insert(offset) }
        }
        if c2 && !returnsC2Info {
            return SectorReadResult(data: data, isC2Unavailable: true)
        }
        return SectorReadResult(
            data: data,
            c2ErrorCount: c2 ? c2Offsets.count : 0,
            c2ErrorOffsets: c2 ? c2Offsets : []
        )
    }
}

/// 指定 LBA を読んだときに、読み出しを実行中のタスクをキャンセルする偽ドライブ
final class CancellingReader: SectorReading, @unchecked Sendable {
    let cancelAtLBA: UInt32
    private let inner = FakeSectorReader()
    init(cancelAtLBA: UInt32) { self.cancelAtLBA = cancelAtLBA }

    func readSectors(lba: UInt32, count: UInt32, c2: Bool) async -> SectorReadResult? {
        if lba >= cancelAtLBA {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        return await inner.readSectors(lba: lba, count: count, c2: c2)
    }
}

/// 呼ばれた内容を記録するだけのエンコーダ（ファイルは空で作る）
final class RecordingEncoder: AudioTrackEncoder, @unchecked Sendable {
    let formatName = "TEST"
    let fileExtension = "pcm"
    private let lock = NSLock()
    private(set) var encoded: [(url: URL, pcm: Data)] = []

    func encode(pcmData: Data, to url: URL) async throws {
        try pcmData.write(to: url)
        lock.lock(); encoded.append((url, pcmData)); lock.unlock()
    }
}

/// エンジンから届いたイベントを集める
final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var events: [RipEvent] = []
    /// トラックの読み出し中に起きたこと
    var trackReads: [TrackReadEvent] { events.compactMap { if case .trackRead(_, let event) = $0 { return event } else { return nil } } }
    func record(_ e: RipEvent) { lock.lock(); events.append(e); lock.unlock() }
}

private func context(start: UInt32, end: UInt32, reader: SectorReading, leadOut: UInt32 = 300_000, recorder: EventRecorder) -> TrackReadContext {
    TrackReadContext(
        plan: RipTrackPlan(trackNumber: 1, startLBA: start, endLBA: end),
        leadOutLBA: leadOut,
        reader: reader,
        report: { recorder.record(.trackRead(trackNumber: 1, event: $0)) },
        progress: { recorder.record(.trackProgress(index: 0, fraction: $0)) }
    )
}

private func expectedPCM(_ range: Range<UInt32>) -> Data {
    range.reduce(into: Data()) { $0.append(FakeSectorReader.normalSector(lba: $1)) }
}

// MARK: - 読み出し方式ごとのテスト

final class TrackReaderTests: XCTestCase {

    func testQuickReadsInChunksAndReportsProgress() async throws {
        let reader = FakeSectorReader()
        let recorder = EventRecorder()
        let outcome = try await QuickTrackReader().readTrack(context(start: 100, end: 220, reader: reader, recorder: recorder))

        XCTAssertEqual(outcome, .succeeded(pcm: expectedPCM(100..<220), stats: TrackReadStats()))
        XCTAssertEqual(reader.requests.map(\.count), [50, 50, 20])
        XCTAssertEqual(recorder.events.last, .trackProgress(index: 0, fraction: 1.0))
    }

    func testQuickFailsOnReadError() async throws {
        let reader = FakeSectorReader()
        reader.script(lba: 160, [.init(data: nil)])
        let recorder = EventRecorder()
        let outcome = try await QuickTrackReader().readTrack(context(start: 100, end: 220, reader: reader, recorder: recorder))

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(recorder.trackReads, [.readFailed(lba: 150, pass: nil)])
    }

    func testTwoPassAllMatch() async throws {
        let reader = FakeSectorReader()
        let recorder = EventRecorder()
        let outcome = try await TwoPassTrackReader().readTrack(context(start: 0, end: 60, reader: reader, recorder: recorder))
        XCTAssertEqual(outcome, .succeeded(pcm: expectedPCM(0..<60), stats: TrackReadStats()))
    }

    func testTwoPassResolvesMismatchByThirdRead() async throws {
        let reader = FakeSectorReader()
        let good = FakeSectorReader.normalSector(lba: 30)
        // 1回目だけ化ける → 2回目と3回目が一致
        reader.script(lba: 30, [.init(data: FakeSectorReader.sector(0xEE)), .init(data: good)])
        let recorder = EventRecorder()
        let outcome = try await TwoPassTrackReader().readTrack(context(start: 0, end: 60, reader: reader, recorder: recorder))

        var stats = TrackReadStats()
        stats.majorityRecoveredCount = 1
        XCTAssertEqual(outcome, .succeeded(pcm: expectedPCM(0..<60), stats: stats))
        XCTAssertEqual(recorder.trackReads, [
            .passStarted(pass: 1), .passStarted(pass: 2), .passesDiffer(lba: 30, rereadCount: 16), .rereadMatched(lba: 30)
        ])
    }

    func testTwoPassFailsWhenAllThreeDiffer() async throws {
        let reader = FakeSectorReader()
        reader.script(lba: 59, [.init(data: FakeSectorReader.sector(1)), .init(data: FakeSectorReader.sector(2)), .init(data: FakeSectorReader.sector(3))])
        let recorder = EventRecorder()
        let outcome = try await TwoPassTrackReader().readTrack(context(start: 0, end: 60, reader: reader, recorder: recorder))

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(recorder.trackReads.last, .rereadDiffers(lba: 59))
    }

    func testC2StandardAdoptsCleanRetry() async throws {
        let reader = FakeSectorReader()
        let good = FakeSectorReader.normalSector(lba: 10)
        reader.script(lba: 10, [.init(data: FakeSectorReader.sector(0xEE), c2Error: true), .init(data: good)])
        let recorder = EventRecorder()
        let outcome = try await C2VerifiedTrackReader(mode: .standard).readTrack(context(start: 0, end: 50, reader: reader, recorder: recorder))

        var stats = TrackReadStats()
        stats.c2ClearedCount = 1
        XCTAssertEqual(outcome, .succeeded(pcm: expectedPCM(0..<50), stats: stats))
    }

    func testC2StandardFallsBackToMajority() async throws {
        let reader = FakeSectorReader()
        let a = FakeSectorReader.sector(0xAA)
        // 3回とも C2 あり。1回目と3回目が一致
        reader.script(lba: 10, [.init(data: a, c2Error: true), .init(data: FakeSectorReader.sector(0xBB), c2Error: true), .init(data: a, c2Error: true)])
        let recorder = EventRecorder()
        let outcome = try await C2VerifiedTrackReader(mode: .standard).readTrack(context(start: 0, end: 50, reader: reader, recorder: recorder))

        guard case .succeeded(let pcm, let stats) = outcome else { return XCTFail("成功するはず") }
        XCTAssertEqual(stats.c2MajorityCount, 1)
        XCTAssertEqual(RipPlanner.sector(pcm, at: 10), a)
    }

    func testC2AccurateFailsWhenC2NeverClears() async throws {
        let reader = FakeSectorReader()
        reader.script(lba: 10, [.init(data: FakeSectorReader.sector(0xEE), c2Error: true)])
        let recorder = EventRecorder()
        let outcome = try await C2VerifiedTrackReader(mode: .accurate).readTrack(context(start: 0, end: 50, reader: reader, recorder: recorder))

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(recorder.trackReads, [.c2Detected(lbas: [10], mode: .accurate), .c2NotCleared(lba: 10, attempts: 3)])
        // 追加リトライ3回（チャンク読みは LBA 0 から、ダミーリードは離れた LBA なので数えない）
        let reads = reader.requests.filter { $0.lba == 10 }
        XCTAssertEqual(reads.count, 3)
    }
}

// MARK: - トラックの結果表示

final class TrackProcessStatusTests: XCTestCase {
    private func status(_ stats: TrackReadStats, isC2Supported: Bool) -> TrackProcessStatus {
        TrackProcessStatus(result: .saved(fileNames: ["Track 01.wav"], stats: stats, method: RipReadMethod(mode: .standard, isC2Supported: isC2Supported)))
    }

    func testDoneCountsMajoritySectorsInEitherReadMethod() {
        XCTAssertEqual(status(TrackReadStats(c2ClearedCount: 5, c2MajorityCount: 2), isC2Supported: true), .done(majoritySectorCount: 2))
        XCTAssertEqual(status(TrackReadStats(majorityRecoveredCount: 3), isC2Supported: false), .done(majoritySectorCount: 3))
    }

    /// 読み直しだけで直ったトラックは、多数決を含まない扱いにする
    func testRetriesWithoutMajorityAreNotCounted() {
        XCTAssertEqual(status(TrackReadStats(c2ClearedCount: 5), isC2Supported: true), .done(majoritySectorCount: 0))
    }

    func testOnlyResultsRemainAfterRipping() {
        XCTAssertTrue(TrackProcessStatus(result: .failed).isFinished)
        XCTAssertTrue(TrackProcessStatus.done(majoritySectorCount: 1).isFinished)
        XCTAssertFalse(TrackProcessStatus.waiting.isFinished)
        XCTAssertFalse(TrackProcessStatus.reading(progress: 0.5).isFinished)
    }
}

// MARK: - エンジン全体のテスト

final class CDReaderEngineTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private let quick = RipReadMethod(mode: .quick, isC2Supported: false)
    private let standardC2 = RipReadMethod(mode: .standard, isC2Supported: true)

    private func job(_ plans: [RipTrackPlan], encoder: AudioTrackEncoder) -> RipJob {
        RipJob(tracks: plans, leadOutLBA: 300_000, requestedReadMode: .standard, readSpeed: 0xFFFF, encoder: encoder, destinationURL: tempDir)
    }

    func testRipsAllTracksAndSkipsFailedOnes() async throws {
        let reader = FakeSectorReader()
        reader.script(lba: 120, [.init(data: nil)]) // Track 2 だけ読めない
        let encoder = RecordingEncoder()
        let recorder = EventRecorder()
        let plans = [
            RipTrackPlan(trackNumber: 1, startLBA: 0, endLBA: 100),
            RipTrackPlan(trackNumber: 2, startLBA: 100, endLBA: 200),
            RipTrackPlan(trackNumber: 3, startLBA: 200, endLBA: 260),
        ]

        let failed = try await CDReaderEngine(reader: reader).ripTracks(job(plans, encoder: encoder), method: quick) { recorder.record($0) }

        XCTAssertEqual(failed, [2])
        XCTAssertEqual(encoder.encoded.map { $0.url.lastPathComponent }, ["Track 01.pcm", "Track 03.pcm"])
        XCTAssertEqual(encoder.encoded[1].pcm, expectedPCM(200..<260))
        XCTAssertTrue(recorder.events.contains(.trackStarted(index: 2, plan: plans[2])))
        // 失敗トラックも進捗は 1.0 まで進める
        XCTAssertTrue(recorder.events.contains(.trackProgress(index: 1, fraction: 1.0)))
        // トラックごとの成否が届く（画面の ✓ / ✗ 表示に使う）
        let finished = recorder.events.filter { if case .trackFinished = $0 { return true } else { return false } }
        XCTAssertEqual(finished, [
            .trackFinished(index: 0, trackNumber: 1, result: .saved(fileNames: ["Track 01.pcm"], stats: TrackReadStats(), method: quick)),
            .trackFinished(index: 1, trackNumber: 2, result: .failed),
            .trackFinished(index: 2, trackNumber: 3, result: .saved(fileNames: ["Track 03.pcm"], stats: TrackReadStats(), method: quick)),
        ])
    }

    /// インデックスで分けるトラックは、分けたファイルだけを作る。つなげると元のトラックと同じになる
    func testSplitsTrackByIndex() async throws {
        let encoder = RecordingEncoder()
        let recorder = EventRecorder()
        var split = RipTrackPlan(trackNumber: 1, startLBA: 10, endLBA: 200)
        // 最後のインデックスの後ろに、除去しなかったギャップ (180〜199) が続いている
        split.splitIndexes = [
            TrackIndex(number: 1, startLBA: 10, sectorCount: 60),
            TrackIndex(number: 2, startLBA: 70, sectorCount: 1),
            TrackIndex(number: 3, startLBA: 71, sectorCount: 109),
        ]
        let plans = [split, RipTrackPlan(trackNumber: 2, startLBA: 200, endLBA: 260)]

        _ = try await CDReaderEngine(reader: FakeSectorReader()).ripTracks(job(plans, encoder: encoder), method: quick) { recorder.record($0) }

        let names = ["Track 01-01.pcm", "Track 01-02.pcm", "Track 01-03.pcm"]
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tempDir.path).sorted(), names + ["Track 02.pcm"])
        XCTAssertEqual(encoder.encoded.map(\.pcm), [expectedPCM(10..<70), expectedPCM(70..<71), expectedPCM(71..<200), expectedPCM(200..<260)])
        let finished = RipEvent.trackFinished(index: 0, trackNumber: 1, result: .saved(fileNames: names, stats: TrackReadStats(), method: quick))
        XCTAssertTrue(recorder.events.contains(finished))
        XCTAssertEqual(DriveLogText.rip(finished, job: job(plans, encoder: encoder)),
                       ["Track 1 保存完了: Track 01-01.pcm, Track 01-02.pcm, Track 01-03.pcm (クイック1パス)"])
    }

    /// 分割したファイルの書き出しに途中で失敗したら、書き終わった分も残さない
    func testFailedSplitLeavesNoFiles() async throws {
        struct FailingEncoder: AudioTrackEncoder {
            let formatName = "TEST"
            let fileExtension = "pcm"
            func encode(pcmData: Data, to url: URL) async throws {
                try pcmData.write(to: url)
                if url.lastPathComponent.contains("-02") { throw AudioEncodeError.flacEncodeFailed }
            }
        }
        var plan = RipTrackPlan(trackNumber: 1, startLBA: 0, endLBA: 100)
        plan.splitIndexes = [TrackIndex(number: 1, startLBA: 0, sectorCount: 50), TrackIndex(number: 2, startLBA: 50, sectorCount: 50)]
        do {
            _ = try await CDReaderEngine(reader: FakeSectorReader()).ripTracks(job([plan], encoder: FailingEncoder()), method: quick) { _ in }
            XCTFail("失敗するはず")
        } catch is AudioEncodeError {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tempDir.path), [])
        }
    }

    func testReportsWhenC2InfoIsUnavailable() async throws {
        let reader = FakeSectorReader()
        reader.returnsC2Info = false
        let encoder = RecordingEncoder()
        let recorder = EventRecorder()
        let plans = [
            RipTrackPlan(trackNumber: 1, startLBA: 0, endLBA: 120),
            RipTrackPlan(trackNumber: 2, startLBA: 120, endLBA: 200),
        ]

        let failed = try await CDReaderEngine(reader: reader).ripTracks(job(plans, encoder: encoder), method: standardC2) { recorder.record($0) }

        // 読み取り自体はこれまでどおり続けて、ファイルも書き出す
        XCTAssertEqual(failed, [])
        XCTAssertEqual(encoder.encoded.map(\.pcm), [expectedPCM(0..<120), expectedPCM(120..<200)])
        // 取得できなかったことは、1トラックにつき1回だけ届く
        let reads = recorder.events.filter { if case .trackRead = $0 { return true } else { return false } }
        XCTAssertEqual(reads, [
            .trackRead(trackNumber: 1, event: .c2Unavailable(lba: 0)),
            .trackRead(trackNumber: 2, event: .c2Unavailable(lba: 120)),
        ])
        // 完了の通知でも、C2 情報がなかったことがわかる
        var stats = TrackReadStats()
        stats.isC2Unavailable = true
        XCTAssertTrue(recorder.events.contains(.trackFinished(index: 0, trackNumber: 1, result: .saved(fileNames: ["Track 01.pcm"], stats: stats, method: standardC2))))
    }

    func testDoesNotReportC2UnavailableOnNormalDrive() async throws {
        let recorder = EventRecorder()
        let plans = [RipTrackPlan(trackNumber: 1, startLBA: 0, endLBA: 120)]

        _ = try await CDReaderEngine(reader: FakeSectorReader()).ripTracks(job(plans, encoder: RecordingEncoder()), method: standardC2) { recorder.record($0) }

        XCTAssertEqual(recorder.trackReads, [])
    }

    func testDoesNotReportC2UnavailableWhenDriveHasNoC2Support() async throws {
        // 事前チェックで C2 非対応と判定されたドライブでは、C2 を要求しないので通知もしない
        for mode in [ReadMode.quick, .standard] {
            let reader = FakeSectorReader()
            reader.returnsC2Info = false
            let recorder = EventRecorder()
            let plans = [RipTrackPlan(trackNumber: 1, startLBA: 0, endLBA: 120)]

            _ = try await CDReaderEngine(reader: reader).ripTracks(job(plans, encoder: RecordingEncoder()), method: RipReadMethod(mode: mode, isC2Supported: false)) { recorder.record($0) }

            XCTAssertFalse(recorder.trackReads.contains { if case .c2Unavailable = $0 { return true } else { return false } })
            XCTAssertTrue(reader.requests.allSatisfy { !$0.c2 })
        }
    }

    /// トラックの途中で「キャンセル」を押しても、保存先にある同名のファイルは消えない
    func testCancellationKeepsExistingFileAndThrows() async throws {
        let encoder = RecordingEncoder()
        let plans = [RipTrackPlan(trackNumber: 1, startLBA: 0, endLBA: 5000)]
        let existing = tempDir.appendingPathComponent("Track 01.pcm")
        try Data([1, 2, 3]).write(to: existing)

        // トラック途中（LBA 1000 を読んだ時点）でユーザーがキャンセルした状況を再現する
        let reader = CancellingReader(cancelAtLBA: 1000)
        let ripJob = job(plans, encoder: encoder)
        let method = quick
        let task = Task {
            try await CDReaderEngine(reader: reader).ripTracks(ripJob, method: method) { _ in }
        }

        do {
            _ = try await task.value
            XCTFail("キャンセルされるはず")
        } catch is CancellationError {
            XCTAssertEqual(try Data(contentsOf: existing), Data([1, 2, 3]))
            XCTAssertTrue(encoder.encoded.isEmpty)
        }
    }

    /// 同名のファイルは、読めたトラックだけ置き換わり、読み込みに失敗したトラックの分は残る。余計なファイルは残らない
    func testReplacesExistingFilesOnlyForSavedTracks() async throws {
        let reader = FakeSectorReader()
        reader.script(lba: 120, [.init(data: nil)]) // Track 2 だけ読めない
        let old = Data([1, 2, 3])
        for name in ["Track 01.pcm", "Track 02.pcm"] { try old.write(to: tempDir.appendingPathComponent(name)) }
        let plans = [
            RipTrackPlan(trackNumber: 1, startLBA: 0, endLBA: 100),
            RipTrackPlan(trackNumber: 2, startLBA: 100, endLBA: 200),
            RipTrackPlan(trackNumber: 3, startLBA: 200, endLBA: 260),
        ]

        _ = try await CDReaderEngine(reader: reader).ripTracks(job(plans, encoder: RecordingEncoder()), method: quick) { _ in }

        XCTAssertEqual(try Data(contentsOf: tempDir.appendingPathComponent("Track 01.pcm")), expectedPCM(0..<100))
        XCTAssertEqual(try Data(contentsOf: tempDir.appendingPathComponent("Track 02.pcm")), old)
        XCTAssertEqual(try Data(contentsOf: tempDir.appendingPathComponent("Track 03.pcm")), expectedPCM(200..<260))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tempDir.path).sorted(), ["Track 01.pcm", "Track 02.pcm", "Track 03.pcm"])
    }

    /// ファイルの書き出しに失敗しても、保存先にある同名のファイルは消えない
    func testEncodeFailureKeepsExistingFile() async throws {
        struct FailingEncoder: AudioTrackEncoder {
            let formatName = "TEST"
            let fileExtension = "pcm"
            func encode(pcmData: Data, to url: URL) async throws {
                try pcmData.prefix(10).write(to: url)
                throw AudioEncodeError.flacEncodeFailed
            }
        }
        let existing = tempDir.appendingPathComponent("Track 01.pcm")
        try Data([1, 2, 3]).write(to: existing)

        do {
            _ = try await CDReaderEngine(reader: FakeSectorReader()).ripTracks(job([RipTrackPlan(trackNumber: 1, startLBA: 0, endLBA: 100)], encoder: FailingEncoder()), method: quick) { _ in }
            XCTFail("失敗するはず")
        } catch is AudioEncodeError {
            XCTAssertEqual(try Data(contentsOf: existing), Data([1, 2, 3]))
        }
    }
}
