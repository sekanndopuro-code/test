import SwiftUI
import AVFoundation
import UIKit
import ImageIO
import CryptoKit
import Observation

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
    case note, wipe, slide, remove, lasso, order, plugin, selectRange, slideModify, addSegment

    /// Note / Wipe / Slide (配置 + 既存ノーツの選択・移動ができるツール)
    var isPlacement: Bool { self == .note || self == .wipe || self == .slide }
    /// Slide modify / Add segment (選択中スライドの seg を直接編集するツール)
    var isSlideEditTool: Bool { self == .slideModify || self == .addSegment }
}

/// レーンを触っている間の段階
enum LanePhase {
    case began, changed, ended
}

/// 1回のタッチ (指を置いてから離すまで) が何をしているか
enum LaneDragMode {
    case idle
    case place          // 空きスペースから始めた → 従来どおり配置
    case ignore         // 取り消されたタッチ / 無視するタッチ (何もしない)
    case pendingDeselect // 空きスペースに触れた直後 (動かさず単指で離したときだけ選択解除)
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

/// 右側からスライドして出るウィンドウ (BPM list / Effect list / Information / SETTING)。シートではなくオーバーレイとして表示 (SideWindow.swift)
enum SidePanel {
    case bpm
    case effect
    case information      // META → Information (曲名・作者・オフセットなど)
    case setting          // SETTING (音量・各種チェックボックス)
}

/// 作成中のスライド (Slide ツール)。1回目のタップ = 始点、2回目以降のタップ = seg。
/// 最初の seg を置くまでは、始点は譜面に入れない (画面にはゴーストで出る)。最初の seg を置いた時点で noteID のノーツとして譜面に入る
struct SlideDraft: Equatable {
    var beat: Beat
    var x: Int
    var w: Int
    let noteID: NoteID = NoteIDGen.next()
}

/// FX 表示 (擬似テストプレイ) 用の「拍 → 表示位置」の写像。
struct FXWarp {
    let map: EffectMap
    let time: TimeMap
    let spbRef: Double
    let nowSec: Double
    let pNow: Double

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
    var viewBeat: Double
    var ppb: Double
    var fx: FXWarp? = nil
    var noteScale: CGFloat = 1.0
    var showNegativeBeats = false
    var bpmDetectMode = false

    var trackL: CGFloat { 25.2 }
    var trackW: CGFloat { max(10, W - 35.4) }
    var playY: CGFloat { H * 0.9134 }

    func px(_ x: Double) -> CGFloat { trackL + CGFloat(x / 255.0) * trackW }
    func xOf(_ p: CGFloat) -> Double { Double((p - trackL) / trackW) * 255.0 }
    func py(_ b: Double) -> CGFloat {
        if let f = fx { return playY - CGFloat((f.pSec(ofBeat: b) - f.pNow) * fxPxPerSec(f)) }
        return playY - CGFloat((b - viewBeat) * ppb)
    }
    func beatOf(_ y: CGFloat) -> Double { viewBeat + Double(playY - y) / ppb }
    func fxPxPerSec(_ f: FXWarp) -> Double { ppb / f.spbRef }
}

// MARK: - EditorState (5 つの @Observable ストアを束ねる軽量コーディネータ)
//
// 状態と責務は以下の 5 つの独立した @Observable ストアへ完全分離した:
//   - document : 譜面データ・TimeMap・NoteIndex・Undo/Redo・自動保存 (ChartDocument)
//   - viewport : 再生位置・ズーム・再生速度・分割・FX 表示 (ViewportState)
//   - tools    : 編集ツール・選択・投げ縄・時間範囲・ドラッグ状態 (ToolState)
//   - overlay  : ポップアップ・右サイドパネル・ダイアログ・トースト・プラグイン UI (OverlayState)
//   - settings : 24 項目の設定とデバウンス永続化 (EditorSettings)
//
// Swift 5.9 の @Observable は転送プロパティ経由でも末端のプロパティ単位で自動追跡するため、
// viewBeat の 60〜120Hz 更新が右パネル・背景・サイドウィンドウ等の再評価を起こさない。

@Observable
final class EditorState {
    // 定数 (既存参照との互換のため再公開)
    static let speeds = ViewportState.speeds
    static let divides = ViewportState.divides
    static let speedRange = ViewportState.speedRange
    static let divideRange = ViewportState.divideRange
    static let zoomCount = ViewportState.zoomCount
    static let hardBeatLimit = ViewportState.hardBeatLimit
    static let holdRange = EditorSettings.holdRange
    static let smallTextScaleRange = EditorSettings.smallTextScaleRange
    static let noteHeightScaleRange = EditorSettings.noteHeightScaleRange
    static let menuScaleRange = EditorSettings.menuScaleRange
    static let advPanelWidthRange = EditorSettings.advPanelWidthRange
    static let visualOpacityRange = EditorSettings.visualOpacityRange
    static let visualContrastRange = EditorSettings.visualContrastRange
    static let visualStrengthRange = EditorSettings.visualStrengthRange
    static let visualThresholdRange = EditorSettings.visualThresholdRange

    // MARK: 6 つの責務別ストア
    let document: ChartDocument
    let viewport: ViewportState
    let tools: ToolState
    let overlay: OverlayState
    let settings: EditorSettings
    let bpmDetect: BPMDetectState

    // MARK: 共有リソース・非監視ランタイム状態
    @ObservationIgnored let song: SongPCM?
    @ObservationIgnored let audioVisuals: AudioVisualCache
    @ObservationIgnored var onClose: (() -> Void)?
    /// エディタを閉じた後かどうか (非同期タスクの遅延反映を抑止する)
    @ObservationIgnored var isClosed = false
    @ObservationIgnored var isExporting = false
    @ObservationIgnored var pluginBridge: PluginBridge? = nil
    @ObservationIgnored var pluginSession: PluginSession? = nil
    @ObservationIgnored var pluginDragStarted = false

    @ObservationIgnored private var engineAudio: GameAudio?
    @ObservationIgnored private var frameLink: FrameLink?
    @ObservationIgnored private var frameObservers: [Int: () -> Void] = [:]
    @ObservationIgnored private var nextFrameObserverID = 1
    @ObservationIgnored private var keyTimes: [Double] = []
    @ObservationIgnored private var keyCounts: [Int] = []
    @ObservationIgnored private var keyDirty = true
    @ObservationIgnored private var keyDone = -1.0
    @ObservationIgnored private var warmWork: DispatchWorkItem?
    @ObservationIgnored private var routeResyncWork: DispatchWorkItem?
    @ObservationIgnored private var resumeAfterRouteResync = false
    @ObservationIgnored private var lastAudioClockRevision = 0
    @ObservationIgnored private var lifecycleObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var isApplyingUndoRedo = false

    private static let keyLookahead = 0.25
    private static let playLead = 0.05

    // MARK: - ストア転送プロパティ (末端 @Observable プロパティへ直結)

    // BPMDetectState
    var bpmDetectMode: Bool { bpmDetect.active }

    // ChartDocument
    var chart: ChartData { get { document.chart } set { document.chart = newValue } }
    var timeMap: TimeMap { document.timeMap }
    var totalSec: Double { document.totalSec }
    var minSec: Double { document.minSec }
    var ignoredBeatCount: Int { document.ignoredBeatCount }
    var maxBeat: Double { document.maxBeat }
    var undoCount: Int { bpmDetect.active ? bpmDetect.undoCount : document.undoCount }
    var redoCount: Int { bpmDetect.active ? bpmDetect.redoCount : document.redoCount }
    var saveState: SaveState { get { document.saveState } set { document.saveState = newValue } }
    var saveStatus: String { document.saveStatus }
    var diskConflict: Bool { get { document.diskConflict } set { document.diskConflict = newValue } }
    var mcURL: URL { document.mcURL }
    var mcName: String { document.mcName }
    var oggURL: URL? { document.oggURL }
    var oggFileName: String { document.oggFileName }
    var bgURL: URL? { get { document.bgURL } set { document.bgURL = newValue } }
    var bgFileName: String { get { document.bgFileName } set { document.bgFileName = newValue } }
    var bgImage: UIImage? { get { document.bgImage } set { document.bgImage = newValue } }

    // ViewportState
    var viewBeat: Double { get { viewport.viewBeat } set { viewport.viewBeat = newValue } }
    var isPlaying: Bool { get { viewport.isPlaying } set { viewport.isPlaying = newValue } }
    var zoomLevel: Double { get { viewport.zoomLevel } set { viewport.zoomLevel = newValue } }
    var fxMode: Bool { get { viewport.fxMode } set { viewport.fxMode = newValue } }
    var compactLayout: Bool { get { viewport.compactLayout } set { viewport.compactLayout = newValue } }
    /// タップとドラッグを切り替える移動閾値 (設計 pt)。スマホ縮小時は指ブレ吸収のため広げる
    var tapDragThreshold: CGFloat { compactLayout ? 18 : 10 }
    var snapDen: Int { get { viewport.snapDen } set { viewport.snapDen = newValue } }
    var playSpeed: Double { get { viewport.playSpeed } set { viewport.playSpeed = newValue } }
    var playInfo: String { get { viewport.playInfo } set { viewport.playInfo = newValue } }
    var audioVisualRevision: Int { get { viewport.audioVisualRevision } set { viewport.audioVisualRevision = newValue } }
    var fxCache: EffectMap { get { viewport.fxCache } set { viewport.fxCache = newValue } }
    var fxKey: Int? { get { viewport.fxKey } set { viewport.fxKey = newValue } }
    var seekWasPlaying: Bool { get { viewport.seekWasPlaying } set { viewport.seekWasPlaying = newValue } }
    var zoomIndex: Int { viewport.zoomIndex }
    var visibleBeats: Double { viewport.visibleBeats }
    var stripBeats: Double { viewport.stripBeats }
    var stripScrollBeats: Double { viewport.stripScrollBeats }
    var zoomLabel: String { bpmDetect.active ? bpmDetect.zoomLabel : viewport.zoomLabel }

    // ToolState
    var editing: Bool { get { tools.editing } set { tools.editing = newValue } }
    var traceWipeMode: Bool { get { tools.traceWipeMode } set { tools.traceWipeMode = newValue } }
    var lockedNoteIDs: Set<NoteID> { get { tools.lockedNoteIDs } set { tools.lockedNoteIDs = newValue } }
    var tool: EditTool { get { tools.tool } set { tools.tool = newValue } }
    var slideDraft: SlideDraft? { get { tools.slideDraft } set { tools.slideDraft = newValue } }
    var selectedIDs: Set<NoteID> { get { tools.selectedIDs } set { tools.selectedIDs = newValue } }
    var orderIDs: [NoteID] { get { tools.orderIDs } set { tools.orderIDs = newValue } }
    var modifySlideID: NoteID? { get { tools.modifySlideID } set { tools.modifySlideID = newValue } }
    var modifyPoint: SlideModifyPoint? { get { tools.modifyPoint } set { tools.modifyPoint = newValue } }
    var gridLines: Int { get { tools.gridLines } set { tools.gridLines = newValue } }
    var gridAlign: Bool { get { tools.gridAlign } set { tools.gridAlign = newValue } }
    var widthUnits: Int { get { tools.widthUnits } set { tools.widthUnits = newValue } }
    var lassoPoints: [CGPoint] { get { tools.lassoPoints } set { tools.lassoPoints = newValue } }
    var rangeStart: Beat? { get { tools.rangeStart } set { tools.rangeStart = newValue } }
    var rangeEnd: Beat? { get { tools.rangeEnd } set { tools.rangeEnd = newValue } }
    var clip: [Note] { get { tools.clip } set { tools.clip = newValue } }
    var holdWork: DispatchWorkItem? { get { tools.holdWork } set { tools.holdWork = newValue } }
    var dragMode: LaneDragMode { get { tools.dragMode } set { tools.dragMode = newValue } }
    var dragMoved: Bool { get { tools.dragMoved } set { tools.dragMoved = newValue } }
    var dragTouchedID: NoteID? { get { tools.dragTouchedID } set { tools.dragTouchedID = newValue } }
    var dragToggleOnTap: Bool { get { tools.dragToggleOnTap } set { tools.dragToggleOnTap = newValue } }
    var multiFingerTouchActive: Bool { get { tools.multiFingerTouchActive } set { tools.multiFingerTouchActive = newValue } }
    var multiFingerConsumed: Bool { get { tools.multiFingerConsumed } set { tools.multiFingerConsumed = newValue } }
    var stashedSelectedIDs: Set<NoteID> { get { tools.stashedSelectedIDs } set { tools.stashedSelectedIDs = newValue } }
    var selectionBeforeLaneTouch: Set<NoteID>? { get { tools.selectionBeforeLaneTouch } set { tools.selectionBeforeLaneTouch = newValue } }
    var moveTargets: [(index: Int, orig: Note)] { get { tools.moveTargets } set { tools.moveTargets = newValue } }
    var moveAnchorBeat: Beat { get { tools.moveAnchorBeat } set { tools.moveAnchorBeat = newValue } }
    var moveMinBeat: Beat { get { tools.moveMinBeat } set { tools.moveMinBeat = newValue } }
    var moveLeftEdge: Double { get { tools.moveLeftEdge } set { tools.moveLeftEdge = newValue } }
    var moveRightEdge: Double { get { tools.moveRightEdge } set { tools.moveRightEdge = newValue } }
    var moveLastDelta: Beat { get { tools.moveLastDelta } set { tools.moveLastDelta = newValue } }
    var moveLastDX: Int { get { tools.moveLastDX } set { tools.moveLastDX = newValue } }
    var segDragNoteID: NoteID? { get { tools.segDragNoteID } set { tools.segDragNoteID = newValue } }
    var segDragPoint: SlideModifyPoint { get { tools.segDragPoint } set { tools.segDragPoint = newValue } }
    var segDragOrig: SegDragSnapshot? { get { tools.segDragOrig } set { tools.segDragOrig = newValue } }
    var segDragGrab: CGSize { get { tools.segDragGrab } set { tools.segDragGrab = newValue } }
    var segDragUndoPushed: Bool { get { tools.segDragUndoPushed } set { tools.segDragUndoPushed = newValue } }
    var widthTargets: [(index: Int, orig: Note)] { get { tools.widthTargets } set { tools.widthTargets = newValue } }
    var widthUndoPushed: Bool { get { tools.widthUndoPushed } set { tools.widthUndoPushed = newValue } }

    // OverlayState
    var metaOpen: Bool { get { overlay.metaOpen } set { overlay.metaOpen = newValue } }
    var advOpen: Bool { get { overlay.advOpen } set { overlay.advOpen = newValue } }
    var popup: EditPopup { get { overlay.popup } set { overlay.popup = newValue } }
    var sidePanel: SidePanel? { get { overlay.sidePanel } set { overlay.sidePanel = newValue } }
    var showGridDialog: Bool { get { overlay.showGridDialog } set { overlay.showGridDialog = newValue } }
    var showTestDialog: Bool { get { overlay.showTestDialog } set { overlay.showTestDialog = newValue } }
    var uiAdjustMode: Bool { get { overlay.uiAdjustMode } set { overlay.uiAdjustMode = newValue } }
    var toast: String? { get { overlay.toast } set { overlay.toast = newValue } }
    var reviewNoticeTick: Int { get { overlay.reviewNoticeTick } set { overlay.reviewNoticeTick = newValue } }
    var testLaunch: TestPlayLaunch? { get { overlay.testLaunch } set { overlay.testLaunch = newValue } }
    var pluginRunning: Bool { get { overlay.pluginRunning } set { overlay.pluginRunning = newValue } }
    var pluginLog: String { get { overlay.pluginLog } set { overlay.pluginLog = newValue } }
    var pluginDialog: PluginDialog? { get { overlay.pluginDialog } set { overlay.pluginDialog = newValue } }
    var pluginSettingsItem: PluginItem? { get { overlay.pluginSettingsItem } set { overlay.pluginSettingsItem = newValue } }
    var activePluginID: String? { get { overlay.activePluginID } set { overlay.activePluginID = newValue } }
    var pluginSprites: [PluginSprite] { get { overlay.pluginSprites } set { overlay.pluginSprites = newValue } }

    // EditorSettings
    var musicVolume: Double { get { settings.musicVolume } set { settings.musicVolume = newValue } }
    var noteVolume: Double { get { settings.noteVolume } set { settings.noteVolume = newValue } }
    var noteSound: NoteSoundKind { get { settings.noteSound } set { settings.noteSound = newValue } }
    var bgDim: Double { get { settings.bgDim } set { settings.bgDim = newValue } }
    var holdDeselectSec: Double { get { settings.holdDeselectSec } set { settings.holdDeselectSec = newValue } }
    var touchEffect: Bool { get { settings.touchEffect } set { settings.touchEffect = newValue } }
    var showWaveform: Bool { get { settings.showWaveform } set { settings.showWaveform = newValue } }
    var waveformOpacity: Double { get { settings.waveformOpacity } set { settings.waveformOpacity = newValue } }
    var waveformContrast: Double { get { settings.waveformContrast } set { settings.waveformContrast = newValue } }
    var showSpectrogram: Bool { get { settings.showSpectrogram } set { settings.showSpectrogram = newValue } }
    var spectrogramMode: SpectrogramMode { get { settings.spectrogramMode } set { settings.spectrogramMode = newValue } }
    var spectrogramChannel: SpectrogramChannel { get { settings.spectrogramChannel } set { settings.spectrogramChannel = newValue } }
    var spectrogramSuppressFlutter: Bool { get { settings.spectrogramSuppressFlutter } set { settings.spectrogramSuppressFlutter = newValue } }
    var spectrogramOptions: SpectrogramOptions { settings.spectrogramOptions }
    var spectrogramOpacity: Double { get { settings.spectrogramOpacity } set { settings.spectrogramOpacity = newValue } }
    var spectrogramContrast: Double { get { settings.spectrogramContrast } set { settings.spectrogramContrast = newValue } }
    var melodyStrength: Double { get { settings.melodyStrength } set { settings.melodyStrength = newValue } }
    var melodyThreshold: Double { get { settings.melodyThreshold } set { settings.melodyThreshold = newValue } }
    var edgeStrength: Double { get { settings.edgeStrength } set { settings.edgeStrength = newValue } }
    var edgeThreshold: Double { get { settings.edgeThreshold } set { settings.edgeThreshold = newValue } }
    var smallTextScale: Double { get { settings.smallTextScale } set { settings.smallTextScale = newValue } }
    var smallTextBoost: CGFloat { compactLayout ? CGFloat(settings.smallTextScale) : 1 }
    var noteHeightScale: Double { get { settings.noteHeightScale } set { settings.noteHeightScale = newValue } }
    var menuScale: Double { get { settings.menuScale } set { settings.menuScale = newValue } }
    var stripWidth: CGFloat { get { settings.stripWidth } set { settings.stripWidth = newValue } }
    var rightPanelWidth: CGFloat { get { settings.rightPanelWidth } set { settings.rightPanelWidth = newValue } }
    var advPanelWidth: Double { get { settings.advPanelWidth } set { settings.advPanelWidth = newValue } }
    var clipNotesToTrack: Bool { get { settings.clipNotesToTrack } set { settings.clipNotesToTrack = newValue } }
    var sharpStretch: Bool { get { settings.sharpStretch } set { settings.sharpStretch = newValue } }
    var allowUnorderedSeg: Bool { get { settings.allowUnorderedSeg } set { settings.allowUnorderedSeg = newValue } }
    var gridCenterAlign: Bool { get { settings.gridCenterAlign } set { settings.gridCenterAlign = newValue } }
    var allowNoteOverflow: Bool { get { settings.allowNoteOverflow } set { settings.allowNoteOverflow = newValue } }
    var allowSegVerticalMove: Bool { get { settings.allowSegVerticalMove } set { settings.allowSegVerticalMove = newValue } }
    var addSegPromoteHead: Bool { get { settings.addSegPromoteHead } set { settings.addSegPromoteHead = newValue } }
    var snapViewToLFB: Bool { get { settings.snapViewToLFB } set { settings.snapViewToLFB = newValue } }
    var clampToSongLength: Bool { get { settings.clampToSongLength } set { settings.clampToSongLength = newValue } }
    var twoFingerUndoRedo: Bool { get { settings.twoFingerUndoRedo } set { settings.twoFingerUndoRedo = newValue } }
    var resnapExistingNotes: Bool { get { settings.resnapExistingNotes } set { settings.resnapExistingNotes = newValue } }
    var copyKeepsRangeOffset: Bool { get { settings.copyKeepsRangeOffset } set { settings.copyKeepsRangeOffset = newValue } }
    var showSettingNotes: Bool { get { settings.showSettingNotes } set { settings.showSettingNotes = newValue } }
    var pinnedSettingIDs: [String] { get { settings.pinnedSettingIDs } set { settings.pinnedSettingIDs = newValue } }
    func isSettingPinned(_ id: String) -> Bool { settings.isSettingPinned(id) }
    func toggleSettingPin(_ id: String) { settings.toggleSettingPin(id) }

    // MARK: - 初期化・終了処理

    init(
        chart: ChartData,
        mcURL: URL,
        mcName: String,
        song: SongPCM?,
        oggURL: URL?,
        oggFileName: String,
        bgURL: URL?,
        bgFileName: String,
        bgImage: UIImage? = nil,
        baselineDigest: SHA256Digest? = nil,
        defaults: UserDefaults = .standard
    ) {
        self.song = song
        self.audioVisuals = AudioVisualCache(song: song)
        let decodedBG = bgImage ?? Self.makeBackground(url: bgURL)
        self.document = ChartDocument(
            chart: chart,
            mcURL: mcURL,
            mcName: mcName,
            songDuration: song?.duration ?? 0,
            oggURL: oggURL,
            oggFileName: oggFileName,
            bgURL: bgURL,
            bgFileName: bgFileName,
            bgImage: decodedBG,
            baselineDigest: baselineDigest
        )
        self.viewport = ViewportState()
        self.tools = ToolState()
        self.overlay = OverlayState()
        self.settings = EditorSettings(defaults: defaults)
        self.bpmDetect = BPMDetectState()

        if let d = self.document.chart.testInt("divide"), Self.divideRange.contains(d) {
            self.viewport.snapDen = d
        }

        wireStores()
        let initialDigestHex = baselineDigest.map { LayerPersistence.digestHex(of: $0) }
        self.restorePersistedLayers(rawMCDigestHex: initialDigestHex)
        self.restorePersistedTraceLayer(rawMCDigestHex: initialDigestHex)
        self.document.recomputeTotal()

        audioVisuals.onReady = { [weak self] in self?.viewport.audioVisualRevision += 1 }
        audioVisuals.onStatus = { [weak self] s in self?.showToast(s) }
        audioVisuals.ensureWaveform(settings.showWaveform)
        audioVisuals.ensureSpectrogram(settings.showSpectrogram, options: settings.spectrogramOptions)

        prepareEngineAudio()
        applyVolumes()
        KeySound.shared.select(settings.noteSound)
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
                guard let self = self else { return }
                if self.isPlaying { self.pause() }
                self.settings.flushPendingSaves()
                if !self.tools.traceWipeMode {
                    if self.tools.traceLayerActive && self.document.undoCount > 0 {
                        self.leaveTraceLayerTab()
                    }
                    if self.document.saveState == .pending {
                        self.document.flushForBackground()
                    } else if self.document.saveState == .saved && !self.document.diskConflict && !self.tools.traceLayerActive {
                        self.persistLayers(sync: true)
                    }
                }
            },
            NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.checkExternalChange()
            }
        ]
    }

    private func wireStores() {
        document.clampToSongLengthProvider = { [weak self] in
            self?.settings.clampToSongLength ?? true
        }
        document.selectedIDsProvider = { [weak self] in
            self?.tools.selectedIDs ?? []
        }
        document.orderIDsProvider = { [weak self] in
            self?.tools.orderIDs ?? []
        }
        document.layerStateProvider = { [weak self] in
            guard let self = self else { return (false, 1) }
            return (self.tools.hasLayer2, self.tools.activeLayer)
        }
        document.traceLayerStateProvider = { [weak self] in
            guard let self = self else { return ([], []) }
            return (self.tools.traceHosts, self.tools.traceSlides)
        }
        document.traceLayerCompileProvider = { [weak self] in
            self?.makeTraceCompileSnapshot()
        }
        document.onChartDidChange = { [weak self] in
            guard let self = self else { return }
            if self.isApplyingUndoRedo, !self.tools.traceWipeMode, !self.tools.traceLayerActive {
                if let ls = self.document.lastRestoredLayerState {
                    self.tools.hasLayer2 = ls.hasLayer2
                    self.tools.activeLayer = ls.hasLayer2 ? ls.activeLayer : 1
                }
                if let tl = self.document.lastRestoredTraceLayerState {
                    self.tools.traceHosts = tl.hosts
                    self.tools.traceSlides = tl.traceSlides
                }
            }
            let snapSel = self.isApplyingUndoRedo ? self.document.lastRestoredSelectedIDs : []
            let snapOrder = self.isApplyingUndoRedo ? self.document.lastRestoredOrderIDs : []
            let beforeIDs = self.isApplyingUndoRedo ? self.document.lastBeforeUndoRedoNoteIDs : []
            self.pruneSelection(
                preserveInStash: self.isApplyingUndoRedo,
                snapshotSelectedIDs: snapSel,
                snapshotOrderIDs: snapOrder,
                beforeNoteIDs: beforeIDs
            )
            self.keyDirty = true
            self.scheduleWarm()
        }
        document.onConflictDetected = { [weak self] in
            self?.noteDiskConflict()
        }
        viewport.onViewBeatChanged = { [weak self] in
            self?.scheduleWarm()
        }
        tools.onLeaveInteractivePlugin = { [weak self] in
            self?.stopInteractivePlugin()
        }
        tools.isSlideNote = { [weak self] id in
            guard let self = self, let idx = self.indexOfNote(id: id) else { return false }
            guard !self.isNoteEditProtected(id) else { return false }
            return self.document.chart.notes[idx].isSlide
        }
        settings.onVolumesChanged = { [weak self] in
            self?.applyVolumes()
        }
        settings.onNoteSoundChanged = { kind in
            KeySound.shared.select(kind)
        }
        settings.onShowWaveformChanged = { [weak self] on in
            self?.audioVisuals.ensureWaveform(on)
        }
        settings.onShowSpectrogramChanged = { [weak self] on in
            guard let self = self else { return }
            self.audioVisuals.ensureSpectrogram(on, options: self.settings.spectrogramOptions)
        }
        settings.onSpectrogramOptionsChanged = { [weak self] options in
            guard let self = self else { return }
            self.audioVisuals.ensureSpectrogram(self.settings.showSpectrogram, options: options)
        }
        settings.onSharpStretchChanged = { [weak self] in
            guard let self = self, self.engineAudio != nil else { return }
            self.scheduleWarm()
        }
        settings.onClampToSongLengthChanged = { [weak self] clamped in
            guard let self = self else { return }
            self.recomputeTotal()
            if clamped {
                self.viewport.viewBeat = min(max(0, self.viewport.viewBeat), self.maxBeat)
                if self.ignoredBeatCount > 0 {
                    self.showToast("異常に遠い位置の点が\(self.ignoredBeatCount)個あります(曲の長さの計算から除外)")
                }
            }
        }
    }

    deinit {
        for o in lifecycleObservers { NotificationCenter.default.removeObserver(o) }
        lifecycleObservers.removeAll()
        shutdownAudio()
        pluginBridge?.cancel.cancel()
        DispatchQueue.main.async {
            PluginFilePicker.cancelActive()
            PluginPhotoPicker.cancelActive()
        }
        settings.flushPendingSaves()
    }

    /// エディタを閉じるとき (META → Quit) および deinit 時に呼ぶ。
    /// 共有 AudioEngineHost の音楽スロット所有権と予約済みタイマーを即座に手放す。
    func shutdownAudio() {
        routeResyncWork?.cancel()
        routeResyncWork = nil
        resumeAfterRouteResync = false
        warmWork?.cancel()
        warmWork = nil
        frameLink?.stop()
        frameLink = nil
        engineAudio?.shutdown()
    }

    // MARK: - 背景デコード (CGImageSource 先行確認)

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

    // MARK: - 時間・座標

    static func visibleBeats(forLevel z: Double) -> Double { ViewportState.visibleBeats(forLevel: z) }
    static func level(forVisibleBeats v: Double) -> Double { ViewportState.level(forVisibleBeats: v) }

    func recomputeTotal() { document.recomputeTotal() }
    func seekDensityRatios() -> [Double] { document.seekDensityRatios() }

    func currentSec() -> Double {
        if bpmDetect.active {
            return viewport.isPlaying ? playSec(atHost: viewport.frameHost) : bpmDetect.viewSec
        }
        guard viewport.isPlaying else { return timeMap.sec(atBeat: viewport.viewBeat) }
        return playSec(atHost: viewport.frameHost)
    }

    private func playSec(atHost h: Double) -> Double {
        if viewport.useEngine, let a = engineAudio {
            return max(viewport.startSec, a.chartTime(atUptime: h))
        }
        return viewport.startSec + max(0, h - viewport.startWall) * viewport.rateNow
    }

    func currentBeat() -> Double {
        if bpmDetect.active { return timeMap.beat(atSec: currentSec()) }
        return viewport.isPlaying ? timeMap.beat(atSec: currentSec()) : viewport.viewBeat
    }

    func geo(_ size: CGSize) -> LaneGeo {
        if bpmDetect.active {
            let pps = Double(size.height) / max(0.05, bpmDetect.visibleSec)
            var g = LaneGeo(W: size.width, H: size.height, viewBeat: currentSec(), ppb: pps)
            g.noteScale = CGFloat(settings.noteHeightScale)
            g.showNegativeBeats = false
            g.bpmDetectMode = true
            return g
        }
        var g = LaneGeo(W: size.width, H: size.height, viewBeat: currentBeat(), ppb: Double(size.height) / visibleBeats)
        g.noteScale = CGFloat(settings.noteHeightScale)
        g.showNegativeBeats = !settings.clampToSongLength
        if viewport.fxMode { g.fx = FXWarp(map: fxEffectMap, time: timeMap, nowSec: currentSec()) }
        return g
    }

    func timeString(_ sec: Double) -> String {
        let negative = !settings.clampToSongLength && sec < 0
        let s = negative ? -sec : max(0, sec)
        let ms = Int((s * 1000).rounded())
        return (negative ? "-" : "") + String(format: "%02d:%02d.%03d", ms / 60000, (ms / 1000) % 60, ms % 1000)
    }

    // MARK: - 再生制御

    private func prepareEngineAudio() {
        AudioEngineHost.shared.onInterruptionBegan = { [weak self] in
            guard let self = self, self.viewport.isPlaying else { return }
            self.pause()
        }
        AudioEngineHost.shared.onRouteOrConfigChanged = { [weak self] in
            self?.handleAudioRouteOrConfigChange()
        }
        guard engineAudio == nil, let s = song else { return }
        do {
            let g = try GameAudio(song: s)
            g.setVolume(Float(settings.musicVolume))
            g.onBeginMetrics = { [weak self] ms, warmed, engineLabel in
                guard let self = self else { return }
                if ms < 0 {
                    self.viewport.playInfo = "オーディオエンジンを起動できません: \(engineLabel)"
                    return
                }
                let rate = self.viewport.rateNow
                let stretchTag = rate < 1.0 && !engineLabel.isEmpty ? "・伸ばした音(\(engineLabel))" : ""
                self.viewport.playInfo = String(format: "再生開始の下ごしらえ %.0f ms (%@%@)", ms, warmed ? "先読み済み" : "先読みなし", stretchTag)
            }
            engineAudio = g
        } catch {
            engineAudio = nil
            showToast("オーディオエンジンを起動できなかったので、音なしで動かします")
        }
    }

    /// イヤホン抜き差しやオーディオ設定変更時に、古い出力遅延の予約キー音を破棄して
    /// 新しいデバイスの出力遅延・グラフ構成で曲とキー音を再同期する。
    private func handleAudioRouteOrConfigChange() {
        guard overlay.testLaunch == nil else { return }
        routeResyncWork?.cancel()
        routeResyncWork = nil
        warmWork?.cancel()
        warmWork = nil

        // 通知が連続して届いても「元々再生中だった」意図を失わないようフラグを保持する
        if viewport.isPlaying {
            resumeAfterRouteResync = true
            pause(cancelRouteResync: false)
        }

        // イヤホン抜き差し (特に Bluetooth) では複数の通知が連続して届き、
        // 出力遅延とサンプルレートが落ち着くまで 0.3〜0.4 秒かかる。
        // 0.15 秒後にエンジン再構築を先行開始し、0.35 秒後に安定した遅延値で再生再開／先読みを取り直す。
        let shouldResume = resumeAfterRouteResync
        let scheduledWork = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.routeResyncWork = nil
            guard self.overlay.testLaunch == nil else { return }
            if shouldResume && self.resumeAfterRouteResync {
                self.resumeAfterRouteResync = false
                if !self.viewport.isPlaying {
                    self.play()
                }
            } else if !self.viewport.isPlaying {
                self.scheduleWarm()
            }
        }
        routeResyncWork = scheduledWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self, weak scheduledWork] in
            guard let self = self, let work = scheduledWork, self.routeResyncWork === work else { return }
            AudioEngineHost.shared.prepareAsync()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: scheduledWork)
    }

    func addFrameObserver(_ block: @escaping () -> Void) -> Int {
        let id = nextFrameObserverID
        nextFrameObserverID += 1
        frameObservers[id] = block
        return id
    }

    func removeFrameObserver(_ id: Int) {
        frameObservers.removeValue(forKey: id)
    }

    private func onFrame(_ link: CADisplayLink) {
        guard viewport.isPlaying else { return }
        let now = MonotonicClock.now()
        viewport.frameHost = link.targetTimestamp
        if viewport.useEngine, let a = engineAudio {
            a.refreshAnchor()
            // ハードウェア実開始時刻へ時計が再基準化されたら、未発音の先行予約キー音だけを即破棄して取り直す
            let rev = a.clockRevision
            if rev != lastAudioClockRevision {
                lastAudioClockRevision = rev
                KeySound.shared.cancelScheduled(futureOnly: true)
                keyDone = a.renderChartTime(atRenderHost: now)
            }
        }
        scheduleKeySounds(now: now)
        for observer in frameObservers.values {
            observer()
        }
        viewport.displayTick &+= 1
        if currentSec() > totalSec + 0.5 {
            DispatchQueue.main.async { [weak self] in self?.pause() }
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
        if viewport.isPlaying { pause() } else { play() }
    }

    func play() {
        guard !viewport.isPlaying else { return }
        flushActiveDragAndWidth()
        routeResyncWork?.cancel()
        routeResyncWork = nil
        resumeAfterRouteResync = false
        overlay.popup = .none
        let rawSec = timeMap.sec(atBeat: viewport.viewBeat)
        let sec = bpmDetect.active
            ? max(0, bpmDetect.viewSec)
            : (settings.clampToSongLength ? max(0, rawSec) : rawSec)
        let rate = viewport.playSpeed
        let lead = Self.playLead
        let offSec = Double(document.chart.offsetMs) / 1000.0
        warmWork?.cancel()
        KeySound.shared.prepare()
        if let a = engineAudio {
            viewport.useEngine = true
            lastAudioClockRevision = a.clockRevision
            a.setStretchSize(settings.sharpStretch ? 512 : 1024)
            a.setRate(rate)
            a.begin(chartTime: sec, offsetTotal: offSec)
        } else {
            viewport.useEngine = false
            viewport.playInfo = ""
        }
        viewport.startSec = sec
        viewport.startWall = MonotonicClock.now() + lead
        viewport.rateNow = rate
        keyDone = sec - 0.000001
        viewport.frameHost = MonotonicClock.now()
        viewport.isPlaying = true
        startFrameLink()
    }

    func pause() {
        pause(cancelRouteResync: true)
    }

    private func pause(cancelRouteResync: Bool) {
        if cancelRouteResync {
            routeResyncWork?.cancel()
            routeResyncWork = nil
            resumeAfterRouteResync = false
        }
        guard viewport.isPlaying else { return }
        let stoppedSec = currentSec()
        // 音声と予約済み SE を最優先で停止してから拍計算・UI 更新を行う
        if viewport.useEngine, let a = engineAudio {
            let q = a.queueStats()
            let wasStretched = a.rate < 1.0
            a.halt()
            if wasStretched {
                if q.min >= 0 {
                    viewport.playInfo += String(format: " / 先読みの残り最小 %d/%d", q.min, q.target)
                } else {
                    viewport.playInfo += String(format: " / 先読みが目標(%d)に届く前に停止", q.target)
                }
            }
        }
        KeySound.shared.cancelScheduled()
        stopFrameLink()
        let b = timeMap.beat(atSec: stoppedSec)
        viewport.isPlaying = false
        if bpmDetect.active {
            bpmDetect.viewSec = clampedBPMDetectSec(stoppedSec)
        } else {
            viewport.viewBeat = clampedViewBeat(b)
        }
    }

    private func clampedViewBeat(_ b: Double) -> Double {
        viewport.clampedBeat(b, maxBeat: maxBeat, clampToSongLength: settings.clampToSongLength)
    }

    func setViewBeat(_ b: Double) {
        viewport.viewBeat = clampedViewBeat(b)
    }

    func scrollViewBeat(_ b: Double) {
        guard settings.snapViewToLFB, b.isFinite else {
            setViewBeat(b)
            return
        }
        let den = Double(max(1, viewport.snapDen))
        if !settings.clampToSongLength {
            setViewBeat((b * den).rounded() / den)
            return
        }
        var s = (max(0, b) * den).rounded() / den
        let hi = maxBeat
        if s > hi { s = (hi * den).rounded(.down) / den }
        setViewBeat(s)
    }

    func seekBegin() {
        viewport.seekWasPlaying = viewport.isPlaying
        if viewport.isPlaying { pause() }
    }

    func seek(fraction f: Double) {
        let sec = min(max(0, f), 1) * totalSec
        if bpmDetect.active {
            setBPMDetectViewSec(sec)
        } else {
            scrollViewBeat(timeMap.beat(atSec: sec))
        }
    }

    func seekEnd() {
        if viewport.seekWasPlaying { play() }
        viewport.seekWasPlaying = false
    }

    // MARK: - テストプレイ

    /// 右パネルのテストボタン押下時: 選択ダイアログを開く
    func openTestPlayDialog() {
        if viewport.isPlaying { pause() }
        overlay.popup = .none
        let hasPlayable = document.chart.notes.contains { $0.type != 1 }
        guard hasPlayable else {
            showToast("ノーツがないのでテストできません")
            return
        }
        overlay.showTestDialog = true
    }

    /// テストプレイを開始する (`fromBeginning == true`: 曲の最初から / `false`: 現在の再生位置から)
    func startTestPlay(fromBeginning: Bool = false) {
        overlay.showTestDialog = false
        routeResyncWork?.cancel()
        routeResyncWork = nil
        resumeAfterRouteResync = false
        if viewport.isPlaying { pause() }
        // pause() が viewBeat を書き換えると scheduleWarm() が 40ms 後に走り、エディタ側 GameAudio が
        // 共有 musicPlayer の所有権をテストプレイから奪って曲を止めてしまう。先読みを確実に破棄し、
        // エディタ側セッションの世代も進めて、先読み済みバッファの完了コールバックを無効化しておく。
        warmWork?.cancel()
        warmWork = nil
        engineAudio?.halt()
        overlay.popup = .none
        do {
            let compiled = compiledChartForPlayback(notifyWarnings: true)
            let played = try MalodyChart.make(from: compiled)
            if played.isEmpty {
                showToast("ノーツがないのでテストできません")
                return
            }
            var game: GameAudio? = nil
            if let s = song {
                do {
                    game = try GameAudio(song: s)
                    game?.setVolume(Float(settings.musicVolume))
                } catch {
                    showToast("音源を読めなかったので無音でテストします")
                }
            }
            KeySound.shared.prepare()

            let startSec: Double
            let skipBeforeMs: Int?
            if fromBeginning {
                // 曲の最初からテストする: 本家 Malody と同じく -2.0 秒から開始（マイナス側の飾りワイプで無音待ちにならないようにする）
                startSec = song != nil ? min(-2.0, played.offset) : -2.0
                skipBeforeMs = nil
            } else {
                // この位置からテストする: エディタの現在位置から開始し、それより前の過去ノーツをスキップ (途中スライドは残す)
                let rawCur = timeMap.sec(atBeat: viewport.viewBeat)
                let cur = settings.clampToSongLength ? max(0.0, rawCur) : rawCur
                startSec = cur
                skipBeforeMs = slideTrunc(cur * 1000.0)
            }

            overlay.testLaunch = TestPlayLaunch(
                chart: played,
                audio: game,
                startSec: startSec,
                skipBeforeMs: skipBeforeMs,
                background: document.bgImage,
                bgDim: settings.bgDim,
                touchEffect: settings.touchEffect
            )
        } catch {
            showToast("テストプレイを開始できませんでした")
        }
    }

    /// テストプレイ画面を閉じた直後に呼ぶ。
    /// テストプレイが共有エンジンの音楽スロットを使うため、エディタ側の先読み (warm) を取り直す。
    func testPlayDidEnd() {
        scheduleWarm()
    }

    func zoomIn() {
        if bpmDetect.active { bpmDetect.zoomIn() } else { viewport.zoomIn() }
    }
    func zoomOut() {
        if bpmDetect.active { bpmDetect.zoomOut() } else { viewport.zoomOut() }
    }
    func pinchZoom(startVisibleBeats: Double, scale: Double) {
        viewport.pinchZoom(startVisibleBeats: startVisibleBeats, scale: scale)
    }

    func setSpeed(_ v: Double) {
        let nv = min(max(v, Self.speedRange.lowerBound), Self.speedRange.upperBound)
        let was = viewport.isPlaying
        if was { pause() }
        viewport.playSpeed = nv
        overlay.popup = .none
        if was { play() } else { scheduleWarm() }
    }

    func setDivide(_ d: Int) {
        let nd = min(max(d, Self.divideRange.lowerBound), Self.divideRange.upperBound)
        viewport.snapDen = nd
        document.chart.setTest("divide", nd)
        overlay.popup = .none
        scheduleSave()
    }

    func applyDivideInput(_ text: String) {
        var t = text.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("1/") { t.removeFirst(2) }
        guard let v = Int(t) else {
            showToast("分割は 2〜1024 の整数で入力してください")
            return
        }
        setDivide(v)
        if viewport.snapDen != v {
            showToast("分割を 1/\(viewport.snapDen) にしました (入力できるのは 1/2〜1/1024)")
        }
    }

    // MARK: - バッチ編集 / Undo / Redo / 索引

    @discardableResult
    func mutateChart(recordUndo: Bool = true, _ body: (inout ChartData) -> Bool) -> Bool {
        document.mutate(recordUndo: recordUndo, body)
    }

    func pushUndo() {
        tools.stashedSelectedIDs.removeAll()
        document.pushUndo()
    }
    func dropLastUndo() { document.dropLastUndo() }

    func undo() {
        if isPlaying { pause() }
        if bpmDetect.active {
            if bpmDetect.undo() {
                saveBPMDetect()
                markKeySoundsDirty()
            }
            return
        }
        guard !pluginRunning else { return }
        flushActiveDragAndWidth()
        if slideDraft != nil && slideDraftIndex() == nil {
            slideDraft = nil
            return
        }
        tools.modifyPoint = nil
        isApplyingUndoRedo = true
        defer { isApplyingUndoRedo = false }
        _ = document.undo()
        if let d = slideDraft, slideDraftIndex() == nil || isNoteLocked(d.noteID) {
            slideDraft = nil
        }
    }

    func redo() {
        if isPlaying { pause() }
        if bpmDetect.active {
            if bpmDetect.redo() {
                saveBPMDetect()
                markKeySoundsDirty()
            }
            return
        }
        guard !pluginRunning else { return }
        flushActiveDragAndWidth()
        tools.modifyPoint = nil
        isApplyingUndoRedo = true
        defer { isApplyingUndoRedo = false }
        _ = document.redo()
        if let d = slideDraft, slideDraftIndex() == nil || isNoteLocked(d.noteID) {
            slideDraft = nil
        }
    }

    func chartChanged() {
        document.commitChartChange()
    }

    func pruneSelection(
        preserveInStash: Bool = false,
        snapshotSelectedIDs: Set<NoteID> = [],
        snapshotOrderIDs: [NoteID] = [],
        beforeNoteIDs: Set<NoteID> = []
    ) {
        let locked = effectiveLockedNoteIDs
        if let id = tools.modifySlideID, indexOfNote(id: id) == nil || locked.contains(id) || isNoteEditProtected(id) {
            tools.modifySlideID = nil
            tools.modifyPoint = nil
        }
        if let d = tools.slideDraft, locked.contains(d.noteID) {
            tools.slideDraft = nil
        }
        if let pt = tools.modifyPoint {
            switch pt {
            case .head:
                if modifySlideIndex == nil { tools.modifyPoint = nil }
            case .seg(let j):
                if let i = modifySlideIndex, j >= 0, j < document.chart.notes[i].segs.count {} else { tools.modifyPoint = nil }
            }
        }
        var existingCache: Set<NoteID>? = nil
        func existingIDs() -> Set<NoteID> {
            if let e = existingCache { return e }
            let e = Set(document.chart.notes.map(\.id))
            existingCache = e
            return e
        }
        if preserveInStash && !tools.stashedSelectedIDs.isEmpty {
            let restored = tools.stashedSelectedIDs.intersection(existingIDs()).subtracting(locked)
            if !restored.isEmpty {
                tools.selectedIDs.formUnion(restored)
                tools.stashedSelectedIDs.subtract(restored)
            }
        } else if !preserveInStash && !tools.stashedSelectedIDs.isEmpty {
            tools.stashedSelectedIDs.removeAll()
        }
        if !tools.selectedIDs.isEmpty, let alive = aliveSubset(of: tools.selectedIDs) {
            if preserveInStash {
                let missing = tools.selectedIDs.subtracting(alive)
                tools.stashedSelectedIDs.formUnion(missing)
            }
            tools.selectedIDs = alive
        }
        if !locked.isEmpty && !tools.selectedIDs.isEmpty {
            tools.selectedIDs.subtract(locked)
        }
        // 削除・変換 (Slide↔Wipe)・ペースト・結合プラグイン等を Undo/Redo したとき:
        // ・現在の選択が空になった場合はスナップショットに記録されていた選択ノーツを復帰
        // ・一部のノーツだけ残った状態（枝分かれ敷・折り返し敷など）から Undo で盤面へ戻ったノーツも再選択
        if preserveInStash && !snapshotSelectedIDs.isEmpty {
            let existing = existingIDs()
            if tools.selectedIDs.isEmpty {
                let restored = snapshotSelectedIDs.intersection(existing).subtracting(locked)
                if !restored.isEmpty {
                    tools.selectedIDs = restored
                    tools.stashedSelectedIDs.subtract(restored)
                }
            } else {
                let reappeared = snapshotSelectedIDs.intersection(existing).subtracting(beforeNoteIDs).subtracting(locked)
                if !reappeared.isEmpty {
                    tools.selectedIDs.formUnion(reappeared)
                    tools.stashedSelectedIDs.subtract(reappeared)
                }
            }
        }
        if !tools.orderIDs.isEmpty, let alive = aliveSubset(of: Set(tools.orderIDs)) {
            tools.orderIDs = tools.orderIDs.filter { alive.contains($0) }
        }
        if !locked.isEmpty && !tools.orderIDs.isEmpty {
            tools.orderIDs.removeAll { locked.contains($0) }
        }
        if preserveInStash && !snapshotOrderIDs.isEmpty {
            let existing = existingIDs()
            let hasReappearedOrder = snapshotOrderIDs.contains { existing.contains($0) && !beforeNoteIDs.contains($0) && !locked.contains($0) }
            if tools.orderIDs.isEmpty || hasReappearedOrder {
                var merged: [NoteID] = []
                var seen = Set<NoteID>()
                for id in snapshotOrderIDs where existing.contains(id) && !locked.contains(id) {
                    if seen.insert(id).inserted { merged.append(id) }
                }
                for id in tools.orderIDs where existing.contains(id) && !locked.contains(id) {
                    if seen.insert(id).inserted { merged.append(id) }
                }
                tools.orderIDs = merged
            }
        }
    }

    private func aliveSubset(of ids: Set<NoteID>) -> Set<NoteID>? {
        var found = Set<NoteID>()
        found.reserveCapacity(ids.count)
        for n in document.chart.notes where ids.contains(n.id) {
            found.insert(n.id)
            if found.count == ids.count { return nil }
        }
        return found
    }

    func indexOfNote(id: NoteID) -> Int? { document.indexOfNote(id: id) }
    func notesOverlapping(lo: Double, hi: Double) -> [Int] { document.notesOverlapping(lo: lo, hi: hi) }
    func isNoteSegMonotone(at index: Int) -> Bool { document.isNoteSegMonotone(at: index) }

    func visibleNoteIndices(_ g: LaneGeo) -> [Int] {
        let ppb = g.ppb
        guard ppb.isFinite, ppb > 0 else { return Array(document.chart.notes.indices) }
        let margin = 0.05 + 40.0 / ppb
        return notesOverlapping(lo: g.beatOf(g.H) - margin, hi: g.beatOf(0) + margin)
    }

    func metaChanged() {
        scheduleWarm()
        recomputeTotal()
        scheduleSave()
    }

    // MARK: - 保存・外部変更・エクスポート

    func scheduleSave() { document.scheduleSave() }
    func saveInBackground() { document.saveInBackground() }
    func saveNow(force: Bool = false) { document.saveNow(force: force) }

    private func noteDiskConflict() {
        if !document.diskConflict {
            document.diskConflict = true
            showToast("Malody側でファイルが変わっていたので、上書きしませんでした", seconds: 4)
        }
    }

    private func checkExternalChange() {
        document.checkExternalChange { [weak self] now in
            self?.handleExternalChange(diskData: now)
        }
    }

    func handleExternalChange(diskData: Data) {
        let hasTraceEdits = (tools.traceWipeMode || tools.traceLayerActive) && document.undoCount > 0
        if document.hasUnsavedChanges || hasTraceEdits {
            noteDiskConflict()
        } else if reloadFromDisk(data: diskData) {
            showToast("Malody側の変更を読み込み直しました", seconds: 3)
        }
    }

    @discardableResult
    private func reloadFromDisk(data: Data) -> Bool {
        guard let c = try? ChartData.parse(data) else {
            showToast("ファイルを読み込み直せませんでした")
            return false
        }
        if viewport.isPlaying { pause() }
        if tools.traceWipeMode || tools.traceLayerActive {
            document.endScopedHistory(entrySnapshot: nil, changed: false)
            document.suppressAutoSave = false
        }
        document.applyReloadedChart(c, rawData: data)
        if let d = document.chart.testInt("divide"), Self.divideRange.contains(d) {
            viewport.snapDen = d
        }
        tools.resetForReload()
        restorePersistedLayers(rawMCData: data)
        restorePersistedTraceLayer(rawMCData: data)
        keyDirty = true
        scheduleWarm()
        return true
    }

    func resolveConflictLoadDisk() {
        let backupChart: ChartData?
        if tools.traceWipeMode {
            let committed = TraceWipeConverter.commit(editingChart: document.chart, lockedNoteIDs: tools.lockedNoteIDs)
            if hasTraceHosts {
                backupChart = TraceLayerCompiler.compile(
                    baseChart: committed,
                    hosts: tools.traceHosts,
                    traceSlides: tools.traceSlides
                ).chart
            } else {
                backupChart = committed
            }
        } else if tools.traceLayerActive || hasTraceHosts {
            backupChart = compiledChartForPlayback(notifyWarnings: false)
        } else {
            backupChart = nil
        }
        document.backupEditorCopy(backupChart)
        document.readExternalChartDataAsync { [weak self] data in
            guard let self = self else { return }
            guard let d = data else {
                self.showToast("ファイルを読み込めませんでした")
                return
            }
            if self.reloadFromDisk(data: d) {
                self.showToast("読み込みました。エディタ側の内容は \(ChartDocument.copyName(self.document.mcName, "editor")) に残してあります", seconds: 4)
            }
        }
    }

    func resolveConflictOverwrite() {
        if tools.traceWipeMode {
            leaveTraceWipeMode()
        }
        if tools.traceLayerActive {
            leaveTraceLayerTab()
        }
        document.diskConflict = false
        document.backupMalodyCopyAndAcceptCurrentDisk()
        saveNow(force: true)
        if document.saveState == .saved {
            showToast("上書きしました。上書き前の内容は \(ChartDocument.copyName(document.mcName, "malody")) に残してあります", seconds: 4)
        }
    }

    // MARK: - 背景画像を写真から入れ替える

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

    @discardableResult
    func applyBackground(jpeg: Data) -> String? {
        guard let img = Self.makeBackground(data: jpeg) else {
            showToast("画像を読み込めませんでした")
            return nil
        }
        var name = document.chart.metaString(["background"]).trimmingCharacters(in: .whitespaces)
        if name.isEmpty { name = document.bgFileName.trimmingCharacters(in: .whitespaces) }
        let ext = (name as NSString).pathExtension.lowercased()
        if name.isEmpty {
            name = "bg.jpg"
        } else if ext != "jpg" && ext != "jpeg" {
            name = (name as NSString).deletingPathExtension + ".jpg"
        }
        let persistedURL = persistBackground(jpeg, name: name)
        let nextURL = persistedURL ?? (try? MediaStaging.writeStaged(jpeg, fileName: name))
        if document.bgURL != nextURL {
            MediaStaging.removeIfStaged(document.bgURL)
        }
        document.bgURL = nextURL
        document.bgImage = img
        document.bgFileName = name
        document.chart.setMetaString(["background"], name)
        metaChanged()
        showToast(persistedURL != nil ? "背景を写真に入れ替えました (\(name))" : "背景を入れ替えました (\(name))。画像ファイルは保存できませんでした")
        return name
    }

    private func persistBackground(_ data: Data, name: String) -> URL? {
        let leaf = (name as NSString).lastPathComponent
        guard !leaf.isEmpty, leaf != ".", leaf != ".." else { return nil }
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let appRoot = docs.appendingPathComponent("MalodySlideEditor", isDirectory: true)
        let mcDir = document.mcURL.deletingLastPathComponent()
        let dir: URL
        if mcDir.resolvingSymlinksInPath().path.hasPrefix(appRoot.resolvingSymlinksInPath().path + "/") {
            dir = mcDir
        } else {
            let base = (document.mcName as NSString).deletingPathExtension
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

    @MainActor
    func exportPackageAsync() async throws -> URL {
        try await document.exportPackageAsync()
    }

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
        try ChartDocument.buildPackage(
            mcData: mcData,
            mcName: mcName,
            oggURL: oggURL,
            oggFileName: oggFileName,
            bgURL: bgURL,
            bgFileName: bgFileName,
            chartTitle: chartTitle,
            outputDirectory: outputDirectory
        )
    }

    // MARK: - トースト・オフセット

    func showToast(_ s: String, seconds: Double = 2.2) { overlay.showToast(s, seconds: seconds) }
    func showPluginNotice(_ s: String) { overlay.showPluginNotice(s) }

    func setOffset(_ ms: Int) {
        if viewport.isPlaying { pause() }
        document.chart.offsetMs = ms
        metaChanged()
    }

    // MARK: - 音量 / キー音

    private func scheduleWarm() {
        warmWork?.cancel()
        guard engineAudio != nil else { return }
        let rate = viewport.playSpeed
        let w = DispatchWorkItem { [weak self] in
            guard let self = self, !self.viewport.isPlaying, self.overlay.testLaunch == nil else { return }
            if self.keyDirty { self.rebuildKeyTimes() }
            let rawSec = self.timeMap.sec(atBeat: self.viewport.viewBeat)
            let sec = self.settings.clampToSongLength ? max(0, rawSec) : rawSec
            let offSec = Double(self.document.chart.offsetMs) / 1000.0
            self.engineAudio?.setStretchSize(self.settings.sharpStretch ? 512 : 1024)
            self.engineAudio?.setRate(rate)
            self.engineAudio?.warm(chartTime: sec, offsetTotal: offSec)
        }
        warmWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: w)
    }

    func applyVolumes() {
        engineAudio?.setVolume(Float(settings.musicVolume))
        KeySound.shared.volume = Float(settings.noteVolume)
    }

    func markKeySoundsDirty() {
        keyDirty = true
    }

    /// エディタ再生時に鳴らすノーツ SE の時刻と同時押し数（本体ノーツのみ対象・トレースwipeは除外）
    func editorKeySoundEvents() -> (times: [Double], counts: [Int]) {
        var out: [Double]
        if bpmDetect.active {
            out = bpmDetectKeySoundTimes()
        } else {
            let traceCutoffSec = TraceWipeConverter.autoJudgeCutoffMs / 1000.0
            out = []
            out.reserveCapacity(document.chart.notes.count)
            for n in document.chart.notes {
                if tools.traceWipeMode || tools.traceLayerActive {
                    // トレース編集中は本体ノーツ（ロック済み）の音だけを鳴らし、編集中の飾りノーツは鳴らさない
                    guard isNoteLocked(n.id) else { continue }
                    out.append(timeMap.sec(atBeat: n.beat.value))
                    continue
                }
                let t = timeMap.sec(atBeat: n.beat.value)
                // 通常モードでもマイナス側に退避済みのトレースwipe（< -2.17s）は鳴らさない
                if n.isWipe && !n.isSlide && t < traceCutoffSec { continue }
                out.append(t)
            }
        }
        out.sort()
        var uniq: [Double] = []
        var counts: [Int] = []
        uniq.reserveCapacity(out.count)
        counts.reserveCapacity(out.count)
        for t in out {
            if let last = uniq.last, t - last < 0.001 {
                counts[counts.count - 1] += 1
                continue
            }
            uniq.append(t)
            counts.append(1)
        }
        return (uniq, counts)
    }

    private func rebuildKeyTimes() {
        let events = editorKeySoundEvents()
        keyTimes = events.times
        keyCounts = events.counts
        keyDirty = false
    }

    private func scheduleKeySounds(now: Double) {
        guard viewport.isPlaying else { return }
        let rate = viewport.rateNow
        let eng: GameAudio? = viewport.useEngine ? engineAudio : nil
        // 再生開始直後は時計が仮置き (audioQueue 側の実際の開始時刻で確定する前)。
        // 先読みなし低速再生 (Rubber Band の下ごしらえが 50ms 超) では仮時計で予約したキー音が
        // 曲より早く鳴ってしまうため、確定するまで予約を始めない (keyDone は進めない)。
        if let a = eng, !a.isClockCommitted { return }
        let horizon: Double
        if let a = eng {
            // 同一 AudioEngineHost 上で音楽とキー音が同じ出力遅延を通るため、
            // 手動 outputLatency 補正なしで「レンダリング時刻」を直接合わせる
            horizon = a.renderChartTime(atRenderHost: now + Self.keyLookahead)
        } else {
            horizon = viewport.startSec + (now + Self.keyLookahead - viewport.startWall) * rate
        }
        if horizon <= keyDone { return }
        if settings.noteVolume <= 0.001 {
            keyDone = horizon
            return
        }
        if keyDirty { rebuildKeyTimes() }
        if keyTimes.isEmpty { keyDone = horizon; return }

        var lo = 0
        var hi = keyTimes.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if keyTimes[mid] <= keyDone { lo = mid + 1 } else { hi = mid }
        }
        var i = lo
        while i < keyTimes.count && keyTimes[i] <= horizon {
            let t = keyTimes[i]
            let host: Double
            if let a = eng {
                host = a.renderHost(atChartTime: t)
            } else {
                host = viewport.startWall + (t - viewport.startSec) / rate
            }
            if host > now - 0.08 {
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
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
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
