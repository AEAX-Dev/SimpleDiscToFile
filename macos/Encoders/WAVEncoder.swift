//
//  WAVEncoder.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import Foundation

/// 44.1kHz / 16-bit / 2ch PCM データを無圧縮 WAV（RIFF）として書き出すエンコーダ
struct WAVEncoder: AudioTrackEncoder {
    let formatName = "WAV"
    let fileExtension = "wav"
    
    func encode(pcmData: Data, to url: URL) async throws {
        let header = makeWavHeader(dataSize: pcmData.count)
        var wavData = Data(capacity: header.count + pcmData.count)
        wavData.append(header)
        wavData.append(pcmData)
        try await Task.detached(priority: .medium) {
            try wavData.write(to: url)
        }.value
    }
    
    private func makeWavHeader(dataSize: Int) -> Data {
        var header = Data()
        header.append("RIFF".data(using: .ascii)!)
        var chunkSize = UInt32(36 + dataSize)
        withUnsafeBytes(of: &chunkSize) { header.append(contentsOf: $0) }
        header.append("WAVE".data(using: .ascii)!)
        header.append("fmt ".data(using: .ascii)!)
        var subchunk1Size = UInt32(16)
        withUnsafeBytes(of: &subchunk1Size) { header.append(contentsOf: $0) }
        var audioFormat = UInt16(1) // Linear PCM
        withUnsafeBytes(of: &audioFormat) { header.append(contentsOf: $0) }
        var numChannels = UInt16(2) // Stereo
        withUnsafeBytes(of: &numChannels) { header.append(contentsOf: $0) }
        var sampleRate = UInt32(44100) // 44.1 kHz
        withUnsafeBytes(of: &sampleRate) { header.append(contentsOf: $0) }
        var byteRate = UInt32(176400) // 44100 * 2 * 2
        withUnsafeBytes(of: &byteRate) { header.append(contentsOf: $0) }
        var blockAlign = UInt16(4) // 2 channels * 2 bytes (16-bit)
        withUnsafeBytes(of: &blockAlign) { header.append(contentsOf: $0) }
        var bitsPerSample = UInt16(16) // 16-bit
        withUnsafeBytes(of: &bitsPerSample) { header.append(contentsOf: $0) }
        header.append("data".data(using: .ascii)!)
        var subchunk2Size = UInt32(dataSize)
        withUnsafeBytes(of: &subchunk2Size) { header.append(contentsOf: $0) }
        return header
    }
}
