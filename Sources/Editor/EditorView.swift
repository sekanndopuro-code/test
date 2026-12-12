import SwiftUI
import UIKit

// MARK: - 単一 120Hz CADisplayLink に同期して描き直す Canvas

/// EditorState の単一 120Hz CADisplayLink が加算する `displayTick` と
/// 停止中の操作トリガ (`trigger`) に同期して再描画する軽量 Canvas。
/// 旧 `FrameCanvas` の `TimelineView(.animation)` を撤廃し、フレームループを 1 本へ統合した。
struct SyncedCanvas<Trigger: Equatable>: View {
    let tick: UInt64
    let trigger: Trigger
    let draw: (GraphicsContext, CGSize) -> Void

    var body: some View {
        let t = tick
        let sig = trigger
        Canvas { ctx, size in
            _ = t
            _ = sig
            draw(ctx, size)
        }
    }
}

// MARK: - 背景画像 (画面全体)

/// 最初に読み込んだ背景画像を、画面いっぱい (ホームインジケータの下まで) に敷いて、黒を重ねて暗くする。
/// 帯・タイムライン・レーン・右ボタン列は透明に描くので、画像がすべての下に透けて見える。
/// 画像が無いときは、これまでどおり真っ黒。暗さは SETTING の「背景画像の暗さ」で変える
struct EditorBackground: View {
    let document: ChartDocument
    let settings: EditorSettings

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                if let img = document.bgImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                    Color.black.opacity(settings.bgDim)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

// MARK: - 譜面レーン

struct LaneView: View {
    let state: EditorState

    /// 1回のタッチ (指を置いてから離すまで) の使い道。最初の1回で決まり、離すまで変わらない
    private enum Session {
        case idle
        case tool      // 編集ツールで操作 (配置 / 選択 / 移動 / 削除 ...)
        case pan       // 上下スライドでスクロール
    }

    @State private var session: Session = .idle
    @State private var touchStart: CGPoint? = nil    // 今のタッチの始点 (タッチの見分けに使う)
    @State private var scrollOrigin: Double? = nil
    @State private var pinchStart: Double? = nil     // ピンチ開始時の表示拍数
    @State private var panBlocked = false            // ピンチ中・直後は、指が1本残ってもスクロールしない
    @GestureState private var pinchActive = false    // ピンチ中だけ true (途中で取り消されても自動で false に戻る)
    @GestureState private var laneDragging = false   // ドラッグ中だけ true (キャンセル時の状態残留を防ぐ)

    /// レーンの右隣のボタン列の幅 (ノーツがレーンの右端からはみ出したとき、この下まで描く)。UI調整モードで変えた幅に従う
    private var spillRight: CGFloat { state.rightPanelWidth }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            // レーンの左端が、エディタ全体の左端からどれだけ右にあるか (左の帯・シークバー・Adv. メニューの幅。Adv. の開閉アニメーションにも追従する)
            let spillL = max(0, proxy.frame(in: .named(EditorView.rootSpace)).minX)
            let spillR = spillRight

            // タッチを受けるのは、これまでどおりレーンの枠の中だけ。描画は下の overlay が、枠の外まで広げて行う。
            Color.clear
                .contentShape(Rectangle())
                .gesture(laneGesture(size: size))
                .simultaneousGesture(pinchGesture)
                .onChange(of: pinchActive) { _, active in
                    if !active {
                        pinchStart = nil    // ピンチの onEnded が届かなかった場合の保険
                        if !laneDragging { panBlocked = false }
                    }
                }
                .onChange(of: laneDragging) { _, active in
                    if !active && session != .idle {
                        if session == .tool {
                            state.cancelInterruptedLaneTool()
                        } else {
                            state.holdCancel()
                        }
                        session = .idle
                        touchStart = nil
                        scrollOrigin = nil
                        panBlocked = false
                    }
                }
                .overlay(alignment: .topLeading) {
                    // 枠をはみ出したノーツ (リボン・点・棒) も、本家と同じく左の帯・シークバー・右のボタン列の下まで描く。
                    // Metal 単一パイプラインへ一本化し、状態監視は Coordinator 側の withObservationTracking へ委譲することで
                    // 120Hz スクロール・再生時の SwiftUI body 再評価と巨大 Trigger 比較を完全に排除する。
                    EditorLaneMetalView(
                        state: state,
                        laneSize: size,
                        spillL: spillL,
                        spillR: spillR
                    )
                    .frame(width: size.width + spillL + spillR, height: size.height)
                    .offset(x: -spillL)
                    .allowsHitTesting(false)
                }
                // EDIT を開いている間は、どのツール (未選択 / LASSO / Remove なども) でも常に出す。
                // LASSO などで選んだノーツの幅を、その場で変えられるようにするため
                .overlay(alignment: .bottom) {
                    if state.editing || state.bpmDetectMode || state.traceWipeMode {
                        widthBar
                    }
                }
                .overlay(alignment: .top) {
                    if state.bpmDetectMode {
                        BPMDetectOverlay(state: state)
                    } else if state.editing && !state.traceWipeMode && (state.hasLayer2 || state.hasTraceHosts) {
                        LayerSwitchOverlay(state: state)
                    }
                }
        }
        // ここで .clipped() はしない (枠の外まで描くため)。左の帯・シークバーより下の層に置くのは EditorView 側の zIndex
    }

    /// 新しいタッチの始まりの処理 (使い道を決める)。onChanged の最初の1回で呼ぶ。
    /// 指が触れてすぐ離れた短いタップでは、onChanged が1回も呼ばれずに onEnded だけ届くことがあるので、onEnded からも呼ぶ。
    /// - Returns: 編集ツールのタッチとして始めたら true (呼び出し側は、この回の続きの処理をしない)
    @discardableResult
    private func beginSession(_ v: DragGesture.Value, size: CGSize) -> Bool {
        touchStart = v.startLocation
        scrollOrigin = nil
        panBlocked = pinchStart != nil      // 本当にピンチの最中のときだけ、スクロールを止める
        // 編集ツールを選んでいるときだけ編集操作。未選択 (または閲覧モード) のときは上下スライドだけ
        // ピンチ中はツール操作を開始しない
        session = (!panBlocked && state.laneToolActive) ? .tool : .pan
        state.holdCancel()
        if session == .tool {
            state.laneTouch(start: v.startLocation, current: v.location, size: size, phase: .began)
            return true
        }
        if !panBlocked { state.holdBegan() }     // ツール未選択: 押し続けると選択が解除される (SETTING の秒数)
        return false
    }

    private func laneGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($laneDragging) { _, active, _ in
                active = true
            }
            .onChanged { v in
                // 新しいタッチかどうかは、始点 (startLocation) でも見分ける。
                // ピンチに取り消されたタッチは onEnded が届かないことがあり、session / panBlocked が残ったままになる。
                // その状態だと、ピンチの後の最初のドラッグが「ピンチの続き」と見なされて無視されていた。
                if session == .idle || touchStart != v.startLocation {
                    if beginSession(v, size: size) { return }
                }
                switch session {
                case .tool:
                    state.laneTouch(start: v.startLocation, current: v.location, size: size, phase: .changed)
                case .pan:
                    if hypot(v.translation.width, v.translation.height) > state.tapDragThreshold { state.holdCancel() }
                    if panBlocked { return }
                    if scrollOrigin == nil {
                        if state.isPlaying { state.pause() }
                        scrollOrigin = state.bpmDetectMode ? state.bpmDetect.viewSec : state.viewBeat
                    }
                    if state.bpmDetectMode {
                        let pps = Double(size.height) / max(0.05, state.bpmDetect.visibleSec)
                        if let o = scrollOrigin, v.translation.height != 0 {
                            state.setBPMDetectViewSec(o + Double(v.translation.height) / pps)
                        }
                    } else {
                        let ppb = Double(size.height) / state.visibleBeats
                        // 触れただけ (まだ動かしていない) では位置を動かさない: スナップで触れた瞬間に飛ばないように
                        if let o = scrollOrigin, v.translation.height != 0 {
                            state.scrollViewBeat(o + Double(v.translation.height) / ppb)
                        }
                    }
                case .idle:
                    break
                }
            }
            .onEnded { v in
                state.holdCancel()
                if state.multiFingerConsumed {
                    state.multiFingerConsumed = false
                    state.multiFingerTouchActive = false
                    session = .idle
                    touchStart = nil
                    scrollOrigin = nil
                    panBlocked = false
                    return
                }
                // onChanged が1回も届かないまま離された (指が触れてすぐ離れた短いタップ。メニューを閉じた直後などに起きる) とき。
                // これまでは session が idle のままで、タップが丸ごと無視されていた (Time range の始点・LASSO のタップ解除が反応しない)。
                // 編集ツールのときだけ、ここで「始まり → 終わり」を続けて処理する
                if (session == .idle || touchStart != v.startLocation) && !panBlocked && state.laneToolActive {
                    beginSession(v, size: size)
                }
                if session == .tool {
                    // 2 本 / 3 本指のタップ (Undo / Redo) の途中だったら、1 本目の指の操作 (ノーツを置く・選択を変える) は取り消す
                    // (オフのときは multiFingerTouchActive が立たないので、これまでどおり)
                    if state.multiFingerTouchActive && state.cancelLaneTouchForMultiFinger() {
                        // 取り消した
                    } else {
                        state.laneTouch(start: v.startLocation, current: v.location, size: size, phase: .ended)
                    }
                }
                session = .idle
                touchStart = nil
                scrollOrigin = nil
                panBlocked = false
            }
    }

    /// ピンチでズーム (編集ツール未選択 / 閲覧モードのときだけ)。再生ラインの位置を基準に拡大縮小する
    private var pinchGesture: some Gesture {
        MagnificationGesture()
            .updating($pinchActive) { _, active, _ in active = true }
            .onChanged { scale in
                if state.laneToolActive { return }
                // 2 本指のタップ (Undo) のとき、指の間隔がほんの少し揺れただけでズームが動かないように、
                // 「2 本 / 3 本指で Undo / Redo」がオンのあいだは、5% 以上の変化があるまで、ピンチを始めない
                if pinchStart == nil && state.twoFingerUndoRedo && abs(scale - 1) < 0.05 { return }
                state.holdCancel()                      // ピンチは長押しではない
                if !panBlocked { panBlocked = true }    // ピンチ中は上下スクロールしない
                if pinchStart == nil {
                    if state.bpmDetectMode {
                        state.cancelBPMDetectTouchForPinch()
                        session = .idle
                    }
                    pinchStart = state.bpmDetectMode ? state.bpmDetect.visibleSec : state.visibleBeats
                    scrollOrigin = nil
                }
                if let s0 = pinchStart {
                    if state.bpmDetectMode {
                        state.bpmDetect.pinchZoom(startVisibleSec: s0, scale: Double(scale))
                    } else {
                        state.pinchZoom(startVisibleBeats: s0, scale: Double(scale))
                    }
                }
            }
            .onEnded { _ in
                pinchStart = nil
            }
    }

    /// ノーツ幅スライダー。本家と同じく、レーンの左端 (x=0) から、置かれるノーツの幅の位置までを、透明な白の単色の帯で見せる。
    /// 文字・つまみ・暗い土台は出さない。レーンの x=0〜255 とぴったり同じ位置に置く (レーンの描画と同じ trackL / trackW を使う)。
    /// 帯は本家の位置 (画面の下端から約 19pt 上、高さ 18pt) に描き、指で触れる範囲はその周りの下端まで広くとっている
    private var widthBar: some View {
        GeometryReader { proxy in
            let g = LaneGeo(W: proxy.size.width, H: DesignScreen.height, viewBeat: 0, ppb: 1)
            LaneWidthSlider(
                value: Binding(
                    get: { state.snapWidth(state.widthUnits) },      // グリッド有効時は、ノーツに入る幅 (1マスの整数倍) をそのまま見せる
                    set: { state.widthSliderMoved($0) }      // 選択中のノーツがあれば、その幅も変わる
                ),
                trackL: g.trackL,
                trackW: g.trackW,
                onBegan: { state.widthSliderBegan() },
                onEnded: { state.widthSliderEnded() }
            )
        }
        .frame(height: max(LaneWidthSlider.touchHeight, DesignScreen.height * (1.0 - 0.9134)))
    }
}

/// レーンに合わせたノーツ幅スライダー (1〜255)
/// 座標は LaneView と同じ (左端 = レーンビューの左端)。x = trackL + 幅/255 × trackW が、帯の右端
struct LaneWidthSlider: View {
    @Binding var value: Int
    let trackL: CGFloat
    let trackW: CGFloat
    var onBegan: () -> Void = {}                 // 指を置いた瞬間 / 離した瞬間
    var onEnded: () -> Void = {}
    @State private var grab: CGFloat? = nil      // 帯の右端を掴んだときの、指と右端のずれ
    @GestureState private var touching = false   // 指が触れている間だけ true (取り消されても自動で false に戻る)

    static let touchHeight: CGFloat = 60         // 指で触れる範囲の高さ (画面の下端から。下端の edgeDead も含む)
    static let barHeight: CGFloat = 18           // 帯の高さ (本家の実測 約 18pt)
    static let barBottom: CGFloat = 19           // 帯の下端から画面の下端までの距離 (本家の実測 約 19pt)
    /// 画面の下端のこの高さ (ホームバーの所) は、スライダーを始められない。ここから横になぞり始めると、
    /// iPad がホームバーの操作 (アプリの切り替えなど) と見なして、スライダーが動かなくなるため。
    /// 帯のすぐ下までなので、帯そのものは全部触れる
    static let edgeDead: CGFloat = barBottom

    private let minValue = 1
    private let maxValue = 255

    private func xOf(_ v: Int) -> CGFloat {
        trackL + CGFloat(v) / 255.0 * trackW
    }

    var body: some View {
        let hx = xOf(value)
        // 判定線より下の全領域をスライダーの当たり判定にし、バーの見た目位置だけ barBottom で維持する
        ZStack(alignment: .bottomLeading) {
            Color.clear
            HStack(spacing: 0) {
                Color.clear.frame(width: trackL, height: Self.barHeight)
                // 左端 → 右端 (= ノーツの幅)。本家と同じ透明な白 (背景に対して約 50% の白)
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.white.opacity(0.5))
                    .frame(width: max(0, hx - trackL), height: Self.barHeight)
                Spacer(minLength: 0)
            }
            .padding(.bottom, Self.barBottom)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($touching) { _, active, _ in active = true }
                .onChanged { v in
                    if grab == nil {
                        // 帯の右端の近くを掴んだら、ずれを保ったまま動かす。それ以外はタッチした位置へ移る
                        let tx = xOf(value)
                        grab = abs(v.startLocation.x - tx) <= 26 ? tx - v.startLocation.x : 0
                        onBegan()
                    }
                    let px = v.location.x + (grab ?? 0)
                    let u = Int(((px - trackL) / trackW * 255.0).rounded())
                    let nv = min(maxValue, max(minValue, u))
                    if nv != value { value = nv }
                }
                .onEnded { _ in
                    grab = nil
                    onEnded()
                }
        )
        .onChange(of: touching) { _, active in
            // システムジェスチャーや2本目の指でタッチが取り消されると、onEnded は届かない。
            // そのまま grab が残ると、次のタッチで onBegan が呼ばれず、選択中のノーツの幅が変わらなくなる (onEnded は何度呼んでも安全)
            if !active {
                grab = nil
                onEnded()
            }
        }
    }
}

// MARK: - 左の縦長タイムライン (ノーツ配置中のスクロール用) + ズーム

private struct StripCanvasTrigger: Equatable {
    let viewBeat: Double
    let zoomLevel: Double
    let snapDen: Int
    let compactLayout: Bool
    let stripWidth: CGFloat
    let clampToSongLength: Bool
}

struct StripView: View {
    /// 左の帯 (拍の番号と目盛り) の幅。本家 (iPad Air 4 の横画面 1180pt) では 約 145pt。
    /// この幅 + シークバー 66 + 時刻 38 で、レーン (左の番号の欄 25.2pt を含む) の左端が 249pt になる。
    /// 本家の帯は、右に約10pt の暗い側面 (斜めの面取り) が続く。側面はシークバーの左端に重なるので、SeekRenderer が描く。
    /// これは従来 (本家) の幅。実際の幅は state.stripWidth (UI調整モードで広げられる。UIAdjust.swift)
    static let width: CGFloat = UIAdjust.stripWidthDefault

    let state: EditorState
    @Environment(\.editorCompact) private var compact
    @Environment(\.designScale) private var designScale
    @Environment(\.notchBand) private var notchBand
    @State private var origin: Double? = nil
    @State private var scrollBeats: Double = 1      // ドラッグを始めたときの「帯の高さ全体 = 何拍か」(ズームに比例。ドラッグ中は固定)
    @GestureState private var touching = false      // 指が触れている間だけ true (取り消されても自動で false に戻る)

    var body: some View {
        let tick = state.viewport.displayTick
        let trigger = StripCanvasTrigger(
            viewBeat: state.bpmDetectMode ? state.bpmDetect.viewSec : state.viewport.viewBeat,
            zoomLevel: state.bpmDetectMode ? state.bpmDetect.visibleSec : state.viewport.zoomLevel,
            snapDen: state.viewport.snapDen,
            compactLayout: state.viewport.compactLayout,
            stripWidth: state.settings.stripWidth,
            clampToSongLength: state.settings.clampToSongLength
        )
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                SyncedCanvas(tick: tick, trigger: trigger) { ctx, size in
                    StripRenderer.draw(ctx: ctx, size: size, state: state)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($touching) { _, active, _ in active = true }
                        .onChanged { v in
                            if origin == nil {
                                if state.isPlaying { state.pause() }
                                if state.bpmDetectMode {
                                    origin = state.bpmDetect.viewSec
                                    scrollBeats = max(0.05, state.bpmDetect.visibleSec)
                                } else {
                                    origin = state.viewBeat
                                    // スクロール量はズームに比例させる。ドラッグ中に別の指でズームが変わっても飛ばないよう、始めた時点の値で固定する
                                    scrollBeats = state.stripScrollBeats
                                }
                            }
                            let ppb = Double(proxy.size.height) / scrollBeats
                            if let o = origin, v.translation.height != 0 {
                                if state.bpmDetectMode {
                                    state.setBPMDetectViewSec(o + Double(v.translation.height) / ppb)
                                } else {
                                    state.scrollViewBeat(o + Double(v.translation.height) / ppb)
                                }
                            }
                        }
                        .onEnded { _ in origin = nil }
                )
                .onChange(of: touching) { _, active in
                    if !active { origin = nil }     // 取り消されて onEnded が届かなくても、次のドラッグが古い位置から始まらないように
                }

                // 本家の実測: − の上端は画面の上から 10.75pt、＋はその 57.25pt 下 (ボタンの高さ 45pt + すき間 12.25pt)
                // コンパクト表示 (iPhone) では、画面の角丸に − の記号が掛からないよう、列全体を下へずらす。
                // 下げ量は一番角丸の大きい iPhone 16 Pro 系 (実寸 半径 55pt) 基準:
                // − の記号中心が実寸 約44pt の高さに来て、記号の左端 (実寸 左から約2pt) でも
                // 角丸の弧 (その x では実寸 約41pt) より下に収まる。
                // あわせて、当たり判定を広げたぶんボタンが縦に伸びるので、すき間は詰める (12.25 → 4)。
                // それでも FX の見た目の下端は実寸 約130pt で、Dynamic Island の範囲
                // (横画面では左端・上下中央、iPhone 16 では実寸 上から約134pt〜) に入る前に収まる。
                //
                // UI調整モードで帯を広げると、ボタンも幅に比例して大きくなる (layout.scale)。
                // 島に掛からない大きさ・位置は StripButtonLayout が決める (FX は、島に掛かるなら島を跨いで下へ移る)
                let layout = StripButtonLayout.resolve(requested: state.stripWidth / UIAdjust.stripWidthDefault,
                                                       compact: compact, designScale: designScale, band: notchBand)
                VStack(alignment: .leading, spacing: 0) {
                    ZoomButton(isPlus: false, scale: layout.scale) { state.zoomOut() }
                    Color.clear.frame(width: 1, height: layout.gap)
                    ZoomButton(isPlus: true, scale: layout.scale) { state.zoomIn() }
                    Text("Zoom " + state.zoomLabel)
                        .font(.system(size: layout.labelFont, design: .monospaced))
                        .foregroundColor(Color.white.opacity(0.7))
                        .padding(.leading, 4 * layout.scale)
                        .padding(.top, 3)
                }
                .padding(.top, layout.minusTop)

                // FX (擬似テストプレイ): ズームボタンの下 (本家のスクリーンショットでは、上端から約 160pt に中心が来る位置)。
                // 位置は layout.fxTop (従来と同じ位置か、大きくなったときは「Zoom n」の下 / 島の下)
                FXButton(isOn: state.fxMode, scale: layout.scale) { state.toggleFX() }
                    .padding(.top, layout.fxTop)
            }
        }
        .clipped()
    }
}

/// FX ボタン。ズームボタンと同じ五角形 (幅 39 × 高さ 45pt、左端が画面の外で切れる)。
/// OFF = ズームボタンと同じ灰色 / ON = 選択中の色 (Color.panelBlue = 右ボタン列の選択色) で塗る。
/// 文字は「FX」だけ (幅 39pt に「FX ON」は収まらないので、ON / OFF は色で見せる)。中心は記号 (＋ / −) と同じ左端から 16.5pt
struct FXButton: View {
    let isOn: Bool
    /// 見た目の拡大率 (UI調整モードで帯を広げたとき。1 = 従来の大きさ)
    var scale: CGFloat = 1
    let action: () -> Void
    @Environment(\.editorCompact) private var compact
    @Environment(\.designScale) private var designScale
    @Environment(\.panelFontBoost) private var fontBoost

    var body: some View {
        // 当たり判定の大きさ (設計 pt)。コンパクト表示では見た目より広げる (DesignScreen.hitLength)
        let hit = StripButtonLayout.hit(forScale: scale, compact: compact, designScale: designScale)
        let hitW = hit.width
        let hitH = hit.height
        Button(action: action) {
            // .frame / .contentShape は Button の「外」ではなくラベルの中に付ける。
            // 外に付けると、Button のタップ範囲はラベル (39×45) のままで広がらないことがある。
            // 中では、透明な当たり判定 (hitW × hitH) の左寄せ・上下中央に、見た目の五角形 (39×45) を置く。
            // 左寄せなので、五角形の左端 (画面端) の位置はこれまでどおり
            ZStack(alignment: .leading) {
                Color.clear
                    .frame(width: hitW, height: hitH)
                ZStack {
                    ZoomButtonShape().fill(isOn ? Color.panelBlue : Color(red: 127.0 / 255.0, green: 131.0 / 255.0, blue: 138.0 / 255.0))
                    ZoomButtonShape().stroke(Color.white, style: StrokeStyle(lineWidth: 1.5, lineJoin: .miter))
                    Text("FX")
                        // 拡大率は他の PanelFont (×1.45) より抑える: 21 × 1.45 = 約30pt では、
                        // 幅 39pt の五角形 (上辺は 24.65pt まで) から文字の角がはみ出すため。
                        // ×1.2 = 25.2pt なら幅 約24pt に収まる。念のため minimumScaleFactor でも縮められるようにする
                        .font(PanelFont.menu(21, boost: min(fontBoost, 1.2)))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .frame(width: 35)
                        .shadow(color: Color.black.opacity(isOn ? 0.35 : 0), radius: 1)
                        .position(x: 16.5, y: 22.5)
                }
                .frame(width: 39, height: 45)
                .scaleEffect(scale, anchor: .leading)      // 左端 (画面の端) と縦の中心はそのまま、右へ・上下へ広がる
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 拡大/縮小ボタン。本家の実測: 幅 39 × 高さ 45pt の五角形 (形は ZoomButtonShape)、
/// 塗りは不透明な青みのある灰色、縁は白 1.5pt、記号は白い棒 (長さ 25pt × 太さ 3.3pt) で中心は左端から 16.5pt
struct ZoomButton: View {
    let isPlus: Bool
    /// 見た目の拡大率 (UI調整モードで帯を広げたとき。1 = 従来の大きさ)
    var scale: CGFloat = 1
    let action: () -> Void
    @Environment(\.editorCompact) private var compact
    @Environment(\.designScale) private var designScale

    var body: some View {
        // FXButton と同じく、当たり判定はラベルの中に入れて長方形全体にする (理由は FXButton 側のコメント)
        let hit = StripButtonLayout.hit(forScale: scale, compact: compact, designScale: designScale)
        let hitW = hit.width
        let hitH = hit.height
        Button(action: action) {
            ZStack(alignment: .leading) {
                Color.clear
                    .frame(width: hitW, height: hitH)
                ZStack {
                    ZoomButtonShape().fill(Color(red: 127.0 / 255.0, green: 131.0 / 255.0, blue: 138.0 / 255.0))
                    ZoomButtonShape().stroke(Color.white, style: StrokeStyle(lineWidth: 1.5, lineJoin: .miter))
                    ZStack {
                        Rectangle().fill(Color.white).frame(width: 25.5, height: 3.3)
                        if isPlus {
                            Rectangle().fill(Color.white).frame(width: 3.3, height: 25)
                        }
                    }
                    .position(x: 16.5, y: 22.5)
                }
                .frame(width: 39, height: 45)
                .scaleEffect(scale, anchor: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 曲全体シークバー + 時刻表示 + 再生ボタン

/// シークバー (66pt) と時刻表示 (38pt) を並べ、その上に再生ボタンを重ねる。
/// 再生ボタンはシークバーの幅からレーン側へはみ出して、時刻表示の上まで広がる (レーンには掛けない)。
/// シークバーをドラッグしている間 (seeking) は、ボタンを透明にして下のシークバーを見えるようにする。
struct SeekPanel: View {
    let state: EditorState
    @State private var seeking = false

    static let seekWidth: CGFloat = 66
    static let labelWidth: CGFloat = 38
    static var totalWidth: CGFloat { seekWidth + labelWidth }
    /// 六角形の中心の x (このビューの左端から)。本家は、画面の左端から 205pt (左の帯 145pt + 60pt)
    static let hexCenterX: CGFloat = 60

    var body: some View {
        GeometryReader { proxy in
            let H = proxy.size.height
            // 押せる範囲は、従来どおりの縦長の長方形 (本家の六角形だと小さくて、シークバーを誤って触ってしまうため)。
            // 高さは全体の 1/5。ただし、上下の時刻表示 (縦書き) に掛からない範囲に収める (小さい画面用)
            let btnH = min(H / 5, max(60, H - 340))
            let btnW = Self.totalWidth - 2          // レーンとの間に 2pt 空ける
            // 現在位置の白い線は左の帯の端 (145pt) で終わるので、六角形の左の頂点まで少し伸ばす (本家は線が頂点に届く)
            let stubW = Self.hexCenterX - PlayToggleButton.hexWidth / 2 + 1
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    SeekView(state: state, seeking: $seeking).frame(width: Self.seekWidth)
                    TimeLabelView(state: state).frame(width: Self.labelWidth)
                }
                Rectangle()
                    .fill(Color.white)
                    .frame(width: stubW, height: 3)
                    .position(x: stubW / 2, y: H / 2)
                    .opacity(seeking ? 0 : 1)
                    .allowsHitTesting(false)
                // 見た目は六角形 (中心は hexCenterX)、押せる範囲は btnW × btnH の長方形 (左端から)
                PlayToggleButton(state: state, dimmed: seeking,
                                 hitSize: CGSize(width: btnW, height: btnH),
                                 hexOffsetX: Self.hexCenterX - btnW / 2)
                    .frame(width: btnW, height: btnH)
                    .position(x: btnW / 2, y: H / 2)
            }
        }
    }
}

private struct SeekCanvasTrigger: Equatable {
    let viewBeat: Double
    let zoomLevel: Double
    let docRevision: Int
    let notesRevision: Int
    let clampToSongLength: Bool
    let songDuration: Double
}

struct SeekView: View {
    let state: EditorState
    @Binding var seeking: Bool
    @State private var dragging = false
    @GestureState private var touching = false      // 指が触れている間だけ true (取り消されても自動で false に戻る)

    var body: some View {
        let tick = state.viewport.displayTick
        let trigger = SeekCanvasTrigger(
            viewBeat: state.bpmDetectMode ? state.bpmDetect.viewSec : state.viewport.viewBeat,
            zoomLevel: state.bpmDetectMode ? state.bpmDetect.visibleSec : state.viewport.zoomLevel,
            docRevision: state.document.revision,
            notesRevision: state.document.chart.notesRevision,
            clampToSongLength: state.settings.clampToSongLength,
            songDuration: state.document.songDuration
        )
        GeometryReader { proxy in
            SyncedCanvas(tick: tick, trigger: trigger) { ctx, size in
                SeekRenderer.draw(ctx: ctx, size: size, state: state)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($touching) { _, active, _ in active = true }
                    .onChanged { v in
                        if !dragging {
                            dragging = true
                            state.seekBegin()
                        }
                        let (regionTop, regionBottom) = SeekRenderer.regionBounds(height: proxy.size.height)
                        let f = 1.0 - Double((v.location.y - regionTop) / max(1, regionBottom - regionTop))
                        state.seek(fraction: f)
                    }
                    .onEnded { _ in
                        dragging = false
                        state.seekEnd()
                    }
            )
            .onChange(of: touching) { _, active in
                seeking = active
                if !active && dragging {        // 取り消されて onEnded が届かなかったとき (seekEnd は何度呼んでも安全)
                    dragging = false
                    state.seekEnd()
                }
            }
        }
        .clipped()
    }
}

/// 再生/停止ボタン。見た目は本家と同じ六角形 (外形 100 × 86.6pt、白い縁 2.8pt、中は不透明なグレー) だが、
/// 押せる範囲は hitSize の縦長の長方形 (六角形より大きい。六角形は押せる範囲の飾りで、タッチは受けない)。
/// 通常の Button は「指を離した時」に反応するため、タップの長さぶん(60〜120ms)が必ず遅れる。
/// ここでは指が触れた瞬間に切り替える (停止の体感遅延を減らすため)。
/// 離した時に切り替える従来の動きに戻したい場合は、下の gesture を Button { state.togglePlay() } に置き換える。
/// dimmed (シークバーをドラッグ中) のときは透明にして、タッチも受けない。
struct PlayToggleButton: View {
    let state: EditorState
    var dimmed: Bool = false
    /// 押せる範囲の大きさ (従来の縦長の長方形)
    var hitSize: CGSize
    /// 六角形の中心の、押せる範囲の中心からのずれ (右が正)
    var hexOffsetX: CGFloat = 0
    @State private var pressed = false
    @GestureState private var touching = false      // 指が触れている間だけ true (取り消されても自動で false に戻る)

    /// 六角形の外形 (正六角形: 頂点から頂点まで 100pt、高さ 100 × √3 / 2 = 86.6pt)。本家の動画から実測
    static let hexWidth: CGFloat = 100
    static let hexHeight: CGFloat = 86.6
    /// 白い縁の太さ
    private static let border: CGFloat = 2.8

    var body: some View {
        // 縁の内側の六角形 (辺からの距離を border だけ縮める。頂点から頂点までは 2 / √3 倍ぶん縮む)
        let innerW = Self.hexWidth - Self.border * 2 * 1.1547
        let innerH = Self.hexHeight - Self.border * 2
        let fillColor = pressed ? Color(red: 0.60, green: 0.62, blue: 0.67) : Color(red: 128.0 / 255.0, green: 131.0 / 255.0, blue: 141.0 / 255.0)
        ZStack {
            // 見た目の六角形。タッチは受けない (押せる範囲は、下の透明な長方形が決める)
            ZStack {
                HexagonShape().fill(Color.white)
                HexagonShape().fill(fillColor).frame(width: innerW, height: innerH)
                PlayGlyph(isPlaying: state.isPlaying)
            }
            .frame(width: Self.hexWidth, height: Self.hexHeight)
            .offset(x: hexOffsetX)
            .allowsHitTesting(false)
            // 押せる範囲 (透明)
            Rectangle()
                .fill(Color.clear)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($touching) { _, active, _ in active = true }
                        .onChanged { _ in
                            if !pressed {
                                pressed = true
                                state.togglePlay()
                            }
                        }
                        .onEnded { _ in pressed = false }
                )
        }
        .frame(width: hitSize.width, height: hitSize.height)
        .opacity(dimmed ? 0 : 1)
        .animation(.easeOut(duration: 0.12), value: dimmed)
        .allowsHitTesting(!dimmed)
        .onChange(of: touching) { _, active in
            if !active { pressed = false }      // 取り消されても、次のタップが無視されないように
        }
    }
}

private struct TimeLabelCanvasTrigger: Equatable {
    let viewBeat: Double
    let docRevision: Int
    let notesRevision: Int
    let compactLayout: Bool
    let clampToSongLength: Bool
    let songDuration: Double
}

struct TimeLabelView: View {
    let state: EditorState

    var body: some View {
        let tick = state.viewport.displayTick
        let trigger = TimeLabelCanvasTrigger(
            viewBeat: state.bpmDetectMode ? state.bpmDetect.viewSec : state.viewport.viewBeat,
            docRevision: state.document.revision,
            notesRevision: state.document.chart.notesRevision,
            compactLayout: state.viewport.compactLayout,
            clampToSongLength: state.settings.clampToSongLength,
            songDuration: state.document.songDuration
        )
        SyncedCanvas(tick: tick, trigger: trigger) { ctx, size in
            TimeLabelRenderer.draw(ctx: ctx, size: size, state: state)
        }
    }
}

// MARK: - 右端のボタン列

/// 右ボタン列の1つぶん。ジェネリック `@ViewBuilder` により `AnyView` の型消去オーバーヘッドをゼロ化。
struct PanelButton<Icon: View>: View {
    let glyph: String
    var active: Bool = false
    var dimmed: Bool = false
    var badge: String? = nil
    private let hasCustomIcon: Bool
    private let icon: (Color) -> Icon
    let action: () -> Void
    /// アイコンの拡大率 (UI調整モードで右ボタン列を広げたとき。RightPanel が入れる。1 = 従来の大きさ)
    @Environment(\.panelIconScale) private var iconScale

    init(
        glyph: String,
        active: Bool = false,
        dimmed: Bool = false,
        badge: String? = nil,
        @ViewBuilder icon: @escaping (Color) -> Icon,
        action: @escaping () -> Void
    ) {
        self.glyph = glyph
        self.active = active
        self.dimmed = dimmed
        self.badge = badge
        self.hasCustomIcon = true
        self.icon = icon
        self.action = action
    }

    var body: some View {
        let fg = active ? Color.panelBlue : (dimmed ? Color.white.opacity(0.35) : Color.white)
        Button(action: action) {
            ZStack {
                if hasCustomIcon {
                    icon(fg)
                } else {
                    Text(glyph)
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundColor(fg)
                }
                if let badge = badge {
                    Text(badge)
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundColor(Color.laneCyan)
                        .offset(x: 22, y: -21)
                }
            }
            .scaleEffect(iconScale)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

extension PanelButton where Icon == EmptyView {
    init(
        glyph: String,
        active: Bool = false,
        dimmed: Bool = false,
        badge: String? = nil,
        action: @escaping () -> Void
    ) {
        self.glyph = glyph
        self.active = active
        self.dimmed = dimmed
        self.badge = badge
        self.hasCustomIcon = false
        self.icon = { _ in EmptyView() }
        self.action = action
    }
}

struct RightPanel: View {
    let state: EditorState
    @Environment(\.editorLayout) private var layout

    static let width: CGFloat = UIAdjust.panelWidthDefault
    static let slotPitch: CGFloat = 68.5
    static let edgeInset: CGFloat = 10.75
    private static let bottomCount = 2
    static let sideGap: CGFloat = 10.8
    static let labelGap: CGFloat = 12.4
    static let popupBottomInset: CGFloat = 2.5

    @State private var labelAlpha: Double = 1
    @State private var labelFade: DispatchWorkItem? = nil

    static let compactEdgeExtra: CGFloat = 0
    /// コンパクト表示で右端の角丸を横方向で避ける余白 (縦幅確保を優先する)
    static let compactRightPad: CGFloat = 14

    /// 上下の空き (スマホでも縦幅確保を優先し、上下を角丸で削らない)
    static func edgeInset(compact: Bool, edgeMargin: CGFloat? = nil) -> CGFloat {
        Self.edgeInset
    }

    static func rightPad(compact: Bool) -> CGFloat {
        compact ? compactRightPad : 0
    }

    static func contentWidth(panelWidth: CGFloat, compact: Bool) -> CGFloat {
        max(width, panelWidth - rightPad(compact: compact))
    }

    static func pitch(forHeight height: CGFloat, editing: Bool, compact: Bool = false, iconScale: CGFloat = 1,
                      hideUndoRedo: Bool = false, edgeMargin: CGFloat? = nil,
                      metaOpen: Bool = false, traceWipe: Bool = false) -> CGFloat {
        let base = basePitch(forHeight: height, editing: editing, compact: compact, hideUndoRedo: hideUndoRedo,
                             edgeMargin: edgeMargin, metaOpen: metaOpen, traceWipe: traceWipe)
        return base + PanelIconView.refHeight * max(0, iconScale - 1)
    }

    private static func topCount(editing: Bool, hideUndoRedo: Bool, metaOpen: Bool = false, traceWipe: Bool = false) -> Int {
        if editing { return hideUndoRedo ? 8 : 9 }
        if traceWipe { return hideUndoRedo ? 6 : 7 }
        if metaOpen { return 7 }
        return 6
    }

    private static func basePitch(forHeight height: CGFloat, editing: Bool, compact: Bool,
                                  hideUndoRedo: Bool, edgeMargin: CGFloat?,
                                  metaOpen: Bool = false, traceWipe: Bool = false) -> CGFloat {
        let count = topCount(editing: editing, hideUndoRedo: hideUndoRedo, metaOpen: metaOpen, traceWipe: traceWipe)
        return min(slotPitch, (height - edgeInset(compact: compact, edgeMargin: edgeMargin) * 2) / CGFloat(count + bottomCount))
    }

    static func iconScaleLimit(forHeight height: CGFloat, editing: Bool, compact: Bool,
                               hideUndoRedo: Bool = false, edgeMargin: CGFloat? = nil,
                               metaOpen: Bool = false, traceWipe: Bool = false) -> CGFloat {
        let count = CGFloat(topCount(editing: editing, hideUndoRedo: hideUndoRedo, metaOpen: metaOpen, traceWipe: traceWipe) + bottomCount)
        let room = (height - edgeInset(compact: compact, edgeMargin: edgeMargin) * 2) / count
        let gap = basePitch(forHeight: height, editing: editing, compact: compact, hideUndoRedo: hideUndoRedo,
                            edgeMargin: edgeMargin, metaOpen: metaOpen, traceWipe: traceWipe) - PanelIconView.refHeight
        return max(1, (room - gap) / PanelIconView.refHeight)
    }

    static func effectiveIconScale(requested: CGFloat, forHeight height: CGFloat, editing: Bool, compact: Bool,
                                   hideUndoRedo: Bool = false, edgeMargin: CGFloat? = nil,
                                   metaOpen: Bool = false, traceWipe: Bool = false) -> CGFloat {
        max(1, min(requested, iconScaleLimit(forHeight: height, editing: editing, compact: compact,
                                             hideUndoRedo: hideUndoRedo, edgeMargin: edgeMargin,
                                             metaOpen: metaOpen, traceWipe: traceWipe)))
    }

    static func moreCenterY(forHeight height: CGFloat, compact: Bool = false, iconScale: CGFloat = 1,
                            hideUndoRedo: Bool = false, edgeMargin: CGFloat? = nil,
                            bpmDetect: Bool = false, traceWipe: Bool = false) -> CGFloat {
        let p = pitch(forHeight: height, editing: !bpmDetect && !traceWipe, compact: compact, iconScale: iconScale,
                      hideUndoRedo: hideUndoRedo, edgeMargin: edgeMargin, traceWipe: traceWipe)
        let slot: CGFloat = bpmDetect ? 3.5 : (traceWipe ? 4.5 : 7.5)
        return edgeInset(compact: compact, edgeMargin: edgeMargin) + p * slot
    }

    static func reviewCenterY(forHeight height: CGFloat, compact: Bool = false, iconScale: CGFloat = 1,
                              edgeMargin: CGFloat? = nil) -> CGFloat {
        let p = pitch(forHeight: height, editing: false, compact: compact, iconScale: iconScale,
                      edgeMargin: edgeMargin, metaOpen: true)
        return edgeInset(compact: compact, edgeMargin: edgeMargin) + p * 3.5
    }

    var body: some View {
        let compact = layout.isCompact
        let margin = layout.edgeMargin
        GeometryReader { proxy in
            let hideUR = state.twoFingerUndoRedo
            let iconScale = Self.effectiveIconScale(requested: Self.contentWidth(panelWidth: state.rightPanelWidth, compact: compact) / Self.width,
                                                    forHeight: proxy.size.height, editing: state.editing, compact: compact,
                                                    hideUndoRedo: hideUR, edgeMargin: margin,
                                                    metaOpen: state.metaOpen, traceWipe: state.traceWipeMode)
            let pitch = Self.pitch(forHeight: proxy.size.height, editing: state.editing, compact: compact, iconScale: iconScale,
                                   hideUndoRedo: hideUR, edgeMargin: margin,
                                   metaOpen: state.metaOpen, traceWipe: state.traceWipeMode)
            VStack(spacing: 0) {
                ZStack(alignment: .top) {
                    if state.bpmDetectMode {
                        bpmDetectButtons(pitch: pitch)
                            .transition(.panelSwap)
                    } else if state.traceWipeMode {
                        traceWipeButtons(pitch: pitch)
                            .transition(.panelSwap)
                    } else if state.editing {
                        editButtons(pitch: pitch)
                            .transition(.panelSwap)
                    } else if state.metaOpen {
                        metaButtons(pitch: pitch)
                            .transition(.panelSwap)
                    } else {
                        mainButtons(pitch: pitch)
                            .transition(.panelSwap)
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: state.bpmDetectMode)
                .animation(.easeInOut(duration: 0.2), value: state.traceWipeMode)
                .animation(.easeInOut(duration: 0.2), value: state.editing)
                .animation(.easeInOut(duration: 0.2), value: state.metaOpen)
                Spacer(minLength: 0)
                PanelButton(glyph: "⏱", icon: { PanelIconView(kind: .speed, color: $0) }) {
                    state.popup = state.popup == .speed ? .none : .speed
                }
                .frame(height: pitch)
                PanelButton(glyph: "▤", icon: { PanelIconView(kind: .divide, color: $0) }) {
                    state.popup = state.popup == .divide ? .none : .divide
                }
                .frame(height: pitch)
            }
            .environment(\.panelIconScale, iconScale)
            .padding(.vertical, Self.edgeInset(compact: compact, edgeMargin: margin))
            .padding(.trailing, Self.rightPad(compact: compact))
            .overlay(alignment: .topLeading) {
                labelColumn(pitch: pitch, compact: compact, edgeMargin: margin)
                    .animation(.easeInOut(duration: 0.2), value: state.bpmDetectMode)
                    .animation(.easeInOut(duration: 0.2), value: state.traceWipeMode)
                    .animation(.easeInOut(duration: 0.2), value: state.editing)
                    .animation(.easeInOut(duration: 0.2), value: state.metaOpen)
            }
            .overlay(alignment: .bottom) {
                Text(state.saveStatus)
                    .font(.system(size: compact ? 12 : 9))
                    .foregroundColor(Color.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .frame(width: state.rightPanelWidth - 4)
                    .padding(.bottom, Self.edgeInset(compact: compact, edgeMargin: margin) + pitch * CGFloat(Self.bottomCount) + 1)
                    .allowsHitTesting(false)
            }
        }
        .opacity(state.sidePanel == nil ? 1 : 0)
        .frame(width: state.rightPanelWidth)
        .frame(maxHeight: .infinity)
        .background(Color.black.opacity(0.35))
        .overlay(Rectangle().fill(Color.white.opacity(0.6)).frame(width: 1), alignment: .leading)
        .onChange(of: state.editing) { _, editing in
            restartLabelTimer(editing)
        }
        .onChange(of: state.metaOpen) { _, open in
            restartLabelTimer(open)
        }
        .onChange(of: state.bpmDetectMode) { _, active in
            restartLabelTimer(active)
        }
        .onChange(of: state.traceWipeMode) { _, active in
            restartLabelTimer(active)
        }
    }

    private var editLabels: [String] {
        let labels = ["Back", "Note", "Wipe", state.slideDraft != nil ? "Done" : "Slide", "Remove",
                      "Order", "Adv.", "More"]
        return state.twoFingerUndoRedo ? labels : labels + ["Undo / Redo"]
    }

    private var metaLabels: [String] { ["Back", "Information", "More", "Review", "BPM detect", "Trace Wipe", "Quit"] }
    private var bpmDetectLabels: [String] {
        let head = ["Back", "Note", "Remove", "More"]
        return state.twoFingerUndoRedo ? head + ["Setting"] : head + ["Undo / Redo", "Setting"]
    }
    private var traceWipeLabels: [String] {
        let head = ["Back", "Wipe", "Remove", "Adv.", "More"]
        return state.twoFingerUndoRedo ? head + ["Setting"] : head + ["Undo / Redo", "Setting"]
    }

    @ViewBuilder
    private func labelColumn(pitch: CGFloat, compact: Bool, edgeMargin: CGFloat) -> some View {
        if state.bpmDetectMode || state.traceWipeMode || state.editing || state.metaOpen {
            let activeLabels = state.bpmDetectMode
                ? bpmDetectLabels
                : (state.traceWipeMode ? traceWipeLabels : (state.editing ? editLabels : metaLabels))
            VStack(alignment: .trailing, spacing: 0) {
                ForEach(Array(activeLabels.enumerated()), id: \.offset) { entry in
                    PanelEditLabel(text: entry.element)
                        .frame(height: pitch)
                }
            }
            .padding(.top, Self.edgeInset(compact: compact, edgeMargin: edgeMargin))
            .fixedSize()
            .frame(width: 0, alignment: .trailing)
            .offset(x: -Self.labelGap)
            .opacity(labelAlpha)
            .allowsHitTesting(false)
            .transition(.panelSwap)
        }
    }

    private func restartLabelTimer(_ editing: Bool) {
        labelFade?.cancel()
        labelFade = nil
        guard editing else { return }
        labelAlpha = 1
        let work = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.7)) { labelAlpha = 0 }
        }
        labelFade = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: work)
    }

    private func mainButtons(pitch: CGFloat) -> some View {
        VStack(spacing: 0) {
            PanelButton(glyph: "✎", icon: { PanelIconView(kind: .edit, color: $0) }) {
                state.popup = .none
                state.setFX(false)
                state.editing = true
            }
            .frame(height: pitch)
            PanelButton(glyph: "♩", icon: { PanelIconView(kind: .bpm, color: $0) }) {
                state.openSidePanel(.bpm)
            }
            .frame(height: pitch)
            PanelButton(glyph: "✦") { state.openSidePanel(.effect) }
                .frame(height: pitch)
            PanelButton(glyph: "▶︎|", icon: { PanelIconView(kind: .test, color: $0) }) {
                state.openTestPlayDialog()
            }
            .frame(height: pitch)
            PanelButton(glyph: "≡", icon: { PanelIconView(kind: .meta, color: $0) }) {
                state.openMetaMenu()
            }
            .frame(height: pitch)
            PanelButton(glyph: "⚙︎", icon: { PanelIconView(kind: .setting, color: $0) }) {
                state.openSidePanel(.setting)
            }
            .frame(height: pitch)
        }
    }

    private func metaButtons(pitch: CGFloat) -> some View {
        VStack(spacing: 0) {
            PanelButton(glyph: "←", icon: { PanelIconView(kind: .back, color: $0) }) {
                state.closeMetaMenu()
            }
            .frame(height: pitch)
            PanelButton(glyph: "i", icon: { InfoIcon(color: $0) }) {
                state.openSidePanel(.information)
            }
            .frame(height: pitch)
            PanelButton(glyph: "•••", icon: { PanelIconView(kind: .more, color: $0) }) {
                state.shareMCZNow()
            }
            .frame(height: pitch)
            PanelButton(glyph: "□", active: state.popup == .review, icon: { ReviewIcon(color: $0) }) {
                state.popup = state.popup == .review ? .none : .review
            }
            .frame(height: pitch)
            PanelButton(glyph: "♩", icon: { BPMDetectIcon(color: $0) }) {
                state.enterBPMDetectMode()
            }
            .frame(height: pitch)
            PanelButton(glyph: "◆", icon: { TraceWipeIcon(color: $0) }) {
                state.enterTraceWipeMode()
            }
            .frame(height: pitch)
            PanelButton(glyph: "⏻", icon: { PowerIcon(color: $0) }) {
                state.quitEditor()
            }
            .frame(height: pitch)
        }
    }

    private func bpmDetectButtons(pitch: CGFloat) -> some View {
        VStack(spacing: 0) {
            PanelButton(glyph: "←", icon: { PanelIconView(kind: .back, color: $0) }) {
                state.leaveBPMDetectMode()
            }
            .frame(height: pitch)
            PanelButton(glyph: "▬", active: state.bpmDetect.tool == .note, icon: { PanelIconView(kind: .note, color: $0) }) {
                state.toggleBPMDetectTool(.note)
            }
            .frame(height: pitch)
            PanelButton(glyph: "✕", active: state.bpmDetect.tool == .remove, icon: { PanelIconView(kind: .remove, color: $0) }) {
                state.bpmDetectRemoveButtonTapped()
            }
            .frame(height: pitch)
            PanelButton(glyph: "•••",
                        active: state.popup == .more || state.bpmDetect.tool == .selectRange || state.bpmDetect.tool == .lasso,
                        icon: { PanelIconView(kind: .more, color: $0) }) {
                state.popup = state.popup == .more ? .none : .more
            }
            .frame(height: pitch)
            if !state.twoFingerUndoRedo {
                HStack(spacing: 0) {
                    PanelButton(glyph: "↶", dimmed: state.undoCount == 0) { state.undo() }
                        .disabled(state.undoCount == 0)
                    PanelButton(glyph: "↷", dimmed: state.redoCount == 0) { state.redo() }
                        .disabled(state.redoCount == 0)
                }
                .frame(height: pitch)
            }
            PanelButton(glyph: "⚙︎", icon: { PanelIconView(kind: .setting, color: $0) }) {
                state.openSidePanel(.setting)
            }
            .frame(height: pitch)
        }
    }

    private func traceWipeButtons(pitch: CGFloat) -> some View {
        VStack(spacing: 0) {
            PanelButton(glyph: "←", icon: { PanelIconView(kind: .back, color: $0) }) {
                state.leaveTraceWipeMode()
            }
            .frame(height: pitch)
            PanelButton(glyph: "◆", active: state.tool == .wipe, icon: { PanelIconView(kind: .wipe, color: $0) }) {
                state.toggleTool(.wipe)
            }
            .frame(height: pitch)
            PanelButton(glyph: "✕", active: state.tool == .remove, icon: { PanelIconView(kind: .remove, color: $0) }) {
                state.removeButtonTapped()
            }
            .frame(height: pitch)
            PanelButton(glyph: "λ", active: state.advOpen) {
                state.popup = .none
                withAnimation(.easeInOut(duration: 0.22)) { state.advOpen.toggle() }
            }
            .frame(height: pitch)
            PanelButton(glyph: "•••",
                        active: state.popup == .more || state.tool == .selectRange || state.tool == .lasso || state.tool.isSlideEditTool,
                        icon: { PanelIconView(kind: .more, color: $0) }) {
                state.popup = state.popup == .more ? .none : .more
            }
            .frame(height: pitch)
            if !state.twoFingerUndoRedo {
                HStack(spacing: 0) {
                    PanelButton(glyph: "↶", dimmed: state.undoCount == 0) { state.undo() }
                        .disabled(state.undoCount == 0)
                    PanelButton(glyph: "↷", dimmed: state.redoCount == 0) { state.redo() }
                        .disabled(state.redoCount == 0)
                }
                .frame(height: pitch)
            }
            PanelButton(glyph: "⚙︎", icon: { PanelIconView(kind: .setting, color: $0) }) {
                state.openSidePanel(.setting)
            }
            .frame(height: pitch)
        }
    }

    private func editButtons(pitch: CGFloat) -> some View {
        VStack(spacing: 0) {
            PanelButton(glyph: "←", icon: { PanelIconView(kind: .back, color: $0) }) {
                state.leaveEdit()
            }
            .frame(height: pitch)
            PanelButton(glyph: "▬", active: state.tool == .note, dimmed: state.traceLayerActive, icon: { PanelIconView(kind: .note, color: $0) }) {
                state.toggleTool(.note)
            }
            .frame(height: pitch)
            PanelButton(glyph: "◆", active: state.tool == .wipe, icon: { PanelIconView(kind: .wipe, color: $0) }) {
                state.toggleTool(.wipe)
            }
            .frame(height: pitch)
            if state.slideDraft != nil {
                PanelButton(glyph: "完", active: state.tool == .slide) {
                    state.finishSlide()
                }
                .frame(height: pitch)
            } else {
                PanelButton(glyph: "⌇", active: state.tool == .slide, icon: { PanelIconView(kind: .slide, color: $0) }) {
                    state.toggleTool(.slide)
                }
                .frame(height: pitch)
            }
            PanelButton(glyph: "✕", active: state.tool == .remove, icon: { PanelIconView(kind: .remove, color: $0) }) {
                state.removeButtonTapped()
            }
            .frame(height: pitch)
            PanelButton(glyph: "①②", active: state.tool == .order,
                        badge: state.orderIDs.isEmpty ? nil : "\(state.orderIDs.count)",
                        icon: { OrderIcon(color: $0) }) {
                state.toggleTool(.order)
                if state.tool == .order {
                    state.showToast("スライドをタップした順に番号を付けます (空きをタップでリセット)")
                }
            }
            .frame(height: pitch)
            PanelButton(glyph: "λ", active: state.advOpen) {
                state.popup = .none
                withAnimation(.easeInOut(duration: 0.22)) { state.advOpen.toggle() }
            }
            .frame(height: pitch)
            PanelButton(glyph: "•••",
                        active: state.popup == .more || state.tool == .selectRange || state.tool == .lasso || state.tool.isSlideEditTool,
                        icon: { PanelIconView(kind: .more, color: $0) }) {
                state.popup = state.popup == .more ? .none : .more
            }
            .frame(height: pitch)
            if !state.twoFingerUndoRedo {
                HStack(spacing: 0) {
                    PanelButton(glyph: "↶", dimmed: state.undoCount == 0) { state.undo() }
                        .disabled(state.undoCount == 0)
                    PanelButton(glyph: "↷", dimmed: state.redoCount == 0) { state.redo() }
                        .disabled(state.redoCount == 0)
                }
                .frame(height: pitch)
            }
        }
    }
}

// MARK: - 画面の比率への対応 (設計画面)

enum DesignScreen {
    static let height: CGFloat = 820

    static func scale(forHeight h: CGFloat) -> CGFloat {
        max(h, 1) / height
    }

    static let compactThreshold: CGFloat = 0.62

    static func isCompact(forHeight h: CGFloat) -> Bool {
        scale(forHeight: h) < compactThreshold
    }

    static let compactFontBoost: CGFloat = 1.45

    static func hitLength(_ visual: CGFloat, scale: CGFloat, compact: Bool) -> CGFloat {
        guard compact else { return visual }
        return min(92, max(visual, 31 / max(scale, 0.2)))
    }
}

private struct EditorCompactKey: EnvironmentKey { static let defaultValue = false }
private struct DesignScaleKey: EnvironmentKey { static let defaultValue: CGFloat = 1 }
private struct PanelFontBoostKey: EnvironmentKey { static let defaultValue: CGFloat = 1 }
private struct PanelIconScaleKey: EnvironmentKey { static let defaultValue: CGFloat = 1 }

extension EnvironmentValues {
    var editorCompact: Bool {
        get { self[EditorCompactKey.self] }
        set { self[EditorCompactKey.self] = newValue }
    }
    var designScale: CGFloat {
        get { self[DesignScaleKey.self] }
        set { self[DesignScaleKey.self] = newValue }
    }
    var panelFontBoost: CGFloat {
        get { self[PanelFontBoostKey.self] }
        set { self[PanelFontBoostKey.self] = newValue }
    }
    var panelIconScale: CGFloat {
        get { self[PanelIconScaleKey.self] }
        set { self[PanelIconScaleKey.self] = newValue }
    }
}

struct DesignCanvas<Content: View>: View {
    let metrics: EditorLayoutMetrics
    private let content: Content

    init(metrics: EditorLayoutMetrics, @ViewBuilder content: () -> Content) {
        self.metrics = metrics
        self.content = content()
    }

    var body: some View {
        let s = metrics.designScale
        let w = metrics.screenSize.width
        let h = metrics.screenSize.height
        content
            .frame(width: w / s, height: DesignScreen.height)
            .scaleEffect(s, anchor: .topLeading)
            .frame(width: w, height: h, alignment: .topLeading)
    }
}

// MARK: - 2 層エディタホスト (設計キャンバス + 実寸ネイティブオーバーレイ層)

/// 下層に Malody 820pt 設計キャンバス (`DesignCanvas`)、
/// 上層に実寸ネイティブ座標のオーバーレイ群 (`SidePanelLayer` / `PluginDialogLayer` / `ToastOverlay` / `ReviewNoticeLayer` / `UIAdjustLayer`) を配置する。
/// キーボード回避・UI 調整ハンドル・サイドウィンドウが `.scaleEffect` の外で動くため、
/// `KeyboardLifter`・`u = 1/designScale`・`SideHitShape` を完全に不要化できる。
struct EditorHostView: View {
    let state: EditorState
    @Environment(\.phonePreviewDevice) private var previewDevice
    @Environment(\.hostSafeAreaInsets) private var hostSafeArea
    @State private var keyboard = KeyboardObserver()

    var body: some View {
        @Bindable var doc = state.document
        @Bindable var overlay = state.overlay

        GeometryReader { safeGeo in
            let insets = safeGeo.safeAreaInsets
            let fullSize = CGSize(
                width: safeGeo.size.width + insets.leading + insets.trailing,
                height: safeGeo.size.height + insets.top + insets.bottom
            )
            let effectiveInsets = EdgeInsets(
                top: max(insets.top, hostSafeArea.top),
                leading: max(insets.leading, hostSafeArea.leading),
                bottom: max(insets.bottom, hostSafeArea.bottom),
                trailing: max(insets.trailing, hostSafeArea.trailing)
            )
            let metrics = EditorLayoutMetrics.make(
                screenSize: fullSize,
                safeAreaInsets: effectiveInsets,
                previewDevice: previewDevice
            )
            ZStack {
                DesignCanvas(metrics: metrics) {
                    EditorView(state: state)
                }
                .environment(\.panelFontBoost, metrics.panelFontBoost)
                NativeEditorOverlayLayer(state: state, keyboard: keyboard)
            }
            .frame(width: fullSize.width, height: fullSize.height)
            .position(
                x: fullSize.width / 2 - insets.leading,
                y: fullSize.height / 2 - insets.top
            )
            .environment(\.editorLayout, metrics)
            .environment(\.editorCompact, metrics.isCompact)
            .environment(\.designScale, metrics.designScale)
            .environment(\.notchBand, metrics.notchBand)
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .rhythmGameEdgeProtection()
        // 単一 UIWindow フック: タッチエフェクト + 2 本 / 3 本指 Undo / Redo を 1 つのジェスチャに統合
        .background(
            WindowTouchOverlayInstaller(
                touchEffectEnabled: state.settings.touchEffect && state.overlay.testLaunch == nil,
                multiFingerEnabled: state.settings.twoFingerUndoRedo && state.overlay.testLaunch == nil && !state.overlay.pluginRunning,
                onSequenceBegan: { state.multiFingerSequenceBegan() },
                onSecondFinger: { state.multiFingerSecondFingerLanded() },
                onMultiFingerTap: { state.multiFingerTapped(fingers: $0) }
            )
        )
        .alert("Malody側でファイルが変更されています", isPresented: $doc.diskConflict) {
            Button("Malody側の内容を読み込む") { state.resolveConflictLoadDisk() }
            Button("このエディタの内容で上書き", role: .destructive) { state.resolveConflictOverwrite() }
        } message: {
            Text("このエディタを開いている間に、ほかのアプリ (Malody など) が譜面ファイルを書き換えました。上書きするとその編集が消えるので、保存を止めています。どちらを使っても、もう一方の内容はアプリ内に控えを残します。")
        }
        .alert("譜面の保存に失敗しました", isPresented: $overlay.showQuitSaveFailedAlert) {
            Button("共有して退避 (.mc)") { state.exportEmergencyMC() }
            Button("保存せず閉じる", role: .destructive) { state.forceQuitEditorWithoutSaving() }
            Button("編集に戻る", role: .cancel) {}
        } message: {
            Text("空き容量不足などの理由で譜面を保存できませんでした。このまま閉じると未保存の編集が失われます。")
        }
        .alert("レイヤー2を削除しますか？", isPresented: $overlay.showDeleteLayer2Alert) {
            Button("削除", role: .destructive) { state.deleteLayer2Confirmed() }
            Button("キャンセル", role: .cancel) {}
        } message: {
            let hostCount = state.layerTraceHostCount(2)
            if hostCount > 0 {
                Text("レイヤー2にある \(state.layerNoteCount(2)) 個のノーツ（トレースホスト \(hostCount) 本を含む）も一緒に削除され、該当ホストは解除されます。（Undo で元に戻せます）")
            } else {
                Text("レイヤー2にある \(state.layerNoteCount(2)) 個のノーツも一緒に削除されます。（Undo で元に戻せます）")
            }
        }
        .fullScreenCover(item: $overlay.testLaunch, onDismiss: { state.testPlayDidEnd() }) { launch in
            TestPlayScreen(launch: launch) { state.overlay.testLaunch = nil }
        }
    }
}

/// `.scaleEffect` の外 (実寸ネイティブ座標) で描画するオーバーレイ層。
private struct NativeEditorOverlayLayer: View {
    let state: EditorState
    let keyboard: KeyboardObserver

    var body: some View {
        ZStack {
            SidePanelLayer(state: state, keyboard: keyboard)
            PluginRunningGuardLayer(state: state)
            PluginDialogLayer(state: state, keyboard: keyboard)
            ToastOverlay(overlay: state.overlay)
            ReviewNoticeLayer(tick: state.overlay.reviewNoticeTick)
            UIAdjustLayer(state: state)
        }
    }
}

/// Run() 型プラグイン実行中は譜面編集・Quit・テストプレイ等を排他し、中断とダイアログ操作のみ許可する
private struct PluginRunningGuardLayer: View {
    let state: EditorState

    var body: some View {
        if state.overlay.pluginRunning {
            ZStack(alignment: .top) {
                Color.black.opacity(0.22)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                HStack(spacing: 10) {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(0.85)
                    Text("プラグインを実行中…")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                    Button("中断") { state.stopPlugin() }
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.red.opacity(0.85)))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color(white: 0.14).opacity(0.95)))
                .overlay(Capsule().stroke(Color.white.opacity(0.25), lineWidth: 1))
                .padding(.top, 14)
            }
        }
    }
}

private struct ToastOverlay: View {
    let overlay: OverlayState

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            if let t = overlay.toast {
                Text(t)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(5)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(white: 0.15).opacity(0.95)))
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.3), lineWidth: 1))
                    .padding(.horizontal, 24)
                    .padding(.bottom, 32)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - エディタ本体 (DesignCanvas 内)

struct EditorView: View {
    let state: EditorState
    @Environment(\.editorLayout) private var layout

    static let rootSpace = "editorRoot"

    @State private var showInput = false
    @State private var inputText = ""

    var body: some View {
        HStack(spacing: 0) {
            StripView(state: state).frame(width: state.stripWidth)
            SeekPanel(state: state).frame(width: SeekPanel.totalWidth)
            AdvPanel(state: state)
                .frame(width: advWidth, alignment: .leading)
                .clipped()
                .allowsHitTesting(advWidth > 0)
            LaneView(state: state)
                .zIndex(-1)
            RightPanel(state: state)
        }
        .coordinateSpace(name: Self.rootSpace)
        .onAppear { state.compactLayout = layout.isCompact }
        .onChange(of: layout.isCompact) { _, compact in state.compactLayout = compact }
        .background(EditorBackground(document: state.document, settings: state.settings))
        .overlay(PopupOverlay(state: state, onOpenDivideInput: openInput))
        .overlay(gridDialogLayer)
        .overlay(testDialogLayer)
        .alert("分割 (1/n)", isPresented: $showInput) {
            TextField("2〜1024", text: $inputText)
                .keyboardType(.numberPad)
            Button("OK") { commitInput() }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("n を 2〜1024 の整数で (例: 48 → 1/48)")
        }
    }

    private var advWidth: CGFloat {
        ((state.editing || state.traceWipeMode) && state.advOpen) ? CGFloat(state.advPanelWidth) : 0
    }

    @ViewBuilder
    private var gridDialogLayer: some View {
        if state.showGridDialog {
            GridSettingsDialog(state: state)
                .transition(.identity)
        }
    }

    @ViewBuilder
    private var testDialogLayer: some View {
        if state.showTestDialog {
            TestStartDialog(state: state)
                .transition(.identity)
        }
    }

    private func openInput() {
        state.popup = .none
        inputText = ""
        showInput = true
    }

    private func commitInput() {
        state.applyDivideInput(inputText)
    }
}

// MARK: - 再生速度 / 分割 / More / Review のポップアップ (EditorView から分離して不要再評価を遮断)

private struct PopupOverlay: View {
    let state: EditorState
    let onOpenDivideInput: () -> Void
    @Environment(\.editorLayout) private var layout

    private struct PopupItem {
        let title: String
        let selected: Bool
        let action: () -> Void
    }

    private static let popupWidth: CGFloat = 57.8
    private static let popupRowHeight: CGFloat = 51.6
    private static let popupPad: CGFloat = 10.4
    private static let moreWidth: CGFloat = 275
    private static let moreRowHeight: CGFloat = 45.6
    private static let morePad: CGFloat = 2
    private static let moreTextX: CGFloat = 54.5
    private static let moreTopAboveButton: CGFloat = 263
    private static let moreRowCount = 10
    private static let reviewWidth: CGFloat = 310
    private static let reviewRowHeight: CGFloat = 58
    private static let reviewPad: CGFloat = 4
    private static let reviewRowCount = 2

    var body: some View {
        GeometryReader { proxy in
            let isTop = state.popup == .more || state.popup == .review
            let maxRoomW = max(200, proxy.size.width - state.rightPanelWidth - RightPanel.sideGap - 12)
            let k = popupScale(screenHeight: proxy.size.height, maxRoomW: maxRoomW)
            ZStack(alignment: isTop ? .topTrailing : .bottomTrailing) {
                if state.popup != .none {
                    Color.black.opacity(0.001)
                        .contentShape(Rectangle())
                        .onTapGesture { state.popup = .none }
                    popupBody(maxRoomW: maxRoomW)
                        .scaleEffect(k, anchor: isTop ? .topTrailing : .bottomTrailing)
                        .padding(.trailing, state.rightPanelWidth + RightPanel.sideGap)
                        .padding(isTop ? Edge.Set.top : Edge.Set.bottom,
                                 state.popup == .more ? moreMenuTop(height: proxy.size.height, scale: k) :
                                 state.popup == .review ? reviewMenuTop(height: proxy.size.height, scale: k) :
                                 RightPanel.popupBottomInset)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .allowsHitTesting(state.popup != .none)
    }

    @ViewBuilder
    private func popupBody(maxRoomW: CGFloat) -> some View {
        switch state.popup {
        case .speed:  popupList(speedItems())
        case .divide: popupList(divideItems())
        case .more:   moreList(width: effectiveMoreWidth(maxRoomW: maxRoomW))
        case .review: reviewList
        case .none:   EmptyView()
        }
    }

    private func effectiveMoreWidth(maxRoomW: CGFloat) -> CGFloat {
        let boost = layout.panelFontBoost
        let raw = boost > 1 ? ceil(Self.moreWidth * boost) : Self.moreWidth
        return min(raw, maxRoomW)
    }

    private func speedItems() -> [PopupItem] {
        EditorState.speeds.map { v in
            PopupItem(title: String(format: "%gx", v), selected: abs(v - state.playSpeed) < 0.0001) {
                state.setSpeed(v)
            }
        }
    }

    private func divideItems() -> [PopupItem] {
        var out = EditorState.divides.map { d in
            PopupItem(title: "1/\(d)", selected: d == state.snapDen) { state.setDivide(d) }
        }
        out.append(PopupItem(title: "入力…", selected: !EditorState.divides.contains(state.snapDen), action: onOpenDivideInput))
        return out
    }

    private func popupList(_ items: [PopupItem]) -> some View {
        let boost = layout.panelFontBoost
        let w = boost > 1 ? ceil(Self.popupWidth * boost * 1.35) : Self.popupWidth
        let padX: CGFloat = boost > 1 ? 10 : 3
        return VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { entry in
                Button(action: entry.element.action) {
                    Text(entry.element.title)
                        .font(PanelFont.menu(29, boost: boost))
                        .foregroundColor(entry.element.selected ? Color.panelBlue : Color.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .padding(.horizontal, padX)
                        .frame(minWidth: w, idealWidth: w, minHeight: Self.popupRowHeight, maxHeight: Self.popupRowHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, Self.popupPad)
        .background(Color.black.opacity(0.5))
        .overlay(Rectangle().stroke(Color.white.opacity(0.7), lineWidth: 1.2))
    }

    private func popupScale(screenHeight: CGFloat, maxRoomW: CGFloat) -> CGFloat {
        let want = CGFloat(state.menuScale)
        let listHeight = { (rows: Int) -> CGFloat in CGFloat(rows) * Self.popupRowHeight + Self.popupPad * 2 }
        let base: CGFloat
        let room: CGFloat
        switch state.popup {
        case .speed:
            base = listHeight(EditorState.speeds.count)
            room = screenHeight - RightPanel.popupBottomInset - 4
        case .divide:
            base = listHeight(EditorState.divides.count + 1)
            room = screenHeight - RightPanel.popupBottomInset - 4
        case .more:
            let rows = currentMoreRowCount
            base = Self.moreRowHeight * CGFloat(rows) + Self.morePad * 2
            room = screenHeight - 8
            let maxWScale = max(1, maxRoomW / effectiveMoreWidth(maxRoomW: maxRoomW))
            return max(1, min(want, room / base, maxWScale))
        case .review:
            base = Self.reviewRowHeight * CGFloat(Self.reviewRowCount) + Self.reviewPad * 2 + 1
            room = screenHeight - 8
        case .none:
            return 1
        }
        return max(1, min(want, room / base))
    }

    private var currentMoreRowCount: Int {
        if state.bpmDetectMode { return 4 }
        if state.traceWipeMode { return 6 }
        if state.traceLayerActive { return 10 }
        return Self.moreRowCount + (state.hasLayer2 ? 2 : 1) + 1
    }

    private func moreMenuTop(height: CGFloat, scale: CGFloat = 1) -> CGFloat {
        let isBPM = state.bpmDetectMode
        let isTrace = state.traceWipeMode
        let hideUR = state.twoFingerUndoRedo
        let iconScale = RightPanel.effectiveIconScale(requested: RightPanel.contentWidth(panelWidth: state.rightPanelWidth, compact: layout.isCompact) / RightPanel.width,
                                                      forHeight: height, editing: !isBPM && !isTrace, compact: layout.isCompact,
                                                      hideUndoRedo: hideUR, edgeMargin: layout.edgeMargin, traceWipe: isTrace)
        let centerY = RightPanel.moreCenterY(forHeight: height, compact: layout.isCompact, iconScale: iconScale,
                                             hideUndoRedo: hideUR, edgeMargin: layout.edgeMargin,
                                             bpmDetect: isBPM, traceWipe: isTrace)
        let rows = currentMoreRowCount
        let menuHeight = (Self.moreRowHeight * CGFloat(rows) + Self.morePad * 2) * scale
        let top = (isBPM || isTrace) ? (centerY - menuHeight / 2) : (centerY - Self.moreTopAboveButton)
        return max(4, min(top, height - menuHeight - 4))
    }

    private func reviewMenuTop(height: CGFloat, scale: CGFloat = 1) -> CGFloat {
        let iconScale = RightPanel.effectiveIconScale(requested: RightPanel.contentWidth(panelWidth: state.rightPanelWidth, compact: layout.isCompact) / RightPanel.width,
                                                      forHeight: height, editing: false, compact: layout.isCompact,
                                                      edgeMargin: layout.edgeMargin, metaOpen: true)
        let centerY = RightPanel.reviewCenterY(forHeight: height, compact: layout.isCompact, iconScale: iconScale,
                                               edgeMargin: layout.edgeMargin)
        let menuHeight = (Self.reviewRowHeight * CGFloat(Self.reviewRowCount) + Self.reviewPad * 2 + 1) * scale
        let top = centerY - menuHeight / 2
        return max(4, min(top, height - menuHeight - 4))
    }

    private var reviewList: some View {
        VStack(spacing: 0) {
            reviewItem("ノーツの重なり", subtitle: "(該当箇所へジャンプ)", icon: ReviewNoteOverlapIcon(color: .white)) {
                state.popup = .none
                state.reviewChart()
            }
            Rectangle()
                .fill(Color.white.opacity(0.2))
                .frame(height: 0.7)
            reviewItem("中継点のタイミングの重なり", subtitle: "(一括修正)", icon: ReviewSegOverlapIcon(color: .white)) {
                state.popup = .none
                state.reviewFixDuplicateSegBeats()
            }
        }
        .padding(.vertical, Self.reviewPad)
        .frame(width: Self.reviewWidth, alignment: .leading)
        .background(Color.black.opacity(0.5))
        .overlay(Rectangle().strokeBorder(Color.white.opacity(0.75), lineWidth: 0.7))
    }

    private func reviewItem<Icon: View>(_ title: String, subtitle: String, icon: Icon, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                icon
                    .frame(width: 44, height: Self.reviewRowHeight)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(PanelFont.label(18, boost: layout.panelFontBoost))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                    Text(subtitle)
                        .font(PanelFont.label(13, boost: layout.panelFontBoost))
                        .foregroundColor(Color.white.opacity(0.65))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 6)
            .padding(.trailing, 12)
            .frame(width: Self.reviewWidth, height: Self.reviewRowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func moreList(width: CGFloat) -> some View {
        VStack(spacing: 0) {
            if state.bpmDetectMode {
                moreItem("Time range", icon: .timeRange, active: state.bpmDetect.tool == .selectRange) {
                    state.popup = .none
                    state.beginBPMDetectSelectRange()
                }
                moreItem("Lasso", icon: .lasso, active: state.bpmDetect.tool == .lasso) {
                    state.popup = .none
                    state.toggleBPMDetectTool(.lasso)
                    if state.bpmDetect.tool == .lasso {
                        state.showToast("指でなぞって囲んだ測定ノーツを選択に追加します (タップで解除)")
                    }
                }
                moreItem("Grid settings", icon: .grid) {
                    state.popup = .none
                    state.showGridDialog = true
                }
                moreItem("Clear all", icon: .clearAll, dim: state.bpmDetect.markers.isEmpty) {
                    state.popup = .none
                    state.clearAllBPMMarkers()
                }
            } else {
            moreItem("Copy", icon: .copy, dim: state.selectedIDs.isEmpty) { state.popup = .none; state.copySelection() }
            moreItem("Paste", icon: .paste, dim: state.traceWipeMode ? !state.clip.contains(where: { $0.isWipe && !$0.isSlide }) : (state.traceLayerActive ? !state.clip.contains(where: { $0.isSlide || $0.isWipe }) : state.clip.isEmpty)) { state.popup = .none; state.paste() }
            moreItem("Time range", icon: .timeRange, active: state.tool == .selectRange) {
                state.popup = .none
                state.beginSelectRange()
            }
            moreItem("Lasso", icon: .lasso, active: state.tool == .lasso) {
                state.popup = .none
                state.toggleTool(.lasso)
                if state.tool == .lasso {
                    state.showToast("指でなぞって囲んだノーツを選択に追加します (タップで解除)")
                }
            }
            moreItem("Flip notes horizontal", icon: .flip) { state.popup = .none; state.flipHorizontal() }
            moreItem("Grid settings", icon: .grid) { state.popup = .none; state.showGridDialog = true }
            if !state.traceWipeMode {
                moreItem("Slide modify", icon: .slideModify, active: state.tool == .slideModify) {
                    state.popup = .none
                    state.tool = .slideModify
                }
                moreItem("Add segment", icon: .addSegment, active: state.tool == .addSegment) {
                    state.popup = .none
                    state.toggleTool(.addSegment)
                    if state.tool == .addSegment && state.modifySlideID == nil {
                        state.showToast("中継点を追加するスライドをタップして選択してください")
                    }
                }
                moreItem("Slide to Wipe", icon: .slideToWipe) { state.popup = .none; state.slideToWipe() }
                moreItem("Wipe to Slide", icon: .wipeToSlide) { state.popup = .none; state.wipeToSlide() }
                if !state.traceLayerActive {
                    if state.canUnsetTraceHost {
                        moreItem("Unset Trace Host", icon: .traceHostUnset, active: true) {
                            state.popup = .none
                            state.unsetSelectedTraceHost()
                        }
                    } else {
                        moreItem("Set Trace Host", icon: .traceHostSet, dim: !state.canSetTraceHost) {
                            state.popup = .none
                            state.setSelectedAsTraceHost()
                        }
                    }
                    if !state.hasLayer2 {
                        moreItem("Add Layer", icon: .layerAdd) {
                            state.popup = .none
                            state.createLayer2()
                        }
                    } else {
                        moreItem("Merge Layer 2", icon: .layerMerge) {
                            state.popup = .none
                            state.mergeLayer2IntoLayer1()
                        }
                        moreItem("Delete Layer 2", icon: .layerDelete) {
                            state.popup = .none
                            state.requestDeleteLayer2()
                        }
                    }
                }
            }
            }
        }
        .padding(.vertical, Self.morePad)
        .frame(width: width, alignment: .leading)
        .background(Color.black.opacity(0.5))
        .overlay(Rectangle().strokeBorder(Color.white.opacity(0.75), lineWidth: 0.7))
    }

    private func moreItem(_ t: String, icon: MoreMenuIconKind, active: Bool = false, dim: Bool = false,
                          action: @escaping () -> Void) -> some View {
        let fg = active ? Color.panelBlue : (dim ? Color.white.opacity(0.4) : Color.white)
        return Button(action: action) {
            ZStack(alignment: .leading) {
                MoreMenuIcon(kind: icon, color: fg)
                    .frame(width: 64, height: Self.moreRowHeight)
                Text(t)
                    .font(PanelFont.label(22, boost: layout.panelFontBoost))
                    .foregroundColor(fg)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .padding(.leading, Self.moreTextX)
                    .padding(.trailing, 14)
            }
            .frame(maxWidth: .infinity, minHeight: Self.moreRowHeight, maxHeight: Self.moreRowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
