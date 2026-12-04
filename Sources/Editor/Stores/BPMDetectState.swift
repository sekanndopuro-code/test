import Foundation
import CoreGraphics
import Observation

/// BPM特定モード専用の Undo/Redo スナップショット。
struct BPMDetectSnapshot: Equatable, Sendable {
    var anchor: BPMDetectAnchor
    var markers: [BPMDetectMarker]
    var selectedIDs: Set<UUID>
}

/// BPM特定モード専用のレーンタッチ状態。
enum BPMDetectDragMode: Equatable {
    case idle
    case moving
    case pendingPanOrTap
}

/// BPM特定モードの状態・測定用マーカー・選択・専用 Undo/Redo・ドラッグ一時状態を管理する独立ストア。
@Observable
final class BPMDetectState {
    // MARK: 監視対象プロパティ
    var active: Bool = false
    /// BPM特定モード内の表示時刻（秒）。停止中の基準位置
    var viewSec: Double = 0
    /// レーンの高さに表示する秒数（ピンチズームで増減）
    var visibleSec: Double = 4.0
    /// モード内のアクティブツール (.unselected / .note / .remove / .lasso / .selectRange)
    var tool: EditTool = .note
    /// 測定用マーカー一覧（未ソート許容、計算時は時刻昇順）
    var markers: [BPMDetectMarker] = [] {
        didSet { revision &+= 1 }
    }
    /// 1ノーツ目（最も早いマーカー）の基準 Beat
    var anchor: BPMDetectAnchor = BPMDetectAnchor(.zero) {
        didSet { revision &+= 1 }
    }
    /// 選択中のマーカー ID
    var selectedIDs: Set<UUID> = [] {
        didSet { revision &+= 1 }
    }
    /// 仮クリック／仮グリッド表示の ON/OFF
    var previewClick: Bool = false {
        didSet { revision &+= 1 }
    }
    /// 1個目のノーツを既存BPM＋オフセットへ自動スナップするかどうか（デフォルト OFF）
    var snapFirstMarker: Bool = false {
        didSet { revision &+= 1 }
    }
    /// Time range ツールの始点・終点（秒）
    var rangeStartSec: Double? = nil
    var rangeEndSec: Double? = nil
    /// 新規マーカー配置時のデフォルト拍数（直前に指定した値を引き継ぐ）
    var defaultBeatsFromPrev: String = "4"
    /// 描画・SE再構築・メモ化用の変更リビジョン
    var revision: Int = 0
    /// 専用 Undo / Redo スタック件数（右パネルボタン活性制御用）
    private(set) var undoCount: Int = 0
    private(set) var redoCount: Int = 0

    // MARK: 定数
    static let maxUndoHistory: Int = 60
    static let minVisibleSec: Double = 0.05
    static let maxVisibleSec: Double = 20.0
    static let zoomStops: [Double] = [
        20.0, 16.0, 12.0, 8.0, 6.0, 4.0, 3.0, 2.0, 1.5, 1.0,
        0.75, 0.5, 0.35, 0.25, 0.15, 0.10, 0.05
    ]

    // MARK: 専用 Undo / Redo スタック（非監視）
    @ObservationIgnored private var undoStack: [BPMDetectSnapshot] = []
    @ObservationIgnored private var redoStack: [BPMDetectSnapshot] = []
    @ObservationIgnored private var prevRedoStack: [BPMDetectSnapshot]? = nil

    // MARK: ドラッグ一時状態（変更通知不要）
    @ObservationIgnored var dragMode: BPMDetectDragMode = .idle
    @ObservationIgnored var dragMoved: Bool = false
    @ObservationIgnored var dragTouchedID: UUID? = nil
    @ObservationIgnored var dragToggleOnTap: Bool = false
    @ObservationIgnored var dragOrigAnchor: BPMDetectAnchor = BPMDetectAnchor(.zero)
    @ObservationIgnored var dragOrigFirstID: UUID? = nil
    @ObservationIgnored var dragOrigScrollSec: Double = 0
    @ObservationIgnored var dragSnapshotPushed: Bool = false
    @ObservationIgnored var selectionBeforeLaneTouch: Set<UUID>? = nil
    @ObservationIgnored var moveTargets: [(id: UUID, origMs: Double, origX: Int, origW: Int)] = []
    @ObservationIgnored var moveAnchorSec: Double = 0
    @ObservationIgnored var moveAnchorX: Double = 0
    @ObservationIgnored var widthTargets: [(id: UUID, origX: Int, origW: Int)] = []
    @ObservationIgnored var widthUndoPushed: Bool = false
    @ObservationIgnored var loadedForChartPath: String? = nil

    // MARK: メモ化キャッシュ
    @ObservationIgnored private var cachedRev: Int = -1
    @ObservationIgnored private var cachedComputed: (
        ordered: [BPMDetectMarker],
        beatsByID: [UUID: Beat],
        segments: [BPMDetectSegment]
    ) = ([], [:], [])

    // MARK: 算出プロパティ（リビジョンメモ化）

    func computed() -> (
        ordered: [BPMDetectMarker],
        beatsByID: [UUID: Beat],
        segments: [BPMDetectSegment]
    ) {
        if cachedRev == revision {
            return cachedComputed
        }
        let result = BPMDetectCalculator.compute(markers: markers, anchor: anchor.beat)
        cachedComputed = result
        cachedRev = revision
        return result
    }

    func resetTransientTools() {
        rangeStartSec = nil
        rangeEndSec = nil
        dragMode = .idle
        dragMoved = false
        dragTouchedID = nil
        dragToggleOnTap = false
        dragOrigAnchor = anchor
        dragOrigFirstID = nil
        dragOrigScrollSec = viewSec
        dragSnapshotPushed = false
        selectionBeforeLaneTouch = nil
        moveTargets = []
        widthTargets = []
        widthUndoPushed = false
    }

    // MARK: 専用 Undo / Redo（裏のメイン譜面には一切触れない）

    func clearHistory() {
        undoStack.removeAll()
        redoStack.removeAll()
        prevRedoStack = nil
        syncUndoCounts()
    }

    private func captureSnapshot() -> BPMDetectSnapshot {
        BPMDetectSnapshot(anchor: anchor, markers: markers, selectedIDs: selectedIDs)
    }

    private func syncUndoCounts() {
        undoCount = undoStack.count
        redoCount = redoStack.count
    }

    func pushUndo() {
        undoStack.append(captureSnapshot())
        if undoStack.count > Self.maxUndoHistory {
            undoStack.removeFirst()
        }
        prevRedoStack = redoStack
        redoStack.removeAll()
        syncUndoCounts()
    }

    func dropLastUndo() {
        guard !undoStack.isEmpty else { return }
        undoStack.removeLast()
        if let prev = prevRedoStack {
            redoStack = prev
            prevRedoStack = nil
        }
        syncUndoCounts()
    }

    @discardableResult
    func undo() -> Bool {
        guard let snap = undoStack.popLast() else { return false }
        prevRedoStack = nil
        redoStack.append(captureSnapshot())
        anchor = snap.anchor
        markers = snap.markers
        selectedIDs = snap.selectedIDs
        syncUndoCounts()
        return true
    }

    @discardableResult
    func redo() -> Bool {
        guard let snap = redoStack.popLast() else { return false }
        prevRedoStack = nil
        undoStack.append(captureSnapshot())
        anchor = snap.anchor
        markers = snap.markers
        selectedIDs = snap.selectedIDs
        syncUndoCounts()
        return true
    }

    // MARK: ズーム

    var zoomLabel: String {
        if visibleSec >= 1.0 {
            return String(format: "%.1fs", visibleSec)
        }
        return String(format: "%.0fms", visibleSec * 1000.0)
    }

    func zoomIn() {
        if let next = Self.zoomStops.first(where: { $0 < visibleSec - 1e-4 }) {
            visibleSec = next
        } else {
            visibleSec = Self.minVisibleSec
        }
    }

    func zoomOut() {
        if let prev = Self.zoomStops.last(where: { $0 > visibleSec + 1e-4 }) {
            visibleSec = prev
        } else {
            visibleSec = Self.maxVisibleSec
        }
    }

    func pinchZoom(startVisibleSec: Double, scale: Double) {
        guard scale.isFinite, scale > 0.01 else { return }
        let next = startVisibleSec / scale
        visibleSec = min(max(Self.minVisibleSec, next), Self.maxVisibleSec)
    }
}
