//
//  SimpleDiscToFileApp.swift
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

import SwiftUI
import AppKit

// アプリのライフサイクルを制御するためのDelegate
class AppDelegate: NSObject, NSApplicationDelegate {
    var onWillTerminate: (() -> Void)?
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        // 通常のアプリケーションとして動作させ、ドックにアイコンを表示し、ウィンドウをフォアグラウンドに持ってくる
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // すべてのウィンドウが閉じられたらアプリを終了する
        return true
    }
    
    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
    }
}

@main
struct SimpleDiscToFileApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var reader = CDReaderViewModel()
    @ObservedObject private var languageSettings = LanguageSettings.shared
    
    var body: some Scene {
        WindowGroup {
            ContentView(reader: reader)
                .onAppear {
                    let readerInstance = reader
                    appDelegate.onWillTerminate = { [weak readerInstance] in
                        MainActor.assumeIsolated {
                            readerInstance?.prepareForTermination()
                        }
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .appInfo) {
                LanguageMenu(settings: languageSettings)
            }
        }
    }
}

struct ContentView: View {
    /// 「実行ログ」を画面に出すか（開発中の確認用。false でもログの記録は続ける）
    private static let showsLog = false
    
    @ObservedObject var reader: CDReaderViewModel
    @ObservedObject private var languageSettings = LanguageSettings.shared
    /// ウインドウの幅が `narrowWidth` より狭いか（境目をまたいだときだけ変わる）
    @State private var isNarrow = false
    
    /// ウインドウの幅がこれより狭いときは、可逆圧縮の設定を次の行に出す（1行に収まる最小の幅。文言の長さが違うので言語ごとに決める）
    private var narrowWidth: CGFloat {
        switch languageSettings.language {
        case .japanese: return 972
        case .english: return 1050
        }
    }
    
    var body: some View {
        VStack(spacing: 0) {
            // ヘッダー領域
            headerView
                .padding(EdgeInsets(top: 12, leading: 16, bottom: 16, trailing: 16))
                .background(Color(NSColor.windowBackgroundColor))
            
            Divider()
            
            // トラックリストまたは初期表示画面
            if reader.isDiskInserted {
                trackListView
            } else {
                emptyStateView
            }
        }
        .font(.system(size: 16))
        .frame(minWidth: 860, minHeight: 700)
        .environment(\.locale, languageSettings.language.locale)
        .alert(reader.lastErrorTitle, isPresented: $reader.isErrorPresented, presenting: reader.lastErrorMessage) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
    }
    
    // ヘッダーUI
    private var headerView: some View {
        HStack {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 30, height: 30)
                    Text(verbatim: "SimpleDiscToFile")
                        .font(.system(size: 22, weight: .bold))
                }
                
                if !reader.opticalDrives.isEmpty {
                    HStack(spacing: 8) {
                        Circle()
                            .fill((reader.selectedOpticalDrive?.hasDisc == true) ? Color.green : Color.secondary.opacity(0.5))
                            .frame(width: 8, height: 8)
                        
                        Text("接続ドライブ:")
                            .font(.system(size: 15))
                            .foregroundColor(.secondary)
                        
                        PopUpPicker(
                            selection: Binding<UInt64>(
                                get: { reader.effectiveDriveID },
                                set: { reader.selectDrive($0) }
                            ),
                            options: reader.opticalDrives.map { ($0.id, reader.driveDisplayLabel(for: $0)) },
                            fontSize: 14,
                            allowsTruncation: true,
                            widthScale: 1.2
                        )
                        .frame(maxWidth: 504, alignment: .leading)
                        .disabled(!reader.canSelectDrive)
                    }
                } else {
                    Text("光学ドライブが検出されていません")
                        .font(.system(size: 15))
                        .foregroundColor(.red)
                }
            }
            
            Spacer()
        }
    }
    
    // トラックリストUI
    private var trackListView: some View {
        VStack(spacing: 0) {

            
            // 設定領域（プレギャップ＆読み込み速度）
            VStack(alignment: .leading, spacing: 12) {
                // 幅が狭いときは、可逆圧縮の設定をまとめて次の行に出す
                let settingsLayout = isNarrow
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                    : AnyLayout(HStackLayout(spacing: 20))
                settingsLayout {
                    HStack(spacing: 20) {
                        pregapAndSpeedControls
                    }
                    losslessControls
                }
                .fixedSize()
                
                // 読み出しモード（選択肢の文が長いので、1行を使う）
                HStack(spacing: 20) {
                    readModeControls
                }
                
                // インデックスの設定（ギャップ解析でインデックスが見つかったときだけ、最後の行に表示）
                if reader.hasIndexes {
                    HStack(spacing: 20) {
                        Toggle("インデックスを表示する", isOn: $reader.showsIndexes)
                        Toggle("インデックスに分割する", isOn: $reader.splitsByIndex)
                            .disabled(!reader.canChangeSettings)
                    }
                    .font(.system(size: 14))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(Color(NSColor.controlBackgroundColor))
            .onGeometryChange(for: Bool.self) { [narrowWidth] in $0.size.width < narrowWidth } action: { isNarrow = $0 }
            
            Divider()
            
            if reader.hasUnreadablePregap {
                warningMessageView("ギャップの読み取れないトラックがありました")
                Divider()
            }
            
            if reader.isC2InfoUnavailable {
                warningMessageView("C2でも修復できないエラーが発生したかの情報の取得ができませんでした。")
                Divider()
            }
            
            // 完了表示は右下に重ねる（safeAreaInset なので、最後のトラックも表示の上までスクロールできる）
            trackListSectionView
                .safeAreaInset(edge: .bottom, alignment: .trailing, spacing: 0) {
                    if let completion = reader.ripCompletion {
                        ripCompletionView(completion)
                            .padding(16)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .animation(.easeOut(duration: 0.25), value: reader.ripCompletion)
            
            Divider()
            
            if Self.showsLog {
                logView
            }
            
            // 操作ツールバー
            HStack(spacing: 12) {
                Button(action: { reader.startEject() }) {
                    Label("イジェクト", systemImage: "eject.fill")
                        .padding(.horizontal, 4)
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .disabled(!reader.canEject)
                
                Button(action: { reader.startScan() }) {
                    Label("再スキャン", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .disabled(!reader.canRescan)
                
                Spacer()
                
                // リッピング進行中のみキャンセルボタンを表示
                if reader.isRipping {
                    Button(action: {
                        reader.cancelRipping()
                    }) {
                        Label("キャンセル", systemImage: "xmark.circle")
                            .padding(.horizontal, 4)
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                }
                
                Button(action: handleRip) {
                    if reader.isRipping {
                        Label("リッピング中...", systemImage: "arrow.down.doc.fill")
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                    } else {
                        Label("リッピング開始", systemImage: "play.fill")
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(!reader.canStartReading)
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))
        }
    }
    
    // プレギャップ・ギャップ解析・読み込み速度
    @ViewBuilder
    private var pregapAndSpeedControls: some View {
        // プレギャップ
        HStack(alignment: .center, spacing: 8) {
            Text("プレギャップ:")
                .font(.system(size: 16, weight: .semibold))
                .fixedSize()
            
            PopUpPicker(
                selection: $reader.pregapMode,
                options: reader.availablePregapModes.map { ($0, $0.displayName) },
                fontSize: 14,
                widthReservingTitles: PregapMode.allCases.map(\.displayName)
            )
            .disabled(!reader.canChangeSettings)
        }
        
        // ギャップ解析ボタン
        pregapScanButton
        
        // 読み込み速度
        HStack(alignment: .center, spacing: 8) {
            Text("速度:")
                .font(.system(size: 16, weight: .semibold))
                .fixedSize()
            
            PopUpPicker(
                selection: $reader.readSpeed,
                options: reader.supportedSpeeds.map { ($0, reader.speedLabel(for: $0)) },
                fontSize: 14
            )
            .disabled(!reader.canChangeSettings)
        }
    }
    
    // 読み出しモード。C2 非対応のドライブではエラーを検知できないので、「エラー時の処理:」は選べず、代わりに「データのチェック:」で選ぶ
    @ViewBuilder
    private var readModeControls: some View {
        HStack(alignment: .center, spacing: 8) {
            Text("エラー時の処理:")
                .font(.system(size: 16, weight: .semibold))
                .fixedSize()
            
            if reader.isDriveC2Supported {
                readModePicker
            } else {
                PopUpPicker(
                    selection: .constant(0),
                    options: [(0, localized("検知できないドライブです"))],
                    fontSize: 14
                )
                .disabled(true)
            }
        }
        
        if !reader.isDriveC2Supported {
            HStack(alignment: .center, spacing: 8) {
                Text("データのチェック:")
                    .font(.system(size: 16, weight: .semibold))
                    .fixedSize()
                
                readModePicker
            }
        }
    }
    
    private var readModePicker: some View {
        PopUpPicker(
            selection: $reader.readMode,
            options: reader.availableReadModes.map { ($0, $0.displayName(isC2Supported: reader.isDriveC2Supported)) },
            fontSize: 14
        )
        .disabled(!reader.canChangeSettings)
    }
    
    // 可逆圧縮出力オプション
    private var losslessControls: some View {
        HStack(spacing: 10) {
            Toggle(isOn: $reader.enableLosslessCompression) {
                Text("可逆圧縮で出力")
                    .font(.system(size: 17))
                    .fixedSize()
            }
            .disabled(!reader.canChangeSettings)
            
            PopUpPicker(
                selection: $reader.losslessFormat,
                options: LosslessFormat.allCases.map { ($0, $0.rawValue) },
                fontSize: 14
            )
            .disabled(!reader.canChangeLosslessFormat)
        }
    }
    
    // 実行ログ出力エリア
    private var logView: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("実行ログ", systemImage: "terminal.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.secondary)
                
                Spacer()
                
                Button(action: { reader.clearLogs() }) {
                    Text("ログクリア")
                        .font(.system(size: 13))
                }
                .buttonStyle(.borderless)
            }
            
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(reader.logEntries.joined(separator: "\n"))
                            .font(.system(size: 15, design: .monospaced))
                            .foregroundColor(.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        
                        Color.clear
                            .frame(height: 1)
                            .id("log_bottom")
                    }
                }
                .frame(height: 220)
                .padding(6)
                .background(Color(NSColor.textBackgroundColor))
                .cornerRadius(4)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color(NSColor.separatorColor), lineWidth: 1)
                )
                .onChange(of: reader.logEntries.count) { _, count in
                    if count > 0 {
                        withAnimation {
                            proxy.scrollTo("log_bottom", anchor: .bottom)
                        }
                    }
                }
            }
        }
        .padding(.horizontal)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }
    
    // ギャップ解析ボタン（解析中は「解析中止」になる）
    // ボタンは文字に合った幅のまま、表示が切り替わっても右側の項目がずれないよう、いちばん長いボタンの幅を確保する
    private var pregapScanButton: some View {
        ZStack(alignment: .leading) {
            Group {
                startPregapScanButton
                rescanPregapButton
                stopPregapScanButton
            }
            .hidden()
            
            if reader.isScanningPregap {
                stopPregapScanButton
            } else if reader.isPregapScanned {
                rescanPregapButton
            } else {
                startPregapScanButton
            }
        }
        .font(.system(size: 14))
        .buttonStyle(.bordered)
    }
    
    private var startPregapScanButton: some View {
        Button(action: { reader.startPregapScan() }) {
            Label("ギャップ解析", systemImage: "waveform.path")
        }
        .disabled(!reader.canStartPregapScan)
    }
    
    private var rescanPregapButton: some View {
        Button(action: { reader.startPregapScan() }) {
            Label("再解析", systemImage: "waveform.path")
        }
        .disabled(!reader.canStartPregapScan)
    }
    
    private var stopPregapScanButton: some View {
        Button(action: { reader.cancelPregapScan() }) {
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Text("解析中止")
            }
        }
        .tint(.red)
    }
    
    // トラックリスト表示
    private var trackListSectionView: some View {
        List {
            Section(header:
                HStack(alignment: .bottom) {
                    Text("トラックリスト")
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    HStack(alignment: .top, spacing: 16) {
                        Text("進行状況")
                            .frame(width: 80, alignment: .center)
                        Text("長さ")
                            .frame(width: 72, alignment: .trailing)
                        Text("ギャップ")
                            .frame(width: 80, alignment: .trailing)
                        VStack(spacing: 2) {
                            Text("プリエンファシス")
                                .frame(maxWidth: .infinity, alignment: .center)
                            HStack(spacing: 12) {
                                Text(verbatim: "TOC")
                                    .frame(width: 84, alignment: .center)
                                Text("先頭セクタ")
                                    .frame(width: 84, alignment: .center)
                            }
                        }
                        .frame(width: 180)
                    }
                    .font(.system(size: 14))
                    .foregroundColor(.secondary)
                }
            ) {
                ForEach(reader.tracks) { track in
                    let status = reader.trackStatus(for: track.trackNumber)
                    HStack {
                        Text(verbatim: "Track \(String(format: "%02d", track.trackNumber))")
                            .font(.system(size: 14, design: .monospaced))
                            .bold()
                            .foregroundColor(trackNumberColor(status))
                        
                        Spacer()
                        
                        // 進行状況・本編・ギャップ・プリエンファシス(TOC / 先頭セクタ) を並べて表示
                        HStack(spacing: 16) {
                            // ViewModel の状態をそのまま表示する
                            trackStatusView(status)
                                .frame(width: 80, alignment: .center)
                            Text(track.index01String)
                                .font(.system(size: 14, design: .monospaced))
                                .frame(width: 72, alignment: .trailing)
                            HStack(spacing: 4) {
                                if track.isPregapUnreadable {
                                    warningMark
                                        .help(localized("ギャップを読み取れませんでした"))
                                }
                                Text(track.index00String)
                                    .font(.system(size: 14, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
                            .frame(width: 80, alignment: .trailing)
                            HStack(spacing: 12) {
                                preEmphasisStatusView(track.tocPreEmphasis)
                                    .frame(width: 84, alignment: .center)
                                preEmphasisStatusView(track.firstSectorPreEmphasis)
                                    .frame(width: 84, alignment: .center)
                            }
                            .frame(width: 180)
                        }
                    }
                    .padding(.vertical, 4)
                    
                    ForEach(reader.showsIndexes ? track.indexes : [], id: \.number) { index in
                        indexRowView(index, in: track)
                    }
                }
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: true))
    }
    
    // トラックの中のインデックス1つ分の行（トラックの行の下に字下げして並べ、名前の右に INDEX 01 を 00:00 とした開始位置、「長さ」の列に長さを表示）
    private func indexRowView(_ index: TrackIndex, in track: TrackInfo) -> some View {
        HStack {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(verbatim: String(format: "index %02d  (", index.number))
                Text("開始位置")
                Text(verbatim: " \(index.startString(from: track.startLBA)))")
            }
            .font(.system(size: 14, design: .monospaced))
            .padding(.leading, 32)
            Spacer()
            HStack(spacing: 16) {
                Color.clear.frame(width: 80, height: 1)
                Text(index.durationString)
                    .font(.system(size: 14, design: .monospaced))
                    .frame(width: 72, alignment: .trailing)
                Color.clear.frame(width: 80, height: 1)
                Color.clear.frame(width: 180, height: 1)
            }
        }
        .foregroundColor(.secondary)
        .padding(.vertical, 2)
    }
    
    // 注意を示す黄色い丸の「!」マーク
    private var warningMark: some View {
        Image(systemName: "exclamationmark.circle.fill")
            .symbolRenderingMode(.palette)
            .foregroundStyle(.black, .yellow)
    }
    
    // 「!」マーク付きのメッセージ（トラックリストの上に表示）
    private func warningMessageView(_ message: LocalizedStringKey) -> some View {
        HStack(spacing: 6) {
            warningMark
            Text(message)
                .font(.system(size: 14, weight: .semibold))
            Spacer()
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
    }
    
    // リッピングの完了表示（右端の X でも、ほかの場所でも、クリックすると閉じる）
    private func ripCompletionView(_ completion: RipCompletion) -> some View {
        Button(action: { reader.dismissRipCompletion() }) {
            HStack(spacing: 12) {
                switch completion {
                case .allSaved:
                    Image(systemName: "checkmark.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .green)
                        .font(.system(size: 20))
                    Text("リッピングが完了しました")
                case .someFailed:
                    warningMark
                        .font(.system(size: 20))
                    Text("完了しましたが、読み込めないトラックがありました")
                }
                
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.secondary)
                    .accessibilityHidden(true)
            }
            .font(.system(size: 15, weight: .semibold))
            .foregroundColor(.primary)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(NSColor.windowBackgroundColor))
                    .shadow(color: .black.opacity(0.2), radius: 10, y: 3)
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.primary.opacity(0.07))
            }
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke((completion == .allSaved ? Color.green : .yellow).opacity(0.5), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .help(localized("クリックで閉じる"))
    }
    
    // トラック番号の文字色
    private func trackNumberColor(_ status: TrackProcessStatus) -> Color {
        switch status {
        case .reading, .analyzing: return .accentColor
        case .idle, .waiting, .done, .failed: return .primary
        }
    }
    
    // トラックの読み込み状態の表示セル
    @ViewBuilder
    private func trackStatusView(_ status: TrackProcessStatus) -> some View {
        switch status {
        case .analyzing:
            Text("解析中")
                .font(.system(size: 14))
                .foregroundColor(.accentColor)
        case .reading(let progress):
            ProgressView(value: progress)
                .progressViewStyle(.linear)
        case .done(let majoritySectorCount) where majoritySectorCount > 0:
            Image(systemName: "checkmark.circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(.black, .yellow)
                .help(localized("多数決で決めたセクタ数: \(majoritySectorCount)"))
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundColor(.red)
        case .idle, .waiting:
            Color.clear
                .frame(height: 1)
        }
    }
    
    // プリエンファシス状態の表示セル
    @ViewBuilder
    private func preEmphasisStatusView(_ status: PreEmphasisStatus) -> some View {
        switch status {
        case .present:
            Text(status.displayText)
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Color.blue)
                .cornerRadius(4)
        case .absent, .unchecked, .unavailable:
            Text(status.displayText)
                .font(.system(size: 14))
                .foregroundColor(.secondary)
        }
    }
    
    // 空ディスク表示UI
    private var emptyStateView: some View {
        VStack(spacing: 18) {
            EmptyStateAppIconView(isScanning: reader.isAutoScanning)
            
            VStack(spacing: 6) {
                Text(reader.isAutoScanning ? "ディスクを読み込み中..." : "ディスクが挿入されていません")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(reader.isAutoScanning ? .primary : .secondary)
                
                if let drive = reader.selectedOpticalDrive {
                    Text("選択中のドライブ: \(drive.displayName)")
                        .font(.system(size: 14))
                        .foregroundColor(.secondary)
                }
            }
            
            if reader.isAutoScanning {
                ProgressView()
                    .controlSize(.small)
                    .padding(.top, 2)
            } else {
                Button(action: { reader.startScan() }) {
                    Text("CDドライブをスキャン")
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 4)
            }
        }
        .frame(maxHeight: .infinity)
    }
    
    // 一括リッピング処理
    private func handleRip() {
        chooseDestination(startingAt: nil)
    }
    
    /// 保存先の選択画面を出し、選ばれたらリッピングを始める。同じ名前のファイルがあれば、始める前に確認する
    private func chooseDestination(startingAt directoryURL: URL?) {
        let panel = NSOpenPanel()
        panel.title = localized("リッピングデータの保存先を選択")
        panel.prompt = localized("ここに保存")
        panel.showsResizeIndicator = true
        panel.showsHiddenFiles = false
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true // 新規フォルダの作成を許可
        panel.allowsMultipleSelection = false
        if let directoryURL { panel.directoryURL = directoryURL }
        
        let accessoryView = NSHostingView(rootView: FileNamingView(reader: reader))
        accessoryView.frame.size = accessoryView.fittingSize
        panel.accessoryView = accessoryView
        panel.isAccessoryViewDisclosed = true // 「オプション」を押さなくても、最初から見えるようにする
        
        // runModal() で出すと、開いている間は下部の欄（SwiftUI）の選択肢やボタンが動かないため、ウィンドウのシートとして出す
        guard let window = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) else { return }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            let existing = reader.existingFileNames(in: url)
            if existing.isEmpty {
                reader.startRipping(to: url)
            } else {
                // 選択画面のシートが閉じてから出す
                DispatchQueue.main.async { confirmReplacing(existing, in: url, window: window) }
            }
        }
    }
    
    /// 同じ名前のファイルを置き換えるか確認する。「戻る」なら、同じフォルダを開いた状態で保存先の選択画面に戻る
    private func confirmReplacing(_ fileNames: [String], in url: URL, window: NSWindow) {
        makeReplaceAlert(fileNames: fileNames).beginSheetModal(for: window) { response in
            DispatchQueue.main.async {
                if response == .alertSecondButtonReturn {
                    reader.startRipping(to: url)
                } else {
                    chooseDestination(startingAt: url)
                }
            }
        }
    }
}

/// 同じ名前のファイルを置き換えるかの確認画面（1つ目のボタンが「戻る」、2つ目が「置き換える」）
@MainActor
func makeReplaceAlert(fileNames: [String]) -> NSAlert {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = localized("同じ名前のファイルがあります。置き換えますか？")
    // return キーでうっかり置き換えないよう、「戻る」を既定のボタン（1つ目）にする
    alert.addButton(withTitle: localized("戻る"))
    alert.addButton(withTitle: localized("置き換える")).hasDestructiveAction = true
    
    let listView = NSHostingView(rootView: ExistingFilesView(fileNames: fileNames))
    listView.frame.size = listView.fittingSize
    alert.accessoryView = listView
    return alert
}

/// 確認画面に出す、重複するファイルの一覧。多いときは高さを抑えてスクロールさせる
private struct ExistingFilesView: View {
    let fileNames: [String]
    
    private let rowHeight: CGFloat = 20
    /// 一度に見せる行数（半端にして、続きがあるとわかるようにする）
    private let maxVisibleRows: CGFloat = 7.5
    
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: localized("重複するファイル:"))
                .foregroundColor(.secondary)
            
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(fileNames, id: \.self) { name in
                        Text(verbatim: name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(height: rowHeight)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
            .frame(height: min(CGFloat(fileNames.count), maxVisibleRows) * rowHeight + 8)
            .background(Color(NSColor.textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor)))
        }
        .font(.system(size: 13))
        .frame(width: 300)
    }
}

/// 保存先の選択画面の下部に出す、ファイル名の設定
private struct FileNamingView: View {
    @ObservedObject var reader: CDReaderViewModel
    
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(verbatim: localized("ファイル名:"))
                
                TextField(text: $reader.fileNaming.prefix) { Text(verbatim: localized("ファイル名:")) }
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .frame(width: 220)
                
                PopUpPicker(
                    selection: $reader.fileNaming.numberStyle,
                    options: TrackFileNaming.NumberStyle.allCases.map { ($0, title(for: $0)) },
                    fontSize: 13
                )
                .fixedSize()
            }
            
            HStack(spacing: 8) {
                Text(verbatim: localized("例: \(reader.exampleFileName)"))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                
                Spacer()
                
                Button(action: { reader.fileNaming = TrackFileNaming() }) {
                    Text(verbatim: localized("既定に戻す"))
                }
                .disabled(reader.fileNaming == TrackFileNaming())
            }
        }
        .font(.system(size: 13))
        .frame(width: 500, alignment: .leading)
        .padding(12)
    }
    
    private func title(for style: TrackFileNaming.NumberStyle) -> String {
        switch style {
        case .space: return localized("(スペース)01, 02...")
        case .plain: return "01, 02..."
        case .hyphen: return "-01, -02..."
        case .underscore: return "_01, _02..."
        }
    }
}

// フォントサイズを指定できる macOS ネイティブのポップアップボタン
private struct PopUpPicker<SelectionValue: Hashable>: NSViewRepresentable {
    @Binding var selection: SelectionValue
    let options: [(value: SelectionValue, title: String)]
    let fontSize: CGFloat
    var allowsTruncation: Bool = false
    /// 選択肢が増減しても幅が変わらないよう、幅を確保しておく項目名
    var widthReservingTitles: [String] = []
    /// 項目名に合わせた幅に対する倍率（1 より大きいと、その分だけ余白をとる）
    var widthScale: CGFloat = 1
    
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        if widthScale != 1 {
            let fittingSize = nsView.intrinsicContentSize
            let scaledWidth = (fittingSize.width * widthScale).rounded()
            return CGSize(width: min(scaledWidth, proposal.width ?? scaledWidth), height: fittingSize.height)
        }
        guard !widthReservingTitles.isEmpty else { return nil }
        let sizingButton = NSPopUpButton(frame: .zero, pullsDown: false)
        sizingButton.controlSize = nsView.controlSize
        sizingButton.font = nsView.font
        sizingButton.addItems(withTitles: widthReservingTitles)
        return sizingButton.intrinsicContentSize
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection, options: options)
    }
    
    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.font = NSFont.systemFont(ofSize: fontSize)
        button.menu?.font = NSFont.systemFont(ofSize: fontSize)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .vertical)
        button.setContentCompressionResistancePriority(allowsTruncation ? .defaultLow : .required, for: .horizontal)
        button.target = context.coordinator
        button.action = #selector(Coordinator.selectionChanged(_:))
        updateMenu(on: button, coordinator: context.coordinator)
        return button
    }
    
    func updateNSView(_ nsView: NSPopUpButton, context: Context) {
        context.coordinator.selection = $selection
        context.coordinator.options = options
        
        let targetFont = NSFont.systemFont(ofSize: fontSize)
        if nsView.font != targetFont {
            nsView.font = targetFont
            nsView.menu?.font = targetFont
        }
        
        updateMenu(on: nsView, coordinator: context.coordinator)
        nsView.isEnabled = context.environment.isEnabled
    }
    
    private func updateMenu(on button: NSPopUpButton, coordinator: Coordinator) {
        let currentTitles = button.itemTitles
        let newTitles = options.map(\.title)
        if currentTitles != newTitles {
            button.removeAllItems()
            for title in newTitles {
                button.menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
            }
            button.menu?.font = NSFont.systemFont(ofSize: fontSize)
        }
        
        if let selectedIndex = options.firstIndex(where: { $0.value == selection }) {
            if button.indexOfSelectedItem != selectedIndex {
                button.selectItem(at: selectedIndex)
            }
        }
    }
    
    final class Coordinator: NSObject {
        var selection: Binding<SelectionValue>
        var options: [(value: SelectionValue, title: String)]
        
        init(selection: Binding<SelectionValue>, options: [(value: SelectionValue, title: String)]) {
            self.selection = selection
            self.options = options
        }
        
        @objc func selectionChanged(_ sender: NSPopUpButton) {
            let index = sender.indexOfSelectedItem
            guard index >= 0, index < options.count else { return }
            selection.wrappedValue = options[index].value
        }
    }
}

private struct EmptyStateAppIconView: View {
    let isScanning: Bool
    @State private var isPulsing = false

    private let rubyGlow = Color(red: 0.85, green: 0.12, blue: 0.28)

    var body: some View {
        ZStack {
            if isScanning {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                rubyGlow.opacity(isPulsing ? 0.26 : 0.08),
                                rubyGlow.opacity(0.0)
                            ],
                            center: .center,
                            startRadius: 24,
                            endRadius: 68
                        )
                    )
                    .frame(width: 136, height: 136)
                    .scaleEffect(isPulsing ? 1.08 : 0.94)
            }

            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 108, height: 108)
                .saturation(isScanning ? 1.0 : 0.78)
                .opacity(isScanning ? 1.0 : 0.88)
                .scaleEffect(isScanning && isPulsing ? 1.025 : 1.0)
        }
        .frame(width: 136, height: 120)
        .onAppear {
            updatePulseState(isScanning)
        }
        .onChange(of: isScanning) { _, newValue in
            updatePulseState(newValue)
        }
    }

    private func updatePulseState(_ scanning: Bool) {
        if scanning {
            isPulsing = false
            withAnimation(.easeInOut(duration: 1.5).repeatForever(autoreverses: true)) {
                isPulsing = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.3)) {
                isPulsing = false
            }
        }
    }
}
