import Foundation
import CoreGraphics

// MARK: - 2 本指タップで Undo / 3 本指タップで Redo (SETTING の「Undo / Redo を 2 点 / 3 点同時押しで行う」)
//
// UIWindow へのジェスチャ装着は WindowTouchHook.swift に統合し、
// ここでは純粋な状態機械 (MultiFingerTapStateMachine: UIKit 非依存で単体テスト可能) と
// EditorState との連携ロジックのみを持つ。

enum MultiFingerTapEvent: Equatable {
    case sequenceBegan
    case secondFingerLanded
    case tapped(Int)
}

/// 2 本 / 3 本指タップ判定の純粋な状態機械。
struct MultiFingerTapStateMachine {
    /// 最初の指が触れてから、最後の指が触れるまでの許容 (秒)
    static let landWindow: TimeInterval = 0.35
    /// 最初の指が触れてから、全部の指が離れるまでの許容 (秒)
    static let maxDuration: TimeInterval = 0.7
    /// 指が触れた場所から動いてよい距離 (pt)。これを超えたらタップではない (ピンチ・スクロール)
    static let moveTolerance: CGFloat = 20

    private var live: [AnyHashable: CGPoint] = [:]
    private var maxCount = 0
    private var firstTime: TimeInterval = 0
    private var valid = true
    private var secondReported = false

    mutating func reset() {
        live.removeAll()
        maxCount = 0
        valid = true
        secondReported = false
    }

    mutating func touchBegan(id: AnyHashable, location: CGPoint, timestamp: TimeInterval) -> [MultiFingerTapEvent] {
        var events: [MultiFingerTapEvent] = []
        if live.isEmpty {
            maxCount = 0
            valid = true
            secondReported = false
            firstTime = timestamp
            events.append(.sequenceBegan)
        }
        live[id] = location
        maxCount = max(maxCount, live.count)
        if timestamp - firstTime > Self.landWindow || maxCount > 3 {
            valid = false
        }
        if valid && live.count >= 2 && !secondReported {
            secondReported = true
            events.append(.secondFingerLanded)
        }
        return events
    }

    mutating func touchMoved(id: AnyHashable, location: CGPoint) {
        guard valid, let p0 = live[id] else { return }
        if hypot(location.x - p0.x, location.y - p0.y) > Self.moveTolerance {
            valid = false
        }
    }

    mutating func touchesEnded(ids: [AnyHashable], timestamp: TimeInterval, cancelled: Bool) -> [MultiFingerTapEvent] {
        for id in ids {
            live.removeValue(forKey: id)
        }
        if cancelled { valid = false }
        guard live.isEmpty else { return [] }
        defer { reset() }
        if valid && (maxCount == 2 || maxCount == 3) && timestamp - firstTime <= Self.maxDuration {
            return [.tapped(maxCount)]
        }
        return []
    }
}

extension EditorState {
    /// いま、2 本 / 3 本指のタップを受けつけるか
    var multiFingerTapEnabled: Bool {
        twoFingerUndoRedo && (editing || bpmDetectMode || traceWipeMode) && sidePanel == nil && !showGridDialog && !showTestDialog && !uiAdjustMode && testLaunch == nil
    }

    /// 新しいタッチ (指が 0 本から 1 本になった) が始まった
    func multiFingerSequenceBegan() {
        multiFingerTouchActive = false
        multiFingerConsumed = false
    }

    /// 2 本目の指が (タップの条件に合う早さで) 触れた。レーンが、1 本目の指の操作 (置く・選択を変える) を取り消せるように印を付ける
    func multiFingerSecondFingerLanded() {
        holdCancel()
        if multiFingerTapEnabled {
            multiFingerTouchActive = true
            _ = cancelLaneTouchForMultiFinger()
        }
    }

    /// 全部の指が離れて、2 本 / 3 本指のタップと分かった。2 本 = Undo、3 本 = Redo
    func multiFingerTapped(fingers: Int) {
        guard multiFingerTapEnabled else { return }
        multiFingerConsumed = true
        _ = cancelLaneTouchForMultiFinger()
        switch fingers {
        case 2:
            if undoCount > 0 {
                undo()
                showToast("Undo", seconds: 0.8)
            } else {
                showToast("戻せる操作がありません", seconds: 0.8)
            }
        case 3:
            if redoCount > 0 {
                redo()
                showToast("Redo", seconds: 0.8)
            } else {
                showToast("やり直せる操作がありません", seconds: 0.8)
            }
        default:
            break
        }
    }
}
