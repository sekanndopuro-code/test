import Foundation
import CoreGraphics
import Observation

/// Slide modify / Add segment で掴んでいる点 (始点または seg インデックス)
enum SlideModifyPoint: Equatable, Sendable {
    case head
    case seg(Int)
}

/// Slide modify / Add segment のドラッグ開始時スナップショット
struct SegDragSnapshot: Sendable {
    let headBeat: Beat
    let headX: Int
    let segs: [Seg]
}

/// 編集ツール・選択・投げ縄・時間範囲・クリップボード・ドラッグ一時状態を管理するストア。
@Observable
final class ToolState {
    // MARK: 監視対象プロパティ
    var editing: Bool = false
    /// トレースモード（飾りワイプ設置モード）中かどうか
    var traceWipeMode: Bool = false
    /// トレースモード中に編集ロックするノーツ ID 集合（半透明表示・選択不可）
    var lockedNoteIDs: Set<NoteID> = []
    /// トレースモード開始前のスナップショット（終了時に 1 回分の Undo として積む）
    @ObservationIgnored var traceWipeEntrySnapshot: ChartSnapshot? = nil
    /// レイヤー2が作成されているかどうか (アプリ内補助領域に永続化)
    var hasLayer2: Bool = false
    /// 現在編集中のアクティブレイヤー (1 or 2)
    var activeLayer: Int = 1
    /// トレースレイヤー（Trace タブ）編集中かどうか
    var traceLayerActive: Bool = false
    /// 登録済みトレースホスト一覧（元ホストの保持＋NoteID の紐づけ）
    var traceHosts: [TraceHostEntry] = []
    /// 編集用トレーススライド群（Normal タブ中はここに保持し、Trace タブ中は盤面で直接編集する）
    var traceSlides: [Note] = []
    /// Trace タブ突入前のスナップショット（復帰時に 1 回分の Undo として積む）
    @ObservationIgnored var traceTabEntrySnapshot: ChartSnapshot? = nil
    /// Trace タブ編集中にロックする通常ノーツ（元ホスト含む）の NoteID 集合
    @ObservationIgnored var traceTabNormalNoteIDs: Set<NoteID> = []
    var tool: EditTool = .unselected {
        didSet { handleToolTransition(from: oldValue, to: tool) }
    }
    var slideDraft: SlideDraft? = nil
    var selectedIDs: Set<NoteID> = []
    var orderIDs: [NoteID] = []
    var modifySlideID: NoteID? = nil
    var modifyPoint: SlideModifyPoint? = nil
    var gridLines: Int = 32
    var gridAlign: Bool = true
    var widthUnits: Int = 64
    var lassoPoints: [CGPoint] = []
    var rangeStart: Beat? = nil
    var rangeEnd: Beat? = nil
    var clip: [Note] = []

    // MARK: 変更通知不要のドラッグ一時状態
    @ObservationIgnored var holdWork: DispatchWorkItem? = nil
    @ObservationIgnored var dragMode: LaneDragMode = .idle
    @ObservationIgnored var dragMoved: Bool = false
    @ObservationIgnored var dragTouchedID: NoteID? = nil
    @ObservationIgnored var dragToggleOnTap: Bool = false
    @ObservationIgnored var multiFingerTouchActive: Bool = false
    @ObservationIgnored var multiFingerConsumed: Bool = false
    @ObservationIgnored var stashedSelectedIDs: Set<NoteID> = []
    @ObservationIgnored var selectionBeforeLaneTouch: Set<NoteID>? = nil
    @ObservationIgnored var modifySlideBeforeLaneTouch: NoteID? = nil
    @ObservationIgnored var moveTargets: [(index: Int, orig: Note)] = []
    @ObservationIgnored var moveAnchorBeat: Beat = .zero
    @ObservationIgnored var moveMinBeat: Beat = .zero
    @ObservationIgnored var moveLeftEdge: Double = 0.0
    @ObservationIgnored var moveRightEdge: Double = 255.0
    @ObservationIgnored var moveLastDelta: Beat = .zero
    @ObservationIgnored var moveLastDX: Int = 0

    @ObservationIgnored var segDragNoteID: NoteID? = nil
    @ObservationIgnored var segDragPoint: SlideModifyPoint = .head
    @ObservationIgnored var segDragOrig: SegDragSnapshot? = nil
    @ObservationIgnored var segDragGrab: CGSize = .zero
    @ObservationIgnored var segDragUndoPushed: Bool = false

    @ObservationIgnored var widthTargets: [(index: Int, orig: Note)] = []
    @ObservationIgnored var widthUndoPushed: Bool = false

    /// 操作型プラグインのツール離脱時に呼ばれるフック
    @ObservationIgnored var onLeaveInteractivePlugin: (() -> Void)?
    /// Slide modify 突入時に、単一選択されているスライドを自動ターゲット化するための判定フック
    @ObservationIgnored var isSlideNote: ((NoteID) -> Bool)?

    deinit {
        holdWork?.cancel()
    }

    private func handleToolTransition(from oldValue: EditTool, to newValue: EditTool) {
        if newValue == oldValue { return }
        if oldValue == .slide { slideDraft = nil }
        if newValue == .remove { stashedSelectedIDs.removeAll(); if !selectedIDs.isEmpty { selectedIDs = [] } }
        if oldValue == .selectRange { rangeStart = nil; rangeEnd = nil }
        if oldValue == .lasso { lassoPoints = [] }
        let wasSlideEdit = oldValue.isSlideEditTool
        let isSlideEdit = newValue.isSlideEditTool
        if wasSlideEdit && !isSlideEdit { modifySlideID = nil }
        if oldValue == .plugin && newValue != .plugin { onLeaveInteractivePlugin?() }
        if wasSlideEdit || isSlideEdit { modifyPoint = nil }
        if isSlideEdit, modifySlideID == nil, selectedIDs.count == 1, let id = selectedIDs.first,
           isSlideNote?(id) == true {
            modifySlideID = id
        }
    }

    /// 譜面リロード時に選択・一時操作状態を全クリアする
    func resetForReload() {
        traceWipeMode = false
        lockedNoteIDs = []
        traceWipeEntrySnapshot = nil
        hasLayer2 = false
        activeLayer = 1
        traceLayerActive = false
        traceHosts = []
        traceSlides = []
        traceTabEntrySnapshot = nil
        traceTabNormalNoteIDs = []
        selectedIDs = []
        stashedSelectedIDs = []
        multiFingerTouchActive = false
        multiFingerConsumed = false
        selectionBeforeLaneTouch = nil
        modifySlideBeforeLaneTouch = nil
        orderIDs = []
        modifySlideID = nil
        modifyPoint = nil
        slideDraft = nil
        rangeStart = nil
        rangeEnd = nil
        lassoPoints = []
    }
}
