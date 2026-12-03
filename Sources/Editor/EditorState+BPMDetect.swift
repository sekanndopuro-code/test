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
        tools.editing = false
        tools.tool = .unselected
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
        if let saved = BPMDetectPersistence.load(for: document.mcURL, directory: directory) {
            bpmDetect.anchor = saved.anchor
            bpmDetect.markers = saved.markers
            bpmDetect.previewClick = saved.previewClick
            bpmDetect.selectedIDs = []
        } else {
            bpmDetect.anchor = BPMDetectAnchor(.zero)
            bpmDetect.markers = []
            bpmDetect.previewClick = false
            bpmDetect.selectedIDs = []
        }
    }

    /// 現在の BPM特定データをローカル補助ファイルへ保存する（.mc 本体は変更しない）。
    func saveBPMDetect(directory: URL? = nil) {
        let data = BPMDetectStoreData(
            anchor: bpmDetect.anchor,
            markers: bpmDetect.markers,
            previewClick: bpmDetect.previewClick
        )
        BPMDetectPersistence.save(data, for: document.mcURL, directory: directory)
    }

    /// 2本指ピンチ開始時に、進行中の単指タッチ（誤配置・途中ドラッグ）を元に戻してキャンセルする
    func cancelBPMDetectTouchForPinch() {
        if bpmDetect.dragMode == .moving && bpmDetect.dragMoved && !bpmDetect.moveTargets.isEmpty {
            for t in bpmDetect.moveTargets {
                if let idx = bpmDetect.markers.firstIndex(where: { $0.id == t.id }) {
                    bpmDetect.markers[idx].timeMs = t.origMs
                    bpmDetect.markers[idx].x = t.origX
                }
            }
            markKeySoundsDirty()
        }
        tools.lassoPoints = []
        bpmDetect.dragMode = .idle
        bpmDetect.dragMoved = false
        bpmDetect.dragTouchedID = nil
        bpmDetect.dragToggleOnTap = false
        bpmDetect.moveTargets = []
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

    // MARK: ツール切替・削除・仮クリック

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
        let before = bpmDetect.markers.count
        bpmDetect.markers.removeAll { ids.contains($0.id) }
        bpmDetect.selectedIDs = []
        let removed = before - bpmDetect.markers.count
        if removed > 0 {
            reanchorIfNeededAfterRemoval()
            saveBPMDetect()
            markKeySoundsDirty()
        }
        return removed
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

    // MARK: アクティブマーカー・アクティブ区間・拍数変更・確定

    /// フローティングバーに表示する対象マーカー（選択中があればその最後、なければ先頭/末尾）
    func bpmDetectFocusedMarker() -> (marker: BPMDetectMarker, beat: Beat)? {
        let calc = bpmDetect.computed()
        guard !calc.ordered.isEmpty else { return nil }
        if !bpmDetect.selectedIDs.isEmpty {
            if let lastSel = calc.ordered.last(where: { bpmDetect.selectedIDs.contains($0.id) }),
               let b = calc.beatsByID[lastSel.id] {
                return (lastSel, b)
            }
        }
        let curMs = currentSec() * 1000.0
        if let nearest = calc.ordered.min(by: { abs($0.timeMs - curMs) < abs($1.timeMs - curMs) }),
           let b = calc.beatsByID[nearest.id] {
            return (nearest, b)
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
        bpmDetect.markers[idx].beatsFromPrev = trimmed
        bpmDetect.defaultBeatsFromPrev = trimmed
        saveBPMDetect()
        markKeySoundsDirty()
        return true
    }

    /// 選択中（アクティブ）の1区間だけを `BPM list` へ確定反映する（Undo 対応）
    @discardableResult
    func commitSelectedBPMSegment() -> Bool {
        guard let seg = bpmDetectActiveSegment() else {
            showToast("測定ノーツを2つ以上置いてください")
            return false
        }
        guard let bpm = seg.bpm, bpm.isFinite else {
            showToast("この区間のBPMを計算できません (時刻差や拍数を確認してください)")
            return false
        }
        addOrReplaceBPM(beat: seg.fromBeat, bpm: bpm)
        showToast(String(format: "%@ に %.3f BPM を反映しました", seg.fromBeat.label, max(10, min(3000, bpm))))
        return true
    }

    /// 有効な全区間をまとめて `BPM list` へ確定反映する（1回の Undo で戻せる）
    @discardableResult
    func commitAllBPMSegments() -> Int {
        let calc = bpmDetect.computed()
        let valid = calc.segments.compactMap { seg -> (Beat, Double)? in
            guard let bpm = seg.bpm, bpm.isFinite, seg.fromBeat.value >= 0 else { return nil }
            return (seg.fromBeat, max(10, min(3000, bpm)))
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

    // MARK: 1ノーツ目スナップ & レーンタッチ処理

    private func reanchorIfNeededAfterRemoval() {
        // マーカーが空になったらアンカーを初期化
        if bpmDetect.markers.isEmpty {
            bpmDetect.anchor = BPMDetectAnchor(.zero)
        }
    }

    /// マーカーを追加する。最初の1ノーツ目（または既存先頭より前に置いた場合）は既存BPM＋オフセットに自動スナップする。
    @discardableResult
    func addBPMDetectMarker(atSec rawSec: Double, rawX: Double) -> BPMDetectMarker {
        let clampedSec = max(0.0, rawSec)
        let snappedX = snapNote(centerX: rawX, widthUnits: widthUnits)
        let ordered = BPMDetectCalculator.sortedMarkers(bpmDetect.markers)

        let isFirstAnchor = ordered.isEmpty || (clampedSec * 1000.0 < ordered[0].timeMs - 1e-3)
        let marker: BPMDetectMarker
        if isFirstAnchor {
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
        let halfH = LaneRenderer.barHitHalfH * scale
        for m in bpmDetect.markers.reversed() {
            let lineY = g.py(m.timeSec)
            let cy = LaneRenderer.barCenterY(lineY: lineY, isWipe: false, scale: scale)
            if abs(p.y - cy) > halfH { continue }
            let halfW = max(12.0, CGFloat(Double(m.w) / 255.0) * g.trackW * 0.5)
            let cx = g.px(Double(m.x))
            if abs(p.x - cx) <= halfW + 8 {
                return m.id
            }
        }
        return nil
    }

    /// BPM特定モード中のレーンタッチ処理（Tap / Remove / Lasso / Time range）
    func bpmDetectLaneTouch(start: CGPoint, current: CGPoint, size: CGSize, phase: LanePhase) {
        let g = geo(size)
        switch bpmDetect.tool {
        case .lasso:
            bpmDetectLassoTouch(current: current, g: g, ended: phase == .ended)
        case .selectRange:
            if phase == .ended {
                bpmDetectRangeTap(at: current, g: g)
            }
        case .remove:
            if phase == .ended, let hitID = hitBPMDetectMarker(at: current, g: g) {
                bpmDetect.markers.removeAll { $0.id == hitID }
                bpmDetect.selectedIDs.remove(hitID)
                reanchorIfNeededAfterRemoval()
                saveBPMDetect()
                markKeySoundsDirty()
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
            bpmDetect.moveTargets = []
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
                bpmDetect.dragMode = .pendingDeselect
            }

        case .changed:
            let dist = hypot(current.x - start.x, current.y - start.y)
            if dist > 6 { bpmDetect.dragMoved = true }
            guard bpmDetect.dragMode == .moving, bpmDetect.dragMoved, !bpmDetect.moveTargets.isEmpty else { return }

            let curSec = g.beatOf(current.y)
            let rawDeltaMs = (curSec - bpmDetect.moveAnchorSec) * 1000.0
            let rawDX = g.xOf(current.x) - bpmDetect.moveAnchorX
            let dx = Int(rawDX.rounded())

            // 先頭マーカー（アンカー）が移動対象に含まれる場合は既存BPM＋オフセットに揃える
            let ordered = BPMDetectCalculator.sortedMarkers(bpmDetect.markers)
            let firstID = ordered.first?.id
            let anchorTarget = bpmDetect.moveTargets.first(where: { $0.id == firstID })

            var effectiveDeltaMs = rawDeltaMs
            if let anchorT = anchorTarget {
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
            defer {
                bpmDetect.dragMode = .idle
                bpmDetect.dragMoved = false
                bpmDetect.dragTouchedID = nil
                bpmDetect.dragToggleOnTap = false
                bpmDetect.moveTargets = []
            }
            if bpmDetect.dragMode == .moving {
                if bpmDetect.dragMoved {
                    saveBPMDetect()
                    markKeySoundsDirty()
                } else if bpmDetect.dragToggleOnTap, let id = bpmDetect.dragTouchedID {
                    bpmDetect.selectedIDs.remove(id)
                }
                return
            }
            // 空きタップ: 選択があれば解除、なければ新規マーカーを配置
            if !bpmDetect.dragMoved {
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
                (p.x < (pj.x - pi.x) * (p.y - pi.y) / max(1e-6, (pj.y - pi.y)) + pi.x) {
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

    // MARK: ノーツ幅スライダー連携

    func bpmDetectWidthSliderBegan() {
        bpmDetect.widthTargets = bpmDetect.markers.compactMap { m in
            guard bpmDetect.selectedIDs.contains(m.id) else { return nil }
            return (id: m.id, origX: m.x, origW: m.w)
        }
    }

    func bpmDetectWidthSliderMoved(_ v: Int) {
        widthUnits = v
        guard !bpmDetect.widthTargets.isEmpty else { return }
        let newW = snapWidth(v)
        for t in bpmDetect.widthTargets {
            guard let idx = bpmDetect.markers.firstIndex(where: { $0.id == t.id }) else { continue }
            bpmDetect.markers[idx].w = newW
            if !allowNoteOverflow {
                bpmDetect.markers[idx].x = laneFitted(t.origX, width: newW)
            }
        }
    }

    func bpmDetectWidthSliderEnded() {
        if !bpmDetect.widthTargets.isEmpty {
            bpmDetect.widthTargets = []
            saveBPMDetect()
        }
    }

    // MARK: SEスケジュール用の発音時刻生成

    /// BPM特定モード中のノーツSE（＋仮クリックON時は仮拍SE）の発音時刻配列（秒）を生成する
    func bpmDetectKeySoundTimes() -> [Double] {
        var out: [Double] = []
        out.reserveCapacity(bpmDetect.markers.count + 64)
        for m in bpmDetect.markers {
            out.append(m.timeSec)
        }
        if bpmDetect.previewClick {
            let calc = bpmDetect.computed()
            let targets: [BPMDetectSegment]
            if let activeSeg = bpmDetectActiveSegment() {
                targets = [activeSeg]
            } else {
                targets = calc.segments
            }
            for seg in targets {
                guard let bpm = seg.bpm, bpm > 0 else { continue }
                let spb = 60.0 / bpm
                let lo = max(0.0, seg.fromMs / 1000.0)
                // 1拍未満の短い区間のときは後ろへ4拍ぶん延長して耳確認しやすくする
                let hi = max(seg.toMs / 1000.0, lo + spb * 4.0)
                out.append(contentsOf: seg.previewBeatTimes(clampedTo: lo...hi))
            }
        }
        return out
    }
}
