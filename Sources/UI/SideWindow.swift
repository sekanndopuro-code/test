import SwiftUI
import UIKit
import PhotosUI

// MARK: - 右からスライドして出るウィンドウ (BPM list / Effect list / Information / SETTING)
//
// `.scaleEffect` の外 (`NativeEditorOverlayLayer`) に実寸ネイティブ座標で配置する。
// 本家 (iPad Air 4 / 1180 × 820pt) の実測値を iPad で忠実に維持しつつ、
// iPhone 横画面では実寸ネイティブ pt で十分なタップ領域 (36pt+) と鮮明なフォントを描画する。
// これにより従来の `KeyboardLifter`・`overlap / designScale`・`SideHitShape` を完全撤廃している。

extension EditorState {
    /// 右ウィンドウを開く。右の端から滑って入る
    func openSidePanel(_ panel: SidePanel) {
        overlay.openSidePanel(panel)
    }

    /// 右ウィンドウを閉じる。右の端へ滑って消える
    func closeSidePanel() {
        overlay.closeSidePanel()
    }
}

// MARK: - 実寸スタイル (iPad 本家寸法 / iPhone コンパクト実寸)

private struct SideWindowStyle {
    let isCompact: Bool
    let safeAreaTrailing: CGFloat

    static let regular = SideWindowStyle(isCompact: false, safeAreaTrailing: 0)

    var leadingPad: CGFloat { isCompact ? 20 : 34 }
    var trailingPad: CGFloat { isCompact ? max(20, safeAreaTrailing + 6) : 34 }
    var formTrailingExtra: CGFloat { isCompact ? 6 : 12 }

    var titleFont: CGFloat { isCompact ? 17 : 22 }
    var titleTop: CGFloat { isCompact ? 14 : 47 }

    var rowFont: CGFloat { isCompact ? 13 : 15 }
    var rowHeight: CGFloat { isCompact ? 34 : 31 }
    var rowLeading: CGFloat { isCompact ? 10 : 16.5 }

    var labelFont: CGFloat { isCompact ? 15 : 22 }
    var labelWidth: CGFloat { isCompact ? 50 : 70 }

    var fieldFont: CGFloat { isCompact ? 16 : 22 }
    var placeholderFont: CGFloat { isCompact ? 13 : 18 }
    var fieldWidth: CGFloat { isCompact ? 136 : 170 }
    var fieldHeight: CGFloat { isCompact ? 36 : 44 }

    var buttonFont: CGFloat { isCompact ? 17 : 26 }
    var buttonMinHeight: CGFloat { isCompact ? 36 : 44 }
    var smallButtonFont: CGFloat { isCompact ? 13 : 16 }
    var smallButtonHeight: CGFloat { isCompact ? 36 : 44 }
    var choiceFont: CGFloat { isCompact ? 15 : 22 }
    var choiceHeight: CGFloat { isCompact ? 36 : 44 }

    var settingTitleFont: CGFloat { isCompact ? 15 : 21 }
    var checkTitleFont: CGFloat { isCompact ? 14 : 18 }
    var checkBoxSize: CGFloat { isCompact ? 22 : 28 }
    var checkMarkFont: CGFloat { isCompact ? 13 : 16 }

    var formSpacing: CGFloat { isCompact ? 8 : 12 }
    var sectionSpacing: CGFloat { isCompact ? 12 : 16 }
    var buttonRowSpacing: CGFloat { isCompact ? 14 : 24 }
    var buttonTopExtra: CGFloat { isCompact ? 8 : 52 }
    var bottomPad: CGFloat { isCompact ? 14 : 35 }
    var keyboardBottomPad: CGFloat { isCompact ? 8 : 15 }

    /// 実寸ネイティブ座標における説明文サイズ。iPhone では `smallTextScale` (1.0〜3.0) を自然な実寸範囲に反映する
    func noteFont(smallTextScale: Double) -> CGFloat {
        guard isCompact else { return 11 }
        return 10 + CGFloat(max(0, smallTextScale - 1)) * 4
    }
}

private struct SideWindowStyleKey: EnvironmentKey {
    static let defaultValue: SideWindowStyle = .regular
}

extension EnvironmentValues {
    fileprivate var sideStyle: SideWindowStyle {
        get { self[SideWindowStyleKey.self] }
        set { self[SideWindowStyleKey.self] = newValue }
    }
}

// MARK: - レイヤー (NativeEditorOverlayLayer 内・実寸 pt)

/// 範囲外タップで閉じるための透明な層と、右ウィンドウ本体をまとめる。
/// 開いていないときは、タッチを一切受けない (下のエディタにそのまま通る)。
struct SidePanelLayer: View {
    let state: EditorState
    let keyboard: KeyboardObserver
    @Environment(\.editorLayout) private var layout

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let style = SideWindowStyle(
                isCompact: layout.isCompact,
                safeAreaTrailing: layout.safeAreaInsets.trailing
            )
            let maxWidth: CGFloat = layout.isCompact ? 370 : SideWindow.width
            let width = min(maxWidth, size.width * 0.62)
            let top = size.height * SideWindow.topRatio

            // キーボードが重なる高さ (実寸 pt)。PhonePreview の縮小枠内でも global 座標差で正確に計算する
            let kbOverlap: CGFloat = {
                guard keyboard.overlapHeight > 0 else { return 0 }
                if let kbMinY = keyboard.keyboardMinY {
                    return max(0, proxy.frame(in: .global).maxY - kbMinY)
                }
                return keyboard.overlapHeight
            }()
            let bottom = kbOverlap > 0 ? kbOverlap + 8 : size.height * SideWindow.bottomRatio
            let minH: CGFloat = layout.isCompact ? 150 : 240
            let height = max(size.height - top - bottom, minH)

            ZStack(alignment: .topTrailing) {
                if let kind = state.sidePanel {
                    // ウィンドウの外 (左側) を触ると、すぐ閉じる
                    Color.black.opacity(0.001)
                        .frame(width: size.width, height: size.height)
                        .contentShape(Rectangle())
                        .onTapGesture { state.closeSidePanel() }
                        .transition(.identity)
                    SideWindow(state: state, kind: kind,
                               width: width, height: height, topGap: top,
                               compact: kbOverlap > 0)
                        .environment(\.sideStyle, style)
                        .zIndex(1)
                        .transition(.move(edge: .trailing))
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topTrailing)
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .allowsHitTesting(state.sidePanel != nil)
    }
}

// MARK: - ウィンドウの枠

/// 本家の枠。右上と右下が斜めに欠け、左側の上 (92pt まで) が 7.5pt だけ外に出ている
private struct SideWindowShape: Shape {
    func path(in r: CGRect) -> Path {
        let cham: CGFloat = 12
        let upper = min(92.25, max(24, r.height * 0.25))
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - cham, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY + cham))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - cham))
        p.addLine(to: CGPoint(x: r.maxX - cham, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + 7.5, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + 7.5, y: r.minY + upper + 7.5))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + upper))
        p.closeSubpath()
        return p
    }
}

struct SideWindow: View {
    let state: EditorState
    let kind: SidePanel
    let width: CGFloat
    let height: CGFloat
    let topGap: CGFloat
    /// キーボードが出ているとき (縦が足りないので、説明文や余白を詰める)
    let compact: Bool
    @Environment(\.sideStyle) private var style

    /// 出る: 勢いよく入って、最後にすっと止まる / 閉じる: すぐ出ていく
    static let openAnimation = Animation.easeOut(duration: 0.16)
    static let closeAnimation = Animation.easeIn(duration: 0.12)

    /// 本家の幅 (pt)。画面が狭いときは、画面の 62% までに収める (SidePanelLayer)
    static let width: CGFloat = 445.5
    /// 画面の高さに対する、上と下の空き (本家: 23.4 / 820 と 22.7 / 820。2360 x 1640 のスクリーンショットから実測)
    static let topRatio: CGFloat = 23.4 / 820
    static let bottomRatio: CGFloat = 22.7 / 820

    var body: some View {
        VStack(spacing: 0) {
            switch kind {
            case .bpm:
                BPMWindowContent(state: state, compact: compact)
            case .effect:
                EffectWindowContent(state: state, compact: compact)
            case .information:
                InformationWindowContent(state: state)
            case .setting:
                SettingWindowContent(state: state, compact: compact)
            }
        }
        .padding(.leading, style.leadingPad)
        .padding(.trailing, style.trailingPad)
        // 枠の中の何もないところを触ったら、キーボードだけ下げる (ウィンドウは閉じない)
        .background(
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { dismissKeyboard() }
        )
        .frame(width: width, height: height, alignment: .top)
        .background(SideWindowShape().fill(Color.black.opacity(0.72)))
        .overlay(SideWindowShape().stroke(Color.white.opacity(0.35), lineWidth: 1))
        .padding(.top, topGap)
    }
}

private func dismissKeyboard() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

// MARK: - 部品 (白い縁取りの長方形が基本)

private struct SidePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.55 : 1)
    }
}

private struct SideTitle: View {
    let text: String
    var keyboardUp: Bool = false
    @Environment(\.sideStyle) private var style

    var body: some View {
        Text(text)
            .font(PanelFont.label(style.titleFont))
            .foregroundColor(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, keyboardUp ? min(8, style.titleTop) : style.titleTop)
            .padding(.bottom, 2)
    }
}

/// 一覧の 1 行。選んでいる行は灰色に塗る
private struct SideListRow<Content: View>: View {
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let content: () -> Content
    @Environment(\.sideStyle) private var style

    var body: some View {
        Button(action: action) {
            content()
                .font(PanelFont.label(style.rowFont))
                .foregroundColor(selected ? Color.white : Color.panelBlue)
                .padding(.leading, style.rowLeading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: style.rowHeight)
                .background(selected ? Color.white.opacity(0.41) : Color.clear)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 左に名前、右に中身 (入力欄など)
private struct SideFormRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: () -> Content
    @Environment(\.sideStyle) private var style

    var body: some View {
        HStack(spacing: 0) {
            Text(label)
                .font(PanelFont.label(style.labelFont))
                .foregroundColor(.white)
                .frame(width: style.labelWidth, alignment: .leading)
            Spacer(minLength: 0)
            content()
        }
    }
}

private struct SideField: View {
    @Binding var text: String
    let placeholder: String
    let keyboard: UIKeyboardType
    @Environment(\.sideStyle) private var style
    @FocusState private var focused: Bool

    var body: some View {
        TextField("", text: $text)
            .focused($focused)
            .font(PanelFont.label(style.fieldFont))
            .foregroundColor(.white)
            .tint(.white)
            .multilineTextAlignment(.center)
            .keyboardType(keyboard)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .padding(.horizontal, 6)
            .frame(width: style.fieldWidth, height: style.fieldHeight)
            // TextField は文字の 1 行ぶんしか反応しないので、枠の全面を触っても入力に入るようにする
            .background(
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { focused = true }
            )
            .overlay(
                Text(placeholder)
                    .font(PanelFont.label(style.placeholderFont))
                    .foregroundColor(Color.white.opacity(0.3))
                    .opacity(text.isEmpty ? 1 : 0)
                    .allowsHitTesting(false)
            )
            .overlay(Rectangle().stroke(Color.white, lineWidth: style.isCompact ? 1.5 : 2).allowsHitTesting(false))
    }
}

/// Add / Remove
private struct SideButton: View {
    let title: String
    let action: () -> Void
    @Environment(\.sideStyle) private var style

    var body: some View {
        Button(action: action) {
            // 長いラベルは「…」で切らずに折り返す (短いラベルは 1 行)
            Text(title)
                .font(PanelFont.label(style.buttonFont))
                .foregroundColor(.white)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, style.isCompact ? 4 : 6)
                .frame(maxWidth: .infinity, minHeight: style.buttonMinHeight)
                .overlay(Rectangle().stroke(Color.white, lineWidth: style.isCompact ? 1.5 : 2))
                .contentShape(Rectangle())
        }
        .buttonStyle(SidePressStyle())
    }
}

/// 「現在位置」のような、小さな縁取りボタン
private struct SideSmallButton: View {
    let title: String
    let action: () -> Void
    @Environment(\.sideStyle) private var style

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(PanelFont.label(style.smallButtonFont))
                .foregroundColor(.white)
                .padding(.horizontal, style.isCompact ? 8 : 10)
                .frame(height: style.smallButtonHeight)
                .overlay(Rectangle().stroke(Color.white.opacity(0.7), lineWidth: 1.5))
                .contentShape(Rectangle())
        }
        .buttonStyle(SidePressStyle())
    }
}

/// scroll / jump の切り替え (選んでいるほうが水色)
private struct SideChoice: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    @Environment(\.sideStyle) private var style

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(PanelFont.label(style.choiceFont))
                .foregroundColor(selected ? Color.panelBlue : Color.white)
                .lineLimit(1)
                .minimumScaleFactor(0.6)          // 「sample-normal」のような長い名前も、半分の幅に収める
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity)
                .frame(height: style.choiceHeight)
                .overlay(Rectangle().stroke(selected ? Color.panelBlue : Color.white, lineWidth: style.isCompact ? 1.5 : 2))
                .contentShape(Rectangle())
        }
        .buttonStyle(SidePressStyle())
    }
}

// MARK: - BPM list

private struct BPMWindowContent: View {
    let state: EditorState
    /// キーボードが出ているとき (縦が足りないので、入力欄とボタンの間をつめる)
    let compact: Bool
    @Environment(\.sideStyle) private var style
    @State private var selectedID: UUID?
    @State private var beatText: String
    @State private var bpmText: String

    init(state: EditorState, compact: Bool) {
        self.state = state
        self.compact = compact
        // 開いた最初のフレームから値が入っているように、onAppear ではなくここで決める (BPM は 0 拍以上)
        self._beatText = State(initialValue: state.snapBeat(max(0, state.currentBeat())).label)
        self._selectedID = State(initialValue: state.chart.times.first?.id)
        let first = state.chart.times.first.map { String(format: "%.3f", $0.bpm) } ?? ""
        self._bpmText = State(initialValue: first)
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .trailing) {
                SideTitle(text: "BPM list", keyboardUp: compact)
                Button {
                    state.enterBPMDetectMode()
                } label: {
                    BPMDetectIcon(color: Color.laneCyan, compact: true)
                        .padding(5)
                        .background(Color.white.opacity(0.10))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.laneCyan.opacity(0.45), lineWidth: 0.8))
                        .cornerRadius(6)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("BPM特定モード")
                .padding(.trailing, 2)
                .padding(.top, compact ? 4 : 10)
            }

            ScrollView {
                VStack(spacing: 0) {
                    ForEach(state.chart.times) { tp in
                        SideListRow(selected: tp.id == selectedID, action: {
                            selectedID = tp.id
                            beatText = tp.beat.label
                            bpmText = String(format: "%.3f", tp.bpm)
                        }) {
                            // 本家: 値 (BPM) の中心は、行の左端から 225.6pt。Beat は行の左端から 16.5pt
                            HStack(spacing: 0) {
                                Text(tp.beat.label)
                                    .lineLimit(1)
                                    .fixedSize()
                                    .frame(width: style.isCompact ? 50 : 57, alignment: .leading)
                                Text(String(format: "%.3f", tp.bpm))
                                    .frame(maxWidth: .infinity)
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)

            // 本家: Beat と BPM の行の間は 56pt、BPM の入力欄と Add / Remove の間は 64pt、ボタンの下は 35pt
            VStack(spacing: style.formSpacing) {
                SideFormRow(label: "Beat") {
                    HStack(spacing: 8) {
                        SideSmallButton(title: "現在位置") {
                            beatText = state.snapBeat(max(0, state.currentBeat())).label
                        }
                        SideField(text: $beatText, placeholder: "8:0/4", keyboard: .numbersAndPunctuation)
                    }
                }
                SideFormRow(label: "BPM") {
                    SideField(text: $bpmText, placeholder: "132", keyboard: .decimalPad)
                }
                HStack(spacing: style.buttonRowSpacing) {
                    SideButton(title: "Add") {
                        let text = bpmText.normalizedForNumberInput
                        if let b = Beat.parse(beatText), let v = Double(text), v.isFinite {
                            state.addOrReplaceBPM(beat: b, bpm: v)
                            if let added = state.chart.times.first(where: { $0.beat == b }) {
                                selectedID = added.id
                            }
                        } else {
                            state.showToast("Beat か BPM の形式が不正です")
                        }
                    }
                    SideButton(title: "Remove") {
                        if let sid = selectedID, let idx = state.chart.times.firstIndex(where: { $0.id == sid }) {
                            state.removeBPM(at: idx)
                            selectedID = state.chart.times.first?.id
                        } else {
                            state.showToast("消す BPM を一覧から選んでください")
                        }
                    }
                }
                .padding(.top, compact ? 0 : style.buttonTopExtra)
            }
            .padding(.trailing, style.formTrailingExtra)
            .padding(.top, compact ? 4 : 10)
            .padding(.bottom, compact ? style.keyboardBottomPad : style.bottomPad)
        }
    }
}

// MARK: - Effect list (scroll / jump)

private struct EffectWindowContent: View {
    let state: EditorState
    let compact: Bool
    @Environment(\.sideStyle) private var style
    @State private var selectedID: UUID? = nil
    @State private var beatText: String
    @State private var kind: EffectPoint.Kind = .scroll
    @State private var valueText = "1"

    init(state: EditorState, compact: Bool) {
        self.state = state
        self.compact = compact
        self._beatText = State(initialValue: state.snapBeat(state.currentBeat()).label)
    }

    var body: some View {
        VStack(spacing: 0) {
            SideTitle(text: "Effect list", keyboardUp: compact)

            // effect は 1000 件を超える譜面もあるので、見えている行だけ作る (LazyVStack)。
            // 全行を一度に作ると、開くのにとても時間がかかっていた
            let effects = state.chart.effects
            ScrollView {
                LazyVStack(spacing: 0) {
                    if effects.isEmpty {
                        Text("effect はまだありません")
                            .font(PanelFont.label(style.rowFont))
                            .foregroundColor(Color.white.opacity(0.5))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, style.rowLeading)
                            .frame(height: style.rowHeight)
                    }
                    ForEach(effects) { e in
                        SideListRow(selected: e.id == selectedID, action: {
                            selectedID = e.id
                            beatText = e.beat.label
                            kind = e.kind
                            valueText = e.valueText
                        }) {
                            HStack(spacing: 0) {
                                Text(e.beat.label)
                                    .lineLimit(1)
                                    .fixedSize()
                                    .frame(width: style.isCompact ? 78 : 100, alignment: .leading)
                                Text(e.kind.label)
                                    .frame(width: style.isCompact ? 54 : 70, alignment: .leading)
                                Text(e.valueText)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                                    .padding(.trailing, style.rowLeading)
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)

            VStack(spacing: style.formSpacing) {
                SideFormRow(label: "Beat") {
                    HStack(spacing: 8) {
                        SideSmallButton(title: "現在位置") {
                            beatText = state.snapBeat(state.currentBeat()).label
                        }
                        SideField(text: $beatText, placeholder: "8:0/4", keyboard: .numbersAndPunctuation)
                    }
                }
                HStack(spacing: style.buttonRowSpacing) {
                    SideChoice(title: "scroll", selected: kind == .scroll) { kind = .scroll }
                    SideChoice(title: "jump", selected: kind == .jump) { kind = .jump }
                }
                SideFormRow(label: "Value") {
                    SideField(text: $valueText,
                              placeholder: kind == .scroll ? "0.5 / -1" : "10000000",
                              keyboard: .numbersAndPunctuation)
                }
                if !compact {
                    Text(kind == .scroll
                         ? "scroll: その拍から、譜面の流れる速さが 値 倍になります (1 = 普通 / 0 = 止まる / マイナス = 逆走)。"
                         : "jump: その拍になった瞬間、譜面が先へ一気に飛びます。値は ms で、1000 = 1 秒間に進む距離ぶん (そのときの scroll の値に比例: scroll 0 なら飛ばず、2 なら 2 倍飛びます)。")
                        .font(.system(size: style.noteFont(smallTextScale: state.smallTextScale)))
                        .foregroundColor(Color.white.opacity(0.55))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: style.buttonRowSpacing) {
                    SideButton(title: "Add") {
                        let text = valueText.normalizedForNumberInput
                        // 拍はマイナスも可 (曲の頭より前に置く effect)。値のマイナスは、scroll なら逆走 / jump なら奥へ戻る
                        if let b = Beat.parse(beatText), let v = Double(text), v.isFinite {
                            state.addOrReplaceEffect(beat: b, kind: kind, value: v)
                            if let added = state.chart.effects.first(where: { $0.beat == b && $0.kind == kind }) {
                                selectedID = added.id
                            }
                        } else {
                            state.showToast("Beat か 値の形式が不正です")
                        }
                    }
                    SideButton(title: "Remove") {
                        if let sid = selectedID, let idx = state.chart.effects.firstIndex(where: { $0.id == sid }) {
                            state.removeEffect(at: idx)
                            selectedID = nil
                        } else {
                            state.showToast("消す effect を一覧から選んでください")
                        }
                    }
                }
            }
            .padding(.trailing, style.formTrailingExtra)
            .padding(.top, compact ? 4 : 10)
            .padding(.bottom, compact ? style.keyboardBottomPad : style.bottomPad)
        }
    }
}

// MARK: - Information (META → Information)
//
// 本家の Information と同じく、ラベルを上に、白い縁取りの入力欄を下に並べた縦長のウィンドウ。
// 入力欄は、触ったら編集できる (打つたびに譜面へ反映して、オートセーブする)。縦にスクロールできる。
// 曲のファイル / 背景ファイルは、mc に書いてあるファイル名の入力欄 (打つたびに譜面へ反映して、オートセーブする)。
//   書き換えても、付属の音源・画像のファイル名そのものは変わらない (mc の記述だけが変わる。mcz に書き出すときは、新しい名前で入る)。
// 背景ファイルの下の「写真から読み込む」は、写真アプリから選んだ画像に背景を入れ替える (すでに背景があれば置き換える)。

/// 幅いっぱいの入力欄 (左そろえ)。BPM / Effect の SideField (170pt・中央そろえ) とは別
private struct SideWideField: View {
    @Binding var text: String
    var keyboard: UIKeyboardType = .default
    var isFileName = false      // ファイル名の欄は、先頭を勝手に大文字にしない
    @Environment(\.sideStyle) private var style

    var body: some View {
        TextField("", text: $text)
            .font(PanelFont.label(style.fieldFont))
            .foregroundColor(.white)
            .tint(.white)
            .multilineTextAlignment(.leading)
            .keyboardType(keyboard)
            .autocorrectionDisabled()
            .textInputAutocapitalization(isFileName ? TextInputAutocapitalization.never : nil)
            .padding(.horizontal, style.isCompact ? 8 : 12)
            .frame(maxWidth: .infinity)
            .frame(height: style.fieldHeight)
            .overlay(Rectangle().stroke(Color.white, lineWidth: style.isCompact ? 1.5 : 2))
    }
}

private struct InformationWindowContent: View {
    let state: EditorState
    @Environment(\.sideStyle) private var style
    @State private var offsetText: String
    @State private var soundText: String        // 曲のファイル (mc の sound)
    @State private var backgroundText: String   // 背景ファイル (mc の meta.background)
    @State private var photoItem: PhotosPickerItem? = nil

    init(state: EditorState) {
        self.state = state
        // 開いた最初のフレームから値が入っているように、ここで決める
        self._offsetText = State(initialValue: String(state.chart.offsetMs))
        // mc に名前が書いていないときは、読み込んだファイルの名前を出す
        let sound = state.chart.soundFile
        self._soundText = State(initialValue: sound.isEmpty ? state.oggFileName : sound)
        let bg = state.chart.metaString(["background"])
        self._backgroundText = State(initialValue: bg.isEmpty ? state.bgFileName : bg)
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                Group {
                    labeled("曲名") { SideWideField(text: metaBinding(["song", "title"])) }
                    labeled("Original Title") { SideWideField(text: metaBinding(["song", "titleorg"])) }
                    labeled("アーティスト") { SideWideField(text: metaBinding(["song", "artist"])) }
                    labeled("Original Artist") { SideWideField(text: metaBinding(["song", "artistorg"])) }
                    labeled("Version") { SideWideField(text: metaBinding(["version"])) }
                    labeled("Creator") { SideWideField(text: metaBinding(["creator"])) }
                }
                Group {
                    labeled("曲のファイル") { SideWideField(text: $soundText, isFileName: true) }
                    labeled("背景ファイル") {
                        VStack(alignment: .leading, spacing: 8) {
                            SideWideField(text: $backgroundText, isFileName: true)
                            photoButton
                        }
                    }
                    labeled("オフセット (ms)") {
                        HStack(spacing: 8) {
                            SideWideField(text: $offsetText, keyboard: .numbersAndPunctuation)
                            SideSmallButton(title: "-10") { nudgeOffset(-10) }
                            SideSmallButton(title: "+10") { nudgeOffset(10) }
                        }
                    }
                }
                Text(audioInfo)
                    .font(.system(size: style.noteFont(smallTextScale: state.smallTextScale)))
                    .foregroundColor(Color.white.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, style.isCompact ? 10 : 14)
            .padding(.bottom, style.bottomPad)
        }
        .scrollDismissesKeyboard(.interactively)
        .frame(maxHeight: .infinity)
        // 打っている途中の "-" だけなどは数として読めないので、読めたときだけ反映する (マイナスのオフセットも打てる)
        .onChange(of: offsetText) { _, text in
            if let v = Int(text.trimmingCharacters(in: .whitespaces)), v != state.chart.offsetMs {
                state.setOffset(v)
            }
        }
        // ファイル名は、打った文字をそのまま mc に書く (空にもできる。空のときは、読み込んだファイルの名前が使われる)
        .onChange(of: soundText) { _, text in
            if text == state.chart.soundFile { return }
            if text.isEmpty && state.chart.soundEntries.isEmpty { return }   // 無いものを、空の名前で作らない
            state.chart.soundFile = text
            state.metaChanged()
        }
        .onChange(of: backgroundText) { _, text in
            if text == state.chart.metaString(["background"]) { return }
            state.chart.setMetaString(["background"], text)
            state.metaChanged()
        }
        // 写真を選んだら、背景に入れ替える。変換 (HEIC → JPEG など) は重いので、別スレッドで行う。
        // .task(id:) によりパネル/エディタ閉鎖時は自動キャンセルされ、閉鎖後の遅延書き込みも防ぐ。
        .task(id: photoItem) {
            guard let item = photoItem else { return }
            let raw = try? await item.loadTransferable(type: Data.self)
            guard !Task.isCancelled, !state.isClosed else { return }
            var jpeg: Data? = nil
            if let raw = raw {
                jpeg = await Task.detached(priority: .userInitiated) {
                    EditorState.backgroundJPEG(fromPhoto: raw)
                }.value
            }
            guard !Task.isCancelled, !state.isClosed else { return }
            let result = jpeg
            await MainActor.run {
                guard !state.isClosed else { return }
                photoItem = nil
                if let jpeg = result {
                    if let name = state.applyBackground(jpeg: jpeg) { backgroundText = name }
                } else {
                    state.showToast("写真を読み込めませんでした")
                }
            }
        }
    }

    /// 背景ファイルの下の「写真から読み込む」(ファイルアプリではなく、写真アプリから選ぶ)
    private var photoButton: some View {
        PhotosPicker(selection: $photoItem, matching: .images) {
            Text("写真から読み込む")
                .font(PanelFont.label(style.fieldFont))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: style.fieldHeight)
                .overlay(Rectangle().stroke(Color.white, lineWidth: style.isCompact ? 1.5 : 2))
                .contentShape(Rectangle())
        }
        .buttonStyle(SidePressStyle())
    }

    private var audioInfo: String {
        if let a = state.song {
            return "音源読込: \(a.info) / 長さ \(state.timeString(a.duration))"
        }
        return "音源なし (無音で編集中)"
    }

    private func nudgeOffset(_ delta: Int) {
        offsetText = String(state.chart.offsetMs + delta)
    }

    /// 名前を上に、中身を下に (本家: 1 組 89pt おき)
    private func labeled<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: style.isCompact ? 4 : 6) {
            Text(label)
                .font(PanelFont.label(style.labelFont))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: style.isCompact ? 20 : 26)
            content()
        }
        .padding(.bottom, style.isCompact ? 10 : 13)
    }

    private func metaBinding(_ path: [String]) -> Binding<String> {
        Binding(
            get: { state.chart.metaString(path) },
            set: { newValue in
                state.chart.setMetaString(path, newValue)
                state.metaChanged()
            }
        )
    }
}

// MARK: - SETTING
//
// 本家に SETTING は無いので、BPM list / Effect list と同じ窓の中に、設定項目をカテゴリ別タブで整理している。
// 説明文は初期状態で非表示にし、ヘッダーの一括トグルと各項目の「?」ボタンで開閉できる。
// 各項目の「☆」で「★」タブへピン留めでき、ヘッダーの「🔍」で全カテゴリ横断検索も行える。
// 初期値から変更されている項目は左端に細い水色ライン (panelBlue) で示す。

enum SettingTab: String, CaseIterable, Identifiable {
    case pinned
    case audio
    case edit
    case view
    case visual
    case ui

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .pinned: return "★"
        case .audio: return "音"
        case .edit: return "編集"
        case .view: return "表示"
        case .visual: return "波形"
        case .ui: return "UI"
        }
    }

    var isCategory: Bool { self != .pinned }
}

enum SettingItemID: String, CaseIterable, Identifiable {
    // 音 (Audio)
    case musicVolume
    case noteVolume
    case noteSound
    case sharpStretch

    // 編集 (Edit)
    case allowUnorderedSeg
    case allowSegVerticalMove
    case addSegPromoteHead
    case gridCenterAlign
    case resnapExistingNotes
    case copyKeepsRangeOffset
    case allowNoteOverflow
    case holdDeselectSec
    case twoFingerUndoRedo

    // 表示 (View)
    case snapViewToLFB
    case clampToSongLength
    case bgDim
    case touchEffect

    // 波形 (Visual)
    case waveform
    case spectrogram

    // UI・調整 (UI)
    case smallTextScale
    case menuScale
    case noteHeightScale
    case uiAdjust
    case advPanelWidth
    case clipNotesToTrack
    case overflowTools

    var id: String { rawValue }

    var category: SettingTab {
        switch self {
        case .musicVolume, .noteVolume, .noteSound, .sharpStretch:
            return .audio
        case .allowUnorderedSeg, .allowSegVerticalMove, .addSegPromoteHead, .gridCenterAlign,
             .resnapExistingNotes, .copyKeepsRangeOffset, .allowNoteOverflow,
             .holdDeselectSec, .twoFingerUndoRedo:
            return .edit
        case .snapViewToLFB, .clampToSongLength, .bgDim, .touchEffect:
            return .view
        case .waveform, .spectrogram:
            return .visual
        case .smallTextScale, .menuScale, .noteHeightScale, .uiAdjust,
             .advPanelWidth, .clipNotesToTrack, .overflowTools:
            return .ui
        }
    }

    var title: String {
        switch self {
        case .musicVolume: return "曲の音量"
        case .noteVolume: return "ノーツサウンド音量"
        case .noteSound: return "ノーツサウンドの種類"
        case .sharpStretch: return "音の立ち上がりをはっきり"
        case .allowUnorderedSeg: return "時系列外の seg 配置を許可"
        case .allowSegVerticalMove: return "Slide modify で seg の縦移動を許可"
        case .addSegPromoteHead: return "Add segment で始点より前を始点に繰り上げ"
        case .gridCenterAlign: return "Grid align 時にノーツ中心を吸着"
        case .resnapExistingNotes: return "既存ノーツを LFB に再スナップ"
        case .copyKeepsRangeOffset: return "Time range コピペで始点ズレを保存"
        case .allowNoteOverflow: return "レーン外へのノーツはみ出しを許可"
        case .holdDeselectSec: return "長押しで選択解除"
        case .twoFingerUndoRedo: return "2本 / 3本指タップで Undo / Redo"
        case .snapViewToLFB: return "現在位置を分割線 (LFB) にスナップ"
        case .clampToSongLength: return "曲の長さ・スクロール範囲を制限"
        case .bgDim: return "背景画像の暗さ"
        case .touchEffect: return "タッチエフェクト"
        case .waveform: return "波形を表示"
        case .spectrogram: return "スペクトログラムを表示"
        case .smallTextScale: return "小さい文字の大きさ"
        case .menuScale: return "メニューの文字の大きさ"
        case .noteHeightScale: return "ノーツの縦幅"
        case .uiAdjust: return "UI調整モード"
        case .advPanelWidth: return "プラグインメニューの幅"
        case .clipNotesToTrack: return "ノーツをレーン枠で切り取る (表示のみ)"
        case .overflowTools: return "はみ出しノーツの確認・修正"
        }
    }

    var noteText: String? {
        switch self {
        case .musicVolume, .noteVolume, .bgDim, .waveform:
            return nil
        case .noteSound:
            return "ノーツサウンドは、再生中にノーツが再生ラインに触れる瞬間と、テストプレイで叩いた瞬間に鳴ります。0% で消せます。ノーツが同時に来たときは、個数が多いほど大きな音で鳴ります (\(KeySound.maxChord) 個以上は同じ大きさ)。"
        case .sharpStretch:
            return "伸ばした音の、ドラムなどの出だしのにじみが約半分になります (0.1倍で前46ms・後74ms → 前26ms・後36ms)。そのかわり 60Hz付近の低音が少しゆらぎます。次の再生から変わります。"
        case .allowUnorderedSeg:
            return "オフのとき (初期値): 直前に置いた seg (終点) より前の時間には、seg を置けません。Slide ツールでは、そこをタップすると「完」と同じく配置を終えます。Slide modify では、そこをタップすると選択が外れます。seg を縦にドラッグしても、前後の seg の時間を越えません。オンにすると、時間を行ったり来たりする seg や、始点より前 (beat がマイナス) の seg も置けます。"
        case .allowSegVerticalMove:
            return "オフのとき (初期値): Slide modify / Add segment で始点や seg を動かしても、横 (x) にだけ動きます。時間 (拍) は変わりません。オンにすると、縦にも動かせます (1/n 拍に吸着)。"
        case .addSegPromoteHead:
            return "オフのとき (初期値): Add segment で始点より前の空きスペースをタップすると選択を外します (別スライドならそちらを選択)。オンにすると、始点より前の空きスペースをタップした位置を新しい始点に繰り上げ、元の始点と既存 seg の相対位置を自動でずらします。"
        case .gridCenterAlign:
            return "オンのとき (初期値・本家と同じ): ノーツを動かすと、動かした先でいちばん近いグリッド線に中心が吸着します。置いたときと同じ座標になるので、グリッドに乗っていないノーツを動かして、置いたノーツに重ねても中心が必ずそろいます。スライドは始点と各 seg の中心がそれぞれ吸着します。オフにすると、動かす前の位置から「グリッド1マスの整数倍」だけずらす固定変位になります。"
        case .resnapExistingNotes:
            return "オフのとき (初期値): 選択したノーツを上下 (時間軸方向) に動かすと、指の移動量を 1/n 拍 (LFB) の整数倍に丸めた量だけ、いまの拍からずらします。もともとの LFB からのズレはそのまま保存されます。たとえば LFB を 24 にして 1 マス上へ → 32 に変えて 1 マス下へ戻すと、1/24 − 1/32 = 1/96 拍のズレのノーツを作れます (本家 Malody の手法)。オンにすると、動かした先でいちばん近い LFB の線に吸着します (以前の動き。ズレは消えます)。"
        case .copyKeepsRangeOffset:
            return "オフのとき (初期値): Copy は、いちばん前のノーツの拍を基準にします。Paste すると、そのノーツが再生ラインの位置 (LFB の線) に来るので、もとのノーツが LFB に乗っていなくても、貼り付けた先ではズレが消えます。オンにすると、Time range の範囲が出ている間の Copy は、範囲の始点の拍を基準にします。Paste すると範囲の始点が再生ラインに来て、始点から最初のノーツまでの縦のズレ (たとえば 25:273/18392 の 273/18392 拍ぶん) もそのまま保たれます。再生ラインを範囲の始点に合わせて貼ると、もとのノーツと同じ拍に重なります (同時押し用)。Time range を抜けたあとの Copy は、この設定がオンでも最初のノーツが基準です。"
        case .allowNoteOverflow:
            return "オフのとき (初期値): ノーツの端がレーンの外枠から出ないようになります。置く・動かす・幅を変える・seg を置く / 動かすのすべてが対象です。Grid align がオンのときも、端が外枠を越えるグリッド線には中心を合わせず、端が外枠ぴったりになる位置に止まります (端が収まるときは、今までどおり中心がグリッド線に合います)。オンにすると、ノーツの中心がレーンの中にあればよく、端は外へはみ出せます (以前の動き)。プラグインが置くノーツや、すでにはみ出している譜面は変わりません。"
        case .holdDeselectSec:
            return "編集ツールを選んでいないとき、レーンを動かさずに押し続けると、選択中のノーツが全部解除されます。"
        case .twoFingerUndoRedo:
            return "オフのとき (初期値): Undo / Redo は、EDIT の右メニューの ↶ ↷ ボタンで行います。オンにすると、お絵描きソフトと同じく、EDIT 中に画面を 2 本の指でタップすると Undo、3 本の指でタップすると Redo になり、右メニューの ↶ ↷ ボタンは消えます (そのぶんアイコンを縦に大きくできます)。指が動いたとき (ピンチ・スクロール)、指を置いたままのとき、4 本以上のときは、タップとは見なしません。右ウィンドウ・ダイアログ・UI調整モードが出ているあいだは働きません。2 本 / 3 本指のタップで、1 本目の指のノーツの配置や選択の変更は取り消されます。"
        case .snapViewToLFB:
            return "オンのとき (初期値): レーン・左の帯・シークバーを動かすと、再生ラインの位置が、いつも分割 (1/n 拍) の線の上で止まります。線から線へ動かして、時刻表示の差を見れば、分割 1 マスが何 ms かが分かります (分割 1/1 なら 1 拍が何 ms か)。再生を止めた位置と、「この拍へ飛ぶ」操作の位置は、そのままです。オフにすると、指の動きに合わせて線の間にも止まります。"
        case .clampToSongLength:
            return "オンのとき (初期値): 音源があるときは「曲の長さ + 60 秒」(音源がないときは 3 時間) より遠い点 (絶対値。マイナス側も) と有限でない値は、曲の長さの計算から除きます。再生ラインは 0 〜 曲の終わりの間だけを動き、シークバーのノーツ密度も 0 〜 曲の長さの外のノーツは数えません。オフにすると、遠い点も曲の長さに含め (nan / inf だけは除きます)、再生ラインは 0 拍より前 (マイナスの拍) にも、曲の終わりより先にも動かせます。マイナスの位置では、分割線・拍の番号・時刻に「-」が出ます。シークバーの密度は、範囲の外のノーツを両端の棒に寄せて数えます。マイナスの拍へのノーツ配置・移動・貼り付けや再生、Effect の現在位置取得もできます (BPM の追加のみ 0 拍以上)。譜面のデータは、設定を切り替えても書き換えません。"
        case .touchEffect:
            return "オンにすると、画面に触れた所に白い輪が広がって消え、触れている間は赤い半透明の丸が指についてきます (テストプレイと同じ見た目)。レーン・左の帯・シークバー・右のボタンなど、エディタのどこを触っても出ます。操作の邪魔はしません。テストプレイ中は、これまでどおりテストプレイ側の表示です。"
        case .spectrogram:
            return "通常: 周波数 (低音→高音) を等間隔に表示します。\nメロディ (ピアノ・弦楽器向け): 横軸を C1〜C7 の対数音階にし、調波フィルタで打楽器やノイズを抑えて音程と打鍵アタックを浮かび上がらせます。\n2Dエッジ強調 (ドラム向け): 余韻やリバーブを抑え、発音した瞬間のアタックだけを鋭く表示します。\nチャンネル分離 (M/S): センター抽出で左右に広がるシンセやリバーブを抑え、サイドで中央のキック・ベースを消して左右の音を分離できます。\n揺らぎ抑制: 細かい震えによる星屑ノイズを抑えます。"
        case .smallTextScale:
            return "SETTING の説明文や Adv. メニューの文字など、小さく書かれた文字の拡大率です (iPhone 表示のときだけ効きます)。100% 〜 300% まで変えられます。"
        case .menuScale:
            return "LFB (分割)・再生速度のメニューと、EDIT の More (•••) のメニューの大きさです。文字に合わせて、アイコンと枠も同じ倍率で大きくなります (iPad でも iPhone でも効きます)。100% 〜 200% まで。メニューが画面の縦からはみ出さないよう、項目の多い LFB (分割) は 150% 付近が上限になります。"
        case .noteHeightScale:
            return "タップとウィップの縦の太さを変えます。見た目と、触れて選べる範囲の縦幅が、同じ倍率で広がります (100% が従来どおりで、240% まで)。iPhone でノーツに触りにくいときに大きくしてください。棒の下端は拍の線の上に乗ったまま、上へ伸びます。スライドの点・リボンは変わりません。"
        case .uiAdjust:
            return "オンにすると、譜面の編集や再生はできなくなり、画面構成だけを編集するモードになります。左の帯の右端を右へドラッグすると帯の幅が広がり、ズーム (−/＋) と FX のボタンも大きくなります (FX は、ノッチ / ダイナミックアイランドに掛かるときは、それを跨いで下へ移ります)。右メニューの左端を左へドラッグすると、右メニューのアイコンが大きくなります。縦に収まらなくなったり、アイコン同士の間隔が今より狭くなる大きさにはなりません (EDIT 中はアイコンが多いので、あまり大きくなりません)。画面の「完了」で、もとの画面に戻ります。"
        case .advPanelWidth:
            return "Adv. (λ) を開いたときのメニューの幅です。広げるぶん、レーンは細くなります。"
        case .clipNotesToTrack:
            return "オンにすると、レーンの枠 (x: 0〜255) からはみ出して描かれるノーツを、枠の端で切って描きます。譜面データは変わりません。はみ出しが譜面データ側の問題かどうかを切り分けるための確認用です。"
        case .overflowTools:
            return "描画は譜面データに忠実なので、データの端が x: 0〜255 の外にあるノーツは、そのまま外へ描かれます (Malody から持ってきた譜面や、プラグインが置いたノーツに多い)。「枠に収める」は、幅は変えずに中心を内側へ寄せて収めます。Undo で戻せます。"
        }
    }

    var searchKeywords: [String] {
        switch self {
        case .musicVolume: return ["音量", "bgm", "music", "volume", "音"]
        case .noteVolume: return ["ノーツ", "効果音", "se", "hit", "音量", "keysound"]
        case .noteSound: return ["ノーツ", "音色", "hit", "sample", "効果音"]
        case .sharpStretch: return ["立ち上がり", "ドラム", "伸ばす", "窓", "stretch", "再生速度"]
        case .allowUnorderedSeg: return ["seg", "スライド", "slide", "時系列", "マイナス", "beat"]
        case .allowSegVerticalMove: return ["seg", "スライド", "slide", "modify", "縦", "移動"]
        case .addSegPromoteHead: return ["seg", "segment", "add", "スライド", "slide", "中継点", "始点", "繰り上げ"]
        case .gridCenterAlign: return ["grid", "グリッド", "align", "中心", "吸着", "スナップ"]
        case .resnapExistingNotes: return ["スナップ", "lfb", "再スナップ", "ズレ", "移動"]
        case .copyKeepsRangeOffset: return ["time range", "コピペ", "copy", "paste", "始点", "ズレ", "同時押し"]
        case .allowNoteOverflow: return ["はみ出し", "レーン", "枠", "overflow"]
        case .holdDeselectSec: return ["長押し", "選択解除", "hold", "秒"]
        case .twoFingerUndoRedo: return ["undo", "redo", "ジェスチャー", "指", "タップ", "戻す"]
        case .snapViewToLFB: return ["現在位置", "分割", "lfb", "スナップ", "シークバー", "再生ライン"]
        case .clampToSongLength: return ["曲の長さ", "スクロール", "範囲", "マイナス", "制限"]
        case .bgDim: return ["背景", "画像", "暗さ", "dim"]
        case .touchEffect: return ["タッチ", "エフェクト", "指", "輪", "赤い丸"]
        case .waveform: return ["波形", "waveform", "不透明度", "コントラスト"]
        case .spectrogram: return ["スペクトログラム", "spectrogram", "メロディ", "ピアノ", "エッジ", "周波数", "ドラム", "センター", "サイド", "揺らぎ", "星屑"]
        case .smallTextScale: return ["文字", "サイズ", "説明文", "拡大", "iphone"]
        case .menuScale: return ["メニュー", "文字", "lfb", "more", "拡大"]
        case .noteHeightScale: return ["ノーツ", "縦幅", "太さ", "当たり判定", "タップ", "ウィップ"]
        case .uiAdjust: return ["ui", "調整", "帯", "右メニュー", "幅", "レイアウト"]
        case .advPanelWidth: return ["プラグイン", "adv", "λ", "幅"]
        case .clipNotesToTrack: return ["切り取り", "クリップ", "レーン", "はみ出し", "表示"]
        case .overflowTools: return ["はみ出し", "数える", "枠に収める", "修正", "overflow"]
        }
    }

    static func items(in tab: SettingTab) -> [SettingItemID] {
        allCases.filter { $0.category == tab }
    }

    func matches(query rawQuery: String) -> Bool {
        let tokens = rawQuery
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !tokens.isEmpty else { return true }

        let haystack = ([title, noteText ?? ""] + searchKeywords)
            .joined(separator: " ")
            .lowercased()
        return tokens.allSatisfy { haystack.contains($0) }
    }
}

private struct SideDivider: View {
    var body: some View {
        Rectangle().fill(Color.white.opacity(0.25)).frame(height: 1)
    }
}

private struct SettingWindowContent: View {
    @Bindable var state: EditorState
    let compact: Bool
    @Environment(\.sideStyle) private var style

    @State private var selectedTab: SettingTab = .audio
    @State private var didSelectInitialTab = false
    @State private var toggledNotes: Set<SettingItemID> = []
    @State private var isSearchOpen = false
    @State private var searchQuery = ""
    @FocusState private var searchFocused: Bool

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool {
        !trimmedQuery.isEmpty
    }

    private var visibleItems: [SettingItemID] {
        if isSearching {
            return SettingItemID.allCases.filter { isAvailable($0) && $0.matches(query: trimmedQuery) }
        }
        if selectedTab == .pinned {
            return state.pinnedSettingIDs
                .compactMap(SettingItemID.init(rawValue:))
                .filter { isAvailable($0) }
        }
        return SettingItemID.items(in: selectedTab).filter { isAvailable($0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            if isSearchOpen {
                searchBar
                    .padding(.top, 6)
            }

            if !isSearching {
                tabBar
                    .padding(.top, 6)
            } else {
                searchStatusRow
                    .padding(.top, 6)
            }

            SideDivider()
                .padding(.top, 6)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: style.isCompact ? 10 : 12) {
                        Color.clear
                            .frame(height: 0)
                            .id("setting_scroll_top")

                        if visibleItems.isEmpty {
                            emptyStateView
                        } else {
                            ForEach(Array(visibleItems.enumerated()), id: \.element.id) { index, item in
                                if index > 0 {
                                    SideDivider()
                                }
                                itemView(item)
                            }
                        }

                        if !isSearching && selectedTab == .audio {
                            playInfoText
                        }
                    }
                    .padding(.top, 8)
                    .padding(.bottom, compact ? style.keyboardBottomPad : style.bottomPad)
                }
                .frame(maxHeight: .infinity)
                .onChange(of: selectedTab) { _, _ in
                    proxy.scrollTo("setting_scroll_top", anchor: .top)
                }
            }
        }
        .onAppear {
            guard !didSelectInitialTab else { return }
            didSelectInitialTab = true
            if !state.pinnedSettingIDs.isEmpty {
                selectedTab = .pinned
            }
        }
    }

    // MARK: - ヘッダー・検索・タブバー

    private var headerBar: some View {
        HStack(spacing: 6) {
            Text("SETTING")
                .font(PanelFont.label(style.titleFont))
                .foregroundColor(.white)
                .lineLimit(1)

            Spacer(minLength: 4)

            headerActionButton(
                icon: "magnifyingglass",
                label: nil,
                active: isSearchOpen || isSearching
            ) {
                if isSearchOpen {
                    isSearchOpen = false
                    searchQuery = ""
                    searchFocused = false
                    dismissKeyboard()
                } else {
                    isSearchOpen = true
                    searchFocused = true
                }
            }

            headerActionButton(
                icon: "questionmark.circle",
                label: "説明",
                active: state.showSettingNotes
            ) {
                withAnimation(.easeInOut(duration: 0.14)) {
                    state.showSettingNotes.toggle()
                    toggledNotes.removeAll()
                }
            }
        }
        .padding(.top, compact ? min(8, style.titleTop) : style.titleTop)
        .padding(.bottom, 2)
    }

    private func headerActionButton(icon: String, label: String?, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: style.isCompact ? 12 : 14, weight: .semibold))
                if let label {
                    Text(label)
                        .font(PanelFont.label(style.isCompact ? 12 : 14))
                }
            }
            .foregroundColor(active ? Color.panelBlue : Color.white.opacity(0.85))
            .padding(.horizontal, label == nil ? (style.isCompact ? 7 : 9) : (style.isCompact ? 8 : 10))
            .frame(height: style.isCompact ? 26 : 30)
            .background(active ? Color.panelBlue.opacity(0.16) : Color.clear)
            .overlay(
                Rectangle().stroke(
                    active ? Color.panelBlue : Color.white.opacity(0.55),
                    lineWidth: 1.2
                )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(SidePressStyle())
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: style.isCompact ? 12 : 14))
                .foregroundColor(Color.white.opacity(0.55))

            TextField("", text: $searchQuery)
                .focused($searchFocused)
                .font(PanelFont.label(style.isCompact ? 13 : 15))
                .foregroundColor(.white)
                .tint(.white)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .overlay(alignment: .leading) {
                    if searchQuery.isEmpty {
                        Text("検索 (例: seg, スナップ, 波形)")
                            .font(PanelFont.label(style.isCompact ? 12 : 14))
                            .foregroundColor(Color.white.opacity(0.35))
                            .allowsHitTesting(false)
                    }
                }

            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: style.isCompact ? 13 : 15))
                        .foregroundColor(Color.white.opacity(0.6))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: style.isCompact ? 30 : 34)
        .background(Color.white.opacity(0.06))
        .overlay(Rectangle().stroke(Color.white.opacity(0.65), lineWidth: 1.2))
    }

    private var searchStatusRow: some View {
        HStack {
            Text("検索結果: \(visibleItems.count) 件")
                .font(PanelFont.label(style.isCompact ? 11 : 13))
                .foregroundColor(Color.panelBlue)
            Spacer()
            Button {
                searchQuery = ""
                searchFocused = false
                dismissKeyboard()
            } label: {
                Text("クリア")
                    .font(PanelFont.label(style.isCompact ? 11 : 13))
                    .foregroundColor(Color.white.opacity(0.7))
            }
            .buttonStyle(.plain)
        }
    }

    private var tabBar: some View {
        HStack(spacing: style.isCompact ? 4 : 6) {
            ForEach(SettingTab.allCases) { tab in
                let selected = (selectedTab == tab)
                let hasModified = tab.isCategory && tabHasModified(tab)
                let pinCount = tab == .pinned ? state.pinnedSettingIDs.count : 0

                Button {
                    selectedTab = tab
                } label: {
                    ZStack(alignment: .topTrailing) {
                        HStack(spacing: 2) {
                            Text(tab.shortTitle)
                                .font(PanelFont.label(style.isCompact ? 12 : 14))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                            if tab == .pinned && pinCount > 0 {
                                Text("\(pinCount)")
                                    .font(.system(size: style.isCompact ? 10 : 11, weight: .semibold, design: .monospaced))
                            }
                        }
                        .foregroundColor(selected ? Color.panelBlue : Color.white.opacity(0.85))
                        .frame(maxWidth: .infinity)
                        .frame(height: style.isCompact ? 28 : 32)
                        .background(selected ? Color.panelBlue.opacity(0.18) : Color.clear)
                        .overlay(
                            Rectangle().stroke(
                                selected ? Color.panelBlue : Color.white.opacity(0.45),
                                lineWidth: selected ? 1.5 : 1
                            )
                        )

                        if hasModified {
                            Circle()
                                .fill(Color.panelBlue)
                                .frame(width: 4.5, height: 4.5)
                                .padding(3)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(SidePressStyle())
            }
        }
    }

    @ViewBuilder
    private var emptyStateView: some View {
        VStack(spacing: 8) {
            if isSearching {
                Text("一致する設定がありません")
                    .font(PanelFont.label(style.isCompact ? 13 : 15))
                    .foregroundColor(Color.white.opacity(0.7))
            } else if selectedTab == .pinned {
                Text("よく使う設定はまだ登録されていません")
                    .font(PanelFont.label(style.isCompact ? 13 : 15))
                    .foregroundColor(Color.white.opacity(0.8))
                Text("各タブの項目にある ☆ を押すと、ここに固定して 0 スクロールで切り替えられます。")
                    .font(.system(size: style.noteFont(smallTextScale: state.smallTextScale)))
                    .foregroundColor(Color.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }

    // MARK: - 状態判定

    private func isAvailable(_ id: SettingItemID) -> Bool {
        if id == .bgDim {
            return state.bgImage != nil
        }
        return true
    }

    private func isNoteVisible(_ id: SettingItemID) -> Bool {
        guard id.noteText != nil else { return false }
        return state.showSettingNotes != toggledNotes.contains(id)
    }

    private func toggleNote(_ id: SettingItemID) {
        withAnimation(.easeInOut(duration: 0.14)) {
            if toggledNotes.contains(id) {
                toggledNotes.remove(id)
            } else {
                toggledNotes.insert(id)
            }
        }
    }

    private func tabHasModified(_ tab: SettingTab) -> Bool {
        SettingItemID.items(in: tab).contains { isAvailable($0) && isModified($0) }
    }

    private func isModified(_ id: SettingItemID) -> Bool {
        let eps = 1e-6
        switch id {
        case .musicVolume:
            return abs(state.musicVolume - EditorSettings.defaultMusicVolume) > eps
        case .noteVolume:
            return abs(state.noteVolume - EditorSettings.defaultNoteVolume) > eps
        case .noteSound:
            return state.noteSound != EditorSettings.defaultNoteSound
        case .sharpStretch:
            return state.sharpStretch != EditorSettings.defaultSharpStretch
        case .allowUnorderedSeg:
            return state.allowUnorderedSeg != EditorSettings.defaultAllowUnorderedSeg
        case .allowSegVerticalMove:
            return state.allowSegVerticalMove != EditorSettings.defaultAllowSegVerticalMove
        case .addSegPromoteHead:
            return state.addSegPromoteHead != EditorSettings.defaultAddSegPromoteHead
        case .gridCenterAlign:
            return state.gridCenterAlign != EditorSettings.defaultGridCenterAlign
        case .resnapExistingNotes:
            return state.resnapExistingNotes != EditorSettings.defaultResnapExistingNotes
        case .copyKeepsRangeOffset:
            return state.copyKeepsRangeOffset != EditorSettings.defaultCopyKeepsRangeOffset
        case .allowNoteOverflow:
            return state.allowNoteOverflow != EditorSettings.defaultAllowNoteOverflow
        case .holdDeselectSec:
            return abs(state.holdDeselectSec - EditorSettings.defaultHoldDeselectSec) > eps
        case .twoFingerUndoRedo:
            return state.twoFingerUndoRedo != EditorSettings.defaultTwoFingerUndoRedo
        case .snapViewToLFB:
            return state.snapViewToLFB != EditorSettings.defaultSnapViewToLFB
        case .clampToSongLength:
            return state.clampToSongLength != EditorSettings.defaultClampToSongLength
        case .bgDim:
            return abs(state.bgDim - EditorSettings.defaultBgDim) > eps
        case .touchEffect:
            return state.touchEffect != EditorSettings.defaultTouchEffect
        case .waveform:
            return state.showWaveform != EditorSettings.defaultShowWaveform
                || abs(state.waveformOpacity - EditorSettings.defaultWaveformOpacity) > eps
                || abs(state.waveformContrast - EditorSettings.defaultWaveformContrast) > eps
        case .spectrogram:
            return state.showSpectrogram != EditorSettings.defaultShowSpectrogram
                || state.spectrogramMode != EditorSettings.defaultSpectrogramMode
                || state.spectrogramChannel != EditorSettings.defaultSpectrogramChannel
                || state.spectrogramSuppressFlutter != EditorSettings.defaultSpectrogramSuppressFlutter
                || abs(state.spectrogramOpacity - EditorSettings.defaultSpectrogramOpacity) > eps
                || abs(state.spectrogramContrast - EditorSettings.defaultSpectrogramContrast) > eps
                || abs(state.melodyStrength - EditorSettings.defaultMelodyStrength) > eps
                || abs(state.melodyThreshold - EditorSettings.defaultMelodyThreshold) > eps
                || abs(state.edgeStrength - EditorSettings.defaultEdgeStrength) > eps
                || abs(state.edgeThreshold - EditorSettings.defaultEdgeThreshold) > eps
        case .smallTextScale:
            return abs(state.smallTextScale - EditorSettings.defaultSmallTextScale) > eps
        case .menuScale:
            return abs(state.menuScale - EditorSettings.defaultMenuScale) > eps
        case .noteHeightScale:
            return abs(state.noteHeightScale - EditorSettings.defaultNoteHeightScale) > eps
        case .uiAdjust:
            return state.uiAdjustMode
        case .advPanelWidth:
            return abs(state.advPanelWidth - EditorSettings.defaultAdvPanelWidth) > eps
        case .clipNotesToTrack:
            return state.clipNotesToTrack != EditorSettings.defaultClipNotesToTrack
        case .overflowTools:
            return false
        }
    }

    // MARK: - 項目ディスパッチ

    @ViewBuilder
    private func itemView(_ id: SettingItemID) -> some View {
        switch id {
        case .musicVolume:
            sliderItem(id: id, text: percent(state.musicVolume),
                       value: $state.musicVolume, range: 0...1, step: 0.05, onEditingChanged: nil)
        case .noteVolume:
            sliderItem(id: id, text: percent(state.noteVolume),
                       value: $state.noteVolume, range: 0...1, step: 0.05) { editing in
                if !editing { KeySound.shared.playNow() }
            }
        case .noteSound:
            noteSoundItem
        case .sharpStretch:
            checkItem(id: id, isOn: $state.sharpStretch)
        case .allowUnorderedSeg:
            checkItem(id: id, isOn: $state.allowUnorderedSeg)
        case .allowSegVerticalMove:
            checkItem(id: id, isOn: $state.allowSegVerticalMove)
        case .addSegPromoteHead:
            checkItem(id: id, isOn: $state.addSegPromoteHead)
        case .gridCenterAlign:
            checkItem(id: id, isOn: $state.gridCenterAlign)
        case .resnapExistingNotes:
            checkItem(id: id, isOn: $state.resnapExistingNotes)
        case .copyKeepsRangeOffset:
            checkItem(id: id, isOn: $state.copyKeepsRangeOffset)
        case .allowNoteOverflow:
            checkItem(id: id, isOn: $state.allowNoteOverflow)
        case .holdDeselectSec:
            sliderItem(id: id, text: String(format: "%.1f 秒", state.holdDeselectSec),
                       value: $state.holdDeselectSec, range: EditorState.holdRange, step: 0.1,
                       onEditingChanged: nil)
        case .twoFingerUndoRedo:
            checkItem(id: id, isOn: $state.twoFingerUndoRedo)
        case .snapViewToLFB:
            checkItem(id: id, isOn: $state.snapViewToLFB)
        case .clampToSongLength:
            checkItem(id: id, isOn: $state.clampToSongLength)
        case .bgDim:
            sliderItem(id: id, text: percent(state.bgDim),
                       value: $state.bgDim, range: 0...0.95, step: 0.05, onEditingChanged: nil)
        case .touchEffect:
            checkItem(id: id, isOn: $state.touchEffect)
        case .waveform:
            waveformVisualItem
        case .spectrogram:
            spectrogramVisualItem
        case .smallTextScale:
            sliderItem(id: id, text: percent(state.smallTextScale),
                       value: $state.smallTextScale, range: EditorState.smallTextScaleRange, step: 0.05,
                       onEditingChanged: nil)
        case .menuScale:
            sliderItem(id: id, text: percent(state.menuScale),
                       value: $state.menuScale, range: EditorState.menuScaleRange, step: 0.05,
                       onEditingChanged: nil)
        case .noteHeightScale:
            sliderItem(id: id, text: percent(state.noteHeightScale),
                       value: $state.noteHeightScale, range: EditorState.noteHeightScaleRange, step: 0.05,
                       onEditingChanged: nil)
        case .uiAdjust:
            checkItem(id: id, isOn: Binding(
                get: { state.uiAdjustMode },
                set: { on in
                    if on { state.enterUIAdjust() } else { state.exitUIAdjust() }
                }
            ))
        case .advPanelWidth:
            sliderItem(id: id, text: "\(Int(state.advPanelWidth))pt",
                       value: $state.advPanelWidth, range: EditorState.advPanelWidthRange, step: 4,
                       onEditingChanged: nil)
        case .clipNotesToTrack:
            checkItem(id: id, isOn: $state.clipNotesToTrack)
        case .overflowTools:
            overflowToolsItem
        }
    }

    // MARK: - 共通行パーツ (変更済みライン + 個別 ? + ☆ ピン留め)

    private func settingItemShell<Content: View>(id: SettingItemID, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            content()
            if isNoteVisible(id), let text = id.noteText {
                note(text)
            }
        }
        .padding(.leading, 8)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(isModified(id) ? Color.panelBlue : Color.clear)
                .frame(width: 2.5)
        }
    }

    private func itemAccessories(_ id: SettingItemID) -> some View {
        HStack(spacing: 2) {
            if id.noteText != nil {
                let open = isNoteVisible(id)
                Button {
                    toggleNote(id)
                } label: {
                    Image(systemName: open ? "questionmark.circle.fill" : "questionmark.circle")
                        .font(.system(size: style.isCompact ? 13 : 15))
                        .foregroundColor(open ? Color.panelBlue : Color.white.opacity(0.45))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            let pinned = state.isSettingPinned(id.rawValue)
            Button {
                state.toggleSettingPin(id.rawValue)
            } label: {
                Image(systemName: pinned ? "star.fill" : "star")
                    .font(.system(size: style.isCompact ? 12 : 14))
                    .foregroundColor(pinned ? Color.panelBlue : Color.white.opacity(0.38))
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func checkItem(id: SettingItemID, isOn: Binding<Bool>) -> some View {
        settingItemShell(id: id) {
            HStack(spacing: 6) {
                Button {
                    isOn.wrappedValue.toggle()
                } label: {
                    HStack(spacing: style.isCompact ? 10 : 12) {
                        ZStack {
                            Rectangle()
                                .stroke(isOn.wrappedValue ? Color.panelBlue : Color.white,
                                        lineWidth: style.isCompact ? 1.5 : 2)
                            if isOn.wrappedValue {
                                Image(systemName: "checkmark")
                                    .font(.system(size: style.checkMarkFont, weight: .bold))
                                    .foregroundColor(Color.panelBlue)
                            }
                        }
                        .frame(width: style.checkBoxSize, height: style.checkBoxSize)

                        Text(id.title)
                            .font(PanelFont.label(style.checkTitleFont))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)

                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: style.isCompact ? 30 : 34)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                itemAccessories(id)
            }
        }
    }

    private func sliderItem(id: SettingItemID, text: String, value: Binding<Double>,
                            range: ClosedRange<Double>, step: Double,
                            onEditingChanged: ((Bool) -> Void)?) -> some View {
        settingItemShell(id: id) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(id.title)
                        .font(PanelFont.label(style.settingTitleFont))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 4)
                    Text(text)
                        .font(PanelFont.label(style.settingTitleFont))
                        .foregroundColor(Color.panelBlue)
                    itemAccessories(id)
                }
                Slider(value: value, in: range, step: step, onEditingChanged: { editing in
                    onEditingChanged?(editing)
                })
                .tint(Color.panelBlue)
            }
        }
    }

    /// 補助スライダー行 (波形・スペクトログラムの子項目用)
    private func subSliderRow(title: String, text: String, value: Binding<Double>,
                              range: ClosedRange<Double>, step: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(PanelFont.label(style.isCompact ? 13 : 17))
                    .foregroundColor(Color.white.opacity(0.9))
                Spacer(minLength: 8)
                Text(text)
                    .font(PanelFont.label(style.isCompact ? 13 : 17))
                    .foregroundColor(Color.panelBlue)
            }
            Slider(value: value, in: range, step: step)
                .tint(Color.panelBlue)
        }
    }

    // MARK: - 個別複合項目

    private var noteSoundItem: some View {
        settingItemShell(id: .noteSound) {
            VStack(alignment: .leading, spacing: style.formSpacing) {
                HStack(spacing: 6) {
                    Text(SettingItemID.noteSound.title)
                        .font(PanelFont.label(style.settingTitleFont))
                        .foregroundColor(.white)
                    Spacer(minLength: 4)
                    itemAccessories(.noteSound)
                }
                VStack(spacing: style.formSpacing) {
                    HStack(spacing: style.isCompact ? 10 : 16) {
                        soundChoice(.hit)
                        soundChoice(.hit1)
                    }
                    HStack(spacing: style.isCompact ? 10 : 16) {
                        soundChoice(.hit2)
                        soundChoice(.sampleNormal)
                    }
                }
            }
        }
    }

    private func soundChoice(_ kind: NoteSoundKind) -> some View {
        SideChoice(title: kind.title, selected: state.noteSound == kind) {
            state.noteSound = kind
            KeySound.shared.playNow()
        }
    }

    private var waveformVisualItem: some View {
        settingItemShell(id: .waveform) {
            VStack(alignment: .leading, spacing: style.isCompact ? 8 : 10) {
                HStack(spacing: 6) {
                    Button {
                        state.showWaveform.toggle()
                    } label: {
                        HStack(spacing: style.isCompact ? 10 : 12) {
                            ZStack {
                                Rectangle()
                                    .stroke(state.showWaveform ? Color.panelBlue : Color.white,
                                            lineWidth: style.isCompact ? 1.5 : 2)
                                if state.showWaveform {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: style.checkMarkFont, weight: .bold))
                                        .foregroundColor(Color.panelBlue)
                                }
                            }
                            .frame(width: style.checkBoxSize, height: style.checkBoxSize)
                            Text(SettingItemID.waveform.title)
                                .font(PanelFont.label(style.checkTitleFont))
                                .foregroundColor(.white)
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: style.isCompact ? 30 : 34)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    itemAccessories(.waveform)
                }

                if state.showWaveform {
                    subSliderRow(title: "波形の不透明度", text: percent(state.waveformOpacity),
                                 value: $state.waveformOpacity, range: EditorState.visualOpacityRange, step: 0.05)
                    subSliderRow(title: "波形のコントラスト", text: String(format: "%.2f", state.waveformContrast),
                                 value: $state.waveformContrast, range: EditorState.visualContrastRange, step: 0.05)
                }
            }
        }
    }

    private var spectrogramVisualItem: some View {
        settingItemShell(id: .spectrogram) {
            VStack(alignment: .leading, spacing: style.isCompact ? 8 : 10) {
                HStack(spacing: 6) {
                    Button {
                        state.showSpectrogram.toggle()
                    } label: {
                        HStack(spacing: style.isCompact ? 10 : 12) {
                            ZStack {
                                Rectangle()
                                    .stroke(state.showSpectrogram ? Color.panelBlue : Color.white,
                                            lineWidth: style.isCompact ? 1.5 : 2)
                                if state.showSpectrogram {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: style.checkMarkFont, weight: .bold))
                                        .foregroundColor(Color.panelBlue)
                                }
                            }
                            .frame(width: style.checkBoxSize, height: style.checkBoxSize)
                            Text(SettingItemID.spectrogram.title)
                                .font(PanelFont.label(style.checkTitleFont))
                                .foregroundColor(.white)
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: style.isCompact ? 30 : 34)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    itemAccessories(.spectrogram)
                }

                if state.showSpectrogram {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("表示モード")
                            .font(PanelFont.label(style.isCompact ? 13 : 17))
                            .foregroundColor(Color.white.opacity(0.9))
                        VStack(spacing: style.isCompact ? 6 : 8) {
                            HStack(spacing: style.isCompact ? 8 : 10) {
                                spectrogramModeChoice(.standard)
                                spectrogramModeChoice(.melody)
                            }
                            spectrogramModeChoice(.edge2D)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("チャンネル分離 (M/S)")
                            .font(PanelFont.label(style.isCompact ? 13 : 17))
                            .foregroundColor(Color.white.opacity(0.9))
                        VStack(spacing: style.isCompact ? 6 : 8) {
                            spectrogramChannelChoice(.mid)
                            HStack(spacing: style.isCompact ? 8 : 10) {
                                spectrogramChannelChoice(.center)
                                spectrogramChannelChoice(.side)
                            }
                        }
                    }

                    Button {
                        state.spectrogramSuppressFlutter.toggle()
                    } label: {
                        HStack(spacing: style.isCompact ? 8 : 10) {
                            ZStack {
                                Rectangle()
                                    .stroke(state.spectrogramSuppressFlutter ? Color.panelBlue : Color.white,
                                            lineWidth: style.isCompact ? 1.5 : 2)
                                if state.spectrogramSuppressFlutter {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: style.isCompact ? 11 : 13, weight: .bold))
                                        .foregroundColor(Color.panelBlue)
                                }
                            }
                            .frame(width: style.isCompact ? 18 : 22, height: style.isCompact ? 18 : 22)
                            Text("揺らぎ抑制 (星屑カット)")
                                .font(PanelFont.label(style.isCompact ? 13 : 16))
                                .foregroundColor(.white)
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: style.isCompact ? 26 : 30)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    subSliderRow(title: "スペクトログラムの不透明度", text: percent(state.spectrogramOpacity),
                                 value: $state.spectrogramOpacity, range: EditorState.visualOpacityRange, step: 0.05)
                    subSliderRow(title: "スペクトログラムのコントラスト", text: String(format: "%.2f", state.spectrogramContrast),
                                 value: $state.spectrogramContrast, range: EditorState.visualContrastRange, step: 0.05)

                    if state.spectrogramMode == .melody {
                        subSliderRow(title: "アタック強調", text: percent(state.melodyStrength),
                                     value: $state.melodyStrength, range: EditorState.visualStrengthRange, step: 0.05)
                        subSliderRow(title: "閾値 (ノイズカット)", text: percent(state.melodyThreshold),
                                     value: $state.melodyThreshold, range: EditorState.visualThresholdRange, step: 0.02)
                    } else if state.spectrogramMode == .edge2D {
                        subSliderRow(title: "エッジ強調の強さ", text: percent(state.edgeStrength),
                                     value: $state.edgeStrength, range: EditorState.visualStrengthRange, step: 0.05)
                        subSliderRow(title: "閾値 (余韻カット)", text: percent(state.edgeThreshold),
                                     value: $state.edgeThreshold, range: EditorState.visualThresholdRange, step: 0.02)
                    }
                }
            }
        }
    }

    private func spectrogramModeChoice(_ mode: SpectrogramMode) -> some View {
        SideChoice(title: mode.title, selected: state.spectrogramMode == mode) {
            state.spectrogramMode = mode
        }
    }

    private func spectrogramChannelChoice(_ channel: SpectrogramChannel) -> some View {
        SideChoice(title: channel.title, selected: state.spectrogramChannel == channel) {
            state.spectrogramChannel = channel
        }
    }

    private var overflowToolsItem: some View {
        settingItemShell(id: .overflowTools) {
            VStack(alignment: .leading, spacing: style.formSpacing) {
                HStack(spacing: 6) {
                    Text(SettingItemID.overflowTools.title)
                        .font(PanelFont.label(style.settingTitleFont))
                        .foregroundColor(.white)
                    Spacer(minLength: 4)
                    itemAccessories(.overflowTools)
                }
                SideButton(title: "はみ出しノーツを数える") {
                    let r = state.overflowNotes()
                    if r.count == 0 {
                        state.showToast("はみ出しているノーツはありません", seconds: 2.6)
                    } else if let b = r.firstBeat {
                        state.showToast("はみ出し: \(r.count) 個 (最初は \(b.label))", seconds: 2.6)
                    }
                }
                SideButton(title: "はみ出しを枠に収める") {
                    state.fixOverflowNotes()
                }
            }
        }
    }

    /// 再生開始の下ごしらえの診断 (再生したあとに出る)
    @ViewBuilder
    private var playInfoText: some View {
        if !state.playInfo.isEmpty {
            Text(state.playInfo)
                .font(.system(size: style.noteFont(smallTextScale: state.smallTextScale), design: .monospaced))
                .foregroundColor(Color.laneCyan.opacity(0.8))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func percent(_ v: Double) -> String {
        "\(Int((v * 100).rounded()))%"
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: style.noteFont(smallTextScale: state.smallTextScale)))
            .foregroundColor(Color.white.opacity(0.55))
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}
