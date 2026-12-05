// テストプレイ機能 (本家の Slide モードの仕様・見た目に合わせた版)
//
// このファイルに残っているもの:
//   ・ゲーム設定 (GameSession: ポーズ画面で変える値)
//   ・SwiftUI の橋渡し (GameRepresentable / PauseOverlay / TestPlayLaunch / TestPlayScreen)
// 音声エンジンは Sources/Audio/ (AudioEngineHost.swift / GameAudio.swift / AudioController.swift) へ集約。
// 判定・スコア・時間計算は SlideCore.swift、画面の幾何は SlideLayout.swift、画像は SlideSkin.swift、
// プレイ画面そのもの (GameView) は SlideGameView.swift、エディタの譜面からの変換は MalodyChartBuilder.swift。

import SwiftUI
import UIKit

// MARK: - ゲーム設定(ポーズ画面で変える値。次回起動時も保存される)

struct SlideFinishSummary: Equatable {
    let score: Int
    let maxCombo: Int
    let acc: Double
    let rank: Int
    let n2: Int
    let n4: Int
    let n8: Int
    let n1: Int

    var rankLabel: String {
        let ranks = ["-", "SS", "S", "A", "B", "C"]
        return ranks[min(max(rank, 0), ranks.count - 1)]
    }
}

final class GameSession: ObservableObject {
    @Published var paused = false
    /// ポーズ中にウィンドウと暗転を隠して譜面をじっくり見るモード
    @Published var pauseMenuHidden = false
    /// 曲終了時のリザルト表示データ (Web 版 FINISH バナーと統一)
    @Published var finishSummary: SlideFinishSummary? = nil
    /// テストプレイの再生速度 (倍速)。毎回 1.0 倍速から開始する
    @Published var playbackRate: Double = 1.0 {
        didSet {
            if paused { view?.updatePlaybackRate(playbackRate) }
        }
    }
    /// スクロール速度 n (整数。速度係数 = exp(n × 0.05)。本家の「速度」設定の整数。既定 10 は本家の画面収録の実測から)
    @Published var speedN: Int {
        didSet {
            UserDefaults.standard.set(speedN, forKey: "slide.speedN")
            if paused { view?.redrawPausedFrame() }
        }
    }
    /// 判定レベル 0...4 (窓のずれ +20/+10/0/−8/−16 ms とスコア倍率 78/85/100/110/120 %。既定 2 = 標準)
    @Published var judgeLevel: Int {
        didSet { UserDefaults.standard.set(judgeLevel, forKey: "slide.judgeLevel") }
    }
    /// ヒット音 (頭を叩いたとき。エディタのノーツサウンドと同じ音)。既定はオン
    @Published var hitSound: Bool {
        didSet { UserDefaults.standard.set(hitSound, forKey: "slide.hitSound") }
    }
    /// オートプレイ (全ノーツを判定線ピッタリのタイミングで自動処理)。既定はオフ
    @Published var autoPlay: Bool {
        didSet { UserDefaults.standard.set(autoPlay, forKey: "slide.autoPlay") }
    }
    @Published var offsetMs: Double {               // ±300ms。+で音に対してノーツが早く、−で遅くなる (Web版と統一)
        didSet { UserDefaults.standard.set(offsetMs, forKey: "slide.offset") }
    }
    weak var view: GameView?
    var quit: () -> Void = {}

    static let speedRange = 1...30
    static let playbackRates: [Double] = [1.0, 0.75, 0.5, 0.25]

    init() {
        let ud = UserDefaults.standard
        let n = ud.object(forKey: "slide.speedN") == nil ? 10 : ud.integer(forKey: "slide.speedN")
        speedN = min(max(n, Self.speedRange.lowerBound), Self.speedRange.upperBound)
        let k = ud.object(forKey: "slide.judgeLevel") == nil ? 2 : ud.integer(forKey: "slide.judgeLevel")
        judgeLevel = min(max(k, 0), 4)
        hitSound = ud.object(forKey: "slide.hitSound") == nil ? true : ud.bool(forKey: "slide.hitSound")
        autoPlay = ud.bool(forKey: "slide.autoPlay")
        offsetMs = min(max(ud.double(forKey: "slide.offset"), -300), 300)
    }

    func pause() { view?.pause() }
    func resume() { view?.resume() }
    func retry() { view?.retry() }
    func hidePauseMenu() {
        view?.redrawPausedFrame()
        pauseMenuHidden = true
    }
    func showPauseMenu() {
        pauseMenuHidden = false
    }
    func quitGame() {
        paused = false
        pauseMenuHidden = false
        finishSummary = nil
        quit()
    }
}

// MARK: - SwiftUI(メニューと画面の橋渡し)

struct GameRepresentable: UIViewRepresentable {
    let chart: MalodyChart
    let audio: GameAudio?
    let session: GameSession
    var startAt: Double = 0
    var skipBeforeMs: Int? = nil
    var background: UIImage? = nil
    var bgDim: Double = 0.7

    func makeUIView(context: Context) -> GameView {
        GameView(chart: chart, audio: audio, session: session, startAt: startAt,
                 skipBeforeMs: skipBeforeMs, background: background, bgDim: bgDim)
    }
    func updateUIView(_ uiView: GameView, context: Context) {}
}

struct PauseOverlay: View {
    @ObservedObject var session: GameSession

    private var offsetBinding: Binding<Double> {
        Binding(get: { session.offsetMs },
                set: { session.offsetMs = min(max($0.rounded(), -300), 300) })
    }

    private var speedBinding: Binding<Double> {
        Binding(get: { Double(session.speedN) },
                set: { session.speedN = min(max(Int($0.rounded()), GameSession.speedRange.lowerBound),
                                            GameSession.speedRange.upperBound) })
    }

    var body: some View {
        GeometryReader { proxy in
            let compactLandscape = proxy.size.height <= 500 && proxy.size.width > proxy.size.height
            ZStack {
                Color.black.opacity(0.7).ignoresSafeArea()
                if compactLandscape {
                    compactPauseCard
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                } else {
                    ScrollView {
                        regularPauseCard
                            .padding(20)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }

    private var compactPauseCard: some View {
        VStack(spacing: 10) {
            HStack {
                Text("PAUSE").font(.headline.bold())
                Spacer()
                Button {
                    session.hidePauseMenu()
                } label: {
                    Label("ウィンドウを非表示", systemImage: "eye.slash")
                        .font(.subheadline)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 14) {
                        Toggle("ヒット音", isOn: $session.hitSound)
                            .toggleStyle(CheckboxToggleStyle())
                        Toggle("オートプレイ", isOn: $session.autoPlay)
                            .toggleStyle(CheckboxToggleStyle())
                    }
                    .font(.subheadline)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("再生速度 (倍速)").font(.caption)
                        Picker("再生速度 (倍速)", selection: $session.playbackRate) {
                            ForEach(GameSession.playbackRates, id: \.self) { rate in
                                Text(rate == 1.0 ? "1" : String(format: "%g", rate)).tag(rate)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("スクロール速度").font(.caption)
                            Spacer()
                            Text(String(format: "%ld (×%.2f)", session.speedN, exp(Double(session.speedN) * 0.05)))
                                .font(.caption)
                                .monospacedDigit()
                        }
                        Slider(value: speedBinding,
                               in: Double(GameSession.speedRange.lowerBound)...Double(GameSession.speedRange.upperBound),
                               step: 1)
                    }
                }
                .frame(maxWidth: .infinity)

                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("判定レベル").font(.caption)
                        Picker("判定レベル", selection: $session.judgeLevel) {
                            ForEach(0..<5, id: \.self) { Text("\($0)").tag($0) }
                        }
                        .pickerStyle(.segmented)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("オフセット (ms)").font(.caption)
                            Spacer()
                            TextField("0", value: offsetBinding, format: .number)
                                .keyboardType(.numbersAndPunctuation)
                                .multilineTextAlignment(.trailing)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 72)
                        }
                        Slider(value: offsetBinding, in: -300...300, step: 1)
                    }
                }
                .frame(maxWidth: .infinity)
            }

            HStack(spacing: 12) {
                Button("終了") { session.quitGame() }
                    .buttonStyle(.bordered)
                    .tint(.red)
                Button("コンティニュー") { session.resume() }
                    .buttonStyle(.borderedProminent)
                Button("リトライ") { session.retry() }
                    .buttonStyle(.bordered)
            }
            .controlSize(.regular)
        }
        .foregroundColor(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: 720)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.13)))
    }

    private var regularPauseCard: some View {
        VStack(spacing: 18) {
            Text("PAUSE").font(.title.bold())

            Toggle("ヒット音", isOn: $session.hitSound)
                .toggleStyle(CheckboxToggleStyle())

            Toggle("オートプレイ", isOn: $session.autoPlay)
                .toggleStyle(CheckboxToggleStyle())

            VStack(alignment: .leading, spacing: 6) {
                Text("再生速度 (倍速)")
                Picker("再生速度 (倍速)", selection: $session.playbackRate) {
                    ForEach(GameSession.playbackRates, id: \.self) { rate in
                        Text(rate == 1.0 ? "1" : String(format: "%g", rate)).tag(rate)
                    }
                }
                .pickerStyle(.segmented)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("スクロール速度")
                    Spacer()
                    Text(String(format: "%ld  (×%.2f)", session.speedN, exp(Double(session.speedN) * 0.05)))
                        .monospacedDigit()
                }
                Slider(value: speedBinding,
                       in: Double(GameSession.speedRange.lowerBound)...Double(GameSession.speedRange.upperBound),
                       step: 1)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("判定レベル")
                Picker("判定レベル", selection: $session.judgeLevel) {
                    ForEach(0..<5, id: \.self) { Text("\($0)").tag($0) }
                }
                .pickerStyle(.segmented)
                Text("0 = ゆるい (スコア ×0.78) 〜 2 = 標準 〜 4 = きびしい (スコア ×1.20)。コンティニュー / リトライから反映")
                    .font(.caption)
                    .foregroundColor(.gray)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("オフセット (ms)")
                    Spacer()
                    TextField("0", value: offsetBinding, format: .number)
                        .keyboardType(.numbersAndPunctuation)
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                }
                Slider(value: offsetBinding, in: -300...300, step: 1)
                Text("＋で音に対してノーツが早く、−で遅くなります (±300)")
                    .font(.caption)
                    .foregroundColor(.gray)
            }

            Button {
                session.hidePauseMenu()
            } label: {
                Label("ウィンドウを非表示", systemImage: "eye.slash")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)

            HStack(spacing: 12) {
                Button("終了") { session.quitGame() }
                    .buttonStyle(.bordered)
                    .tint(.red)
                Button("コンティニュー") { session.resume() }
                    .buttonStyle(.borderedProminent)
                Button("リトライ") { session.retry() }
                    .buttonStyle(.bordered)
            }
            .controlSize(.large)
        }
        .foregroundColor(.white)
        .padding(24)
        .frame(maxWidth: 460)
        .background(RoundedRectangle(cornerRadius: 20).fill(Color(white: 0.13)))
    }
}

/// ラベル + チェックボックス (iPadOS ではスイッチが標準なので、四角いチェックにする)
private struct CheckboxToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square")
                    .font(.system(size: 24))
                    .foregroundColor(configuration.isOn ? .accentColor : .gray)
                configuration.label
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - エディタ連携 (ここから下がエディタ用の追加分)

/// テストプレイ開始時にエディタが作る「お膳立て」
struct TestPlayLaunch: Identifiable {
    let id = UUID()
    let chart: MalodyChart
    let audio: GameAudio?
    let startSec: Double              // 再生開始する譜面時刻 (秒)
    var skipBeforeMs: Int? = nil      // nil = 曲の最初から (全ノーツ有効) / 非nil = 途中から (これ未満をスキップ)
    var background: UIImage? = nil    // エディタの背景画像 (プレイ画面にも敷く)
    var bgDim: Double = 0.7           // その上に重ねる黒の濃さ (エディタの SETTING と同じ値)
    var touchEffect: Bool = false     // エディタの「タッチエフェクト」のチェック (プレイ中に指の位置へ出す)
}

/// フルスクリーンで出すテストプレイ画面 (左上のポーズボタン → 終了 でエディタに戻る)
struct TestPlayScreen: View {
    let launch: TestPlayLaunch
    let onClose: () -> Void
    @StateObject private var session = GameSession()

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            GameRepresentable(chart: launch.chart, audio: launch.audio, session: session,
                              startAt: launch.startSec, skipBeforeMs: launch.skipBeforeMs,
                              background: launch.background, bgDim: launch.bgDim)
                .ignoresSafeArea()
            if let summary = session.finishSummary, !session.paused {
                FinishOverlay(summary: summary, onRetry: { session.retry() }, onQuit: { session.quitGame() })
            }
            if session.paused && !session.pauseMenuHidden {
                PauseOverlay(session: session)
            }
        }
        // fullScreenCover が出ている間、エディタ側のタッチエフェクトは外れる (EditorView の .background を参照)。
        // プレイ中の指の位置の表示は、エディタのチェックボックスと同じ ON/OFF に従う
        .background(WindowTouchOverlayInstaller(touchEffectEnabled: launch.touchEffect))
        // fullScreenCover は別の画面扱いなので、ここにも音ゲー向けエッジ保護を適用する
        // (persistentSystemOverlays(.hidden) があると下端の遅延が無効化されるため付けない)
        .rhythmGameEdgeProtection()
        .onAppear {
            session.paused = false
            session.pauseMenuHidden = false
            session.finishSummary = nil
            session.playbackRate = 1.0
            session.quit = onClose
        }
    }
}

struct FinishOverlay: View {
    let summary: SlideFinishSummary
    let onRetry: () -> Void
    let onQuit: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.65).ignoresSafeArea()
            VStack(spacing: 14) {
                Text("FINISH   RANK \(summary.rankLabel)")
                    .font(.title2.bold())
                Text("\(summary.score)")
                    .font(.system(size: 30, weight: .bold).monospacedDigit())
                    .foregroundColor(Color(red: 0.0, green: 0.647, blue: 0.878))
                Text(String(format: "ACC %.2f%%   MAX COMBO %d", summary.acc, summary.maxCombo))
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.85))
                HStack(spacing: 16) {
                    Text("BEST: \(summary.n2)")
                    Text("COOL: \(summary.n4)")
                    Text("GOOD: \(summary.n8)")
                    Text("MISS: \(summary.n1)")
                }
                .font(.footnote.monospacedDigit())
                .foregroundColor(.white.opacity(0.75))

                HStack(spacing: 12) {
                    Button("リトライ") { onRetry() }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity)
                    Button("エディタへ戻る") { onQuit() }
                        .buttonStyle(.borderedProminent)
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .padding(.top, 6)
            }
            .foregroundColor(.white)
            .padding(24)
            .frame(maxWidth: 420)
            .background(
                RoundedRectangle(cornerRadius: 18)
                    .fill(Color(white: 0.13))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18)
                            .stroke(Color.white.opacity(0.25), lineWidth: 1.5)
                    )
            )
            .padding(20)
        }
    }
}
