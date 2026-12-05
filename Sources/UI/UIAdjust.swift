import SwiftUI
import UIKit

// MARK: - UI調整モード (画面構成の調整)
//
// SETTING の「UI調整モード」をオンにすると、譜面の編集・再生などは一切できなくなり (画面全体のタッチを止める)、
// 画面構成だけを編集するモードになる (`UIAdjustLayer`)。
//   ・左の帯 (拍の番号と目盛り) の右端をドラッグ → 帯の幅が広がる (`EditorState.stripWidth`。従来は 145pt)。
//       ズーム (−/＋) と FX ボタン、帯の中の拍番号・目盛りも、幅に比例して大きくなる (`StripButtonLayout`)。
//       ノッチ / ダイナミックアイランド (横画面では左端・上下中央) とは重ならない:
//       −/＋ は島より上に収まる大きさまで、FX は島に掛かる位置になるときだけ、島を跨いで下へ移る。
//       それ以上は大きくならない (そこが限界)
//   ・右ボタン列の左端をドラッグ → 列の幅が広がる (`EditorState.rightPanelWidth`。iPad は 58pt、iPhone は 82pt が初めの幅)。
//       アイコンが幅に比例して大きくなる。ただし、縦に収まらなくなったり、アイコン同士の間隔
//       (アイコンの縁から縁まで) が従来より狭くなる大きさにはならない (そこが限界。`RightPanel.iconScaleLimit`)。
//       EDIT 中の列は、SETTING の「Undo / Redo を 2 点 / 3 点同時押しで行う」がオンだと ↶ ↷ の行が無くなる (アイコンが 9 → 8 個)。
//       そのぶん縦に収まる上限が上がり、「EDIT中は ◯%」が増える。幅そのものの上限 (maxPanelWidth) は、通常の列 (6 個) で決まるので変わらない
//       列の上下には、画面の角の丸みに合わせた余白を空ける (`DisplayShape.edgeMargin`。丸みが小さい機種ほど小さく、
//       直角の画面 (iPhone SE など) は 0)。そのぶん、丸みが小さい機種ほど限界が広い
//   ・「完了」で通常の画面に戻る。「リセット」で初めの幅 (帯 145pt / 右ボタン列 58pt (iPhone は 82pt)) に戻す
//   決めた幅は保存される (次回起動時も同じ)。UI調整モードそのものは保存しない (開くたびにオフ)

enum UIAdjust {
    /// 左の帯の幅 (設計 pt)。従来は 145。上限は従来の 3 倍 (レーンの最低幅が先に足りなくなるときは、そこまで)
    static let stripWidthDefault: CGFloat = 145
    static let stripWidthMax: CGFloat = 145 * 3
    /// 右ボタン列の幅 (設計 pt)。従来は 58 (本家の iPad)。アイコンの拡大率の基準 (幅 ÷ 58) もこれ
    static let panelWidthDefault: CGFloat = 58
    static let panelWidthMax: CGFloat = 58 * 3
    /// iPhone など小さい画面での、右ボタン列の初期の幅 (設計 pt)。
    /// 本家を iPhone で画面収録した画像から実測: 高さ 942px の画面で列の幅が 約 94px → 94 ÷ 942 × 820 ≒ 82。
    /// (iPad の 58 のままだと、画面が小さい iPhone では、列もアイコンも本家より細くなる)
    static let panelWidthPhone: CGFloat = 82
    /// 保存した幅が無いときの初期の幅と、「リセット」で戻る幅。iPhone は panelWidthPhone、それ以外は従来の 58
    static var panelWidthInitial: CGFloat {
        PhonePreview.isPhoneLike ? panelWidthPhone : panelWidthDefault
    }
    /// レーンに最低限残す幅 (設計 pt)。Adv. メニューを開いても、これだけは残るように上限を決める
    static let minLaneWidth: CGFloat = 360

    /// 左の帯の幅の上限。designWidth は設計画面の幅 (= 画面の幅 ÷ 倍率)
    static func maxStripWidth(designWidth: CGFloat, panelWidth: CGFloat, advWidth: CGFloat) -> CGFloat {
        let room = designWidth - SeekPanel.totalWidth - panelWidth - advWidth - minLaneWidth
        return max(stripWidthDefault, min(stripWidthMax, room))
    }

    /// 右ボタン列の幅の上限。アイコンがそれ以上大きくならない幅 (通常の列が縦に収まる限界) より、広げても意味が無い。
    /// 列の上下に空ける角丸ぶんの余白 (`EditorLayoutMetrics.edgeMargin`) は、角の丸みが小さい機種ほど小さく、直角の画面 (iPhone SE など) では 0 なので、
    /// そのぶん縦に収まる限界が上がり、上限も広くなる (iPhone 16 Pro 系で 約 85pt、X 系で 約 92pt、直角の画面で 約 108pt。初めの 82pt は、どの機種でも収まる)
    static func maxPanelWidth(designWidth: CGFloat, stripWidth: CGFloat, advWidth: CGFloat,
                              height: CGFloat, compact: Bool, edgeMargin: CGFloat? = nil) -> CGFloat {
        let room = designWidth - stripWidth - SeekPanel.totalWidth - advWidth - minLaneWidth
        let byIcons = panelWidthDefault * RightPanel.iconScaleLimit(forHeight: height, editing: false, compact: compact, edgeMargin: edgeMargin) + RightPanel.rightPad(compact: compact)
        return max(panelWidthDefault, min(panelWidthMax, min(room, byIcons)))
    }
}

// MARK: - 出し入れ

extension EditorState {
    /// UI調整モードに入る。再生を止め、メニューやウィンドウを閉じて、画面構成だけが見える状態にする
    func enterUIAdjust() {
        if isPlaying { pause() }
        popup = .none
        if sidePanel != nil { closeSidePanel() }
        uiAdjustMode = true
    }

    func exitUIAdjust() {
        uiAdjustMode = false
    }

    /// 帯と右ボタン列の幅を、初めの大きさに戻す (帯は 145pt。右ボタン列は iPad で 58pt、iPhone で 82pt)
    func resetUIAdjust() {
        stripWidth = UIAdjust.stripWidthDefault
        rightPanelWidth = UIAdjust.panelWidthInitial
    }
}

// MARK: - ノッチ / ダイナミックアイランド Environment

private struct NotchBandKey: EnvironmentKey { static let defaultValue: ClosedRange<CGFloat>? = nil }

extension EnvironmentValues {
    /// 左端のノッチ / 島が占める縦の範囲 (設計 pt、画面の上端から)。無い機種は nil。EditorHostView が EditorLayoutMetrics から入れる
    var notchBand: ClosedRange<CGFloat>? {
        get { self[NotchBandKey.self] }
        set { self[NotchBandKey.self] = newValue }
    }
}

// MARK: - 左の帯の上のボタン (−/＋ と FX) の配置

/// ズーム (−/＋) と FX ボタンの大きさと位置。左の帯の幅に比例して大きくなる (scale = 帯の幅 ÷ 145)。
/// 島のある機種では、島に掛からない範囲に収める:
///   ・−/＋ とその下の「Zoom n」は、島より上に収まる大きさまで
///   ・FX は、ふだんは「Zoom n」の下。大きくなって島に掛かる位置になるときは、島を跨いで島の下へ移る
/// scale = 1 のときは、これまでと同じ位置になる (島に掛からない)。
struct StripButtonLayout {
    /// 実際に使うボタンの拡大率 (要求より小さいことがある)
    var scale: CGFloat
    /// 要求の拡大率まで大きくできなかったか (島 / 画面の高さが限界)
    var limited: Bool
    /// 島を跨いで、FX を島の下に置いているか
    var jumped: Bool
    /// −の当たり判定の上端 / −と＋のすき間 / 「Zoom n」の文字の大きさ / FX の当たり判定の上端 (どれも設計 pt、帯の上端から)
    var minusTop: CGFloat
    var gap: CGFloat
    var labelFont: CGFloat
    var fxTop: CGFloat

    /// 島との間に空ける余白 (設計 pt)
    private static let notchMargin: CGFloat = 8
    /// 画面の下端に残す余白 (設計 pt)
    private static let bottomMargin: CGFloat = 8

    /// ボタン 1 つの当たり判定の大きさ。見た目 (39 × 45 に scale) より小さくはならない。
    /// コンパクト表示 (iPhone) では、見た目より広げる (DesignScreen.hitLength)
    static func hit(forScale k: CGFloat, compact: Bool, designScale: CGFloat) -> CGSize {
        let vw = 39 * k
        let vh = 45 * k
        return CGSize(width: max(vw, DesignScreen.hitLength(vw, scale: designScale, compact: compact)),
                      height: max(vh, DesignScreen.hitLength(vh, scale: designScale, compact: compact)))
    }

    /// 要求の拡大率から、実際に使える大きさと位置を決める。収まらないときは、1 まで少しずつ小さくする
    static func resolve(requested: CGFloat, compact: Bool, designScale: CGFloat,
                        band: ClosedRange<CGFloat>?) -> StripButtonLayout {
        let want = max(1, requested)
        var k = want
        while k > 1 {
            let (layout, fits) = make(scale: k, compact: compact, designScale: designScale, band: band)
            if fits {
                var l = layout
                l.limited = k < want - 0.005
                return l
            }
            k -= 0.01
        }
        var l = make(scale: 1, compact: compact, designScale: designScale, band: band).0
        l.limited = want > 1.005
        return l
    }

    private static func make(scale k: CGFloat, compact: Bool, designScale: CGFloat,
                             band: ClosedRange<CGFloat>?) -> (StripButtonLayout, Bool) {
        let h = hit(forScale: k, compact: compact, designScale: designScale)
        let visualH = 45 * k
        let slack = (h.height - visualH) / 2          // 当たり判定の中で、見た目が上下に空ける分
        let top: CGFloat = compact ? 60 : 10.75
        let gap: CGFloat = compact ? 4 : 12.25
        let labelFont: CGFloat = (compact ? 17 : 10) * k
        let labelBottom = top + h.height + gap + h.height + 3 + labelFont * 1.2

        // FX の当たり判定の上端。コンパクト表示は「Zoom n」のすぐ下、それ以外は従来の位置 (159.5) か、それより下
        var fxTop = compact ? labelBottom + 4 : max(159.5, labelBottom + 12)
        var jumped = false
        if let b = band {
            let visTop = fxTop + slack
            let visBottom = visTop + visualH
            if visBottom > b.lowerBound && visTop < b.upperBound {
                fxTop = b.upperBound + notchMargin - slack      // 島を跨いで、島の下へ
                jumped = true
            }
        }

        var fits = fxTop + slack + visualH <= DesignScreen.height - bottomMargin
        if let b = band, labelBottom > b.lowerBound - 2 { fits = false }    // −/＋ と「Zoom n」は、島より上に収める
        let layout = StripButtonLayout(scale: k, limited: false, jumped: jumped,
                                       minusTop: top, gap: gap, labelFont: labelFont, fxTop: fxTop)
        return (layout, fits)
    }
}

// MARK: - UI調整モードの画面 (実寸ネイティブ座標)

/// UI調整モードのあいだ、NativeEditorOverlayLayer (`.scaleEffect` の外・実寸 pt) の一番上に重ねる層。
/// 下のエディタへのタッチは全部止める (譜面の編集も再生もできない)。左の帯の右端と、右ボタン列の左端に、
/// 幅を変えるための持ち手を出す。持ち手・札・ボタンはすべて実寸ネイティブ pt で描画する。
struct UIAdjustLayer: View {
    let state: EditorState
    @Environment(\.editorLayout) private var layout

    @State private var stripGrab: CGFloat? = nil      // 帯の右端を掴んだときの、指と右端のずれ (実寸 pt)
    @State private var panelGrab: CGFloat? = nil      // 右ボタン列の左端を掴んだときの、指と左端のずれ (実寸 pt)

    /// この層の座標系の名前 (持ち手が動いても、指の位置が揺れないようにするため)
    private static let space = "uiAdjustRoot"

    var body: some View {
        if state.uiAdjustMode {
            GeometryReader { proxy in
                content(W: proxy.size.width, H: proxy.size.height)
            }
        }
    }

    @ViewBuilder
    private func content(W: CGFloat, H: CGFloat) -> some View {
        let s = max(layout.designScale, 0.2)
        let designW = W / s
        let designH = DesignScreen.height
        let sw = state.stripWidth
        let pw = state.rightPanelWidth
        let swScreen = sw * s
        let pwScreen = pw * s
        let tint = Color.panelBlue
        let stripLayout = StripButtonLayout.resolve(requested: sw / UIAdjust.stripWidthDefault,
                                                    compact: layout.isCompact, designScale: s, band: layout.notchBand)
        let stripAtLimit = sw >= UIAdjust.maxStripWidth(designWidth: designW, panelWidth: pw, advWidth: CGFloat(state.advPanelWidth)) - 0.5
        let panelMax = UIAdjust.maxPanelWidth(designWidth: designW, stripWidth: sw, advWidth: CGFloat(state.advPanelWidth),
                                              height: designH, compact: layout.isCompact, edgeMargin: layout.edgeMargin)
        let panelAtLimit = pw >= panelMax - 0.5
        ZStack(alignment: .topLeading) {
            // 下のエディタのタッチを全部止める (ほんの少し暗くして、調整中だと分かるようにする)
            Color.black.opacity(0.3)
                .frame(width: W, height: H)
                .contentShape(Rectangle())
                .onTapGesture {}
            // 調整できる 2 つの領域 (実寸 pt)
            tint.opacity(0.14)
                .frame(width: swScreen, height: H)
                .allowsHitTesting(false)
            tint.opacity(0.14)
                .frame(width: pwScreen, height: H)
                .offset(x: W - pwScreen)
                .allowsHitTesting(false)
            handle(atLimit: stripAtLimit, H: H, gesture: stripDrag(designW: designW, scale: s))
                .offset(x: swScreen - 30)
            handle(atLimit: panelAtLimit, H: H, gesture: panelDrag(W: W, designW: designW, designH: designH, scale: s))
                .offset(x: W - pwScreen - 30)
            banner(stripLayout: stripLayout, stripLimit: stripAtLimit, panelLimit: panelAtLimit,
                   W: W, designH: designH, scale: s)
        }
        .frame(width: W, height: H, alignment: .topLeading)
        .coordinateSpace(name: Self.space)
    }

    // MARK: 持ち手

    /// 縦の線と、真ん中の ⇔ の丸み。限界まで動かしたら橙色にする (実寸 pt)
    private func handle<G: Gesture>(atLimit: Bool, H: CGFloat, gesture: G) -> some View {
        let c = atLimit ? Color.orange : Color.panelBlue
        return ZStack {
            Rectangle()
                .fill(c)
                .frame(width: 3, height: H)
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black.opacity(0.78))
                .frame(width: 34, height: 84)
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(c, lineWidth: 2)
                .frame(width: 34, height: 84)
            Image(systemName: "arrow.left.and.right")
                .font(.system(size: 20, weight: .bold))
                .foregroundColor(c)
        }
        .frame(width: 60, height: H)                 // 指で掴める幅 (実寸 60pt)
        .contentShape(Rectangle())
        .gesture(gesture)
    }

    private func stripDrag(designW: CGFloat, scale s: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space))
            .onChanged { v in
                if stripGrab == nil { stripGrab = state.stripWidth * s - v.startLocation.x }
                let maxW = UIAdjust.maxStripWidth(designWidth: designW, panelWidth: state.rightPanelWidth,
                                                  advWidth: CGFloat(state.advPanelWidth))
                let target = (v.location.x + (stripGrab ?? 0)) / s
                let nv = min(max(target, UIAdjust.stripWidthDefault), maxW)
                if abs(nv - state.stripWidth) > 0.01 { state.stripWidth = nv }
            }
            .onEnded { _ in stripGrab = nil }
    }

    private func panelDrag(W: CGFloat, designW: CGFloat, designH: CGFloat, scale s: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space))
            .onChanged { v in
                if panelGrab == nil { panelGrab = (W - state.rightPanelWidth * s) - v.startLocation.x }
                let maxW = UIAdjust.maxPanelWidth(designWidth: designW, stripWidth: state.stripWidth,
                                                  advWidth: CGFloat(state.advPanelWidth), height: designH,
                                                  compact: layout.isCompact, edgeMargin: layout.edgeMargin)
                let leftScreen = v.location.x + (panelGrab ?? 0)
                let target = (W - leftScreen) / s
                let nv = min(max(target, UIAdjust.panelWidthDefault), maxW)
                if abs(nv - state.rightPanelWidth) > 0.01 { state.rightPanelWidth = nv }
            }
            .onEnded { _ in panelGrab = nil }
    }

    // MARK: 上の札 (説明・今の倍率・リセット / 完了)

    private func banner(stripLayout: StripButtonLayout, stripLimit: Bool, panelLimit: Bool,
                        W: CGFloat, designH: CGFloat, scale s: CGFloat) -> some View {
        let stripPct = Int((state.stripWidth / UIAdjust.stripWidthDefault * 100).rounded())
        let buttonPct = Int((stripLayout.scale * 100).rounded())
        let want = RightPanel.contentWidth(panelWidth: state.rightPanelWidth, compact: layout.isCompact) / UIAdjust.panelWidthDefault
        let mainPct = Int((min(want, RightPanel.iconScaleLimit(forHeight: designH, editing: false, compact: layout.isCompact,
                                                               edgeMargin: layout.edgeMargin)) * 100).rounded())
        // EDIT 中の列は、SETTING の「Undo / Redo を 2 点 / 3 点同時押しで行う」がオンだと ↶ ↷ の行が無くなり、そのぶん縦に大きくできる
        let editPct = Int((min(want, RightPanel.iconScaleLimit(forHeight: designH, editing: true, compact: layout.isCompact,
                                                               hideUndoRedo: state.twoFingerUndoRedo,
                                                               edgeMargin: layout.edgeMargin)) * 100).rounded())
        let laneLeft = (state.stripWidth + SeekPanel.totalWidth) * s
        let laneW = max(1, W - state.rightPanelWidth * s - laneLeft)

        let line1 = "左の帯 \(stripPct)%  ボタン \(buttonPct)%" + (stripLayout.limited ? " (上限)" : "") + (stripLimit ? "  帯は最大" : "")
        let line2 = "右メニュー \(mainPct)%" + (panelLimit ? " (上限)" : "") + "  EDIT中は \(editPct)% (縦に収まる範囲)"

        return VStack(spacing: 6) {
            Text("UI調整モード")
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(.white)
            Text("青い線をドラッグして、左の帯・右メニューの幅を変えます")
                .font(.system(size: 11))
                .foregroundColor(Color.white.opacity(0.75))
                .multilineTextAlignment(.center)
            Text(line1)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(Color.panelBlue)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(line2)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(Color.panelBlue)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            HStack(spacing: 12) {
                pill("リセット", prominent: false) { state.resetUIAdjust() }
                pill("完了", prominent: true) { state.exitUIAdjust() }
            }
            .padding(.top, 4)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.85)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.35), lineWidth: 1))
        .frame(maxWidth: max(220, laneW - 12))
        .frame(width: laneW, alignment: .top)
        .padding(.top, 14)
        .offset(x: laneLeft)
    }

    private func pill(_ title: String, prominent: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(prominent ? Color.black : Color.white)
                .padding(.horizontal, 22)
                .frame(height: 44)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(prominent ? Color.panelBlue : Color.white.opacity(0.2)))
        }
        .buttonStyle(.plain)
    }
}
