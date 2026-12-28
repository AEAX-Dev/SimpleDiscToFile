//
//  AudioTrackEncoder.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import Foundation

/// エンコード処理で発生するエラー
enum AudioEncodeError: LocalizedError {
    case alacEncodeFailed
    case flacEncodeFailed
    
    var errorDescription: String? {
        switch self {
        case .alacEncodeFailed:
            return localized("ALAC（Apple Lossless）エンコードに失敗しました。")
        case .flacEncodeFailed:
            return localized("FLAC エンコードに失敗しました。")
        }
    }
}

/// 可逆圧縮の出力フォーマット
enum LosslessFormat: String, CaseIterable, Identifiable, Sendable {
    case alac = "ALAC"
    case flac = "FLAC"
    case flacForAudio = "FLAC (optimized for Hi-Fi)"
    
    var id: String { self.rawValue }
    
    var fileExtension: String {
        switch self {
        case .alac: return "m4a"
        case .flac, .flacForAudio: return "flac"
        }
    }
    
    var displayName: String {
        switch self {
        case .alac: return "ALAC (Apple Lossless)"
        case .flac: return "FLAC"
        case .flacForAudio: return "FLAC (optimized for Hi-Fi)"
        }
    }
    
    func makeEncoder() -> any AudioTrackEncoder {
        switch self {
        case .alac: return ALACEncoder()
        case .flac: return FLACEncoder()
        case .flacForAudio: return FLACSimpleEncoder()
        }
    }
}

/// 44.1kHz / 16-bit / 2ch リニア PCM を任意の音声ファイルへ書き出す共通プロトコル
protocol AudioTrackEncoder: Sendable {
    var formatName: String { get }
    var fileExtension: String { get }
    
    /// PCM データを指定 URL へエンコードして書き出す。
    func encode(pcmData: Data, to url: URL) async throws
}
