//
//  FLACEncoder.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import Foundation
import AudioToolbox

/// 44.1kHz / 16-bit / 2ch PCM データを FLAC (.flac) へ直接エンコードするエンコーダ（中間 WAV なし）
struct FLACEncoder: AudioTrackEncoder {
    let formatName = "FLAC"
    let fileExtension = "flac"
    static let vendorString = "SimpleDiscToFile"
    
    func encode(pcmData: Data, to url: URL) async throws {
        try await Task.detached(priority: .medium) {
            try self.writePCMData(url: url, pcmData: pcmData)
            try FLACVorbisComment.setVendor(Self.vendorString, inFileAt: url)
        }.value
    }
    
    /// PCM データから直接 FLAC をエンコードしてファイルを作成する（圧縮率はデフォルト固定）
    private func writePCMData(url: URL, pcmData: Data) throws {
        // 1. 入力フォーマット (PCM: 44.1kHz, 16-bit, 2ch)
        var inputDesc = AudioStreamBasicDescription(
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
        
        // 2. 出力フォーマット (FLAC, 圧縮率は固定・デフォルト)
        var outputDesc = AudioStreamBasicDescription()
        outputDesc.mSampleRate = 44100.0
        outputDesc.mFormatID = kAudioFormatFLAC
        outputDesc.mFormatFlags = kAppleLosslessFormatFlag_16BitSourceData
        outputDesc.mChannelsPerFrame = 2
        outputDesc.mFramesPerPacket = 0
        outputDesc.mBytesPerPacket = 0
        outputDesc.mBytesPerFrame = 0
        outputDesc.mBitsPerChannel = 0
        
        // 3. ファイル作成 (.flac 形式で直接出力)
        var extFile: ExtAudioFileRef? = nil
        var status = ExtAudioFileCreateWithURL(
            url as CFURL,
            kAudioFileFLACType,
            &outputDesc,
            nil,
            AudioFileFlags.eraseFile.rawValue,
            &extFile
        )
        guard status == noErr, let fileRef = extFile else {
            throw AudioEncodeError.flacEncodeFailed
        }
        
        defer {
            ExtAudioFileDispose(fileRef)
        }
        
        // 4. クライアントフォーマット (入力データ仕様) を指定
        status = ExtAudioFileSetProperty(
            fileRef,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &inputDesc
        )
        guard status == noErr else {
            throw AudioEncodeError.flacEncodeFailed
        }
        
        // 5. PCM データの書き込み
        let totalBytes = pcmData.count
        let totalFrames = UInt32(totalBytes / 4)
        
        try pcmData.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else {
                throw AudioEncodeError.flacEncodeFailed
            }
            
            var bufferList = AudioBufferList()
            bufferList.mNumberBuffers = 1
            bufferList.mBuffers.mNumberChannels = 2
            bufferList.mBuffers.mDataByteSize = UInt32(totalBytes)
            bufferList.mBuffers.mData = UnsafeMutableRawPointer(mutating: baseAddress)
            
            status = ExtAudioFileWrite(fileRef, totalFrames, &bufferList)
            guard status == noErr else {
                throw AudioEncodeError.flacEncodeFailed
            }
        }
    }
}

/// FLAC の VORBIS_COMMENT メタデータブロック（vendor 文字列）を生成・更新するヘルパー
enum FLACVorbisComment {
    private static let flacMagic: [UInt8] = [0x66, 0x4C, 0x61, 0x43] // "fLaC"
    private static let blockTypeStreamInfo: UInt8 = 0
    private static let blockTypePadding: UInt8 = 1
    private static let blockTypeVorbisComment: UInt8 = 4
    private static let maxBlockPayloadLength = 0xFF_FFFF
    
    /// VORBIS_COMMENT ブロックの本体（vendor 長(LE) + vendor UTF-8 + ユーザーコメント部分）を生成する
    static func makePayload(vendor: String, trailingUserComments: Data = Data([0, 0, 0, 0])) -> [UInt8] {
        let vendorBytes = Array(vendor.utf8)
        let vendorLen = UInt32(vendorBytes.count)
        var payload = [UInt8]()
        payload.reserveCapacity(4 + vendorBytes.count + trailingUserComments.count)
        payload.append(UInt8(vendorLen & 0xFF))
        payload.append(UInt8((vendorLen >> 8) & 0xFF))
        payload.append(UInt8((vendorLen >> 16) & 0xFF))
        payload.append(UInt8((vendorLen >> 24) & 0xFF))
        payload.append(contentsOf: vendorBytes)
        payload.append(contentsOf: trailingUserComments)
        return payload
    }
    
    /// ヘッダ付きの VORBIS_COMMENT メタデータブロック（ユーザーコメント 0 件）を生成する
    static func makeBlock(vendor: String, isLast: Bool) -> [UInt8] {
        let payload = makePayload(vendor: vendor)
        let length = UInt32(payload.count)
        var block = [UInt8]()
        block.reserveCapacity(4 + payload.count)
        block.append((isLast ? 0x80 : 0x00) | blockTypeVorbisComment)
        block.append(UInt8((length >> 16) & 0xFF))
        block.append(UInt8((length >> 8) & 0xFF))
        block.append(UInt8(length & 0xFF))
        block.append(contentsOf: payload)
        return block
    }
    
    /// 既存の FLAC ファイルの VORBIS_COMMENT ブロックに vendor 文字列を設定する（未存在なら STREAMINFO 直後に追加）
    static func setVendor(_ vendor: String, inFileAt url: URL) throws {
        let readHandle: FileHandle
        do {
            readHandle = try FileHandle(forReadingFrom: url)
        } catch {
            throw AudioEncodeError.flacEncodeFailed
        }
        
        var readClosed = false
        defer {
            if !readClosed {
                try? readHandle.close()
            }
        }
        
        guard let magicData = try readHandle.read(upToCount: 4),
              Array(magicData) == flacMagic else {
            throw AudioEncodeError.flacEncodeFailed
        }
        
        var blocks: [(type: UInt8, payload: Data)] = []
        var audioFramesOffset = 4
        
        while true {
            guard let headerData = try readHandle.read(upToCount: 4), headerData.count == 4 else {
                throw AudioEncodeError.flacEncodeFailed
            }
            let h0 = headerData[headerData.startIndex]
            let h1 = headerData[headerData.startIndex + 1]
            let h2 = headerData[headerData.startIndex + 2]
            let h3 = headerData[headerData.startIndex + 3]
            
            let isLast = (h0 & 0x80) != 0
            let blockType = h0 & 0x7F
            let length = (Int(h1) << 16) | (Int(h2) << 8) | Int(h3)
            
            let payload: Data
            if length == 0 {
                payload = Data()
            } else {
                guard let data = try readHandle.read(upToCount: length), data.count == length else {
                    throw AudioEncodeError.flacEncodeFailed
                }
                payload = data
            }
            
            blocks.append((type: blockType, payload: payload))
            audioFramesOffset += 4 + length
            
            if isLast {
                break
            }
        }
        
        guard let firstBlock = blocks.first, firstBlock.type == blockTypeStreamInfo else {
            throw AudioEncodeError.flacEncodeFailed
        }
        
        if let vcIndex = blocks.firstIndex(where: { $0.type == blockTypeVorbisComment }) {
            let oldPayload = blocks[vcIndex].payload
            let trailing: Data
            if oldPayload.count >= 4 {
                let b0 = UInt32(oldPayload[oldPayload.startIndex])
                let b1 = UInt32(oldPayload[oldPayload.startIndex + 1])
                let b2 = UInt32(oldPayload[oldPayload.startIndex + 2])
                let b3 = UInt32(oldPayload[oldPayload.startIndex + 3])
                let oldVendorLen = Int(b0 | (b1 << 8) | (b2 << 16) | (b3 << 24))
                let commentsStart = 4 + oldVendorLen
                if commentsStart + 4 <= oldPayload.count {
                    trailing = oldPayload.subdata(in: commentsStart..<oldPayload.count)
                } else {
                    trailing = Data([0, 0, 0, 0])
                }
            } else {
                trailing = Data([0, 0, 0, 0])
            }
            blocks[vcIndex].payload = Data(makePayload(vendor: vendor, trailingUserComments: trailing))
        } else {
            blocks.insert((type: blockTypeVorbisComment, payload: Data(makePayload(vendor: vendor))), at: 1)
        }
        
        let newHeaderSize = 4 + blocks.reduce(0) { $0 + 4 + $1.payload.count }
        let delta = newHeaderSize - audioFramesOffset
        
        // PADDING ブロックでサイズ差を吸収できれば先頭の上書きだけで済ませる
        var canWriteInPlace = (delta == 0)
        if !canWriteInPlace, let padIndex = blocks.firstIndex(where: { $0.type == blockTypePadding }) {
            let newPadSize = blocks[padIndex].payload.count - delta
            if newPadSize >= 0 && newPadSize <= maxBlockPayloadLength {
                blocks[padIndex].payload = Data(repeating: 0, count: newPadSize)
                canWriteInPlace = true
            }
        }
        
        var newHeader = Data()
        newHeader.reserveCapacity(4 + blocks.reduce(0) { $0 + 4 + $1.payload.count })
        newHeader.append(contentsOf: flacMagic)
        
        for (index, block) in blocks.enumerated() {
            guard block.payload.count <= maxBlockPayloadLength else {
                throw AudioEncodeError.flacEncodeFailed
            }
            let isLast = (index == blocks.count - 1)
            let length = UInt32(block.payload.count)
            newHeader.append((isLast ? 0x80 : 0x00) | (block.type & 0x7F))
            newHeader.append(UInt8((length >> 16) & 0xFF))
            newHeader.append(UInt8((length >> 8) & 0xFF))
            newHeader.append(UInt8(length & 0xFF))
            newHeader.append(block.payload)
        }
        
        if canWriteInPlace {
            try readHandle.close()
            readClosed = true
            let writeHandle = try FileHandle(forUpdating: url)
            defer { try? writeHandle.close() }
            try writeHandle.seek(toOffset: 0)
            try writeHandle.write(contentsOf: newHeader)
            return
        }
        
        // ヘッダ長が変わる場合は一時ファイルへ書き出して置換する
        let tempURL = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: tempURL.path, contents: nil) else {
            throw AudioEncodeError.flacEncodeFailed
        }
        
        do {
            let tempHandle = try FileHandle(forWritingTo: tempURL)
            do {
                try tempHandle.write(contentsOf: newHeader)
                while let chunk = try readHandle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                    try tempHandle.write(contentsOf: chunk)
                }
                try tempHandle.close()
            } catch {
                try? tempHandle.close()
                throw error
            }
            
            try readHandle.close()
            readClosed = true
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tempURL)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw AudioEncodeError.flacEncodeFailed
        }
    }
}
