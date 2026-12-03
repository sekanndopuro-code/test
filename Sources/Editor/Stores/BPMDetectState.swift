import Foundation
import CoreGraphics
import Observation

/// BPM特定モードの状態・測定用マーカー・選択・ドラッグ一時状態を管理する独立ストア。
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
    /// Time range ツールの始点・終点（秒）
    var rangeStartSec: Double? = nil
    var rangeEndSec: Double? = nil
    /// 新規マーカー配置時のデフォルト拍数（直前に指定した値を引き継ぐ）
    var defaultBeatsFromPrev: String = "4"
    /// 描画・SE再構築用の変更リビジョン
    var revision: Int = 0

    // MARK: ズーム定数
    static let minVisibleSec: Double = 0.05
    static let maxVisibleSec: Double = 20.0
    static let zoomStops: [Double] = [
        20.0, 16.0, 12.0, 8.0, 6.0, 4.0, 3.0, 2.0, 1.5, 1.0,
        0.75, 0.5, 0.35, 0.25, 0.15, 0.10, 0.05
    ]

    // MARK: ドラッグ一時状態（変更通知不要）
    @ObservationIgnored var dragMode: LaneDragMode = .idle
    @ObservationIgnored var dragMoved: Bool = false
    @ObservationIgnored var dragTouchedID: UUID? = nil
    @ObservationIgnored var dragToggleOnTap: Bool = false
    @ObservationIgnored var moveTargets: [(id: UUID, origMs: Double, origX: Int, origW: Int)] = []
    @ObservationIgnored var moveAnchorSec: Double = 0
    @ObservationIgnored var moveAnchorX: Double = 0
    @ObservationIgnored var widthTargets: [(id: UUID, origX: Int, origW: Int)] = []
    @ObservationIgnored var loadedForChartPath: String? = nil

    // MARK: 算出プロパティ（計算キャッシュ）

    func computed() -> (
        ordered: [BPMDetectMarker],
        beatsByID: [UUID: Beat],
        segments: [BPMDetectSegment]
    ) {
        BPMDetectCalculator.compute(markers: markers, anchor: anchor.beat)
    }

    func resetTransientTools() {
        rangeStartSec = nil
        rangeEndSec = nil
        dragMode = .idle
        dragMoved = false
        dragTouchedID = nil
        dragToggleOnTap = false
        moveTargets = []
        widthTargets = []
    }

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
