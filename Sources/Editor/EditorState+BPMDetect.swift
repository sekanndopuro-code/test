import Foundation
import CoreGraphics

// MARK: - BPM特定モード (EditorState 拡張)

extension EditorState {
    // MARK: モード入退室・ローカル永続化

    /// BPM特定モードへ入る（META メニューまたは BPM list の小アイコンから起動）。
    func enterBPMDetectMode() {
        if viewport.isPlaying { pause() }
        overlay.popup = .none
        overlay.metaOpen = false
        overlay.closeSidePanel()
        if tools.editing { leaveEdit() }
        tools.lassoPoints = []
        setFX(false)

        loadBPMDetectIfNeeded()
        bpmDetect.viewSec = max(0.0, currentSec())
        bpmDetect.tool = .note
        bpmDetect.resetTransientTools()
        bpmDetect.active = true
        markKeySoundsDirty()
    }

    /// BPM特定モードを終了して通常エディターへ戻る（マーカーはローカル保存して保持）。
    func leaveBPMDetectMode() {
        guard bpmDetect.active else { return }
        if viewport.isPlaying { pause() }
        overlay.popup = .none
        overlay.closeSidePanel()
        tools.lassoPoints = []
        bpmDetect.resetTransientTools()
        saveBPMDetect()
        let sec = bpmDetect.viewSec
        bpmDetect.active = false
        setViewBeat(timeMap.beat(atSec: max(0.0, sec)))
        markKeySoundsDirty()
    }

    /// 譜面ごとのローカル補助データを読み込む（未ロード時のみ）。
    func loadBPMDetectIfNeeded(directory: URL? = nil) {
        let pathKey = document.mcURL.standardizedFileURL.path
        if bpmDetect.loadedForChartPath == pathKey { return }
        bpmDetect.loadedForChartPath = pathKey
        bpmDetect.clearHistory()
        if let saved = BPMDetectPersistence.load(for: document.mcURL, directory: directory) {
            bpmDetect.anchor = saved.anchor
            bpmDetect.markers = saved.markers
            bpmDetect.previewClick = saved.previewClick
            bpmDetect.snapFirstMarker = saved.snapFirstMarker
            bpmDetect.selectedIDs = []
        } else {
            bpmDetect.anchor = BPMDetectAnchor(.zero)
            bpmDetect.markers = []
            bpmDetect.previewClick = false
            bpmDetect.snapFirstMarker = false
            bpmDetect.selectedIDs = []
        }
    }

    /// 現在の BPM特定データをローカル補助ファイルへ保存する（.mc 本体は変更しない）。
    func saveBPMDetect(directory: URL? = nil) {
        let data = BPMDetectStoreData(
            anchor: bpmDetect.anchor,
            markers: bpmDetect.markers,
            previewClick: bpmDetect.previewClick,
            snapFirstMarker: bpmDetect.snapFirstMarker
        )
        BPMDetectPersistence.save(data, for: document.mcURL, directory: directory)
    }

    /// 2本指ピンチ開始時に、進行中の単指タッチ（誤配置・途中ドラッグ・スクロール）を元に戻してキャンセルする。
    func cancelBPMDetectTouchForPinch() {
        holdCancel()
        if bpmDetect.dragMode == .moving && bpmDetect.dragMoved && !bpmDetect.moveTargets.isEmpty {
            for t in bpmDetect.moveTargets {
                if let idx = bpmDetect.markers.firstIndex(where: { $0.id == t.id }) {
                    bpmDetect.markers[idx].timeMs = t.origMs
                    bpmDetect.markers[idx].x = t.origX
                }
            }
            bpmDetect.anchor = bpmDetect.dragOrigAnchor
            if bpmDetect.dragSnapshotPushed {
                bpmDetect.dropLastUndo()
            }
            markKeySoundsDirty()
        } else if bpmDetect.dragMode == .pendingPanOrTap && bpmDetect.dragMoved {
            bpmDetect.viewSec = bpmDetect.dragOrigScrollSec
        }
        tools.lassoPoints = []
        bpmDetect.resetTransientTools()
    }

    /// 2本 / 3本指タップ（Undo / Redo）発生時に、1本目の指の未確定タッチを取り消して元の選択へ戻す。
    func cancelBPMDetectTouchForMultiFinger() -> Bool {
        if bpmDetect.tool == .lasso {
            tools.lassoPoints = []
            if let before = bpmDetect.selectionBeforeLaneTouch, bpmDetect.selectedIDs != before {
                bpmDetect.selectedIDs = before
            }
            bpmDetect.resetTransientTools()
            return true
        }
        switch bpmDetect.dragMode {
        case .moving:
            if bpmDetect.dragMoved {
                return false
            }
        case .pendingPanOrTap:
            if bpmDetect.dragMoved {
                return false
            }
        case .idle:
            bpmDetect.selectionBeforeLaneTouch = nil
            return true
        }
        if let before = bpmDetect.selectionBeforeLaneTouch, bpmDetect.selectedIDs != before {
            bpmDetect.selectedIDs = before
        }
        bpmDetect.resetTransientTools()
        return true
    }

    // MARK: ビューポート操作 (実時間 sec 軸)

    func clampedBPMDetectSec(_ s: Double) -> Double {
        guard s.isFinite else { return bpmDetect.viewSec }
        if settings.clampToSongLength {
            return min(max(0.0, s), max(1.0, totalSec))
        }
        return max(-60.0, min(s, max(60.0, totalSec + 60.0)))
    }

    func setBPMDetectViewSec(_ s: Double) {
        bpmDetect.viewSec = clampedBPMDetectSec(s)
    }

    // MARK: ツール切替・削除・仮クリック・基準スナップ

    func toggleBPMDetectTool(_ t: EditTool) {
        overlay.popup = .none
        tools.lassoPoints = []
        bpmDetect.rangeStartSec = nil
        bpmDetect.rangeEndSec = nil
        if bpmDetect.tool == t {
            bpmDetect.tool = .unselected
        } else {
            bpmDetect.tool = t
        }
    }

    func bpmDetectRemoveButtonTapped() {
        overlay.popup = .none
        if !bpmDetect.selectedIDs.isEmpty {
            let removed = removeSelectedBPMMarkers()
            if removed > 0 {
                showToast("\(removed) 個の測定ノーツを削除しました")
            }
            return
        }
        toggleBPMDetectTool(.remove)
    }

    @discardableResult
    func removeSelectedBPMMarkers() -> Int {
        let ids = bpmDetect.selectedIDs
        guard !ids.isEmpty else { return 0 }
        let prevCalc = bpmDetect.computed()
        let prevFirstID = prevCalc.ordered.first?.id
        bpmDetect.pushUndo()
        let before = bpmDetect.markers.count
        bpmDetect.markers.removeAll { ids.contains($0.id) }
        bpmDetect.selectedIDs = []
        let removed = before - bpmDetect.markers.count
        if removed > 0 {
            reanchorAfterBPMRemoval(prevBeatsByID: prevCalc.beatsByID, prevFirstID: prevFirstID)
            saveBPMDetect()
            markKeySoundsDirty()
        } else {
            bpmDetect.dropLastUndo()
        }
        return removed
    }

    /// すべての測定マーカーを一括削除する（専用 Undo で復元可能）。
    func clearAllBPMMarkers() {
        guard !bpmDetect.markers.isEmpty else { return }
        bpmDetect.pushUndo()
        bpmDetect.markers = []
        bpmDetect.selectedIDs = []
        bpmDetect.anchor = BPMDetectAnchor(.zero)
        saveBPMDetect()
        markKeySoundsDirty()
        showToast("すべての測定ノーツを削除しました")
    }

    /// 先頭マーカーが削除されたとき、新しく先頭になったマーカーが直前に持っていた Beat をアンカーへ引き継ぐ。
    private func reanchorAfterBPMRemoval(prevBeatsByID: [UUID: Beat], prevFirstID: UUID?) {
        if bpmDetect.markers.isEmpty {
            bpmDetect.anchor = BPMDetectAnchor(.zero)
            return
        }
        let newOrdered = BPMDetectCalculator.sortedMarkers(bpmDetect.markers)
        if let newFirst = newOrdered.first,
           let oldFirstID = prevFirstID,
           newFirst.id != oldFirstID,
           let prevBeat = prevBeatsByID[newFirst.id] {
            bpmDetect.anchor = BPMDetectAnchor(prevBeat)
        }
    }

    func beginBPMDetectSelectRange() {
        overlay.popup = .none
        tools.lassoPoints = []
        bpmDetect.rangeStartSec = nil
        bpmDetect.rangeEndSec = nil
        bpmDetect.tool = .selectRange
        showToast("範囲の始点と終点をタップしてください")
    }

    func toggleBPMDetectPreviewClick() {
        bpmDetect.previewClick.toggle()
        saveBPMDetect()
        markKeySoundsDirty()
    }

    func toggleBPMDetectSnapFirstMarker() {
        bpmDetect.snapFirstMarker.toggle()
        saveBPMDetect()
        showToast(
            bpmDetect.snapFirstMarker
                ? "1個目の既存BPM自動スナップ: ON"
                : "1個目の既存BPM自動スナップ: OFF (自由配置)"
        )
    }

    // MARK: アクティブマーカー・アクティブ区間・微調整・拍数変更・確定

    /// フローティングバーに表示する対象マーカー（選択中があればその最後、なければ現在時刻に最も近いマーカー）
    func bpmDetectFocusedMarker() -> (marker: BPMDetectMarker, beat: Beat, isFirst: Bool)? {
        let calc = bpmDetect.computed()
        guard let firstID = calc.ordered.first?.id else { return nil }
        if !bpmDetect.selectedIDs.isEmpty {
            if let lastSel = calc.ordered.last(where: { bpmDetect.selectedIDs.contains($0.id) }),
               let b = calc.beatsByID[lastSel.id] {
                return (lastSel, b, lastSel.id == firstID)
            }
        }
        let curMs = currentSec() * 1000.0
        if let nearest = calc.ordered.min(by: { abs($0.timeMs - curMs) < abs($1.timeMs - curMs) }),
           let b = calc.beatsByID[nearest.id] {
            return (nearest, b, nearest.id == firstID)
        }
        return nil
    }

    /// フローティングバーに表示・操作する対象区間
    func bpmDetectActiveSegment() -> BPMDetectSegment? {
        let calc = bpmDetect.computed()
        guard !calc.segments.isEmpty else { return nil }

        // 選択中マーカーがある場合：選択中の最後のマーカーを終点とする区間（1ノーツ目のみ選択中なら最初の区間）
        if !bpmDetect.selectedIDs.isEmpty {
            if let seg = calc.segments.last(where: { bpmDetect.selectedIDs.contains($0.toID) }) {
                return seg
            }
            if let seg = calc.segments.first(where: { bpmDetect.selectedIDs.contains($0.fromID) }) {
                return seg
            }
        }

        // 未選択時：現在再生位置が含まれる区間、なければ現在位置に最も近い区間
        let curMs = currentSec() * 1000.0
        if let containing = calc.segments.first(where: { curMs >= $0.fromMs && curMs <= $0.toMs }) {
            return containing
        }
        return calc.segments.min(by: {
            let m0 = ($0.fromMs + $0.toMs) * 0.5
            let m1 = ($1.fromMs + $1.toMs) * 0.5
            return abs(m0 - curMs) < abs(m1 - curMs)
        })
    }

    /// アクティブ区間の拍数文字列を更新する（"4", "1/2", "3/4", "1:1/4", "0.5" 等）
    @discardableResult
    func updateBPMDetectSegmentSpan(toMarkerID: UUID, spanText: String) -> Bool {
        let trimmed = spanText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard BPMBeatSpan.parse(trimmed) != nil else {
            showToast("拍数の形式が不正です (例: 4, 1/2, 3/4, 1:1/4)")
            return false
        }
        guard let idx = bpmDetect.markers.firstIndex(where: { $0.id == toMarkerID }) else { return false }
        bpmDetect.pushUndo()
        bpmDetect.markers[idx].beatsFromPrev = trimmed
        bpmDetect.defaultBeatsFromPrev = trimmed
        saveBPMDetect()
        markKeySoundsDirty()
        return true
    }

    /// 1個目の基準 Beat（アンカー）を手動変更する。
    @discardableResult
    func updateBPMDetectAnchorBeat(_ beatText: String) -> Bool {
        guard let parsed = BPMBeatSpan.parseAnchorBeat(beatText) else {
            showToast("基準Beatの形式が不正です (例: 0, 32, 16:1/2)")
            return false
        }
        bpmDetect.pushUndo()
        bpmDetect.anchor = BPMDetectAnchor(parsed)
        saveBPMDetect()
        markKeySoundsDirty()
        showToast("基準Beatを \(bpmDetect.anchor.beat.label) に設定しました")
        return true
    }

    /// フォーカス中マーカーの時刻を指定 ms だけ微調整する（±1ms / ±5ms）。
    @discardableResult
    func nudgeFocusedBPMMarker(_ deltaMs: Double) -> Bool {
        guard let focused = bpmDetectFocusedMarker() else { return false }
        return setBPMMarkerMs(focused.marker.id, rawMs: focused.marker.timeMs + deltaMs)
    }

    /// フォーカス中マーカーの時刻を直接 ms 指定で設定する。
    @discardableResult
    func setFocusedBPMMarkerMs(_ timeMs: Double) -> Bool {
        guard let focused = bpmDetectFocusedMarker() else { return false }
        return setBPMMarkerMs(focused.marker.id, rawMs: timeMs)
    }

    @discardableResult
    private func setBPMMarkerMs(_ markerID: UUID, rawMs: Double) -> Bool {
        guard rawMs.isFinite else { return false }
        guard let idx = bpmDetect.markers.firstIndex(where: { $0.id == markerID }) else { return false }
        let clamped = max(0.0, rawMs)
        bpmDetect.pushUndo()
        bpmDetect.markers[idx].timeMs = clamped
        bpmDetect.selectedIDs = [markerID]
        saveBPMDetect()
        markKeySoundsDirty()
        return true
    }

    /// 選択中（アクティブ）の1区間だけを `BPM list` へ確定反映する（メイン譜面の Undo 対応）。
    @discardableResult
    func commitSelectedBPMSegment(overrideBpm: Double? = nil) -> Bool {
        guard let seg = bpmDetectActiveSegment() else {
            showToast("測定ノーツを2つ以上置いてください")
            return false
        }
        let rawBpm = overrideBpm ?? seg.bpm
        guard let bpm = rawBpm, bpm.isFinite else {
            showToast("この区間のBPMを計算できません (時刻差や拍数を確認してください)")
            return false
        }
        let clamped = max(10.0, min(3000.0, bpm))
        addOrReplaceBPM(beat: seg.fromBeat, bpm: clamped)
        showToast(String(format: "%@ に %.3f BPM を反映しました", seg.fromBeat.label, clamped))
        return true
    }

    /// 有効な全区間をまとめて `BPM list` へ確定反映する（メイン譜面の1回の Undo で戻せる）。
    @discardableResult
    func commitAllBPMSegments(useRounded: Bool = false) -> Int {
        let calc = bpmDetect.computed()
        let valid = calc.segments.compactMap { seg -> (Beat, Double)? in
            guard var bpm = seg.bpm, bpm.isFinite, seg.fromBeat.value >= 0 else { return nil }
            if useRounded, let cand = BPMDetectCalculator.roundedCandidate(bpm) {
                bpm = cand.value
            }
            return (seg.fromBeat, max(10.0, min(3000.0, bpm)))
        }
        guard !valid.isEmpty else {
            showToast("反映できる有効な区間がありません")
            return 0
        }
        if isPlaying { pause() }
        document.mutate(recordUndo: true) { chart in
            for (beat, bpm) in valid {
                if let idx = chart.times.firstIndex(where: { $0.beat == beat }) {
                    chart.times[idx].bpm = bpm
                } else {
                    chart.times.append(TimePoint(beat: beat, bpm: bpm))
                }
            }
            chart.times.sort { $0.beat < $1.beat }
            return true
        }
        showToast("\(valid.count) 区間のBPMをBPM listへ反映しました")
        return valid.count
    }

    // MARK: マーカー追加 & レーンタッチ処理

    /// マーカーを追加する。`snapFirstMarker` が ON のときのみ、先頭マーカーを既存BPM＋オフセットへ自動スナップする。
    @discardableResult
    func addBPMDetectMarker(atSec rawSec: Double, rawX: Double) -> BPMDetectMarker {
        let clampedSec = max(0.0, rawSec)
        let snappedX = snapNote(centerX: rawX, widthUnits: widthUnits)
        let ordered = BPMDetectCalculator.sortedMarkers(bpmDetect.markers)
        let isFirstAnchor = ordered.isEmpty || (clampedSec * 1000.0 < ordered[0].timeMs - 1e-3)

        bpmDetect.pushUndo()
        let marker: BPMDetectMarker
        if isFirstAnchor && bpmDetect.snapFirstMarker {
            let snapped = BPMDetectCalculator.snapFirstMarker(
                timeSec: clampedSec,
                timeMap: timeMap,
                snapDen: snapDen
            )
            bpmDetect.anchor = BPMDetectAnchor(snapped.beat)
            marker = BPMDetectMarker(
                timeMs: snapped.timeMs,
                x: snappedX.x,
                w: snappedX.w,
                beatsFromPrev: bpmDetect.defaultBeatsFromPrev
            )
        } else {
            // 先頭配置時（初回、または既存1個目より前への自由配置時）は現在位置の最寄り Beat をアンカーにする
            if isFirstAnchor {
                let nearestBeat = Beat.nearest(max(0.0, timeMap.beat(atSec: clampedSec)), den: max(1, snapDen)).reduced
                if ordered.isEmpty || nearestBeat < bpmDetect.anchor.beat {
                    bpmDetect.anchor = BPMDetectAnchor(nearestBeat)
                }
            }
            marker = BPMDetectMarker(
                timeMs: clampedSec * 1000.0,
                x: snappedX.x,
                w: snappedX.w,
                beatsFromPrev: bpmDetect.defaultBeatsFromPrev
            )
        }
        bpmDetect.markers.append(marker)
        bpmDetect.selectedIDs = [marker.id]
        saveBPMDetect()
        markKeySoundsDirty()
        return marker
    }

    /// タップ位置にヒットする測定マーカーの ID を返す
    func hitBPMDetectMarker(at p: CGPoint, g: LaneGeo) -> UUID? {
        let scale = g.noteScale
        let compact = compactLayout
        let halfH = LaneRenderer.barHitHalfH * (compact ? 1.4 : 1.0) * scale
        let tolX: CGFloat = compact ? 12 : 8
        for m in bpmDetect.markers.reversed() {
            let lineY = g.py(m.timeSec)
            let cy = LaneRenderer.barCenterY(lineY: lineY, isWipe: false, scale: scale)
            if abs(p.y - cy) > halfH { continue }
            let halfW = max(12.0, CGFloat(Double(m.w) / 255.0) * g.trackW * 0.5)
            let cx = g.px(Double(m.x))
            if abs(p.x - cx) <= halfW + tolX {
                return m.id
            }
        }
        return nil
    }

    /// BPM特定モード中のレーンタッチ処理（Tap / Remove / Lasso / Time range）
    func bpmDetectLaneTouch(start: CGPoint, current: CGPoint, size: CGSize, phase: LanePhase) {
        let g = geo(size)
        if phase == .began {
            bpmDetect.selectionBeforeLaneTouch = bpmDetect.selectedIDs
        }
        switch bpmDetect.tool {
        case .lasso:
            bpmDetectLassoTouch(current: current, g: g, ended: phase == .ended)
        case .selectRange:
            if phase == .ended {
                bpmDetectRangeTap(at: current, g: g)
                bpmDetect.selectionBeforeLaneTouch = nil
            }
        case .remove:
            if phase == .ended {
                if let hitID = hitBPMDetectMarker(at: current, g: g) {
                    let prevCalc = bpmDetect.computed()
                    let prevFirstID = prevCalc.ordered.first?.id
                    bpmDetect.pushUndo()
                    bpmDetect.markers.removeAll { $0.id == hitID }
                    bpmDetect.selectedIDs.remove(hitID)
                    reanchorAfterBPMRemoval(prevBeatsByID: prevCalc.beatsByID, prevFirstID: prevFirstID)
                    saveBPMDetect()
                    markKeySoundsDirty()
                }
                bpmDetect.selectionBeforeLaneTouch = nil
            }
        case .note:
            bpmDetectNoteTouch(start: start, current: current, g: g, phase: phase)
        default:
            break
        }
    }

    private func bpmDetectNoteTouch(start: CGPoint, current: CGPoint, g: LaneGeo, phase: LanePhase) {
        switch phase {
        case .began:
            bpmDetect.dragMoved = false
            bpmDetect.dragTouchedID = nil
            bpmDetect.dragToggleOnTap = false
            bpmDetect.dragSnapshotPushed = false
            bpmDetect.dragOrigAnchor = bpmDetect.anchor
            bpmDetect.dragOrigScrollSec = bpmDetect.viewSec
            bpmDetect.moveTargets = []

            let ordered = BPMDetectCalculator.sortedMarkers(bpmDetect.markers)
            bpmDetect.dragOrigFirstID = ordered.first?.id

            if let hitID = hitBPMDetectMarker(at: start, g: g) {
                bpmDetect.dragTouchedID = hitID
                if bpmDetect.selectedIDs.contains(hitID) {
                    bpmDetect.dragToggleOnTap = true
                } else {
                    bpmDetect.selectedIDs = [hitID]
                }
                bpmDetect.dragMode = .moving
                bpmDetect.moveAnchorSec = g.beatOf(start.y)
                bpmDetect.moveAnchorX = g.xOf(start.x)
                bpmDetect.moveTargets = bpmDetect.markers.compactMap { m in
                    guard bpmDetect.selectedIDs.contains(m.id) else { return nil }
                    return (id: m.id, origMs: m.timeMs, origX: m.x, origW: m.w)
                }
            } else {
                // Note ツール選択中でも、空きタップは配置/解除、空きドラッグは上下スクロールに対応
                bpmDetect.dragMode = .pendingPanOrTap
            }

        case .changed:
            let dist = hypot(current.x - start.x, current.y - start.y)
            if dist > 6 { bpmDetect.dragMoved = true }

            if bpmDetect.dragMode == .pendingPanOrTap {
                guard bpmDetect.dragMoved else { return }
                if isPlaying { pause() }
                let dy = Double(current.y - start.y)
                setBPMDetectViewSec(bpmDetect.dragOrigScrollSec + dy / g.ppb)
                return
            }

            guard bpmDetect.dragMode == .moving, bpmDetect.dragMoved, !bpmDetect.moveTargets.isEmpty else { return }

            if !bpmDetect.dragSnapshotPushed {
                bpmDetect.pushUndo()
                bpmDetect.dragSnapshotPushed = true
            }

            let curSec = g.beatOf(current.y)
            let rawDeltaMs = (curSec - bpmDetect.moveAnchorSec) * 1000.0
            let rawDX = g.xOf(current.x) - bpmDetect.moveAnchorX
            let dx = Int(rawDX.rounded())

            // ドラッグ開始時の先頭マーカー ID に固定してスナップ（ドラッグ中の順序入れ替わりで暴走させない）
            var effectiveDeltaMs = rawDeltaMs
            if bpmDetect.snapFirstMarker,
               let firstID = bpmDetect.dragOrigFirstID,
               let anchorT = bpmDetect.moveTargets.first(where: { $0.id == firstID }) {
                let snapped = BPMDetectCalculator.snapFirstMarker(
                    timeSec: max(0.0, (anchorT.origMs + rawDeltaMs) / 1000.0),
                    timeMap: timeMap,
                    snapDen: snapDen
                )
                bpmDetect.anchor = BPMDetectAnchor(snapped.beat)
                effectiveDeltaMs = snapped.timeMs - anchorT.origMs
            }

            let minOrigMs = bpmDetect.moveTargets.map(\.origMs).min() ?? 0
            if minOrigMs + effectiveDeltaMs < 0 {
                effectiveDeltaMs = -minOrigMs
            }

            for t in bpmDetect.moveTargets {
                guard let idx = bpmDetect.markers.firstIndex(where: { $0.id == t.id }) else { continue }
                bpmDetect.markers[idx].timeMs = max(0.0, t.origMs + effectiveDeltaMs)
                let nextX: Int
                if gridAlign && gridLines >= 1 {
                    nextX = snapNote(centerX: Double(t.origX) + rawDX, widthUnits: t.origW).x
                } else {
                    nextX = laneFitted(t.origX + dx, width: t.origW)
                }
                bpmDetect.markers[idx].x = nextX
            }
            markKeySoundsDirty()

        case .ended:
            let mode = bpmDetect.dragMode
            let moved = bpmDetect.dragMoved
            let toggleOnTap = bpmDetect.dragToggleOnTap
            let touchedID = bpmDetect.dragTouchedID
            bpmDetect.resetTransientTools()

            if mode == .moving {
                if moved {
                    saveBPMDetect()
                    markKeySoundsDirty()
                } else if toggleOnTap, let id = touchedID {
                    bpmDetect.selectedIDs.remove(id)
                }
                return
            }

            if mode == .pendingPanOrTap && !moved {
                if !bpmDetect.selectedIDs.isEmpty {
                    bpmDetect.selectedIDs = []
                } else {
                    let sec = g.beatOf(current.y)
                    let x = g.xOf(current.x)
                    addBPMDetectMarker(atSec: sec, rawX: x)
                }
            }
        }
    }

    private func bpmDetectLassoTouch(current: CGPoint, g: LaneGeo, ended: Bool) {
        if !ended {
            if let last = tools.lassoPoints.last, hypot(current.x - last.x, current.y - last.y) < 3 {
                return
            }
            tools.lassoPoints.append(current)
            return
        }
        let poly = tools.lassoPoints
        tools.lassoPoints = []
        bpmDetect.selectionBeforeLaneTouch = nil
        if poly.count < 3 {
            if !bpmDetect.selectedIDs.isEmpty {
                bpmDetect.selectedIDs = []
                showToast("選択を解除しました")
            }
            return
        }
        var added = 0
        for m in bpmDetect.markers {
            let cy = LaneRenderer.barCenterY(lineY: g.py(m.timeSec), isWipe: false, scale: g.noteScale)
            let pt = CGPoint(x: g.px(Double(m.x)), y: cy)
            if Self.pointInPolygon(pt, polygon: poly) {
                if bpmDetect.selectedIDs.insert(m.id).inserted { added += 1 }
            }
        }
        if added > 0 {
            showToast("\(added) 個を選択に追加しました")
        }
    }

    private static func pointInPolygon(_ p: CGPoint, polygon: [CGPoint]) -> Bool {
        var inside = false
        var j = polygon.count - 1
        for i in 0..<polygon.count {
            let pi = polygon[i]
            let pj = polygon[j]
            if ((pi.y > p.y) != (pj.y > p.y)) &&
                (p.x < (pj.x - pi.x) * (p.y - pi.y) / (abs(pj.y - pi.y) > 1e-6 ? (pj.y - pi.y) : 1e-6) + pi.x) {
                inside.toggle()
            }
            j = i
        }
        return inside
    }

    private func bpmDetectRangeTap(at p: CGPoint, g: LaneGeo) {
        let sec = max(0.0, g.beatOf(p.y))
        if bpmDetect.rangeStartSec == nil {
            bpmDetect.rangeStartSec = sec
            bpmDetect.rangeEndSec = nil
            return
        }
        let s0 = bpmDetect.rangeStartSec!
        let lo = min(s0, sec)
        let hi = max(s0, sec)
        bpmDetect.rangeStartSec = lo
        bpmDetect.rangeEndSec = hi
        var ids = Set<UUID>()
        for m in bpmDetect.markers where m.timeSec >= lo - 1e-6 && m.timeSec <= hi + 1e-6 {
            ids.insert(m.id)
        }
        bpmDetect.selectedIDs = ids
        bpmDetect.rangeStartSec = nil
        bpmDetect.rangeEndSec = nil
        bpmDetect.tool = .unselected
        showToast("\(ids.count) 個の測定ノーツを選択しました")
    }

    // MARK: ノーツ幅スライダー連携（専用 Undo 対応）

    func bpmDetectWidthSliderBegan() {
        bpmDetectWidthSliderEnded()
        bpmDetect.widthUndoPushed = false
        bpmDetect.widthTargets = bpmDetect.markers.compactMap { m in
            guard bpmDetect.selectedIDs.contains(m.id) else { return nil }
            return (id: m.id, origX: m.x, origW: m.w)
        }
    }

    func bpmDetectWidthSliderMoved(_ v: Int) {
        widthUnits = v
        guard !bpmDetect.widthTargets.isEmpty else { return }
        let newW = snapWidth(v)
        if !bpmDetect.widthUndoPushed {
            bpmDetect.pushUndo()
            bpmDetect.widthUndoPushed = true
        }
        for t in bpmDetect.widthTargets {
            guard let idx = bpmDetect.markers.firstIndex(where: { $0.id == t.id }) else { continue }
            bpmDetect.markers[idx].w = newW
            if !allowNoteOverflow {
                bpmDetect.markers[idx].x = laneFitted(t.origX, width: newW)
            }
        }
    }

    func bpmDetectWidthSliderEnded() {
        let targets = bpmDetect.widthTargets
        let pushed = bpmDetect.widthUndoPushed
        bpmDetect.widthTargets = []
        bpmDetect.widthUndoPushed = false
        guard !targets.isEmpty else { return }

        var changed = false
        for t in targets {
            if let m = bpmDetect.markers.first(where: { $0.id == t.id }),
               (m.w != t.origW || m.x != t.origX) {
                changed = true
                break
            }
        }
        if changed {
            saveBPMDetect()
        } else if pushed {
            bpmDetect.dropLastUndo()
        }
    }

    // MARK: SEスケジュール用の発音時刻生成

    /// BPM特定モード中のノーツSE（＋仮クリックON時は仮拍SE）の発音時刻配列（秒）を生成する。
    /// 未選択時は全有効区間を連続スケジュールし、選択時は選択区間のみ（短い区間は4拍延長）スケジュールする。
    func bpmDetectKeySoundTimes() -> [Double] {
        var out: [Double] = []
        out.reserveCapacity(bpmDetect.markers.count + 128)
        for m in bpmDetect.markers {
            out.append(m.timeSec)
        }
        if bpmDetect.previewClick {
            let calc = bpmDetect.computed()
            if !bpmDetect.selectedIDs.isEmpty {
                if let activeSeg = bpmDetectActiveSegment(), let bpm = activeSeg.bpm, bpm > 0 {
                    let spb = 60.0 / bpm
                    let lo = max(0.0, activeSeg.fromMs / 1000.0)
                    let hi = max(activeSeg.toMs / 1000.0, lo + spb * 4.0)
                    out.append(contentsOf: activeSeg.previewBeatTimes(clampedTo: lo...hi, maxCount: 4096, allowStride: false))
                }
            } else {
                for (i, seg) in calc.segments.enumerated() {
                    guard let bpm = seg.bpm, bpm > 0 else { continue }
                    let spb = 60.0 / bpm
                    let lo = max(0.0, seg.fromMs / 1000.0)
                    let isLast = (i == calc.segments.count - 1)
                    let hi = isLast
                        ? max(seg.toMs / 1000.0, lo + spb * 4.0)
                        : seg.toMs / 1000.0
                    out.append(contentsOf: seg.previewBeatTimes(clampedTo: lo...hi, maxCount: 4096, allowStride: false))
                }
            }
        }
        return out
    }
}
