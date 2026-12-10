import SwiftUI

// Adv. メニュー。
//   ・EDIT 中の右パネルにある「Adv.」を押すと開く。レーンは右端を固定したまま、左端が右へ動いて横に縮み、
//     再生ボタン(シークバー)とレーンの間にこのメニューが現れる
//   ・プラグインは縦にスクロールして並ぶ。押すとそのプラグインの Run() を実行する
//   ・一番下の「プラグイン(lua)を読み込む」で、.lua / .zip / 画像を追加できる (複数選択可・次回起動時も残る)。
//     「フォルダごと読み込む」は、フォルダの中の .lua と画像をまとめて入れる (1 つずつ選ばなくてよい)

struct AdvPanel: View {
    /// メニューを開いたときの幅の初期値 (レーンはこの分だけ細くなる)。
    /// 実際の幅は state.advPanelWidth (SETTING の「プラグインメニューの幅」で変更でき、保存される)
    static let width: CGFloat = 196

    let state: EditorState
    @ObservedObject private var store = PluginStore.shared
    @ObservedObject private var pluginSettings = PluginSettingsStore.shared

    /// 小さい文字の拡大率 (SETTING の「小さい文字の大きさ」。iPhone 表示のときだけ 1 より大きい)
    private var textBoost: CGFloat { state.smallTextBoost }
    private var isCompact: Bool { state.compactLayout }
    private var rowTextBoost: CGFloat { isCompact ? max(textBoost, 1.35) : textBoost }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(Color.white.opacity(0.2)).frame(height: 1)
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(spacing: isCompact ? 10 : 6) {
                    ForEach(store.items) { item in
                        row(item)
                    }
                }
                .padding(isCompact ? 10 : 8)
            }
            if !state.pluginLog.isEmpty {
                logView
            }
            Rectangle().fill(Color.white.opacity(0.2)).frame(height: 1)
            importButton
        }
        .frame(width: CGFloat(state.advPanelWidth))
        .frame(maxHeight: .infinity)
        .background(Color(white: 0.06))
        .overlay(Rectangle().fill(Color.white.opacity(0.3)).frame(width: 1), alignment: .trailing)
        .onChange(of: state.advOpen) { _, open in
            if open { store.reload() }      // Files アプリで Plugins フォルダをいじったあと、開いたときに読み直す
        }
    }

    // MARK: - 部品

    private var header: some View {
        HStack(spacing: 6) {
            // 小さい文字を 300% まで大きくしても、ヘッダーの中で押し合わないように、「Lua plugins」は先に縮めてよい
            Text("Adv.")
                .font(.system(size: 13 * textBoost, weight: .bold, design: .monospaced))
                .foregroundColor(Color.laneCyan)
                .lineLimit(1)
            Text("Lua plugins")
                .font(.system(size: 9 * textBoost))
                .foregroundColor(Color.white.opacity(0.5))
                .lineLimit(1)
                .minimumScaleFactor(0.4)
            Spacer(minLength: 0)
            if state.pluginRunning {
                ProgressView()
                    .scaleEffect(0.6)
                Button {
                    state.stopPlugin()
                } label: {
                    Text("停止")
                        .font(.system(size: 11 * textBoost, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.red.opacity(0.7)))
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    withAnimation(.easeInOut(duration: 0.22)) { state.advOpen = false }
                } label: {
                    Text("✕")
                        .font(.system(size: 14 * textBoost, weight: .bold))
                        .foregroundColor(Color.white.opacity(0.8))
                        .frame(width: 28 * headerScale, height: 28 * headerScale)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 36 * headerScale)
    }

    /// ヘッダーの高さ・✕ の大きさの倍率。小さい文字が 150% (初期値) までは従来のまま、それより大きくしたときだけ文字に合わせて広げる
    private var headerScale: CGFloat { max(1, textBoost / 1.5) }

    @ViewBuilder
    private func row(_ item: PluginItem) -> some View {
        let isActive = state.activePluginID == item.id
        // 操作型は、実行中のプラグイン (Run) が無ければ、いつでも ON/OFF できる。Run 型は、何も実行していないときだけ
        let runnable = item.isRunnable && !state.pluginRunning
        let hasSettings = PluginSettingsStore.supportsSettings(pluginID: item.id)
        let isCustomized = hasSettings && pluginSettings.isCustomized(pluginID: item.id)
        HStack(spacing: 0) {
            Button {
                if item.isInteractive {
                    state.toggleInteractivePlugin(item)
                } else {
                    state.runPlugin(item)
                }
            } label: {
                HStack(spacing: isCompact ? 10 : 8) {
                    if let name = item.info?.icon, !name.isEmpty,
                       let ui = PluginImageCache.shared.image(dir: item.baseDir, name: name) {
                        Image(uiImage: ui)
                            .resizable()
                            .scaledToFit()
                            .frame(width: isCompact ? 44 : 30, height: isCompact ? 44 : 30)
                    }
                    VStack(alignment: .leading, spacing: isCompact ? 4 : 2) {
                        Text(item.title)
                            .font(.system(size: 13 * rowTextBoost, weight: .semibold))
                            .foregroundColor(item.hasError ? Color.red.opacity(0.9) : Color.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text(item.subtitle)
                            .font(.system(size: 9 * rowTextBoost, design: .monospaced))
                            .foregroundColor(Color.white.opacity(0.5))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 0)
                    if isActive {
                        Text("ON")
                            .font(.system(size: 10 * rowTextBoost, weight: .bold, design: .monospaced))
                            .foregroundColor(.black)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color.laneCyan))
                    }
                }
                .frame(maxWidth: .infinity, minHeight: isCompact ? 76 : nil, alignment: .leading)
                .padding(.leading, isCompact ? 12 : 9)
                .padding(.trailing, hasSettings ? (isCompact ? 6 : 4) : (isCompact ? 12 : 9))
                .padding(.vertical, isCompact ? 13 : 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!runnable)

            if hasSettings {
                Rectangle()
                    .fill(Color.white.opacity(0.14))
                    .frame(width: 1)
                    .padding(.vertical, isCompact ? 10 : 6)
                Button {
                    state.pluginSettingsItem = item
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: isCompact ? 15 : 12, weight: .medium))
                        .foregroundColor(isCustomized ? Color.laneCyan : Color.white.opacity(0.65))
                        .frame(width: isCompact ? 36 : 28)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(state.pluginRunning)
                .accessibilityLabel("\(item.title) の設定")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(RoundedRectangle(cornerRadius: isCompact ? 10 : 7).fill(isActive ? Color.laneCyan.opacity(0.18) : Color.white.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: isCompact ? 10 : 7).stroke(isActive ? Color.laneCyan : Color.white.opacity(0.25), lineWidth: isActive ? 2 : 1))
        .opacity(runnable || item.info == nil ? 1.0 : 0.5)
        .contextMenu {
            if !item.isBuiltin {
                Button(role: .destructive) {
                    store.remove(item)
                } label: {
                    Label("削除", systemImage: "trash")
                }
            }
        }
    }

    private var logView: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("出力")
                    .font(.system(size: 9 * textBoost, weight: .bold))
                    .foregroundColor(Color.white.opacity(0.55))
                Spacer()
                Button {
                    state.pluginLog = ""
                } label: {
                    Text("消す")
                        .font(.system(size: 9 * textBoost))
                        .foregroundColor(Color.laneCyan)
                }
                .buttonStyle(.plain)
            }
            ScrollView(.vertical) {
                Text(state.pluginLog)
                    .font(.system(size: 10 * textBoost, design: .monospaced))
                    .foregroundColor(Color.white.opacity(0.85))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 72)
        }
        .padding(8)
        .background(Color.white.opacity(0.05))
    }

    private var importButton: some View {
        VStack(spacing: 6) {
            importButtonLabel("プラグイン(lua)を読み込む") { openFilePicker() }
            importButtonLabel("フォルダごと読み込む") { openFolderPicker() }
            Text("ファイルは右上の「選択」を押すと、複数まとめて選べます。画像だけを後から足すこともできます")
                .font(.system(size: 9 * min(textBoost, 1.5)))
                .foregroundColor(Color.white.opacity(0.45))
                .multilineTextAlignment(.leading)
                .lineLimit(4)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(8)
    }

    private func importButtonLabel(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12 * rowTextBoost, weight: .semibold))
                .multilineTextAlignment(.center)
                .foregroundColor(Color.laneCyan)
                .frame(maxWidth: .infinity, minHeight: isCompact ? 56 : nil)
                .padding(.vertical, isCompact ? 14 : 10)
                .background(RoundedRectangle(cornerRadius: isCompact ? 10 : 7).fill(Color.white.opacity(0.07)))
                .overlay(RoundedRectangle(cornerRadius: isCompact ? 10 : 7).stroke(Color.laneCyan, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(state.pluginRunning)
    }

    /// 「ファイル」アプリを開いて、プラグイン (.lua / .zip / 画像) を選ばせる
    private func openFilePicker() {
        PluginFilePicker.present { urls in
            if urls.isEmpty { return }
            store.importFiles(urls) { summary in
                state.pluginDialog = PluginDialog(kind: .message, title: "プラグインの読み込み", message: summary)
            }
        }
    }

    /// 「ファイル」アプリでフォルダを選ばせて、中の .lua / .zip / 画像をまとめて取り込む
    private func openFolderPicker() {
        PluginFilePicker.presentFolder { urls in
            if urls.isEmpty { return }
            store.importFiles(urls) { summary in
                state.pluginDialog = PluginDialog(kind: .message, title: "プラグインの読み込み", message: summary)
            }
        }
    }
}

// MARK: - プラグインが出すダイアログ (ShowMessage / GetUserInput / GetUserOption / ShowImagePreview / エラー表示)

/// 画面全体の上に重ねる。出ている間はほかの操作を受けない (プラグインはここで答えを待っている)
struct PluginDialogLayer: View {
    let state: EditorState
    let keyboard: KeyboardObserver

    var body: some View {
        if let d = state.pluginDialog {
            if d.kind == .imagePreview {
                // ShowImagePreview: 画像のプレビュー + 長さ / 分割数 / しきい値 / 反転 (PluginImagePreview.swift)
                PluginImagePreviewCard(state: state, dialog: d)
                    .id(d.id)
            } else if d.kind == .scrollInput {
                // AddScroll 用: 始点scroll / 終点scroll / 個数 の3欄専用数値ダイアログ
                PluginScrollInputCard(state: state, dialog: d, keyboard: keyboard)
                    .id(d.id)
            } else {
                PluginDialogCard(state: state, dialog: d, keyboard: keyboard)
                    .id(d.id)
            }
        } else if let item = state.pluginSettingsItem {
            PluginSettingsDialogCard(state: state, item: item, keyboard: keyboard)
                .id(item.id)
        }
    }
}

struct PluginDialogCard: View {
    let state: EditorState
    let dialog: PluginDialog
    let keyboard: KeyboardObserver
    @State private var text: String
    @FocusState private var focused: Bool

    init(state: EditorState, dialog: PluginDialog, keyboard: KeyboardObserver) {
        self.state = state
        self.dialog = dialog
        self.keyboard = keyboard
        _text = State(initialValue: dialog.defaultText)
    }

    var body: some View {
        GeometryReader { proxy in
            let bottomOverlap: CGFloat = {
                guard keyboard.overlapHeight > 0 else { return 0 }
                if let kbMinY = keyboard.keyboardMinY {
                    return max(0, proxy.frame(in: .global).maxY - kbMinY)
                }
                return keyboard.overlapHeight
            }()
            let availableH = max(120, proxy.size.height - bottomOverlap - 24)

            ZStack(alignment: .top) {
                Color.black.opacity(0.55)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {}
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 12) {
                        Text(dialog.title)
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(Color.laneCyan)
                            .multilineTextAlignment(.center)
                        if !dialog.message.isEmpty {
                            ScrollView(.vertical) {
                                Text(dialog.message)
                                    .font(.system(size: 14))
                                    .foregroundColor(.white)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: bottomOverlap > 0 ? 90 : 170)
                        }
                        if dialog.kind == .input {
                            TextField("", text: $text)
                                .textFieldStyle(.roundedBorder)
                                .focused($focused)
                                .onSubmit { state.resolvePluginDialog(text) }
                                .onAppear { focused = true }
                        }
                        if dialog.kind == .choice {
                            // GetUserOption: 選択肢の一覧 (多いときは縦にスクロール)。押したものの番号 (0 始まり) を答えにする
                            ScrollView(.vertical) {
                                VStack(spacing: 6) {
                                    ForEach(0..<dialog.options.count, id: \.self) { i in
                                        Button {
                                            state.resolvePluginDialog(String(i))
                                        } label: {
                                            Text(dialog.options[i])
                                                .font(.system(size: 14, weight: .semibold))
                                                .foregroundColor(.white)
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 9)
                                                .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.1)))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .frame(maxHeight: 300)
                        }
                        HStack(spacing: 12) {
                            if dialog.kind == .input || dialog.kind == .choice {
                                Button("キャンセル") { state.resolvePluginDialog(nil) }
                                    .buttonStyle(.bordered)
                            }
                            if dialog.kind != .choice {
                                Button("OK") {
                                    state.resolvePluginDialog(dialog.kind == .input ? text : "")
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                    }
                    .padding(16)
                }
                .frame(maxWidth: 420, maxHeight: availableH)
                .fixedSize(horizontal: false, vertical: true)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.12)))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.35), lineWidth: 1))
                .padding(.top, bottomOverlap > 0 ? 12 : 24)
                .padding(.horizontal, 16)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
    }
}


// MARK: - AddScroll 用 3項目専用数値ダイアログ

struct PluginScrollInputCard: View {
    let state: EditorState
    let dialog: PluginDialog
    let keyboard: KeyboardObserver

    @State private var startText: String
    @State private var endText: String
    @State private var countText: String
    @State private var errorMessage: String = ""

    private let scrollPresets = ["0", "0.5", "1", "2"]
    private let countPresets = ["2", "4", "8", "16", "32"]

    init(state: EditorState, dialog: PluginDialog, keyboard: KeyboardObserver) {
        self.state = state
        self.dialog = dialog
        self.keyboard = keyboard
        let parts = Self.splitInitial(dialog.defaultText)
        _startText = State(initialValue: parts.0)
        _endText = State(initialValue: parts.1)
        _countText = State(initialValue: parts.2)
    }

    private static func splitInitial(_ raw: String) -> (String, String, String) {
        let half = raw.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? raw
        let normalized = half
            .replacingOccurrences(of: "、", with: " ")
            .replacingOccurrences(of: ",", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        let tokens = normalized.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let s = tokens.count >= 1 ? tokens[0] : "1"
        let e = tokens.count >= 2 ? tokens[1] : "0.5"
        let c = tokens.count >= 3 ? tokens[2] : "8"
        return (s, e, c)
    }

    private static func normalizeNumeric(_ raw: String) -> String {
        let half = raw.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? raw
        return half
            .replacingOccurrences(of: "ー", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 小数または分数 (例: "-1/2") を数値として検証する
    private static func parseScrollValue(_ raw: String) -> (value: Double, normalizedText: String)? {
        let s = normalizeNumeric(raw)
        guard !s.isEmpty else { return nil }
        if s.contains("/") {
            let parts = s.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let lhsStr = parts[0].trimmingCharacters(in: .whitespaces)
            let rhsStr = parts[1].trimmingCharacters(in: .whitespaces)
            guard !lhsStr.isEmpty, !rhsStr.isEmpty,
                  let lhs = Double(lhsStr), let rhs = Double(rhsStr),
                  lhs.isFinite, rhs.isFinite, rhs != 0 else { return nil }
            let val = lhs / rhs
            guard val.isFinite else { return nil }
            return (val, s)
        }
        guard let val = Double(s), val.isFinite else { return nil }
        return (val, s)
    }

    private static func parseCount(_ raw: String) -> Int? {
        let s = normalizeNumeric(raw)
        guard !s.isEmpty, let v = Int(s), (1...10000).contains(v) else { return nil }
        return v
    }

    private static func toggleSign(_ raw: String) -> String {
        let s = normalizeNumeric(raw)
        if s.isEmpty { return "-" }
        if s.hasPrefix("-") { return String(s.dropFirst()) }
        if s.hasPrefix("+") { return "-" + String(s.dropFirst()) }
        return "-" + s
    }

    var body: some View {
        GeometryReader { proxy in
            let bottomOverlap: CGFloat = {
                guard keyboard.overlapHeight > 0 else { return 0 }
                if let kbMinY = keyboard.keyboardMinY {
                    return max(0, proxy.frame(in: .global).maxY - kbMinY)
                }
                return keyboard.overlapHeight
            }()
            let availableH = max(140, proxy.size.height - bottomOverlap - 24)

            ZStack(alignment: .top) {
                Color.black.opacity(0.55)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {}
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(spacing: 4) {
                            Text(dialog.title)
                                .font(.system(size: 15, weight: .bold))
                                .foregroundColor(Color.laneCyan)
                                .frame(maxWidth: .infinity, alignment: .center)
                            if !dialog.message.isEmpty {
                                Text(dialog.message)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundColor(Color.white.opacity(0.75))
                                    .frame(maxWidth: .infinity, alignment: .center)
                            }
                        }

                        // 1) 始点 scroll
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("始点 scroll")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundColor(.white)
                                Spacer(minLength: 0)
                                Button("±") {
                                    startText = Self.toggleSign(startText)
                                    errorMessage = ""
                                }
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 3)
                                .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.14)))
                                .buttonStyle(.plain)
                            }
                            TextField("1", text: $startText)
                                .keyboardType(.numbersAndPunctuation)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: startText) { _, _ in errorMessage = "" }
                            presetRow(scrollPresets, current: Self.normalizeNumeric(startText)) { val in
                                startText = val
                                errorMessage = ""
                            }
                        }

                        // 始点・終点の入れ替えボタン
                        HStack {
                            Spacer(minLength: 0)
                            Button {
                                let tmp = startText
                                startText = endText
                                endText = tmp
                                errorMessage = ""
                            } label: {
                                Label("始点と終点を入れ替え", systemImage: "arrow.up.arrow.down")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(Color.laneCyan)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.laneCyan.opacity(0.14)))
                            }
                            .buttonStyle(.plain)
                            Spacer(minLength: 0)
                        }

                        // 2) 終点 scroll
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("終点 scroll")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundColor(.white)
                                Spacer(minLength: 0)
                                Button("±") {
                                    endText = Self.toggleSign(endText)
                                    errorMessage = ""
                                }
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 3)
                                .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.14)))
                                .buttonStyle(.plain)
                            }
                            TextField("0.5", text: $endText)
                                .keyboardType(.numbersAndPunctuation)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: endText) { _, _ in errorMessage = "" }
                            presetRow(scrollPresets, current: Self.normalizeNumeric(endText)) { val in
                                endText = val
                                errorMessage = ""
                            }
                        }

                        // 3) 個数
                        VStack(alignment: .leading, spacing: 6) {
                            Text("個数（始点〜終点）")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.white)
                            HStack(spacing: 8) {
                                Button("−") {
                                    let cur = Self.parseCount(countText) ?? 2
                                    countText = String(max(1, cur - 1))
                                    errorMessage = ""
                                }
                                .font(.system(size: 16, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 34, height: 32)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.14)))
                                .buttonStyle(.plain)

                                TextField("8", text: $countText)
                                    .keyboardType(.numberPad)
                                    .textFieldStyle(.roundedBorder)
                                    .onChange(of: countText) { _, _ in errorMessage = "" }

                                Button("+") {
                                    let cur = Self.parseCount(countText) ?? 1
                                    countText = String(min(10000, cur + 1))
                                    errorMessage = ""
                                }
                                .font(.system(size: 16, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 34, height: 32)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.14)))
                                .buttonStyle(.plain)
                            }
                            presetRow(countPresets, current: Self.normalizeNumeric(countText)) { val in
                                countText = val
                                errorMessage = ""
                            }
                        }

                        if !errorMessage.isEmpty {
                            Text(errorMessage)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(Color.red.opacity(0.95))
                        }

                        HStack(spacing: 12) {
                            Spacer(minLength: 0)
                            Button("キャンセル") {
                                state.resolvePluginDialog(nil)
                            }
                            .buttonStyle(.bordered)
                            Button("配置する") {
                                submit()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(.top, 2)
                    }
                    .padding(16)
                }
                .frame(maxWidth: 420, maxHeight: availableH)
                .fixedSize(horizontal: false, vertical: true)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.12)))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.35), lineWidth: 1))
                .padding(.top, bottomOverlap > 0 ? 12 : 24)
                .padding(.horizontal, 16)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
    }

    private func presetRow(_ presets: [String], current: String, onSelect: @escaping (String) -> Void) -> some View {
        HStack(spacing: 6) {
            ForEach(presets, id: \.self) { value in
                let selected = current == value
                Button {
                    onSelect(value)
                } label: {
                    Text(value)
                        .font(.system(size: 11, weight: selected ? .bold : .medium, design: .monospaced))
                        .foregroundColor(selected ? .black : .white.opacity(0.85))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 5).fill(selected ? Color.laneCyan : Color.white.opacity(0.1)))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func submit() {
        guard let start = Self.parseScrollValue(startText) else {
            errorMessage = "始点 scroll は数値または分数（例: 1, -0.5, 1/2）で入力してください"
            return
        }
        guard let end = Self.parseScrollValue(endText) else {
            errorMessage = "終点 scroll は数値または分数（例: 0.5, 0, -1）で入力してください"
            return
        }
        guard let count = Self.parseCount(countText) else {
            errorMessage = "個数は 1〜10000 の整数で入力してください"
            return
        }
        state.resolvePluginDialog("\(start.normalizedText), \(end.normalizedText), \(count)")
    }
}

// MARK: - 内蔵プラグイン設定ダイアログ (quad_InOut / quad_OutIn)

struct PluginSettingsDialogCard: View {
    let state: EditorState
    let item: PluginItem
    let keyboard: KeyboardObserver

    @State private var beatDenomText: String
    @State private var minIntervalText: String
    @State private var errorMessage: String = ""

    private let beatDenomPresets = ["192", "288", "1048576"]
    private let minIntervalPresets = ["0", "1/128", "1/96", "1/64", "1/48"]

    init(state: EditorState, item: PluginItem, keyboard: KeyboardObserver) {
        self.state = state
        self.item = item
        self.keyboard = keyboard
        let current = PluginSettingsStore.shared.quadEaseSettings(for: item.id)
        _beatDenomText = State(initialValue: String(current.beatDenom))
        _minIntervalText = State(initialValue: current.normalizedMinIntervalText)
    }

    var body: some View {
        GeometryReader { proxy in
            let bottomOverlap: CGFloat = {
                guard keyboard.overlapHeight > 0 else { return 0 }
                if let kbMinY = keyboard.keyboardMinY {
                    return max(0, proxy.frame(in: .global).maxY - kbMinY)
                }
                return keyboard.overlapHeight
            }()
            let availableH = max(120, proxy.size.height - bottomOverlap - 24)

            ZStack(alignment: .top) {
                Color.black.opacity(0.55)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        state.pluginSettingsItem = nil
                    }
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("\(item.title) の設定")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(Color.laneCyan)
                            .frame(maxWidth: .infinity, alignment: .center)

                        VStack(alignment: .leading, spacing: 6) {
                            Text("BEAT_DENOM")
                                .font(.system(size: 13, weight: .bold, design: .monospaced))
                                .foregroundColor(.white)
                            Text("拍の分割精度（正の整数 / 初期値: \(QuadEaseSettings.defaultBeatDenom)）")
                                .font(.system(size: 11))
                                .foregroundColor(Color.white.opacity(0.6))
                            TextField("1048576", text: $beatDenomText)
                                .keyboardType(.numberPad)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: beatDenomText) { _, _ in errorMessage = "" }
                            presetRow(beatDenomPresets, current: QuadEaseSettings.normalizeNumericInput(beatDenomText)) { val in
                                beatDenomText = val
                                errorMessage = ""
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("MIN_INTERVAL")
                                .font(.system(size: 13, weight: .bold, design: .monospaced))
                                .foregroundColor(.white)
                            Text("間引く最小間隔（分数・小数どちらでも可 / 0 で間引きなし / 初期値: \(QuadEaseSettings.defaultMinIntervalText)）")
                                .font(.system(size: 11))
                                .foregroundColor(Color.white.opacity(0.6))
                            TextField("1/48", text: $minIntervalText)
                                .keyboardType(.numbersAndPunctuation)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: minIntervalText) { _, _ in errorMessage = "" }
                            presetRow(minIntervalPresets, current: QuadEaseSettings.normalizeNumericInput(minIntervalText)) { val in
                                minIntervalText = val
                                errorMessage = ""
                            }
                        }

                        if !errorMessage.isEmpty {
                            Text(errorMessage)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(Color.red.opacity(0.95))
                        }

                        HStack(spacing: 10) {
                            Button("初期値に戻す") {
                                beatDenomText = String(QuadEaseSettings.defaultBeatDenom)
                                minIntervalText = QuadEaseSettings.defaultMinIntervalText
                                errorMessage = ""
                            }
                            .font(.system(size: 12))
                            .foregroundColor(Color.white.opacity(0.75))
                            .buttonStyle(.plain)

                            Spacer(minLength: 0)

                            Button("キャンセル") {
                                state.pluginSettingsItem = nil
                            }
                            .buttonStyle(.bordered)

                            Button("保存") {
                                save()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(.top, 2)
                    }
                    .padding(16)
                }
                .frame(maxWidth: 420, maxHeight: availableH)
                .fixedSize(horizontal: false, vertical: true)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.12)))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.35), lineWidth: 1))
                .padding(.top, bottomOverlap > 0 ? 12 : 24)
                .padding(.horizontal, 16)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
    }

    private func presetRow(_ presets: [String], current: String, onSelect: @escaping (String) -> Void) -> some View {
        HStack(spacing: 6) {
            ForEach(presets, id: \.self) { value in
                let selected = current == value
                Button {
                    onSelect(value)
                } label: {
                    Text(value)
                        .font(.system(size: 11, weight: selected ? .bold : .medium, design: .monospaced))
                        .foregroundColor(selected ? .black : .white.opacity(0.85))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 5).fill(selected ? Color.laneCyan : Color.white.opacity(0.1)))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func save() {
        guard let denom = QuadEaseSettings.parseBeatDenom(beatDenomText) else {
            errorMessage = "BEAT_DENOM は 1〜\(QuadEaseSettings.maxBeatDenom) の整数で入力してください"
            return
        }
        guard let interval = QuadEaseSettings.parseMinInterval(minIntervalText) else {
            errorMessage = "MIN_INTERVAL は 0 以上の数値、または分数（例: 1/48）で入力してください"
            return
        }
        let settings = QuadEaseSettings(beatDenom: denom, minIntervalText: interval.normalizedText)
        PluginSettingsStore.shared.setQuadEaseSettings(settings, for: item.id)
        state.pluginSettingsItem = nil
        state.showToast("「\(item.title)」の設定を保存しました")
    }
}
