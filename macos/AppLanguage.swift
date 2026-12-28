//
//  AppLanguage.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import SwiftUI

/// アプリの表示言語（アプリメニューの「言語」で選ぶ）
enum AppLanguage: String, CaseIterable, Identifiable {
    case japanese = "ja"
    case english = "en"

    var id: String { rawValue }

    /// メニューに出す名前（どの言語で表示中でも読めるよう、その言語自身の表記にする）
    var nativeName: String {
        switch self {
        case .japanese: return "日本語"
        case .english: return "English"
        }
    }

    var locale: Locale { Locale(identifier: rawValue) }

    /// この言語の文言が入ったバンドル（文言を同梱しない `swift test` では見つからず、キーの日本語がそのまま出る）
    fileprivate var bundle: Bundle {
        Bundle.main.path(forResource: rawValue, ofType: "lproj").flatMap(Bundle.init(path:)) ?? .main
    }

    /// 起動時の言語（「システム設定」のアプリごとの言語、なければ Mac の言語に従う）
    fileprivate static var atLaunch: AppLanguage {
        Bundle.main.preferredLocalizations.first.flatMap(AppLanguage.init) ?? .japanese
    }
}

/// いま選ばれている表示言語。変えると画面の文言がその場で切り替わる
final class LanguageSettings: ObservableObject {
    static let shared = LanguageSettings()

    @Published var language: AppLanguage {
        didSet {
            bundle = language.bundle
            // macOS が用意するメニュー（「ファイル」「終了」など）は起動時の言語で決まるため、次の起動から合わせる
            UserDefaults.standard.set([language.rawValue], forKey: "AppleLanguages")
        }
    }

    fileprivate private(set) var bundle: Bundle

    private init() {
        language = .atLaunch
        bundle = AppLanguage.atLaunch.bundle
    }
}

/// 選ばれている言語の文言を返す（View の Text に直接書いた文言は、環境の locale で切り替わるので不要）
func localized(_ key: String.LocalizationValue) -> String {
    String(localized: key, bundle: LanguageSettings.shared.bundle)
}

/// アプリメニューの「言語」
struct LanguageMenu: View {
    @ObservedObject var settings: LanguageSettings

    var body: some View {
        Picker(localized("言語"), selection: $settings.language) {
            ForEach(AppLanguage.allCases) { language in
                Text(verbatim: language.nativeName).tag(language)
            }
        }
    }
}
