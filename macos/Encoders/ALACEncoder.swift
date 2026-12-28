//
//  ALACEncoder.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import Foundation
import AudioToolbox

/// 44.1kHz / 16-bit / 2ch PCM データを ALAC (.m4a) へエンコードするエンコーダ
struct ALACEncoder: AudioTrackEncoder {
    let formatName = "ALAC"
    let fileExtension = "m4a"
    
    func encode(pcmData: Data, to url: URL) async throws {
        try await Task.detached(priority: .medium) {
            try self.writePCMData(url: url, pcmData: pcmData)
        }.value
    }
    
    /// PCM データから直接 ALAC をエンコードしてファイルを作成する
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
        
        // 2. 出力フォーマット (ALAC)
        var outputDesc = AudioStreamBasicDescription()
        outputDesc.mSampleRate = 44100.0
        outputDesc.mFormatID = kAudioFormatAppleLossless
        outputDesc.mFormatFlags = 0
        outputDesc.mChannelsPerFrame = 2
        outputDesc.mFramesPerPacket = 0
        outputDesc.mBytesPerPacket = 0
        outputDesc.mBytesPerFrame = 0
        outputDesc.mBitsPerChannel = 16
        
        // 3. ファイル作成 (.m4a 形式で直接出力)
        var extFile: ExtAudioFileRef? = nil
        var status = ExtAudioFileCreateWithURL(
            url as CFURL,
            kAudioFileM4AType,
            &outputDesc,
            nil,
            AudioFileFlags.eraseFile.rawValue,
            &extFile
        )
        guard status == noErr, let fileRef = extFile else {
            throw AudioEncodeError.alacEncodeFailed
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
            throw AudioEncodeError.alacEncodeFailed
        }
        
        // 5. PCM データの書き込み
        let totalBytes = pcmData.count
        let totalFrames = UInt32(totalBytes / 4)
        
        try pcmData.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else {
                throw AudioEncodeError.alacEncodeFailed
            }
            
            var bufferList = AudioBufferList()
            bufferList.mNumberBuffers = 1
            bufferList.mBuffers.mNumberChannels = 2
            bufferList.mBuffers.mDataByteSize = UInt32(totalBytes)
            bufferList.mBuffers.mData = UnsafeMutableRawPointer(mutating: baseAddress)
            
            status = ExtAudioFileWrite(fileRef, totalFrames, &bufferList)
            guard status == noErr else {
                throw AudioEncodeError.alacEncodeFailed
            }
        }
    }
}
