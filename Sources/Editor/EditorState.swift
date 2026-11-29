import SwiftUI
import AVFoundation
import UIKit
import ImageIO
import CryptoKit

/// 「このエディタが最後に読んだ / 書いた時点の、mc ファイルの SHA-256 ダイジェスト (32 byte)」。
/// 全文 Data (巨大譜面で数 MB) を RAM に常駐させず、32 byte のハッシュのみで外部変更を検知する。
/// 保存は別スレッドでも走るので、ロックで守る。
final class DiskBaseline: @unchecked Sendable {
    private let lock = NSLock()
    private var digest: SHA256Digest?

    init(digest: SHA256Digest? = nil) {
        self.digest = digest
    }

    static func hash(_ data: Data) -> SHA256Digest {
        SHA256.hash(data: data)
    }

    func get() -> SHA256Digest? {
        lock.lock()
        defer { lock.unlock() }
        return digest
    }

    func set(digest d: SHA256Digest?) {
        lock.lock()
        digest = d
        lock.unlock()
    }

    func set(data: Data?) {
        set(digest: data.map { Self.hash($0) })
    }

    /// 記録済みベースラインがあり、かつ `data` の SHA-256 と異なる場合に true (外部変更あり)
    func hasConflict(with data: Data) -> Bool {
        guard let base = get() else { return false }
        return Self.hash(data) != base
    }
}

enum EditTool: Equatable {
    case unselected                      // どのツールも選んでいない (レーンの上下スライド/ピンチだけできる)
    case note, wipe, slide, remove, lasso, order, plugin, selectRange, slideModify

    /// Note / Wipe / Slide (配置 + 既存ノーツの選択・移動ができるツール)
    var isPlacement: Bool { self == .note || self == .wipe || self == .slide }
}

/// レーンを触っている間の段階
enum LanePhase {
    case began, changed, ended
}

/// 1回のタッチ (指を置いてから離すまで) が何をしているか
enum LaneDragMode {
    case idle
    case place          // 空きスペースから始めた → 従来どおり配置
    case ignore         // 選択解除に使ったタッチ / 取り消されたタッチ (何もしない)
    case pendingMove    // ノーツに触れた直後 (動かせば移動、動かさず離せば選択のON/OFF)
    case moving         // 選択中のノーツを移動中
    case legacy         // Remove / Select range / Slide modify (タップだけ)
    case segDrag        // Slide modify: 選択中のスライドの seg (点) に触れた (動かせば移動)
    case lasso          // LASSO: 指でなぞって囲んだ範囲のノーツを選択に追加する
    case plugin         // 操作型プラグイン: タッチを OnClick / OnDragStart / OnDragMove / OnDragEnd に渡す
}

enum EditPopup: Equatable {
    case none, speed, divide, more, review
}

/// 右側からスライドして出るウィンドウ (BPM list / Effect list / Information / SETTING)。シートではなく EditorView に重ねる (SideWindow.swift)
enum SidePanel {
    case bpm
    case effect
    case information      // META → Information (曲名・作者・オフセットなど)
    case setting          // SETTING (音量・各種チェックボックス)
}

/// 作成中のスライド (Slide ツール)。1回目のタップ = 始点、2回目以降のタップ = seg。
/// 最初の seg を置くまでは、始点は譜面に入れない (画面にはゴーストで出る)。最初の seg を置いた時点で noteID のノーツとして譜面に入る
struct SlideDraft {
    var beat: Beat
    var x: Int
    var w: Int
    let noteID: NoteID = NoteIDGen.next()
}

/// FX 表示 (擬似テストプレイ) 用の「拍 → 表示位置」の写像。
/// テストプレイと同じく、ノーツの画面の高さは「表示位置 P(t) − 今の表示位置 P(now)」(秒) で決まる (Effects.swift の `EffectMap`)。
/// 秒 → ピクセルの倍率は `spbRef` (最初の BPM の 1 拍の秒数) で決める。
/// effect も BPM 変化も無い譜面では、通常の表示 (1 拍 = ppb ピクセル) とぴったり同じ位置になる
struct FXWarp {
    let map: EffectMap
    let time: TimeMap
    let spbRef: Double
    let nowSec: Double          // いまの時刻 (再生中は再生位置、止まっているときは再生ラインの拍)
    let pNow: Double            // map.p(nowSec)

    init(map: EffectMap, time: TimeMap, nowSec: Double) {
        self.map = map
        self.time = time
        self.spbRef = max(1e-6, time.firstSecPerBeat)
        self.nowSec = nowSec
        self.pNow = map.p(nowSec)
    }

    /// 拍 b にあるものの表示位置 (秒)
    func pSec(ofBeat b: Double) -> Double { map.p(time.sec(atBeat: b)) }
}

/// レーン座標系 (x: 0...255 / beat <-> 画面座標)
struct LaneGeo {
    var W: CGFloat
    var H: CGFloat
    var viewBeat: Double      // 再生ライン(シアンの横棒)の位置の拍
    var ppb: Double           // 1拍あたりのピクセル
    /// nil = 通常の表示。FX 表示のときだけ入る (py が effect を反映した位置を返す。beatOf は通常のまま = FX 表示では使わない)
    var fx: FXWarp? = nil
    /// タップ / ウィップの棒の縦幅の倍率 (SETTING の「ノーツの縦幅」。1.0 = 従来どおり)。
    /// 見た目 (LaneRenderer) と当たり判定 (EditorState.noteHit) の両方が、この値を見る。スライドの点・リボンには効かない
    var noteScale: CGFloat = 1.0
    /// マイナスの拍にも、分割線と拍の番号を描くか (SETTING の「範囲の制限」をオフにしたとき true)。
    /// false (初期値) のときは、0 拍より前には何も描かない (これまでどおり)
    var showNegativeBeats = false

    // 本家 (iPad Air 4) の縦線を実測した値: レーンの左端 = ビューの左端 + 25.2pt、右端 = ビューの右端 - 10.2pt (幅 837.6pt)。
    // (ビューの幅 873pt = 画面 1180 - 左の帯 145 - シークバーと時刻 104 - 右のボタン列 58)
    // 他の画面比率では、W (ビューの幅) だけが変わる (高さ 820pt の設計画面。DesignCanvas / EditorView.swift)。
    // 25.2 や 35.4 は、設計画面の上の寸法なので、画面比率によらず固定でよい
    // ※ v1/v2 で「枠の幅に上限を付けて中央に寄せる」案 (trackCap) を入れたが、実機で
    //   レーンが半分近くまで縮んで画面構成が崩れたため撤去した (2026-11-10、玲さんの実機確認)。
    //   iPhone では枠はレーン幅いっぱい (元の仕様) が正解
    var trackL: CGFloat { 25.2 }
    var trackW: CGFloat { max(10, W - 35.4) }
    var playY: CGFloat { H * 0.9134 }     // 再生ライン (シアンの横棒)。本家は画面の高さの 91.3% (iPad Air 4 で 749 / 820pt)

    func px(_ x: Double) -> CGFloat { trackL + CGFloat(x / 255.0) * trackW }
    func xOf(_ p: CGFloat) -> Double { Double((p - trackL) / trackW) * 255.0 }
    func py(_ b: Double) -> CGFloat {
        if let f = fx { return playY - CGFloat((f.pSec(ofBeat: b) - f.pNow) * fxPxPerSec(f)) }
        return playY - CGFloat((b - viewBeat) * ppb)
    }
    func beatOf(_ y: CGFloat) -> Double { viewBeat + Double(playY - y) / ppb }

    /// FX 表示: 表示位置 1 秒ぶんの高さ (ピクセル)。通常の 1 拍の高さ ÷ 最初の BPM の 1 拍の秒数
    func fxPxPerSec(_ f: FXWarp) -> Double { ppb / f.spbRef }
}

final class EditorState: ObservableObject {
    static let speeds: [Double] = [1.0, 0.75, 0.5, 0.25, 0.1]
    static let divides: [Int] = [2, 3, 4, 6, 8, 12, 16, 24, 32]
    static let speedRange = 0.1...1.0            // 再生速度の範囲 (一覧の値だけを使う。数値入力はない)
    static let divideRange = 2...1024            // 分割 1/n の n (入力もこの範囲)
    static let zoomCount = 17          // 0...15 が通常16段階、16 が細部用(1/32拍)

    // MARK: 譜面データ
    @Published var chart: ChartData
    private(set) var timeMap: TimeMap
    /// 曲の長さ (秒)。譜面・BPM・曲が変わったあとの最初の読み出しで、まとめて計算し直す (編集のたびには計算しない)
    var totalSec: Double {
        if totalDirty { computeTotal() }
        return totalCache
    }

    // MARK: 表示・操作の状態
    @Published var viewBeat: Double = 0 {
        didSet { if viewBeat != oldValue { scheduleWarm() } }   // 位置が落ち着いたら、次の再生の下ごしらえをしておく
    }
    @Published var isPlaying = false
    @Published var zoomLevel: Double = 8     // 0...16。整数のときは従来の16段階と同じ。ピンチ中は小数になる
    /// FX 表示 (擬似テストプレイ)。ON のあいだ、レーンは seg の丸を消し、scroll / jump を反映して描く。編集はできない (見るだけ)。
    /// 保存はしない (開くたびに OFF)。切り替えは toggleFX() (EditorState+FX.swift)
    @Published var fxMode = false
    /// コンパクト表示 (iPhone 横画面) か。EditorView が Environment (\.editorCompact) を受けて入れる。
    /// Canvas 描画 (Renderers) は Environment を読めないので、文字の大きさなどはこちら経由で切り替える
    @Published var compactLayout = false
    /// FX 表示で使う EffectMap の使い回し (effect / BPM が変わったときだけ作り直す。EditorState+FX.swift)
    var fxCache = EffectMap.none
    var fxKey: Int? = nil
    @Published var snapDen = 4
    @Published var playSpeed = 1.0
    @Published var editing = false
    @Published var tool: EditTool = .unselected {
        didSet {
            if tool == oldValue { return }
            if oldValue == .slide { slideDraft = nil }      // Slide ツールを離れたら、作成中のスライドは終わり (置いた seg は残る)
            // Remove に切り替えたら選択は解除する (タップで消すツールなので、赤いノーツが残ると紛らわしい)。
            // 未選択 / Time range / Slide modify では選択を残す (パン・ズームしてからコピー・貼り付け・変換できるように)
            if tool == .remove && !selectedIDs.isEmpty { selectedIDs = [] }
            // Time range の始点・終点の表示は、Time range を抜けたら消す
            if oldValue == .selectRange { rangeStart = nil; rangeEnd = nil }
            // LASSO を抜けたら、なぞっている途中の線は消す (選択は残る)
            if oldValue == .lasso { lassoPoints = [] }
            // Slide modify を抜けたら、編集中のスライドは外す (選択は残る)。
            // 入るとき、選択がスライド1つだけなら、それをそのまま編集対象にする
            if oldValue == .slideModify { modifySlideID = nil }
            // 操作型プラグインのツールを離れたら、そのプラグインは終わり (OnDeactive を呼んで、画像も消す)
            if oldValue == .plugin && tool != .plugin { stopInteractivePlugin() }
            if oldValue == .slideModify || tool == .slideModify { modifySegIndex = nil }
            if tool == .slideModify, selectedIDs.count == 1, let id = selectedIDs.first,
               let ni = indexOfNote(id: id), chart.notes[ni].isSlide {
                modifySlideID = id
            }
        }
    }
    @Published var slideDraft: SlideDraft? = nil     // 作成中のスライド (nil = 作成中でない)
    @Published var selectedIDs: Set<NoteID> = []     // 選択中のノーツ (赤く表示)
    @Published var orderIDs: [NoteID] = []           // 「順番に選択」(Order) で選んだスライド。タップした順。結合系プラグインがこの順番を使う
    @Published var modifySlideID: NoteID? = nil      // Slide modify で編集中のスライド (選ぶと selectedIDs もそのスライドだけになる)
    @Published var modifySegIndex: Int? = nil        // Slide modify で掴んでいる点 (seg)。ドラッグ中だけ入る (白い輪で目印を出す)
    @Published var popup: EditPopup = .none
    @Published var gridLines = 32
    @Published var gridAlign = true
    @Published var widthUnits = 64
    @Published var lassoPoints: [CGPoint] = []       // LASSO でなぞっている途中の線 (レーン内の画面座標。指を離したら空に戻る)
    @Published var rangeStart: Beat? = nil
    @Published var rangeEnd: Beat? = nil
    @Published var clip: [Note] = []

    // MARK: Adv. (Lua プラグイン)
    @Published var advOpen = false                   // Adv. メニューを開いているか (開くとレーンが右端を固定したまま左から縮む)
    @Published var pluginRunning = false             // プラグインを実行中か
    @Published var pluginLog = ""                    // 直近の実行で print() された内容
    @Published var pluginDialog: PluginDialog? = nil { // プラグインが出した ShowMessage / GetUserInput の表示 (出ている間、プラグインは待っている)
        didSet {
            if oldValue !== pluginDialog { oldValue?.finish(nil) }
        }
    }
    var pluginBridge: PluginBridge? = nil
    // 操作型プラグイン (PluginType 2。例: GizaSlide)
    @Published var activePluginID: String? = nil     // アクティブな操作型プラグイン (Adv. メニューの行に ON と出る)
    @Published var pluginSprites: [PluginSprite] = [] // プラグインが AddSprite でレーンの上に出している画像
    var pluginSession: PluginSession? = nil
    var pluginDragStarted = false                    // いまのタッチで、OnDragStart を呼んだか
    @Published var toast: String? = nil
    @Published var saveStatus = "保存済み"
    /// Malody など、このエディタ以外がファイルを書き換えたことが分かったとき true。EditorView の確認ダイアログが開く
    /// (このエディタが持っている譜面は古いので、そのまま保存すると Malody 側の編集が消える → 保存は止めている)
    @Published var diskConflict = false
    @Published var metaOpen = false           // META を押した後の右ボタン列 (Back / Information / More / Review / Quit)。EDIT と同じく、アイコン列が入れ替わる
    @Published var reviewNoticeTick = 0       // review で tap 同士の重なり / 近すぎが見つからなかった回数。増えるたびに、画面の上に「0 issue found」が一瞬だけ出る (ReviewNotice.swift)
    @Published var sidePanel: SidePanel? = nil    // BPM / Effect / Information / SETTING の右ウィンドウ。出し入れは openSidePanel / closeSidePanel (横から滑って一瞬で出入りする)
    @Published var showGridDialog = false     // Grid settings のダイアログ (シートではなく EditorView の上に重ねる。アニメーションなしで一瞬で出る)
    @Published var testLaunch: TestPlayLaunch? = nil
    @Published var playInfo = ""          // 直近の再生開始に掛かった時間 (SETTING に表示する診断用)
    @Published var undoCount = 0
    @Published var redoCount = 0

    // MARK: SETTING (音量。次回起動時も保存される。ウィンドウは sidePanel = .setting)
    @Published var musicVolume: Double = 1.0 {          // 曲の音量 0...1
        didSet {
            UserDefaults.standard.set(musicVolume, forKey: "editor.musicVolume")
            applyVolumes()
        }
    }
    @Published var noteVolume: Double = 0.8 {           // ノーツサウンドの音量 0...1 (0 でキー音オフ)
        didSet {
            UserDefaults.standard.set(noteVolume, forKey: "editor.noteVolume")
            applyVolumes()
        }
    }
    @Published var noteSound: NoteSoundKind = .defaultKind {   // ノーツサウンドの種類 (hit / hit-1 / hit-2 / sample-normal)
        didSet {
            UserDefaults.standard.set(noteSound.rawValue, forKey: "editor.noteSound")
            KeySound.shared.select(noteSound)
        }
    }

    // 長押しで選択解除 (ツール未選択のとき、レーンを押し続けると選択中のノーツが全部解除される)。次回起動時も保存される
    static let holdRange = 1.0...5.0
    @Published var holdDeselectSec: Double = 2.0 {      // 押し続ける秒数 (SETTING で 1.0〜5.0)
        didSet { UserDefaults.standard.set(holdDeselectSec, forKey: "editor.holdDeselectSec") }
    }

    // タッチエフェクト (画面に触れた所に白い輪、触れている間は赤い丸。テストプレイと同じ見た目)。次回起動時も保存される。初期値はオフ
    @Published var touchEffect = false {
        didSet { UserDefaults.standard.set(touchEffect, forKey: "editor.touchEffect") }
    }

    // 波形 / スペクトログラムをレーンの背景に重ねて表示するか (AudioVisuals.swift / AudioVisualDSP.swift)。次回起動時も保存される。初期値はオフ。
    // オンにした最初の 1 回だけ、曲を背景で計算する (時間が掛かってよい。画面は止まらない)。終わったあとは、できあがった表を読むだけなので軽い。
    // オフのときは、何も計算しないし、何も描かない
    @Published var showWaveform = false {
        didSet {
            UserDefaults.standard.set(showWaveform, forKey: "editor.showWaveform")
            audioVisuals.ensureWaveform(showWaveform)
        }
    }
    @Published var showSpectrogram = false {
        didSet {
            UserDefaults.standard.set(showSpectrogram, forKey: "editor.showSpectrogram")
            audioVisuals.ensureSpectrogram(showSpectrogram)
        }
    }
    /// 波形 / スペクトログラムの計算が終わるたびに増える (Canvas を描き直させるための目印)
    @Published private(set) var audioVisualRevision = 0

    // 小さい文字の拡大率 (SETTING の説明文・Adv. メニューの文字など、.system 直書きの小さい文字用)。
    // コンパクト表示 (iPhone) のときだけ効く (iPad では 1 倍 = 従来どおり)。次回起動時も保存される
    // 上限は 300% (以前は 200%)。初期値は変えていない (150%)
    static let smallTextScaleRange = 1.0...3.0
    @Published var smallTextScale: Double = 1.5 {
        didSet { UserDefaults.standard.set(smallTextScale, forKey: "editor.smallTextScale") }
    }
    /// 実際に使う拡大率 (コンパクト表示でないときは 1)
    var smallTextBoost: CGFloat { compactLayout ? CGFloat(smallTextScale) : 1 }

    // タップ / ウィップの縦幅 (SETTING の「ノーツの縦幅」)。見た目の高さと、触れる範囲 (当たり判定) の高さの両方に掛かる倍率。
    // 100% = 従来どおり、最大 240%。iPhone などで棒が細くて触りにくいときに伸ばす。棒の下端は拍の線のすぐ上に保ったまま、上へ伸びる。
    // スライドの始点・seg の点・リボンには効かない。次回起動時も保存される
    static let noteHeightScaleRange = 1.0...2.4
    @Published var noteHeightScale: Double = 1.0 {
        didSet { UserDefaults.standard.set(noteHeightScale, forKey: "editor.noteHeightScale") }
    }

    // LFB (分割) / 再生速度 / More のメニューの大きさ (SETTING の「メニューの文字の大きさ」)。
    // 文字・アイコン・枠・行の高さをぜんぶ同じ倍率で大きくする (文字だけ大きくすると枠からはみ出すため)。
    // iPad でも iPhone でも効く。100% = 従来どおり。次回起動時も保存される。
    // 画面の縦からはみ出すときは、そのメニューだけ自動で倍率を下げる (EditorView.popupScale。項目の多い LFB は 150% 付近が上限)
    static let menuScaleRange = 1.0...2.0
    @Published var menuScale: Double = 1.0 {
        didSet { UserDefaults.standard.set(menuScale, forKey: "editor.menuScale") }
    }

    // MARK: UI調整モード (SETTING の「UI調整モード」。画面構成だけを編集するモード。UIAdjust.swift)
    //   オン: 譜面の編集・再生などは一切できなくなり、左の帯の右端 / 右ボタン列の左端をドラッグして幅を変えられる。
    //   保存はしない (開くたびにオフ)。決めた幅 (stripWidth / rightPanelWidth) は次回起動時も保存される
    @Published var uiAdjustMode = false
    /// 左の帯 (拍の番号と目盛り) の幅 (設計 pt)。145 が従来どおり。広げると、ズーム / FX ボタンも比例して大きくなる
    @Published var stripWidth: CGFloat = UIAdjust.stripWidthDefault {
        didSet { UserDefaults.standard.set(Double(stripWidth), forKey: "editor.stripWidth") }
    }
    /// 右ボタン列の幅 (設計 pt)。保存した幅が無いときは、iPad で 58 (従来どおり)、iPhone で 82 (本家の iPhone に合わせた幅)。
    /// 広げると、アイコンが比例して大きくなる (縦に収まる範囲まで。比例の基準は 58)
    @Published var rightPanelWidth: CGFloat = UIAdjust.panelWidthInitial {
        didSet { UserDefaults.standard.set(Double(rightPanelWidth), forKey: "editor.rightPanelWidth") }
    }

    // Adv. メニュー (プラグイン一覧) の幅 (設計 pt)。広げるぶんレーンは細くなる。次回起動時も保存される
    static let advPanelWidthRange = 160.0...520.0
    @Published var advPanelWidth: Double = 196 {
        didSet { UserDefaults.standard.set(advPanelWidth, forKey: "editor.advPanelWidth") }
    }

    // ノーツをレーンの枠 (x: 0...255 の範囲) で切り取って描くか (表示のみ。データは変えない)。
    // 譜面データ側のはみ出し (x ± w/2 が 0...255 の外) が見た目に出ているかを切り分けるための確認用。初期値はオフ
    @Published var clipNotesToTrack = false {
        didSet { UserDefaults.standard.set(clipNotesToTrack, forKey: "editor.clipNotesToTrack") }
    }

    // 遅い速度の再生 (伸ばした音) の調整。次回起動時も保存される
    @Published var sharpStretch = false {               // true: 伸ばす窓を小さくして、ドラムなどの立ち上がりをはっきりさせる (低い音は少しぼやける)
        didSet {
            UserDefaults.standard.set(sharpStretch, forKey: "editor.sharpStretch")
            if engineAudio != nil { scheduleWarm() }
        }
    }

    // スライドの seg を、時系列順でない位置に置くのを許可するか。次回起動時も保存される。初期値はオフ (本家と同じ)
    //   「時系列順でない」= 直前に置いた seg (終点の seg) より前の時間。始点より前 (beat がマイナス) もこれに含まれる
    //   オフ: Slide ツールで終点の seg より前の時間をタップすると、「完」と同じく seg の配置を終える。
    //         Slide modify で終点の seg より前の時間をタップすると、seg は足さずに選択を外す。
    //         seg を縦にドラッグしても、前後の seg の時間を越えない
    //   オン: 時間を行ったり来たりする seg (beat がマイナスも) を置ける
    @Published var allowUnorderedSeg = false {
        didSet { UserDefaults.standard.set(allowUnorderedSeg, forKey: "editor.allowUnorderedSeg") }
    }

    // Grid align がオンのとき、ノーツを動かした後の「中心」を、いつもグリッド線の上に合わせるか。次回起動時も保存される。初期値はオン (本家と同じ)
    //   オン: 動かしたノーツ (スライドなら始点と各 seg) の中心が、動かした先でいちばん近いグリッド線に吸着する。
    //         置いたときの座標と同じ値になる (例: 123 にあったノーツを 64 の線へ持っていくと、ちょうど 64。±1 ずれない)
    //   オフ: 指の移動量を「グリッド1マスの整数倍」に丸めて、動かす前の位置からその量だけずらす (固定変位)
    @Published var gridCenterAlign = true {
        didSet { UserDefaults.standard.set(gridCenterAlign, forKey: "editor.gridCenterAlign") }
    }

    // ノーツの端 (幅の半分) が、レーン (x: 0...255) の外へはみ出すのを許可するか。次回起動時も保存される。初期値はオフ
    //   オン: 以前の動き。制限は「ノーツの中心が 0...255 の外に出ない」ことだけ。端は外へはみ出してよい
    //   オフ: ノーツの端もレーンの外枠から出さない (置く / 動かす / 幅を変える / seg を置く・動かす)。
    //         Grid align がオンのときも、端が外枠を越えてしまうグリッド線には中心を合わせず、端が外枠ぴったりの位置に止める
    //         (中心のグリッド吸着より、端を外枠に合わせることを優先する。端が収まるときは、今までどおり中心をグリッドに合わせる)
    @Published var allowNoteOverflow = false {
        didSet { UserDefaults.standard.set(allowNoteOverflow, forKey: "editor.allowNoteOverflow") }
    }

    // Slide modify で seg を動かすとき、縦 (時間) 方向にも動かせるようにするか。次回起動時も保存される。初期値はオフ (本家と同じ)
    //   オフ: seg は横 (x) にだけ動く。拍 (時間) は掴んだ時のまま
    //   オン: 縦にも動く (1/n 拍に吸着)
    @Published var allowSegVerticalMove = false {
        didSet { UserDefaults.standard.set(allowSegVerticalMove, forKey: "editor.allowSegVerticalMove") }
    }

    // 上下スクロール / シークバーで動かす「現在位置」(再生ラインの位置) を、分割 (LFB = 1/n 拍) の線にそろえるか。次回起動時も保存される。初期値はオン
    //   オン: レーン・左の帯・シークバーを動かすと、現在位置はいつも 1/n 拍の線の上で止まる。
    //         線から線へ動かせば、時刻表示の差が「分割 1 マスが何 ms か」(分割 1/1 なら 1 拍が何 ms か) になる
    //   オフ: 指の動きに合わせて、線の間にも止まる (これまでと同じ)
    //   再生を止めた位置と、Info / プラグインなどで「この拍へ飛ぶ」ときの位置は、そのまま (飛ばない)
    @Published var snapViewToLFB = true {
        didSet { UserDefaults.standard.set(snapViewToLFB, forKey: "editor.snapViewToLFB") }
    }

    // 曲の長さ + 60 秒 (音源が無いときは 3 時間) を基準にした「範囲の制限」を使うか。次回起動時も保存される。初期値はオン (これまでの動き)
    //   オン: ・基準より遠い点 (絶対値。マイナス側も) と有限でない値は、曲の長さ (totalSec / maxBeat) の計算から除く
    //         ・再生ライン (現在位置) は 0 〜 maxBeat の中だけを動く
    //         ・シークバーのノーツ密度は、0 〜 totalSec の外のノーツを数えない
    //   オフ: ・遠い点も曲の長さの計算に含める (有限でない値だけは、計算が壊れるので常に除く)
    //         ・再生ラインは 0 より前 (マイナスの拍) にも、maxBeat より先にも動かせる (安全のため ±hardBeatLimit 拍まで)
    //         ・シークバーの密度は、範囲の外のノーツを両端の棒に寄せて数える
    //   オンに戻したときは、いまの位置を 0 〜 maxBeat に収め直す。データそのものは、どちらでも書き換えない
    @Published var clampToSongLength = true {
        didSet {
            UserDefaults.standard.set(clampToSongLength, forKey: "editor.clampToSongLength")
            if clampToSongLength == oldValue { return }
            recomputeTotal()            // 曲の長さとシークバーの密度を、次に読むときに作り直す
            if clampToSongLength {
                viewBeat = min(max(0, viewBeat), maxBeat)
                if ignoredBeatCount > 0 {
                    showToast("異常に遠い位置の点が\(ignoredBeatCount)個あります(曲の長さの計算から除外)")
                }
            }
        }
    }
    /// 範囲の制限をオフにしたときの、再生ラインの絶対値の上限 (拍)。壊れた値が描画の計算 (Int への変換など) を壊さないための安全弁
    static let hardBeatLimit = 1.0e9

    // Undo / Redo を、指のタップで行うか (お絵描きソフトと同じ)。次回起動時も保存される。初期値はオフ
    //   オン: EDIT 中に、画面を 2 本指でタップすると Undo、3 本指でタップすると Redo。
    //         EDIT の右メニューの ↶ ↷ ボタンは消える (そのぶん、アイコンを縦に大きくできる。UI調整モードの EDIT 中の上限も変わる)。
    //         2 本 / 3 本の指が動いたとき (ピンチ・スクロール) や、長く触れていたときは、タップとは見なさない (MultiFingerTap.swift)
    //   オフ: これまでどおり、右メニューのボタンだけ
    @Published var twoFingerUndoRedo = false {
        didSet { UserDefaults.standard.set(twoFingerUndoRedo, forKey: "editor.twoFingerUndoRedo") }
    }

    // 選択したノーツを上下 (時間軸方向) に動かしたとき、動かした先を LFB (分割 = 1/n 拍) の線に「再スナップ」するか。次回起動時も保存される。初期値はオフ
    //   オン: 以前の動き。触れたノーツが動かした先でいちばん近い 1/n 拍の線に吸着する (グリッドに乗っていなかったズレは消える)
    //   オフ: 指の移動量を「1/n 拍の整数倍」に丸めて、動かす前の拍からその量だけずらす (固定変位)。
    //         LFB に乗っていなかったノーツのズレは、そのまま残って保存される。
    //         本家 Malody の「24 分割で 1 マス上へ → 32 分割に変えて 1 マス下へ戻す」(= 1/24 − 1/32 = 1/96 拍のズレ) を再現できる
    @Published var resnapExistingNotes = false {
        didSet { UserDefaults.standard.set(resnapExistingNotes, forKey: "editor.resnapExistingNotes") }
    }

    // Time range で選んだノーツをコピーするとき、範囲の始点の拍から最初のノーツまでの縦のズレも保存するか。次回起動時も保存される。初期値はオフ
    //   オフ: 以前の動き。コピーは「いちばん前のノーツ」を基準にするので、Paste するとそのノーツが再生ライン (LFB に吸着した拍) に来る。
    //         もとのノーツが LFB に乗っていなくても (例: 25:273/18392)、貼り付けた先ではズレが消える
    //   オン: Time range が出ている間の Copy は、「範囲の始点の拍」を基準にする。Paste すると範囲の始点が再生ラインに来て、
    //         最初のノーツまでのズレ (例: 273/18392 拍) もそのまま保たれる。再生ラインを範囲の始点に合わせて貼れば、もとのノーツと同じ拍に重なる (同時押し)
    //   Time range を抜けたあとの Copy (範囲の表示が消えているとき) は、この設定がオンでも、これまでどおり最初のノーツが基準
    @Published var copyKeepsRangeOffset = false {
        didSet { UserDefaults.standard.set(copyKeepsRangeOffset, forKey: "editor.copyKeepsRangeOffset") }
    }

    // MARK: ファイル
    let song: SongPCM?                  // 開くときに 1 回だけ展開した曲 (エディタの再生・テストプレイ・曲の長さが、これを共有する)
    let audioVisuals: AudioVisualCache  // 曲から作った波形・スペクトログラム (SETTING でオンにしたときだけ計算する)
    let mcURL: URL
    let mcName: String
    let oggURL: URL?
    let oggFileName: String
    // 背景画像は、Information の「写真から読み込む」で入れ替えられる (入れ替えると、画面の背景も mcz 書き出しの中身も新しいものになる)
    @Published private(set) var bgURL: URL?
    @Published private(set) var bgFileName: String
    var onClose: (() -> Void)?
    var isExporting = false

    // MARK: 背景画像 (最初に読み込んだ画像を、暗くして画面全体に透かして敷く。本家と同じ)
    @Published private(set) var bgImage: UIImage?
    @Published var bgDim: Double = 0.7 {            // 画像の上に重ねる黒の濃さ (SETTING で 0〜95%)
        didSet { UserDefaults.standard.set(bgDim, forKey: "editor.bgDim") }
    }

    /// 背景画像を画面に出せる大きさ (長辺 2048px 以内) で読み込む。大きいファイルでも重くならないように縮める。
    /// 先に `CGImageSourceCopyPropertiesAtIndex` で寸法だけ確認し、フル解像度ビットマップの無駄な先行デコードを避ける。
    static func makeBackground(url: URL?) -> UIImage? {
        guard let url = url, let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return makeBackground(from: src)
    }

    static func makeBackground(data: Data?) -> UIImage? {
        guard let data = data, let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return makeBackground(from: src)
    }

    private static func makeBackground(from src: CGImageSource) -> UIImage? {
        let maxSide: Double = 2048
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let pw = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let ph = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        let longSide = max(pw, ph)
        let targetSide = (longSide > 0 && longSide <= maxSide) ? max(1, Int(ceil(longSide))) : Int(maxSide)
        // EXIF の回転向きも自動適用しつつ、指定長辺以内で 1 回だけデコードする
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: targetSide
        ]
        if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
            return UIImage(cgImage: cg)
        }
        guard let cg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cg)
    }

    // MARK: 再生クロック
    // 画面の時計は2通り。どちらも「そのフレームが画面に出る時刻 (frameHost)」で時刻を決める。
    //  ・エンジン方式 (音源あり。全部の速度): テストプレイと同じ GameAudio が「実際に鳴っているサンプル位置」から時計を作る。
    //    曲と画面が同じ時計なので、そもそもズレない。キー音もこの時計から予約する。
    //  ・壁時計 (音源なし・エンジンを作れなかったとき): 動き出した時刻からの経過時間だけで進める (曲が無いので、合わせる相手がいない)。
    //    以前は、エンジンが使えないときの予備として AVAudioPlayer の方式があったが、曲を SongPCM に展開するようにしたので無くした。
    private var startWall: Double = 0       // 壁時計: 画面の時計が動き出す時刻
    private var startSec: Double = 0
    private var rateNow: Double = 1
    private var engineAudio: GameAudio?     // サンプル位置の時計を持つ曲の再生 (音源があれば全部の速度で使う)
    private var useEngine = false           // 今の再生がエンジン方式か
    private var frameLink: FrameLink?       // 再生中だけ動く (画面に出る時刻を取る)
    private var frameHost = 0.0             // 今フレームが画面に出る時刻 (CACurrentMediaTime 軸)
    private var saveWork: DispatchWorkItem?
    private var toastWork: DispatchWorkItem?
    var seekWasPlaying = false

    // MARK: キー音の予約 (再生中のみ使う。@Published にしない = 描画中に触っても安全)
    private var keyTimes: [Double] = []      // ノーツ先頭の譜面時刻(秒)。昇順・同時刻は1つにまとめる
    private var keyCounts: [Int] = []        // keyTimes と同じ並び。その時刻に同時に来るノーツの数 (多いほどキー音が大きくなる)
    private var keyDirty = true              // 譜面を触ったら true → 次の tick で作り直す
    private var keyDone = -1.0               // この譜面時刻までのキー音は予約済み
    private var warmWork: DispatchWorkItem?
    /// 異常に遠い位置にあるため、曲の長さの計算から除いた点(ノーツ/seg)の数
    var ignoredBeatCount: Int {
        if totalDirty { computeTotal() }
        return ignoredCache
    }
    private static let keyLookahead = 0.25   // 何秒先まで予約するか (描画が重くてフレームが遅れても、予約は間に合う)
    /// 再生ボタンを押してから、譜面と曲が動き出すまでの余裕 (秒)。短いほど反応が速いが、短すぎると曲の頭出しがずれる
    private static let playLead = 0.05

    // MARK: ノーツ選択・移動中のタッチ状態 (@Published にしない)
    var holdWork: DispatchWorkItem? = nil // 長押しで選択解除のタイマー (指を離す / 動かす / ピンチで取り消す)
    var dragMode: LaneDragMode = .idle
    var dragMoved = false                 // 10pt 以上動かしたか (一度動いたら true のまま)
    var dragTouchedID: NoteID? = nil      // 最初に触れたノーツ
    var dragToggleOnTap = false           // 動かさず離したとき、そのノーツの選択を外すか
    /// 2 本 / 3 本指のタップ (Undo / Redo) になりそうな、複数の指のタッチが、いまのタッチの中で始まったか。
    /// 画面のタッチを見る MultiFingerTap.swift が、2 本目の指が触れたときに true、新しいタッチの始まりで false にする。
    /// レーンは、指を離したときにこれを見て、1 本目の指の操作 (ノーツを置く・選択を変える) を取り消す
    var multiFingerTouchActive = false
    var selectionBeforeLaneTouch: Set<NoteID> = []     // レーンに指を置く直前の選択 (複数の指のタップで取り消すとき、元に戻す)
    var moveTargets: [(index: Int, orig: Note)] = []   // 移動対象と、移動前の状態
    var moveAnchorBeat: Beat = .zero      // 最初に触れたノーツの移動前の拍 (グリッドに吸着させる基準)
    var moveMinBeat: Beat = .zero         // 移動対象の先頭の拍 (0拍より前へ行かせないため)
    var moveLeftEdge = 0.0                // 移動対象全体の左端 / 右端 (x: 0...255 の範囲から出さないため)
    var moveRightEdge = 255.0
    var moveLastDelta: Beat = .zero       // 直近に反映した移動量 (変わらないときは何もしない)
    var moveLastDX = 0

    // Slide modify: seg (点) をドラッグで動かしている間の状態 (指を離すまでが Undo 1回分)
    var segDragNoteID: NoteID? = nil
    var segDragIndex = 0
    var segDragOrig: Seg? = nil           // 動かす前の seg (元の位置に戻して離したら Undo を積まない)
    var segDragGrab: CGSize = .zero       // 触れた位置から、点の中心までのずれ
    var segDragUndoPushed = false

    // 幅スライダーで選択中のノーツの幅を変えている間の状態 (指を離すまでが Undo 1回分)
    var widthTargets: [(index: Int, orig: Note)] = []
    var widthUndoPushed = false

    private let baseline: DiskBaseline
    private var history = UndoHistory<ChartSnapshot>()
    private var lifecycleObservers: [NSObjectProtocol] = []

    init(chart: ChartData, mcURL: URL, mcName: String, song: SongPCM?,
         oggURL: URL?, oggFileName: String,
         bgURL: URL?, bgFileName: String, bgImage: UIImage? = nil,
         baselineDigest: SHA256Digest? = nil) {
        var c = chart
        c.times.sort { $0.beat < $1.beat }
        self.chart = c
        self.timeMap = TimeMap(c.times)
        self.mcURL = mcURL
        self.mcName = mcName
        self.song = song
        self.audioVisuals = AudioVisualCache(song: song)
        self.oggURL = oggURL
        self.oggFileName = oggFileName
        self.bgURL = bgURL
        self.bgFileName = bgFileName
        self.bgImage = bgImage ?? Self.makeBackground(url: bgURL)
        self.baseline = DiskBaseline(digest: baselineDigest)
        if baselineDigest == nil, let d = try? Data(contentsOf: mcURL) {
            self.baseline.set(data: d)
        }
        if let d = c.testInt("divide"), Self.divideRange.contains(d) {
            self.snapDen = d
        }
        recomputeTotal()
        let ud = UserDefaults.standard
        if let v = ud.object(forKey: "editor.musicVolume") as? Double { self.musicVolume = min(max(v, 0), 1) }
        if let v = ud.object(forKey: "editor.noteVolume") as? Double { self.noteVolume = min(max(v, 0), 1) }
        if let s = ud.string(forKey: "editor.noteSound"), let k = NoteSoundKind(rawValue: s) { self.noteSound = k }
        if let v = ud.object(forKey: "editor.bgDim") as? Double { self.bgDim = min(max(v, 0), 0.95) }
        if let v = ud.object(forKey: "editor.sharpStretch") as? Bool { self.sharpStretch = v }
        if let v = ud.object(forKey: "editor.allowUnorderedSeg") as? Bool {
            self.allowUnorderedSeg = v
        } else if let v = ud.object(forKey: "editor.allowNegativeSeg") as? Bool {
            self.allowUnorderedSeg = v          // 前の版の設定「beatがマイナスのsegを置くのを許可する」の値を引き継ぐ
        }
        if let v = ud.object(forKey: "editor.allowSegVerticalMove") as? Bool { self.allowSegVerticalMove = v }
        if let v = ud.object(forKey: "editor.snapViewToLFB") as? Bool { self.snapViewToLFB = v }
        if let v = ud.object(forKey: "editor.clampToSongLength") as? Bool {
            self.clampToSongLength = v
            recomputeTotal()                    // 曲の長さは、読み込んだ設定で計算し直す (init の中は didSet が動かない)
        }
        if let v = ud.object(forKey: "editor.twoFingerUndoRedo") as? Bool { self.twoFingerUndoRedo = v }
        if let v = ud.object(forKey: "editor.gridCenterAlign") as? Bool { self.gridCenterAlign = v }
        if let v = ud.object(forKey: "editor.allowNoteOverflow") as? Bool { self.allowNoteOverflow = v }
        if let v = ud.object(forKey: "editor.resnapExistingNotes") as? Bool { self.resnapExistingNotes = v }
        if let v = ud.object(forKey: "editor.copyKeepsRangeOffset") as? Bool { self.copyKeepsRangeOffset = v }
        if let v = ud.object(forKey: "editor.touchEffect") as? Bool { self.touchEffect = v }
        if let v = ud.object(forKey: "editor.holdDeselectSec") as? Double {
            self.holdDeselectSec = min(max(v, Self.holdRange.lowerBound), Self.holdRange.upperBound)
        }
        if let v = ud.object(forKey: "editor.smallTextScale") as? Double {
            self.smallTextScale = min(max(v, Self.smallTextScaleRange.lowerBound), Self.smallTextScaleRange.upperBound)
        }
        if let v = ud.object(forKey: "editor.menuScale") as? Double {
            self.menuScale = min(max(v, Self.menuScaleRange.lowerBound), Self.menuScaleRange.upperBound)
        }
        if let v = ud.object(forKey: "editor.noteHeightScale") as? Double {
            self.noteHeightScale = min(max(v, Self.noteHeightScaleRange.lowerBound), Self.noteHeightScaleRange.upperBound)
        }
        if let v = ud.object(forKey: "editor.stripWidth") as? Double {
            self.stripWidth = min(max(CGFloat(v), UIAdjust.stripWidthDefault), UIAdjust.stripWidthMax)
        }
        if let v = ud.object(forKey: "editor.rightPanelWidth") as? Double {
            self.rightPanelWidth = min(max(CGFloat(v), UIAdjust.panelWidthDefault), UIAdjust.panelWidthMax)
        }
        if let v = ud.object(forKey: "editor.advPanelWidth") as? Double {
            self.advPanelWidth = min(max(v, Self.advPanelWidthRange.lowerBound), Self.advPanelWidthRange.upperBound)
        }
        if let v = ud.object(forKey: "editor.clipNotesToTrack") as? Bool { self.clipNotesToTrack = v }
        if let v = ud.object(forKey: "editor.showWaveform") as? Bool { self.showWaveform = v }
        if let v = ud.object(forKey: "editor.showSpectrogram") as? Bool { self.showSpectrogram = v }
        audioVisuals.onReady = { [weak self] in self?.audioVisualRevision += 1 }
        audioVisuals.onStatus = { [weak self] s in self?.showToast(s) }
        // init の中で代入したぶんは didSet が動かないので、前回オンにしていたものの計算は、ここで始める
        audioVisuals.ensureWaveform(showWaveform)
        audioVisuals.ensureSpectrogram(showSpectrogram)
        prepareEngineAudio()
        applyVolumes()
        KeySound.shared.select(noteSound)       // init の中で代入したぶんは didSet が動かないので、ここで渡す
        KeySound.shared.prepare()
        scheduleWarm()
        if ignoredBeatCount > 0 {
            showToast("異常に遠い位置の点が\(ignoredBeatCount)個あります(曲の長さの計算から除外)")
        }
        lifecycleObservers = [
            NotificationCenter.default.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.saveNow()
            },
            // アプリに戻ってきたとき: 裏にいる間に Malody などが mc を書き換えていないか調べる
            NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.checkExternalChange()
            }
        ]
    }

    deinit {
        for o in lifecycleObservers { NotificationCenter.default.removeObserver(o) }
        lifecycleObservers.removeAll()
        saveWork?.cancel()
        toastWork?.cancel()
        warmWork?.cancel()
        holdWork?.cancel()
        frameLink?.stop()
        engineAudio?.shutdown()
        pluginBridge?.cancel.cancel()
        pluginDialog?.finish(nil)       // 待っているプラグインがあれば、解放する
    }

    /// サンプル位置の時計つきの再生 (テストプレイと同じ GameAudio)。曲は開くときに展開済みの SongPCM を読むだけで、
    /// ここでファイルを書いたり、デコードし直したりはしない。
    /// 作れなかったとき (オーディオエンジンが起動できないなど) は nil のままにして、音なし (壁時計) で動かす
    private func prepareEngineAudio() {
        guard engineAudio == nil, let s = song else { return }
        do {
            let g = try GameAudio(song: s)
            g.setVolume(Float(musicVolume))
            engineAudio = g
        } catch {
            engineAudio = nil
            showToast("オーディオエンジンを起動できなかったので、音なしで動かします")
        }
    }

    // MARK: - 時間・座標

    /// ズーム段階 → レーンに表示する拍数。0...15 は従来と同じ、15〜16 の間は 1拍 → 1/32拍 をなめらかにつなぐ
    static func visibleBeats(forLevel z: Double) -> Double {
        let zz = max(0.0, min(Double(zoomCount - 1), z))
        if zz <= 15.0 { return 16.0 * pow(1.0 / 16.0, zz / 15.0) }
        return pow(1.0 / 32.0, zz - 15.0)
    }

    /// visibleBeats(forLevel:) の逆変換 (ピンチ操作用)
    static func level(forVisibleBeats v: Double) -> Double {
        let vb = max(1.0 / 32.0, min(16.0, v))
        if vb >= 1.0 { return 15.0 * (1.0 - log(vb) / log(16.0)) }
        return 15.0 + (-log(vb)) / log(32.0)
    }

    var zoomIndex: Int { Int(zoomLevel.rounded()) }
    var visibleBeats: Double { Self.visibleBeats(forLevel: zoomLevel) }

    /// 左の縦長タイムラインは、本家と同じく倍率を固定する (ズームには連動しない)。
    /// 本家の実測: 1拍 = 約 178pt (iPad Air 4 の高さ 820pt で 約 4.6拍)
    var stripBeats: Double { 4.6 }

    /// 左の帯を上下になぞったとき、帯の高さ全体ぶん指を動かすと進む拍数。
    /// 帯の見た目の倍率 (stripBeats) は本家どおり固定のまま、スクロール量だけをズームに比例させる
    /// (= レーンの表示範囲 visibleBeats。拡大するほど細かく、縮小するほど大きく動く)。
    /// 帯の高さ ≒ レーンの高さなので、帯をなぞった距離と、レーンの譜面が動く距離がそろう。
    /// 動きが速すぎる / 遅すぎるときは、ここに倍率 (例: visibleBeats * 0.5) をかけて調整する
    var stripScrollBeats: Double { visibleBeats }

    var zoomLabel: String { zoomIndex >= 16 ? "1/32拍" : "\(zoomIndex + 1)/16" }

    var maxBeat: Double { max(1, timeMap.beat(atSec: totalSec)) }

    /// 曲の長さを「古い」印にするだけ (O(1))。実際の計算は、totalSec / ignoredBeatCount を次に読むときに 1 回だけ行う
    func recomputeTotal() {
        totalDirty = true
        densityDirty = true          // シークバーのノーツ密度は、次に描くときに作り直す
    }

    private var totalCache = 1.0
    private var ignoredCache = 0
    private var totalDirty = true

    private func computeTotal() {
        totalDirty = false
        let audioSec = (song?.duration ?? 0) + Double(chart.offsetMs) / 1000.0
        // 壊れた値 (何億拍も先にある seg など) が1つあるだけで、曲の長さが何万分にもなってしまう。
        // → 「曲の長さ + 60秒」(曲が無いときは3時間) より遠い点(マイナス側も)は、長さの計算から除く。
        //   データそのものは書き換えない (保存時もそのまま)。
        //   SETTING の「範囲の制限」(clampToSongLength) がオフのときは、この距離の制限をかけない
        //   (有限でない値 = nan / inf だけは、曲の長さが壊れるので、オフでも除く)。
        let limitSec = audioSec > 1 ? audioSec + 60.0 : 3.0 * 3600.0
        let limitBeat = clampToSongLength ? timeMap.beat(atSec: limitSec) : Double.infinity
        var last = 0.0
        var ignored = 0
        for n in chart.notes {
            let s = n.beat.value
            if s.isFinite && abs(s) <= limitBeat {
                if s > last { last = s }
            } else {
                ignored += 1
                continue
            }
            for g in n.segs {
                let b = s + g.beat.value
                if b.isFinite && abs(b) <= limitBeat {
                    if b > last { last = b }
                } else {
                    ignored += 1
                }
            }
        }
        ignoredCache = ignored
        let noteSec = timeMap.sec(atBeat: last) + 2.0
        totalCache = max(audioSec, noteSec, 1.0)
    }

    // MARK: シークバーのノーツ密度 (本家と同じ 120 本のヒストグラム。計算は SeekDensity.swift)

    private var densityRatios: [Double] = []
    private var densityDirty = true
    private var densityTotal = -1.0

    /// 120 本それぞれの棒の長さの割合 (0...1)。[0] = 曲の頭 (画面では下)。
    /// 譜面・BPM・曲の長さを触ったとき (recomputeTotal) だけ作り直す。毎フレーム呼んでも、中身は使い回すだけ
    func seekDensityRatios() -> [Double] {
        if densityDirty || densityTotal != totalSec || densityRatios.isEmpty {
            let counts = SeekDensity.counts(notes: chart.notes, timeMap: timeMap, totalSec: totalSec,
                                            clampOutside: !clampToSongLength)
            densityRatios = SeekDensity.ratios(counts)
            densityTotal = totalSec
            densityDirty = false
        }
        return densityRatios
    }

    /// 画面に出す譜面時刻。再生中は「今フレームが画面に出る時刻」で決まるので、
    /// レーン・縦タイムライン・シークバー・時刻表示のどれを先に描いても、同じフレームでは同じ値になる
    func currentSec() -> Double {
        guard isPlaying else { return timeMap.sec(atBeat: viewBeat) }
        return playSec(atHost: frameHost)
    }

    private func playSec(atHost h: Double) -> Double {
        if useEngine, let a = engineAudio {
            return max(startSec, a.chartTime(atUptime: h))      // 動き出す前 (先読みの50ms) は開始位置で止める
        }
        return startSec + max(0, h - startWall) * rateNow
    }

    func currentBeat() -> Double {
        isPlaying ? timeMap.beat(atSec: currentSec()) : viewBeat
    }

    func geo(_ size: CGSize) -> LaneGeo {
        var g = LaneGeo(W: size.width, H: size.height, viewBeat: currentBeat(), ppb: Double(size.height) / visibleBeats)
        g.noteScale = CGFloat(noteHeightScale)
        g.showNegativeBeats = !clampToSongLength
        if fxMode { g.fx = FXWarp(map: fxEffectMap, time: timeMap, nowSec: currentSec()) }
        return g
    }

    func timeString(_ sec: Double) -> String {
        // 制限オフでマイナスの位置にいるときだけ、"-" を付けて表示する (オンのときは、これまでどおり 0 で止める)
        let negative = !clampToSongLength && sec < 0
        let s = negative ? -sec : max(0, sec)
        let ms = Int((s * 1000).rounded())
        return (negative ? "-" : "") + String(format: "%02d:%02d.%03d", ms / 60000, (ms / 1000) % 60, ms % 1000)
    }

    // MARK: - 再生

    /// 再生中、画面の更新ごとに1回だけ呼ばれる (CADisplayLink)。
    /// 時計の更新 → キー音の予約 → 終了判定。Canvas は複数あっても、ここは1フレームに1回だけ
    private func onFrame(_ link: CADisplayLink) {
        guard isPlaying else { return }
        let now = CACurrentMediaTime()
        frameHost = link.targetTimestamp            // 「この更新が画面に出る時刻」で描く (描画にかかった時間の揺れが出ない)
        if useEngine {
            engineAudio?.refreshAnchor()            // 実際に鳴っているサンプル位置で時計を合わせ直す
        }
        scheduleKeySounds(now: now)
        if currentSec() > totalSec + 0.5 {
            DispatchQueue.main.async { [weak self] in self?.pause() }   // リンクのコールバックの中で止めない (pause は何度呼ばれても安全)
        }
    }

    private func startFrameLink() {
        frameLink?.stop()
        frameLink = FrameLink { [weak self] l in self?.onFrame(l) }
    }

    private func stopFrameLink() {
        frameLink?.stop()
        frameLink = nil
    }

    func togglePlay() {
        if isPlaying { pause() } else { play() }
    }

    func play() {
        guard !isPlaying else { return }
        popup = .none
        let sec = max(0, timeMap.sec(atBeat: viewBeat))
        let rate = playSpeed
        let lead = Self.playLead
        let offSec = Double(chart.offsetMs) / 1000.0
        warmWork?.cancel()
        KeySound.shared.prepare()           // 止めていたキー音ノードを先に起こしておく (時計を始めた後に起こすと開始が引っ掛かる)
        // 先に曲の下ごしらえと再生予約をして、画面の時計はその後で始める
        // (逆順だと、下ごしらえに掛かった分だけ曲が譜面より遅れて始まる)
        if let a = engineAudio {
            useEngine = true
            a.setStretchSize(sharpStretch ? 512 : 1024)
            a.setRate(rate)                                   // 1.0 未満のときは、その速度に伸ばした音を流す (1.0 は曲をそのまま)
            a.begin(chartTime: sec, offsetTotal: offSec)      // 以降の時計は、鳴っているサンプル位置から作られる
            let stretchTag = rate < 1.0 ? "・伸ばした音(\(a.stretchEngine))" : ""
            playInfo = String(format: "再生開始の下ごしらえ %.0f ms (%@%@)", a.lastBeginMs, a.lastBeginWarm ? "先読み済み" : "先読みなし", stretchTag)
        } else {
            useEngine = false                                 // 音源なし (または音声エンジンを作れなかった): 壁時計だけで進める
            playInfo = ""
        }
        startSec = sec
        startWall = CACurrentMediaTime() + lead
        rateNow = rate
        keyDone = sec - 0.000001            // 開始位置ちょうどのノーツも鳴らす
        frameHost = CACurrentMediaTime()
        isPlaying = true
        startFrameLink()
    }

    func pause() {
        guard isPlaying else { return }
        let b = timeMap.beat(atSec: currentSec())     // 最後に画面に出した位置で止める (止めた瞬間に飛ばない)
        stopFrameLink()
        if useEngine, let a = engineAudio {
            // 診断: 再生中に「先に作っておいた音」の残りが最小でいくつまで減ったか。0〜2 だと作成が再生に間に合っていない
            let q = a.queueStats()
            if a.rate < 1.0 {
                if q.min >= 0 {
                    playInfo += String(format: " / 先読みの残り最小 %d/%d", q.min, q.target)
                } else {
                    playInfo += String(format: " / 先読みが目標(%d)に届く前に停止", q.target)
                }
            }
            a.halt()
        }
        KeySound.shared.cancelScheduled()
        isPlaying = false
        viewBeat = clampedViewBeat(b)
    }

    /// 再生ラインの位置を、動かせる範囲に収める。
    /// 制限オン (初期値): 0 〜 maxBeat。オフ: 範囲は設けない (マイナスの拍にも、曲の外にも動ける)。
    /// ただし有限でない値は受けつけず (いまの位置のまま)、絶対値は hardBeatLimit までにする
    private func clampedViewBeat(_ b: Double) -> Double {
        if clampToSongLength { return min(max(0, b), maxBeat) }
        guard b.isFinite else { return viewBeat }
        return min(max(-Self.hardBeatLimit, b), Self.hardBeatLimit)
    }

    func setViewBeat(_ b: Double) {
        viewBeat = clampedViewBeat(b)
    }

    /// 上下スクロール / シークバーで現在位置を動かすときに使う。
    /// SETTING の「現在位置を分割(LFB)の線にスナップする」がオンなら、いちばん近い 1/n 拍の線 (n = 分割) にそろえる。
    /// 曲の終わりを越える線は使わず、その手前の線にする (終わりの位置は 1/n 拍の線の上とは限らないため)
    func scrollViewBeat(_ b: Double) {
        guard snapViewToLFB, b.isFinite else {
            setViewBeat(b)
            return
        }
        let den = Double(max(1, snapDen))
        if !clampToSongLength {
            // 制限オフ: 0 より前も、曲の終わりより先も、そのまま 1/n 拍の線にそろえる
            setViewBeat((b * den).rounded() / den)
            return
        }
        var s = (max(0, b) * den).rounded() / den
        let hi = maxBeat
        if s > hi { s = (hi * den).rounded(.down) / den }
        setViewBeat(s)
    }

    /// 曲全体バー: f = 0(曲頭) ... 1(曲末)
    func seekBegin() {
        seekWasPlaying = isPlaying
        if isPlaying { pause() }
    }

    func seek(fraction f: Double) {
        let sec = min(max(0, f), 1) * totalSec
        scrollViewBeat(timeMap.beat(atSec: sec))
    }

    func seekEnd() {
        if seekWasPlaying { play() }
        seekWasPlaying = false
    }

    // MARK: - テストプレイ

    /// 現在の譜面(未保存の編集内容も含む)を、本家の Slide モードの仕様 (SlideCore.swift) でプレイする。
    /// 開始位置はエディタで表示中の位置。最初から遊ぶときは先頭へシークしてから押す。
    func startTestPlay() {
        if isPlaying { pause() }
        popup = .none
        do {
            let played = try MalodyChart.make(from: chart)      // 譜面を JSON にして読み直さず、メモリ上の譜面から直接作る
            if played.isEmpty {
                showToast("ノーツがないのでテストできません")
                return
            }
            // 曲は開くときに展開済みの SongPCM を、そのまま共有する (ファイルを書き直したり、デコードし直したりしない)
            var game: GameAudio? = nil
            if let s = song {
                do {
                    game = try GameAudio(song: s)
                    game?.setVolume(Float(musicVolume))
                } catch {
                    showToast("音源を読めなかったので無音でテストします")
                }
            }
            KeySound.shared.prepare()
            let start = max(0, timeMap.sec(atBeat: viewBeat))
            // 背景画像・暗さ・タッチエフェクトは、エディタの今の設定をそのまま渡す (プレイ中もエディタのチェックと一致させる)
            testLaunch = TestPlayLaunch(chart: played, audio: game, startSec: start,
                                        background: bgImage, bgDim: bgDim, touchEffect: touchEffect)
        } catch {
            showToast("テストプレイを開始できませんでした")
        }
    }

    func zoomIn() { zoomLevel = min(Double(Self.zoomCount - 1), zoomLevel.rounded(.down) + 1) }
    func zoomOut() { zoomLevel = max(0, zoomLevel.rounded(.up) - 1) }

    /// ピンチ操作: 開始時の表示拍数 ÷ 拡大率 にする (再生ラインの位置を基準に拡大縮小)
    func pinchZoom(startVisibleBeats: Double, scale: Double) {
        guard scale.isFinite, scale > 0.01 else { return }
        zoomLevel = Self.level(forVisibleBeats: startVisibleBeats / scale)
    }

    /// 再生速度を変える (一覧の値: 1.0 / 0.75 / 0.5 / 0.25 / 0.1)
    func setSpeed(_ v: Double) {
        let nv = min(max(v, Self.speedRange.lowerBound), Self.speedRange.upperBound)
        let was = isPlaying
        if was { pause() }
        playSpeed = nv
        popup = .none
        if was { play() } else { scheduleWarm() }
    }

    /// 分割 1/n の n を変える (2〜1024)
    func setDivide(_ d: Int) {
        let nd = min(max(d, Self.divideRange.lowerBound), Self.divideRange.upperBound)
        snapDen = nd
        chart.setTest("divide", nd)
        popup = .none
        scheduleSave()
    }

    /// 入力欄の文字から分割を決める ("16" でも "1/16" でもよい)。範囲外は 1/2〜1/1024 に丸める
    func applyDivideInput(_ text: String) {
        var t = text.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("1/") { t.removeFirst(2) }
        guard let v = Int(t) else {
            showToast("分割は 2〜1024 の整数で入力してください")
            return
        }
        setDivide(v)
        if snapDen != v {
            showToast("分割を 1/\(snapDen) にしました (入力できるのは 1/2〜1/1024)")
        }
    }

    // MARK: - Undo / Redo

    private func makeCurrentSnapshot() -> ChartSnapshot {
        ChartSnapshot(notes: chart.notes, times: chart.times, effects: chart.effects)
    }

    func pushUndo() {
        let snap = makeCurrentSnapshot()
        history.push(snap, estimatedBytes: snap.estimatedBytes)
        undoCount = history.undoCount
        redoCount = history.redoCount
    }

    /// 直前の pushUndo を取り消す (結局動かさなかった移動など、何も変わっていないときに使う)
    func dropLastUndo() {
        history.dropLast()
        undoCount = history.undoCount
    }

    func undo() {
        let cur = makeCurrentSnapshot()
        guard let s = history.undo(current: cur, currentBytes: cur.estimatedBytes) else { return }
        modifySegIndex = nil                            // 戻すと seg の並びが変わるので、選んでいた点は外す
        chart.notes = s.notes
        chart.times = s.times
        chart.effects = s.effects
        undoCount = history.undoCount
        redoCount = history.redoCount
        chartChanged()
    }

    func redo() {
        let cur = makeCurrentSnapshot()
        guard let s = history.redo(current: cur, currentBytes: cur.estimatedBytes) else { return }
        modifySegIndex = nil
        chart.notes = s.notes
        chart.times = s.times
        chart.effects = s.effects
        undoCount = history.undoCount
        redoCount = history.redoCount
        chartChanged()
    }

    /// 譜面を変更した後に必ず呼ぶ (時間テーブル再構築 + オートセーブ予約)
    func chartChanged() {
        pruneSelection()
        timeMap = TimeMap(chart.times)
        keyDirty = true
        scheduleWarm()
        recomputeTotal()
        scheduleSave()
    }

    /// 削除・Undo などで消えたノーツを、選択から外す
    func pruneSelection() {
        if let id = modifySlideID, indexOfNote(id: id) == nil { modifySlideID = nil }
        if let j = modifySegIndex {
            if let i = modifySlideIndex, j < chart.notes[i].segs.count {} else { modifySegIndex = nil }
        }
        if selectedIDs.isEmpty && orderIDs.isEmpty { return }
        // 全ノーツの ID から Set を作る (以前のやり方) のではなく、選択中の ID が全部残っているかを 1 回なぞって調べる。
        // 全部残っていれば (ふつうはこちら) 何も作らず、早めに終わる
        if !selectedIDs.isEmpty, let alive = aliveSubset(of: selectedIDs) { selectedIDs = alive }
        if !orderIDs.isEmpty, let alive = aliveSubset(of: Set(orderIDs)) {
            orderIDs = orderIDs.filter { alive.contains($0) }      // 消えたスライドは順番から外す (番号は詰まる)
        }
    }

    /// ids のうち、いま譜面に残っているものだけの集合。全部残っていれば nil
    private func aliveSubset(of ids: Set<NoteID>) -> Set<NoteID>? {
        var found = Set<NoteID>()
        found.reserveCapacity(ids.count)
        for n in chart.notes where ids.contains(n.id) {
            found.insert(n.id)
            if found.count == ids.count { return nil }
        }
        return found
    }

    // MARK: - ノーツの索引 (NoteIndex.swift)
    // chart.notes が書き換わると notesRevision が増える。索引は、その番号が変わったときだけ作り直す (中身は探すときに作る)

    private var noteIndexCache = NoteIndex()
    private var noteIndexRevision = -1
    private var memoID: NoteID = 0          // 最後に調べた ID と、その位置 (同じ ID を何度も調べる操作を O(1) にする)
    private var memoPos = -1

    private var currentNoteIndex: NoteIndex {
        let rev = chart.notesRevision
        if rev != noteIndexRevision {
            noteIndexCache = NoteIndex()
            noteIndexRevision = rev
        }
        return noteIndexCache
    }

    /// ノーツ ID → chart.notes の添字 (無ければ nil)。`firstIndex(where: { $0.id == id })` の代わり
    func indexOfNote(id: NoteID) -> Int? {
        let ns = chart.notes
        if memoPos >= 0, memoPos < ns.count, memoID == id, ns[memoPos].id == id { return memoPos }
        guard let p = currentNoteIndex.position(ofID: id, in: ns) else { return nil }
        memoID = id
        memoPos = p
        return p
    }

    /// 拍の範囲 [lo, hi] に掛かるノーツの添字 (小さい順)。スライドは seg も含めた範囲で判定する
    func notesOverlapping(lo: Double, hi: Double) -> [Int] {
        currentNoteIndex.indices(lo: lo, hi: hi, in: chart.notes)
    }

    /// いま画面に見えているノーツ (の添字)。ノーツの描画・順番の表示が使う。
    /// 描く側が「はみ出し 24pt まで描く」ので、範囲は少し広めに取る (広い分は描く側が画面外として省く)
    func visibleNoteIndices(_ g: LaneGeo) -> [Int] {
        let ppb = g.ppb
        guard ppb.isFinite, ppb > 0 else { return Array(chart.notes.indices) }
        let margin = 0.05 + 40.0 / ppb
        return notesOverlapping(lo: g.beatOf(g.H) - margin, hi: g.beatOf(0) + margin)
    }

    func metaChanged() {
        scheduleWarm()
        recomputeTotal()
        scheduleSave()
    }

    // MARK: - 保存 / エクスポート

    func scheduleSave() {
        saveStatus = "未保存…"
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.saveInBackground() }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: w)
    }

    // 保存は、譜面のコピー (ChartData は値なのでコピーは一瞬) を、別のスレッドで JSON にしてファイルへ書く。
    // 以前はメインスレッドでやっていたので、大きな譜面では、保存の瞬間に画面が止まっていた。
    private static let saveQueue = DispatchQueue(label: "malody.save", qos: .utility)
    private var saveGeneration = 0      // 保存を始めるたびに増やす。古い保存の結果で、新しい表示を上書きしないための目印

    /// 譜面を別のスレッドで保存する (自動保存が使う)。画面は止まらない
    func saveInBackground() {
        saveWork?.cancel()
        saveGeneration += 1
        let gen = saveGeneration
        let snapshot = chart
        let name = mcName
        let url = mcURL
        let base = baseline
        EditorState.saveQueue.async { [weak self] in
            let r = EditorState.writeChart(snapshot, name: name, url: url, baseline: base)
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard self.saveGeneration == gen else { return }
                if r.conflict { self.noteDiskConflict() }
                self.saveStatus = r.status
            }
        }
    }

    /// 譜面を保存して、書き終わるまで待つ (Quit・書き出し・アプリが裏へ回るとき用。途中の自動保存があれば、その後ろに並ぶ)
    func saveNow() {
        saveWork?.cancel()
        saveGeneration += 1
        let snapshot = chart
        let name = mcName
        let url = mcURL
        let base = baseline
        let r = EditorState.saveQueue.sync { EditorState.writeChart(snapshot, name: name, url: url, baseline: base) }
        saveStatus = r.status
        if r.conflict { noteDiskConflict() }
    }

    /// 実際の書き込み。どのスレッドからでも呼べる。戻り値は、画面に出す保存の状態と、「外で書き換えられていたので上書きしなかった」か。
    /// 書く前に、ファイルの今の中身の SHA-256 が「最後に読んだ / 書いたハッシュ (baseline)」と同じか確かめる。
    /// 違うとき (Malody などが書き換えた) は、元ファイルには書かない (Malody 側の編集を消さない)。
    /// このエディタの内容は、アプリ内の別ファイル (<mc名>_editor_copy.mc) に残す
    private static func writeChart(_ chart: ChartData, name: String, url: URL, baseline: DiskBaseline) -> (status: String, conflict: Bool) {
        do {
            let data = try chart.serialized()
            return writeSerializedChart(data, name: name, url: url, baseline: baseline)
        } catch {
            return ("保存失敗", false)
        }
    }

    private static func writeSerializedChart(_ data: Data, name: String, url: URL, baseline: DiskBaseline) -> (status: String, conflict: Bool) {
        let dir = appFolder()
        try? data.write(to: dir.appendingPathComponent(name), options: .atomic)
        if let now = try? Data(contentsOf: url), baseline.hasConflict(with: now) {
            try? data.write(to: dir.appendingPathComponent(copyName(name, "editor")), options: .atomic)
            return ("外部で変更あり(上書きせず)", true)
        }
        do {
            try data.write(to: url, options: .atomic)
            baseline.set(data: data)
            return ("保存済み", false)
        } catch {
            return ("元ファイルに書込不可(アプリ内に保存)", false)
        }
    }

    /// Documents/MalodySlideEditor/ (無ければ作る)
    private static func appFolder() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("MalodySlideEditor", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 控えのファイル名。例: "03.mc" + "editor" → "03_editor_copy.mc"
    private static func copyName(_ name: String, _ tag: String) -> String {
        let base = (name as NSString).deletingPathExtension
        return "\(base.isEmpty ? "chart" : base)_\(tag)_copy.mc"
    }

    // MARK: - 外部 (Malody など) がファイルを書き換えたときの処理

    /// 保存したくても保存できていない変更があるか (保存の待ち / 失敗 / 外部変更で止めている)
    private var hasUnsavedChanges: Bool { saveStatus != "保存済み" }

    /// 保存を止めたことを、画面に知らせる (確認ダイアログを開く)
    private func noteDiskConflict() {
        if !diskConflict {
            diskConflict = true
            showToast("Malody側でファイルが変わっていたので、上書きしませんでした", seconds: 4)
        }
    }

    /// アプリに戻ってきたときに呼ぶ。ファイルの中身が、最後に読んだ / 書いたハッシュと違っていたら:
    ///  ・このエディタに未保存の変更が無い → Malody 側の内容を自動で読み込み直す (これで古い譜面のまま編集して上書きすることが無くなる)
    ///  ・未保存の変更がある → どちらを使うか、確認ダイアログを出す
    private func checkExternalChange() {
        let url = mcURL
        let base = baseline
        EditorState.saveQueue.async { [weak self] in        // 保存と同じキュー: 書き込みの最中に比べない
            guard let now = try? Data(contentsOf: url), base.hasConflict(with: now) else { return }
            DispatchQueue.main.async { self?.handleExternalChange(diskData: now) }
        }
    }

    private func handleExternalChange(diskData: Data) {
        if hasUnsavedChanges {
            noteDiskConflict()
        } else if reloadFromDisk(data: diskData) {
            showToast("Malody側の変更を読み込み直しました", seconds: 3)
        }
    }

    /// ファイルの内容で、譜面を丸ごと読み込み直す (Undo の履歴・選択はリセット)。読めなかったら false で、何も変えない
    @discardableResult
    private func reloadFromDisk(data: Data) -> Bool {
        guard var c = try? ChartData.parse(data) else {
            showToast("ファイルを読み込み直せませんでした")
            return false
        }
        if isPlaying { pause() }
        saveWork?.cancel()                                // 予約済みの自動保存は取り消す (読み込んだ内容を、また書き直す必要は無い)
        saveGeneration += 1
        c.times.sort { $0.beat < $1.beat }
        c.notesRevision = chart.notesRevision &+ 1        // ノーツの索引 (NoteIndex) を必ず作り直させる
        memoPos = -1
        chart = c
        timeMap = TimeMap(c.times)
        if let d = c.testInt("divide"), Self.divideRange.contains(d) { snapDen = d }
        history.removeAll()
        undoCount = 0
        redoCount = 0
        selectedIDs = []
        orderIDs = []
        modifySlideID = nil
        modifySegIndex = nil
        slideDraft = nil
        rangeStart = nil
        rangeEnd = nil
        lassoPoints = []
        keyDirty = true
        baseline.set(data: data)
        saveStatus = "保存済み"
        diskConflict = false
        scheduleWarm()
        recomputeTotal()
        return true
    }

    /// ダイアログ「Malody側の内容を読み込む」: このエディタの内容は <mc名>_editor_copy.mc に残してから、ファイルの内容を読み込む
    func resolveConflictLoadDisk() {
        if let mine = try? chart.serialized() {
            try? mine.write(to: Self.appFolder().appendingPathComponent(Self.copyName(mcName, "editor")), options: .atomic)
        }
        guard let d = try? Data(contentsOf: mcURL) else {
            showToast("ファイルを読み込めませんでした")
            return
        }
        if reloadFromDisk(data: d) {
            showToast("読み込みました。エディタ側の内容は \(Self.copyName(mcName, "editor")) に残してあります", seconds: 4)
        }
    }

    /// ダイアログ「このエディタの内容で上書き」: ファイルの今の内容を <mc名>_malody_copy.mc に残してから、このエディタの内容で上書きする
    func resolveConflictOverwrite() {
        diskConflict = false
        let url = mcURL
        let name = mcName
        let base = baseline
        EditorState.saveQueue.sync {
            if let d = try? Data(contentsOf: url) {
                try? d.write(to: Self.appFolder().appendingPathComponent(Self.copyName(name, "malody")), options: .atomic)
                base.set(data: d)                 // 「今のファイルの内容を承知で上書きする」
            }
        }
        saveNow()
        if saveStatus == "保存済み" {
            showToast("上書きしました。上書き前の内容は \(Self.copyName(mcName, "malody")) に残してあります", seconds: 4)
        }
    }

    // MARK: - 背景画像を写真から入れ替える (Information → 背景ファイル → 写真から読み込む)

    /// 写真アプリから選んだ画像を、背景に使える形 (JPEG) にする。重いので、呼ぶ側は別スレッドで呼んでよい。
    /// - すでに JPEG で、向きも正しいものは、元のデータをそのまま使う (再圧縮で画質を落とさない)
    /// - HEIC / PNG などは JPEG (画質 0.9) に変換する。向き (EXIF) は、画像そのものに反映して正しい向きにする
    static func backgroundJPEG(fromPhoto data: Data) -> Data? {
        guard let img = UIImage(data: data) else { return nil }
        let isJPEG = data.count > 3 && data[data.startIndex] == 0xFF
            && data[data.startIndex + 1] == 0xD8 && data[data.startIndex + 2] == 0xFF
        if isJPEG && img.imageOrientation == .up { return data }
        let upright: UIImage
        if img.imageOrientation == .up {
            upright = img
        } else {
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = img.scale
            format.opaque = true
            upright = UIGraphicsImageRenderer(size: img.size, format: format).image { _ in
                img.draw(in: CGRect(origin: .zero, size: img.size))
            }
        }
        return upright.jpegData(compressionQuality: 0.9)
    }

    /// 背景画像を、JPEG のデータに入れ替える。すでに読み込んでいる背景は置き換える。
    /// - 背景ファイル名 (mc の meta.background) は、いま書いてある名前を引き継ぐ。拡張子が jpg / jpeg でなければ .jpg に直す (中身が JPEG なので)。名前が空なら bg.jpg
    /// - Quit しても消えないように、画像ファイルとしても残す (`persistBackground`)。RAM に生 JPEG を常駐させず URL のみ保持する
    /// - 戻り値: 新しい背景ファイル名 (入れ替えられなければ nil)
    @discardableResult
    func applyBackground(jpeg: Data) -> String? {
        guard let img = Self.makeBackground(data: jpeg) else {
            showToast("画像を読み込めませんでした")
            return nil
        }
        var name = chart.metaString(["background"]).trimmingCharacters(in: .whitespaces)
        if name.isEmpty { name = bgFileName.trimmingCharacters(in: .whitespaces) }
        let ext = (name as NSString).pathExtension.lowercased()
        if name.isEmpty {
            name = "bg.jpg"
        } else if ext != "jpg" && ext != "jpeg" {
            name = (name as NSString).deletingPathExtension + ".jpg"
        }
        let persistedURL = persistBackground(jpeg, name: name)
        let nextURL = persistedURL ?? (try? MediaStaging.writeStaged(jpeg, fileName: name))
        if bgURL != nextURL {
            MediaStaging.removeIfStaged(bgURL)
        }
        bgURL = nextURL
        bgImage = img
        bgFileName = name
        chart.setMetaString(["background"], name)
        metaChanged()
        showToast(persistedURL != nil ? "背景を写真に入れ替えました (\(name))" : "背景を入れ替えました (\(name))。画像ファイルは保存できませんでした")
        return name
    }

    /// 入れ替えた背景を、画像ファイルとしても書き出す。成功時は保存先の URL を返す。
    ///  ・mc がアプリ内のフォルダにある (mcz を展開したときなど) → mc と同じフォルダへ (次に開くとき、名前が合えば自動で読み込まれる)
    ///  ・それ以外 (Files アプリの mc など) → Documents/MalodySlideEditor/<mc名>/ へ (他の譜面の画像と名前がぶつからないように、フォルダを分ける)
    private func persistBackground(_ data: Data, name: String) -> URL? {
        let leaf = (name as NSString).lastPathComponent
        guard !leaf.isEmpty, leaf != ".", leaf != ".." else { return nil }
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let appRoot = docs.appendingPathComponent("MalodySlideEditor", isDirectory: true)
        let mcDir = mcURL.deletingLastPathComponent()
        let dir: URL
        if mcDir.resolvingSymlinksInPath().path.hasPrefix(appRoot.resolvingSymlinksInPath().path + "/") {
            dir = mcDir
        } else {
            let base = (mcName as NSString).deletingPathExtension
            dir = appRoot.appendingPathComponent(base.isEmpty ? "chart" : base, isDirectory: true)
        }
        let dst = dir.appendingPathComponent(leaf)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: dst, options: .atomic)
            return dst
        } catch {
            return nil
        }
    }

    /// 譜面を保存し、mcz パッケージをバックグラウンドで作成する。
    /// `chart.serialized()` は 1 回だけ実行して .mc 保存と ZIP 封入の両方で共用し、
    /// 音源・背景画像はエクスポート時のみディスク URL からストリーミング読み込みする。
    @MainActor
    func exportPackageAsync() async throws -> URL {
        saveWork?.cancel()
        saveGeneration += 1
        let gen = saveGeneration
        let snapshot = chart
        let name = mcName
        let url = mcURL
        let base = baseline
        let audioURL = oggURL
        let audioName = snapshot.soundFile.isEmpty ? oggFileName : snapshot.soundFile
        let imageURL = bgURL
        let bgMeta = snapshot.metaString(["background"])
        let imageName = bgMeta.isEmpty ? bgFileName : bgMeta
        let title = snapshot.metaString(["song", "title"])

        let result = try await Task.detached(priority: .userInitiated) {
            () throws -> (url: URL, status: String, conflict: Bool) in
            let mcData = try snapshot.serialized()
            let saveResult = EditorState.saveQueue.sync {
                EditorState.writeSerializedChart(mcData, name: name, url: url, baseline: base)
            }
            let mczURL = try EditorState.buildPackage(
                mcData: mcData,
                mcName: name,
                oggURL: audioURL,
                oggFileName: audioName,
                bgURL: imageURL,
                bgFileName: imageName,
                chartTitle: title
            )
            return (mczURL, saveResult.status, saveResult.conflict)
        }.value

        if saveGeneration == gen {
            saveStatus = result.status
            if result.conflict { noteDiskConflict() }
        }
        return result.url
    }

    /// シリアライズ済みの .mc データとディスク上の音源・背景 URL から .mcz ファイルを構築する (どのスレッドからも呼び出し可能)
    static func buildPackage(
        mcData: Data,
        mcName: String,
        oggURL: URL?,
        oggFileName: String,
        bgURL: URL?,
        bgFileName: String,
        chartTitle: String,
        outputDirectory: URL = FileManager.default.temporaryDirectory
    ) throws -> URL {
        var zip = ZipWriter()
        let base = (mcName as NSString).deletingPathExtension
        let folder = base.isEmpty ? "chart" : base
        zip.add(name: "\(folder)/\(mcName)", data: mcData)
        if let ou = oggURL, !oggFileName.isEmpty,
           let od = try? Data(contentsOf: ou, options: .mappedIfSafe) {
            zip.add(name: "\(folder)/\(oggFileName)", data: od)
        }
        if let bu = bgURL, !bgFileName.isEmpty,
           let bd = try? Data(contentsOf: bu, options: .mappedIfSafe) {
            zip.add(name: "\(folder)/\(bgFileName)", data: bd)
        }
        let title = chartTitle.isEmpty ? folder : chartTitle
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let safe = title.components(separatedBy: bad).joined(separator: "_")
        let url = outputDirectory.appendingPathComponent("\(safe).mcz")
        try zip.finish().write(to: url, options: .atomic)
        return url
    }

    // MARK: - 小物

    func showToast(_ s: String, seconds: Double = 2.2) {
        toast = s
        toastWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.toast = nil }
        toastWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    /// プラグインからの知らせ用。画面を止めずに出す (文字が長いほど、少し長く出る)
    func showPluginNotice(_ s: String) {
        showToast(s, seconds: min(6.0, 2.2 + Double(s.count) * 0.05))
    }

    func setOffset(_ ms: Int) {
        if isPlaying { pause() }
        chart.offsetMs = ms
        metaChanged()
    }

    // MARK: - 音量 / キー音

    /// 停止中、位置や譜面の変更が少し止まったら、曲の再生位置を先に用意しておく (再生ボタンを押した瞬間の下ごしらえを省くため)。
    /// 曲は展開済みのメモリを読むだけなので、普通の速度ではほとんど要らない。伸ばした音 (0.75倍など) は作るのに時間が掛かるので、これが効く。
    /// 別スレッドで用意するので軽く、0.04秒で動く
    private func scheduleWarm() {
        warmWork?.cancel()
        guard engineAudio != nil else { return }
        let rate = playSpeed
        let w = DispatchWorkItem { [weak self] in
            guard let self = self, !self.isPlaying else { return }
            if self.keyDirty { self.rebuildKeyTimes() }      // 譜面を触った後のキー音の表は、止まっている間に作っておく (再生開始のフレームで作ると引っ掛かる)
            let sec = max(0, self.timeMap.sec(atBeat: self.viewBeat))
            let offSec = Double(self.chart.offsetMs) / 1000.0
            self.engineAudio?.setStretchSize(self.sharpStretch ? 512 : 1024)
            self.engineAudio?.setRate(rate)
            self.engineAudio?.warm(chartTime: sec, offsetTotal: offSec)
        }
        warmWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: w)
    }

    func applyVolumes() {
        engineAudio?.setVolume(Float(musicVolume))
        KeySound.shared.volume = Float(noteVolume)
    }

    private func rebuildKeyTimes() {
        var out: [Double] = []
        out.reserveCapacity(chart.notes.count)
        for n in chart.notes {
            out.append(timeMap.sec(atBeat: n.beat.value))
        }
        out.sort()
        var uniq: [Double] = []
        var counts: [Int] = []
        uniq.reserveCapacity(out.count)
        counts.reserveCapacity(out.count)
        for t in out {
            if let last = uniq.last, t - last < 0.001 {   // 同時押しは1発にまとめる (個数は数えておき、多いほど大きい音で鳴らす)
                counts[counts.count - 1] += 1
                continue
            }
            uniq.append(t)
            counts.append(1)
        }
        keyTimes = uniq
        keyCounts = counts
        keyDirty = false
    }

    /// 再生中、毎フレーム呼ばれる(何度呼ばれても同じ音を二重に予約しない)。
    /// これから keyLookahead 秒以内に来るノーツを、鳴る時刻を指定してオーディオエンジンに渡す。
    /// 時刻の指定なので、フレームの細かさに関係なくサンプル精度で曲と揃う。
    private func scheduleKeySounds(now: Double) {
        guard isPlaying else { return }
        let rate = rateNow
        // どの譜面時刻までを予約するか。エンジン方式は、曲と同じ時計 (サンプル位置) から決める。
        // キー音は出力遅延ぶん早めに鳴らし始める必要があるので、その分だけ先まで見る
        let eng: GameAudio? = useEngine ? engineAudio : nil
        let horizon: Double
        if let a = eng {
            horizon = a.chartTime(atUptime: now + Self.keyLookahead + a.outputLatency)
        } else {
            horizon = startSec + (now + Self.keyLookahead - startWall) * rate
        }
        if horizon <= keyDone { return }
        if noteVolume <= 0.001 {            // 消音中も予約位置だけは進める (戻した時に溜まった分が一気に鳴らないように)
            keyDone = horizon
            return
        }
        if keyDirty { rebuildKeyTimes() }
        if keyTimes.isEmpty { keyDone = horizon; return }

        // keyDone より後ろの最初のノーツを二分探索
        var lo = 0
        var hi = keyTimes.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if keyTimes[mid] <= keyDone { lo = mid + 1 } else { hi = mid }
        }
        var i = lo
        while i < keyTimes.count && keyTimes[i] <= horizon {
            let t = keyTimes[i]
            // 譜面時刻 t が鳴る壁時計の時刻 (レーン上でノーツが再生ラインに触れる瞬間 = 曲のその位置が聞こえる瞬間)。
            // エンジン方式: 画面の時刻は「聞こえる時刻」なので、そこから出力遅延ぶん引いた時刻に鳴らし始める (曲のサンプルと同じ扱い)
            let host: Double
            if let a = eng {
                host = a.uptime(atChartTime: t) - a.outputLatency
            } else {
                host = startWall + (t - startSec) / rate
            }
            if host > now - 0.08 {                  // 大きく遅れてしまった分は捨てる
                KeySound.shared.play(atTime: host, count: keyCounts[i])
            }
            i += 1
        }
        keyDone = horizon
    }
}

/// CADisplayLink を使うための小さな入れ物。EditorState は NSObject ではないので、selector を直接は渡せない。
/// stop() を呼ぶまで CADisplayLink がこのオブジェクトを保持する (EditorState の pause / deinit で止める)
final class FrameLink: NSObject {
    private var link: CADisplayLink?
    private var handler: ((CADisplayLink) -> Void)?

    init(_ handler: @escaping (CADisplayLink) -> Void) {
        self.handler = handler
        super.init()
        let l = CADisplayLink(target: self, selector: #selector(fire(_:)))
        l.add(to: .main, forMode: .common)       // 指でスクロール・ピンチしている間も止まらないように
        link = l
    }

    @objc private func fire(_ l: CADisplayLink) {
        handler?(l)
    }

    func stop() {
        link?.invalidate()
        link = nil
        handler = nil
    }
}
