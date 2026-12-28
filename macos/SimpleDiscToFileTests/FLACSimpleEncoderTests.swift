//
//  FLACSimpleEncoderTests.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import XCTest
import AudioToolbox
@testable import SimpleDiscToFile

final class FLACSimpleEncoderTests: XCTestCase {

    private func makeSamplePCM(sampleCount: Int = 4410) -> Data {
        var pcm = Data()
        pcm.reserveCapacity(sampleCount * 4)
        for i in 0..<sampleCount {
            var l = Int16(truncatingIfNeeded: i * 7).littleEndian
            var r = Int16(truncatingIfNeeded: -i * 3).littleEndian
            withUnsafeBytes(of: &l) { pcm.append(contentsOf: $0) }
            withUnsafeBytes(of: &r) { pcm.append(contentsOf: $0) }
        }
        return pcm
    }

    /// FLAC ファイルから VORBIS_COMMENT の vendor 文字列を読み出すヘルパー
    private func readVorbisCommentVendor(from bytes: [UInt8]) -> String? {
        guard bytes.count >= 4, Array(bytes[0..<4]) == [0x66, 0x4C, 0x61, 0x43] else {
            return nil
        }
        var offset = 4
        while offset + 4 <= bytes.count {
            let isLast = (bytes[offset] & 0x80) != 0
            let blockType = bytes[offset] & 0x7F
            let length = (Int(bytes[offset + 1]) << 16) | (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
            offset += 4
            guard offset + length <= bytes.count else { return nil }
            if blockType == 4 {
                guard length >= 8 else { return nil }
                let vendorLen = Int(UInt32(bytes[offset])
                    | (UInt32(bytes[offset + 1]) << 8)
                    | (UInt32(bytes[offset + 2]) << 16)
                    | (UInt32(bytes[offset + 3]) << 24))
                guard 4 + vendorLen + 4 <= length else { return nil }
                return String(decoding: bytes[(offset + 4)..<(offset + 4 + vendorLen)], as: UTF8.self)
            }
            offset += length
            if isLast { break }
        }
        return nil
    }

    /// FLAC ファイルを AudioToolbox で PCM (44.1kHz / 16-bit / 2ch) にデコードするヘルパー
    private func decodeFLACToPCM(url: URL) throws -> Data {
        var extFile: ExtAudioFileRef?
        let openStatus = ExtAudioFileOpenURL(url as CFURL, &extFile)
        XCTAssertEqual(openStatus, noErr)
        guard let fileRef = extFile else {
            XCTFail("ExtAudioFileOpenURL failed")
            return Data()
        }
        defer { ExtAudioFileDispose(fileRef) }

        var clientDesc = AudioStreamBasicDescription(
            mSampleRate: 44100.0,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        let propStatus = ExtAudioFileSetProperty(
            fileRef,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &clientDesc
        )
        XCTAssertEqual(propStatus, noErr)

        var decoded = Data()
        let chunkFrames: UInt32 = 4096
        var buffer = [UInt8](repeating: 0, count: Int(chunkFrames) * 4)
        while true {
            var frameCount = chunkFrames
            let readStatus: OSStatus = buffer.withUnsafeMutableBytes { rawBuf in
                var abl = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 2,
                        mDataByteSize: UInt32(rawBuf.count),
                        mData: rawBuf.baseAddress
                    )
                )
                return ExtAudioFileRead(fileRef, &frameCount, &abl)
            }
            XCTAssertEqual(readStatus, noErr)
            if frameCount == 0 { break }
            decoded.append(contentsOf: buffer[0..<(Int(frameCount) * 4)])
        }
        return decoded
    }

    /// 書き出したファイルの先頭が「fLaC → STREAMINFO → VORBIS_COMMENT(SimpleDiscToFileEx) → PADDING(2KB, 最後) → 音声フレーム」になっていること
    func testWritesVorbisCommentAndPaddingBlockAfterStreamInfo() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: url) }

        let pcm = makeSamplePCM()
        try await FLACSimpleEncoder().encode(pcmData: pcm, to: url)
        let bytes = [UInt8](try Data(contentsOf: url))

        // "fLaC"
        XCTAssertEqual(Array(bytes[0..<4]), [0x66, 0x4C, 0x61, 0x43])

        // STREAMINFO: type 0、last フラグなし、長さ 34
        XCTAssertEqual(bytes[4], 0x00)
        XCTAssertEqual(Array(bytes[5..<8]), [0x00, 0x00, 34])

        // VORBIS_COMMENT: type 4、last フラグなし、vendor = "SimpleDiscToFileEx"、コメント 0 件
        let vcHeader = 4 + 4 + 34
        let expectedVendor = Array("SimpleDiscToFileEx".utf8)
        let expectedVCLen = 4 + expectedVendor.count + 4
        XCTAssertEqual(bytes[vcHeader], 0x04)
        XCTAssertEqual(Array(bytes[(vcHeader + 1)..<(vcHeader + 4)]), [0x00, 0x00, UInt8(expectedVCLen)])
        let vcStart = vcHeader + 4
        XCTAssertEqual(Array(bytes[vcStart..<(vcStart + 4)]), [UInt8(expectedVendor.count), 0x00, 0x00, 0x00])
        XCTAssertEqual(Array(bytes[(vcStart + 4)..<(vcStart + 4 + expectedVendor.count)]), expectedVendor)
        XCTAssertEqual(Array(bytes[(vcStart + 4 + expectedVendor.count)..<(vcStart + expectedVCLen)]), [0, 0, 0, 0])
        XCTAssertEqual(readVorbisCommentVendor(from: bytes), "SimpleDiscToFileEx")

        // PADDING: type 1、last フラグあり、長さ 2048、中身はすべて 0
        let paddingHeader = vcStart + expectedVCLen
        XCTAssertEqual(bytes[paddingHeader], 0x81)
        XCTAssertEqual(Array(bytes[(paddingHeader + 1)..<(paddingHeader + 4)]), [0x00, 0x08, 0x00])
        let paddingStart = paddingHeader + 4
        XCTAssertEqual(FLACSimpleEncoder.paddingSize, 2048)
        XCTAssertTrue(bytes[paddingStart..<(paddingStart + 2048)].allSatisfy { $0 == 0 })

        // PADDING の直後から最初の音声フレーム（同期コード 0xFFF8）
        let firstFrame = paddingStart + 2048
        XCTAssertEqual(Array(bytes[firstFrame..<(firstFrame + 2)]), [0xFF, 0xF8])

        // デコードして元の PCM と完全一致すること
        let decoded = try decodeFLACToPCM(url: url)
        XCTAssertEqual(decoded, pcm)
    }

    /// FLACEncoder（通常 FLAC）の VORBIS_COMMENT の vendor が "SimpleDiscToFile" になり、音声も正常にデコードできること
    func testFLACEncoderSetsVendorString() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: url) }

        // AudioToolbox の FLAC エンコーダは 1 ブロック分以上のサンプルが必要なので 1 秒分（44100 サンプル）を使う
        let pcm = makeSamplePCM(sampleCount: 44100)
        try await FLACEncoder().encode(pcmData: pcm, to: url)
        let bytes = [UInt8](try Data(contentsOf: url))

        XCTAssertEqual(readVorbisCommentVendor(from: bytes), "SimpleDiscToFile")

        // デコードして元の PCM と完全一致すること
        let decoded = try decodeFLACToPCM(url: url)
        XCTAssertEqual(decoded, pcm)
    }
}
