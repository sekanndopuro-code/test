import SwiftUI

// 編集ツール: 配置 / 削除 / 範囲コピー / 反転 / Slide<->Wipe / BPM / seg 編集

extension EditorState {

    // MARK: - スナップ

    func snapBeat(_ v: Double) -> Beat {
        Beat.nearest(clampToSongLength ? max(0, v) : v, den: snapDen)
    }

    /// 中心x(0...255)と幅から、保存用の (x, w) を決める。
    /// グリッド有効時 (本家と同じ): 幅は 1マスの整数倍 (255 が割り切れない分は四捨五入)。
    /// **ノーツの中心** を、いちばん近いグリッド線に合わせる。幅が偶数マスなら両端もグリッド線の上に来るが、
    /// 奇数マス (例: 32 Grid で 7マス) のときは、両端がマスの半分ずれる (中心がグリッド線の上、が本家の動き)。
    /// SETTING の「レーンからノーツをはみ出せる」(allowNoteOverflow) がオン: 制限は「**中心** が 0...255 の外に出ない」ことだけ。ノーツの端 (幅の半分) はレーンからはみ出してよい。
    /// オフ (初期値): ノーツの端もレーンの外枠から出さない。Grid align がオンでも、端が外枠を越えるときは
    ///   中心のグリッド吸着をやめて、端が外枠ぴったりになる位置に止める (端が収まるときは、今までどおり中心をグリッドに合わせる)
    func snapNote(centerX: Double, widthUnits wu: Int) -> (x: Int, w: Int) {
        if gridAlign && gridLines >= 1 {
            let n = gridLines
            let cell = 255.0 / Double(n)
            let cells = min(n, max(1, Int((Double(wu) / cell).rounded())))
            let w = max(1, Int((cell * Double(cells)).rounded()))
            // 中心にできるグリッド線は j = 0 ... n (番号は左端の線が 0)。幅は関係ない
            let j = max(0, min(n, Int((centerX / cell).rounded())))
            return (laneFitted(Int((cell * Double(j)).rounded()), width: w), w)
        } else {
            let w = max(1, min(255, wu))
            let cx = max(0, min(255, Int(centerX.rounded())))
            return (laneFitted(cx, width: w), w)
        }
    }

    /// 幅 w のノーツの端がレーン (0...255) に収まる、中心 x の範囲。端が外枠ぴったりになる位置が両端
    /// (幅が奇数のときは、整数の x では半分ずれるので、内側に寄せる側へ丸める。幅 255 だけは収まる位置が無いので 127...128)
    func laneCenterRange(width w: Int) -> ClosedRange<Int> {
        let lo = (max(1, min(255, w)) + 1) / 2          // ceil(w / 2)
        let hi = 255 - lo
        return lo <= hi ? lo...hi : hi...lo
    }

    /// 「はみ出せる」がオフのとき、中心 x を、端がレーンに収まる範囲へ止める。オンのときは何もしない
    func laneFitted(_ x: Int, width w: Int) -> Int {
        if allowNoteOverflow { return x }
        let r = laneCenterRange(width: w)
        return max(r.lowerBound, min(r.upperBound, x))
    }

    /// 始点の x (head) を、すべての点 (始点と seg。始点からの相対 x の範囲が relMin...relMax) の端がレーンに収まる範囲へ止める。
    /// origHead を渡すと、もともと範囲の外にあった側は、その位置まで (これ以上外へは行かせない) 許す。nil なら厳密に収める
    func laneFittedHead(_ head: Int, width w: Int, relMin: Int, relMax: Int, origHead: Int?) -> Int {
        let r = laneCenterRange(width: w)
        var minAbs = r.lowerBound               // 点の中心として許される左端 / 右端
        var maxAbs = r.upperBound
        if let o = origHead {
            minAbs = min(minAbs, o + relMin)
            maxAbs = max(maxAbs, o + relMax)
        }
        let lo = minAbs - relMin
        let hi = maxAbs - relMax
        if lo > hi {
            return min(max(0, (lo + hi) / 2), 255)
        }
        return max(lo, min(hi, head))
    }

    /// ノーツ (スライドなら seg を含む) の、始点からの相対 x の範囲
    private func segSpan(of n: Note) -> (min: Int, max: Int) {
        var lo = 0
        var hi = 0
        for s in n.segs {
            lo = min(lo, s.x)
            hi = max(hi, s.x)
        }
        return (lo, hi)
    }

    /// グリッド線 j 番 (左端の線が 0) の x 座標。snapNote で「置く」ときと同じ丸め方 (置いた座標と動かした座標が、必ず同じ値になる)
    func gridLineX(_ j: Int) -> Int {
        let cell = 255.0 / Double(max(1, gridLines))
        return Int((cell * Double(j)).rounded())
    }

    /// x にいちばん近いグリッド線の番号 (0 ... gridLines)
    func nearestGridIndex(_ x: Double) -> Int {
        let n = max(1, gridLines)
        let cell = 255.0 / Double(n)
        return min(n, max(0, Int((x / cell).rounded())))
    }

    // MARK: - Note ツール: 同じ拍のタップを避けて置く

    /// Note ツール (タップ) を置くとき、同じ拍にすでにあるタップと **一部でも被る** なら、1 マス空けて避けた中心 x を返す。
    /// - 被らなければ x をそのまま返す (近くにあっても、被っていなければ動かさない)
    /// - 避ける先は、いちばん近い置ける位置。左右が同じ距離なら、指を置いた側 (被った相手の中心から見て右か左か)。
    ///   グリッド有効時は、snapNote と同じくグリッド線の上
    /// - レーンの枠の中に空きを作れないときは nil (置かない)。枠は snapNote と同じ考え方で、
    ///   「はみ出せる」がオフなら端が 0...255 に収まること、オンなら中心が 0...255 にあること
    /// - 避ける相手は「同じ拍の、スライドでも wipe でもないタップ」(Review の数え方と同じ。端は x ± w / 2)
    /// - 「1 マス」は Grid lines の 1 マス = 255 ÷ Grid lines (Grid align がオフでも同じ)
    func tapXAvoidingOverlap(beat: Beat, x: Int, w: Int) -> Int? {
        let v = beat.value
        var list: [(l: Double, r: Double)] = []
        for i in notesOverlapping(lo: v - 1e-9, hi: v + 1e-9) {
            let e = chart.notes[i]
            if isNoteLocked(e.id) { continue }
            guard e.beat == beat, !e.isSlide, !e.isWipe else { continue }
            let h = Double(e.w) / 2
            list.append((Double(e.x) - h, Double(e.x) + h))
        }
        let taken = list
        let half = Double(w) / 2
        let myL = Double(x) - half
        let myR = Double(x) + half
        // 一部でも被っている相手 (端どうしが触れるだけで、面積が重ならないものは「被る」に入れない)
        guard let hit = taken.first(where: { myL < $0.r && myR > $0.l }) else { return x }

        let gridOn = gridAlign && gridLines >= 1
        let cell = 255.0 / Double(max(1, gridLines))
        // 空けるべき間隔 (レーンの座標)。グリッド有効時は、x と w を整数に丸めて保存するので、グリッド上でちょうど 1 マス空けても
        // 実際の間隔は最大 1.5 ほど縮む。その分だけ許す (ただし 1 は下回らない = Review の「近すぎ」(1 未満) に掛からない)
        let need = gridOn ? max(1.0, cell - min(1.5, cell * 0.4)) : max(1.0, cell)
        func isClear(_ cx: Int) -> Bool {
            let l = Double(cx) - half
            let r = Double(cx) + half
            return taken.allSatisfy { l - $0.r >= need || $0.l - r >= need }
        }
        let range: ClosedRange<Int> = allowNoteOverflow ? 0...255 : laneCenterRange(width: w)
        let rightFirst = Double(x) >= (hit.l + hit.r) / 2
        func nearest(in cs: [Int]) -> Int? {
            cs.filter { range.contains($0) && isClear($0) }.min { a, b in
                let da = abs(a - x)
                let db = abs(b - x)
                return da != db ? da < db : (rightFirst ? a > b : a < b)
            }
        }

        let centers: [Int] = gridOn ? (0...gridLines).map { gridLineX($0) } : Array(range)
        if let c = nearest(in: centers) { return c }
        // グリッド線の上には置けなくても、端が枠ぴったりの位置なら空きを作れることがある
        // (snapNote も、端が枠を越えるときは、グリッド吸着をやめて枠ぴったりに止める)
        if gridOn && !allowNoteOverflow { return nearest(in: [range.lowerBound, range.upperBound]) }
        return nil
    }

    // MARK: - レーン操作 (編集モード)

    func laneDrag(start: CGPoint, current: CGPoint, size: CGSize, ended: Bool) {
        if isPlaying {
            if ended { showToast("再生中は編集できません。停止してから操作してください") }
            return
        }
        let g = geo(size)
        let moved = dragMoved || hypot(current.x - start.x, current.y - start.y) > tapDragThreshold

        switch tool {
        case .unselected, .lasso, .plugin:
            break                           // LASSO は laneTouch の .lasso (lassoTouch)、操作型プラグインは .plugin (pluginTouch) が処理する

        case .order:
            if ended && !moved { orderTap(at: current, g: g) }     // 「順番に選択」: タップしたスライドに番号を付ける

        case .note, .wipe:
            if traceLayerActive { return }
            // 指を置いている間は何も描かない。指を離した時に初めてノーツが置かれる
            // tapDragThreshold 以上スワイプした場合は誤タップとみなし配置をキャンセルする
            if ended && !moved {
                let b = snapBeat(g.beatOf(current.y))
                let p = snapNote(centerX: g.xOf(current.x), widthUnits: widthUnits)
                var x = p.x
                if tool == .note {
                    // タップは、同じ拍のタップと一部でも被るなら、1 マス空けて避けて置く。枠の中に空きを作れないときは置かない
                    guard let ax = tapXAvoidingOverlap(beat: b, x: p.x, w: p.w) else { return }
                    x = ax
                }
                addNote(Note(beat: b, x: x, w: p.w, type: tool == .wipe ? 4 : nil))
            }

        case .slide:
            // ドラッグは使わない。1点ずつ、指を離した位置に置く (指を置いている間は何も描かない)
            // tapDragThreshold 以上スワイプした場合は配置をキャンセルする
            //   作成中でないとき: 1回目のタップ = 始点
            //   作成中のとき    : タップするたびに seg を足す (時系列の順でなくてよい)。
            //                     直前に置いた点 (終点) より前の時間 (始点より前 = beat がマイナスも) は、SETTING の「beatが時系列順でないsegを置くのを許可する」がオンのときだけ置ける。
            //                     オフのときは、終点より前の時間をタップすると「完」と同じ (seg の配置を終える)
            guard ended && !moved else { return }
            let b = snapBeat(g.beatOf(current.y))
            if let base = slideDraftBase(), let from = slideDraftLastPoint() {
                let p = snapNote(centerX: g.xOf(current.x), widthUnits: base.w)
                if !allowUnorderedSeg && b < from.beat {
                    finishSlide()
                } else {
                    appendDraftSeg(beat: b, x: p.x)
                }
            } else {
                let p = snapNote(centerX: g.xOf(current.x), widthUnits: widthUnits)
                slideDraft = SlideDraft(beat: b, x: p.x, w: p.w)
                showToast("始点を置きました。続けて seg をタップしてください (終わるときは「完」)")
            }

        case .remove:
            if ended && !moved {
                if let i = hitNote(at: current, g: g) {
                    removeTapped(note: i, at: current, g: g)
                }
            }

        case .selectRange:
            if ended && !moved {
                let b = snapBeat(g.beatOf(current.y))
                if rangeStart == nil || rangeEnd != nil {
                    rangeStart = b
                    rangeEnd = nil
                    stashedSelectedIDs.removeAll()
                    selectedIDs = []
                    showToast("始点を設定しました。終点をタップしてください")
                } else if let s = rangeStart {
                    let lo = min(s, b)
                    let hi = max(s, b)
                    rangeStart = lo
                    rangeEnd = hi
                    selectNotes(lo: lo, hi: hi)
                }
            }

        case .slideModify:
            // 点 (seg) のドラッグは beginTouch で .segDrag になるので、ここに来るのはタップだけ
            if ended && !moved {
                slideModifyTap(at: current, g: g)
            }

        case .addSegment:
            if ended && !moved {
                addSegmentTap(at: current, g: g)
            }
        }
    }

    // MARK: - レーン操作: 選択 / 移動 (Note・Wipe・Slide ツール選択中)

    /// 編集ツールを選んでいるとき、レーンに触れている間 LaneView から呼ばれる。
    /// - Note/Wipe/Slide: ノーツに触れたら選択(赤)。選択中のノーツに触れて動かすと、選択中の全ノーツが縦横に移動する。
    ///   ノーツの無い所に触れたら選択解除 (そのタッチでは配置しない)。何も選択していなければ従来どおり配置。
    /// - Remove / Select range / Slide modify: 従来どおり (laneDrag)
    func laneTouch(start: CGPoint, current: CGPoint, size: CGSize, phase: LanePhase) {
        if bpmDetect.active {
            bpmDetectLaneTouch(start: start, current: current, size: size, phase: phase)
            return
        }
        let g = geo(size)

        if phase == .began {
            if dragMode == .moving { finishMove() }      // 前のタッチが途中で途切れていた場合の保険
            if dragMode == .segDrag { finishSegDrag() }
            resetDragState()
            selectionBeforeLaneTouch = selectedIDs      // 2 本 / 3 本指のタップになったら、この選択へ戻す (cancelLaneTouchForMultiFinger)
            tools.modifySlideBeforeLaneTouch = modifySlideID
            if isPlaying {
                dragMode = .ignore
            } else {
                beginTouch(at: start, g: g)
            }
        }
        if dragMode == .idle { return }

        if hypot(current.x - start.x, current.y - start.y) > tapDragThreshold { dragMoved = true }

        if dragMode == .pendingMove && dragMoved {
            beginMove()
        }

        switch dragMode {
        case .moving:
            applyMove(start: start, current: current, g: g)
            if phase == .ended { finishMove() }
        case .pendingMove:
            // 動かさずに離した: 選択中のノーツだったなら、そのノーツだけ選択から外す
            if phase == .ended && dragToggleOnTap && !dragMoved, let id = dragTouchedID {
                stashedSelectedIDs.removeAll()
                selectedIDs.remove(id)
            }
        case .pendingDeselect:
            // 空きスペースへの単指タップ (10pt 未満で離した) のときだけ選択解除する。
            // 2 本 / 3 本指タップの 1 本目だった場合、触れた瞬間に選択が消えないようにする。
            if phase == .ended && !dragMoved {
                stashedSelectedIDs.removeAll()
                selectedIDs = []
            }
        case .segDrag:
            if dragMoved { dragSeg(current: current, g: g) }
            if phase == .ended {
                let wasSameSlideTap = !dragMoved
                    && segDragNoteID != nil
                    && segDragNoteID == tools.modifySlideBeforeLaneTouch
                finishSegDrag()
                if wasSameSlideTap {
                    switch tool {
                    case .slideModify: slideModifyTap(at: current, g: g)
                    case .addSegment:  addSegmentTap(at: current, g: g)
                    default: break
                    }
                }
            }
        case .lasso:
            lassoTouch(current: current, g: g, ended: phase == .ended)
        case .plugin:
            pluginTouch(start: start, current: current, g: g, phase: phase)
        case .place, .legacy:
            laneDrag(start: start, current: current, size: size, ended: phase == .ended)
        case .idle, .ignore:
            if phase == .ended && isPlaying { showToast("再生中は編集できません。停止してから操作してください") }
        }

        if phase == .ended { resetDragState() }
    }

    /// 2 本 / 3 本指のタップ (Undo / Redo) の途中だったとき、レーンに触れていた 1 本目の指の操作を取り消す。
    /// 指を離した (.ended) とき、laneTouch の代わりに呼ぶ。取り消せたら true (呼ぶ側は laneTouch(.ended) を呼ばない)。
    /// 置く・選択を変える・タップで消す、などは何もしないで、指を置いた直前の選択に戻す。
    /// すでに動かし始めたもの (ノーツの移動・seg のドラッグ・プラグイン) と、10pt 以上動いたタッチは、取り消さない (false)
    func cancelLaneTouchForMultiFinger() -> Bool {
        if bpmDetect.active {
            return cancelBPMDetectTouchForMultiFinger()
        }
        // すでにノーツ移動・seg 移動・プラグイン操作へ入っていなければ、
        // MultiFingerTapStateMachine (20pt 以内) との閾値差 (10pt) で復元漏れしないよう dragMoved に関わらず巻き戻す。
        switch dragMode {
        case .moving, .plugin:
            return false
        case .segDrag:
            if dragMoved || segDragUndoPushed { return false }
            modifyPoint = nil
            segDragNoteID = nil
            segDragOrig = nil
            segDragUndoPushed = false
            modifySlideID = tools.modifySlideBeforeLaneTouch
        case .idle:
            // アクティブなレーンタッチが無いときは、過去の古い selectionBeforeLaneTouch で
            // 現在の選択を上書きしてしまわないよう何もしない
            selectionBeforeLaneTouch = nil
            return true
        case .lasso:
            lassoPoints = []
        case .place, .ignore, .pendingMove, .pendingDeselect, .legacy:
            break
        }
        if let before = selectionBeforeLaneTouch, selectedIDs != before {
            selectedIDs = before
            pruneSelection(preserveInStash: true)
        }
        resetDragState()
        return true
    }

    private func resetDragState() {
        dragMode = .idle
        dragMoved = false
        dragTouchedID = nil
        dragToggleOnTap = false
        selectionBeforeLaneTouch = nil
        tools.modifySlideBeforeLaneTouch = nil
        moveTargets = []
    }

    /// 編集終了・再生開始・ツール切替時に進行中のドラッグと幅スライダーを確定・掃除する
    func flushActiveDragAndWidth() {
        holdCancel()
        if dragMode == .moving { finishMove() }
        if dragMode == .segDrag { finishSegDrag() }
        resetDragState()
        widthSliderEnded()
    }

    /// システムジェスチャー等で LaneView の DragGesture が onEnded 無しに中断されたときの安全な後始末
    func cancelInterruptedLaneTool() {
        holdCancel()
        if bpmDetect.active {
            bpmDetect.resetTransientTools()
            return
        }
        switch dragMode {
        case .moving:
            finishMove()
        case .segDrag:
            finishSegDrag()
        case .lasso:
            lassoPoints = []
        case .plugin, .place, .legacy, .pendingMove, .pendingDeselect, .idle, .ignore:
            break
        }
        resetDragState()
    }

    /// 指を置いた瞬間に、そのタッチが何をするのか決める
    private func beginTouch(at p: CGPoint, g: LaneGeo) {
        switch tool {
        case .note, .wipe, .slide:
            if tool == .slide && slideDraft != nil {
                dragMode = .place                   // スライド作成中は、どこをタップしても seg を置く (ノーツの選択・移動はしない)
            } else if let i = hitNote(at: p, g: g) {
                let id = chart.notes[i].id
                dragTouchedID = id
                if selectedIDs.contains(id) {
                    dragToggleOnTap = true          // 動かさず離したら、このノーツの選択を外す
                } else {
                    stashedSelectedIDs.removeAll()
                    selectedIDs.insert(id)          // 触れたノーツを選択に追加 (そのまま動かすこともできる)
                    dragToggleOnTap = false
                }
                dragMode = .pendingMove
            } else if !selectedIDs.isEmpty {
                dragMode = .pendingDeselect         // 離した時に単指タップなら選択解除 (2本指Undoで消さないため)
            } else {
                dragMode = .place
            }
        case .slideModify, .addSegment:
            // 始点または seg (点) に触れたら、そのスライドが選択状態になり、そのまま点を動かせる (先にスライドを選ぶ操作は要らない)。
            // 点はどのスライドのものでもよい。点以外はタップ (リボンで選択解除 / 別のスライドを選ぶ / seg を追加)
            if let (i, pt) = hitSegAny(at: p, g: g) {
                let n = chart.notes[i]
                if modifySlideID != n.id { selectModifySlide(n.id) }
                modifyPoint = pt                    // 掴んでいる点 (離すまで白い輪で目印)
                segDragNoteID = n.id
                segDragPoint = pt
                segDragOrig = SegDragSnapshot(headBeat: n.beat, headX: n.x, segs: n.segs)
                let ptX: Int
                let ptBeat: Double
                switch pt {
                case .head:
                    ptX = n.x
                    ptBeat = n.beat.value
                case .seg(let j):
                    let s = n.segs[j]
                    ptX = n.x + s.x
                    ptBeat = n.beat.value + s.beat.value
                }
                // 点の中心と指のずれを保つ (点が指の下に隠れても、触った瞬間に飛ばないように)
                segDragGrab = CGSize(width: g.px(Double(ptX)) - p.x,
                                     height: g.py(ptBeat) - p.y)
                segDragUndoPushed = false
                dragMode = .segDrag
            } else {
                dragMode = .legacy
            }
        case .lasso:
            lassoPoints = [p]                       // なぞり始め。ここから指を離すまでの線で範囲を囲む
            dragMode = .lasso
        case .remove, .selectRange, .order:
            dragMode = .legacy
        case .plugin:
            dragMode = .plugin
            pluginDragStarted = false
        case .unselected:
            dragMode = .ignore
        }
    }

    /// 通常タブで編集・削除・変形から保護されるノーツか（ロック中、または未解除のトレースホスト）
    func isNoteEditProtected(_ id: NoteID) -> Bool {
        isNoteLocked(id) || (!tools.traceLayerActive && isTraceHost(id))
    }

    /// 10pt 以上動かした時点で、移動を開始する (Undo は1回の移動につき1回分)
    private func beginMove() {
        var targets: [(index: Int, orig: Note)] = []
        var skippedHost = false
        for i in chart.notes.indices where selectedIDs.contains(chart.notes[i].id) {
            let id = chart.notes[i].id
            if isNoteLocked(id) { continue }
            if isNoteEditProtected(id) {
                skippedHost = true
                continue
            }
            targets.append((index: i, orig: chart.notes[i]))
        }
        guard let first = targets.first else {
            if skippedHost {
                showToast("ホスト登録中のスライドは移動できません（解除: More → Unset Trace Host）")
            }
            dragMode = .ignore
            return
        }
        var anchor = first.orig.beat
        if let id = dragTouchedID, let t = targets.first(where: { $0.orig.id == id }) {
            anchor = t.orig.beat
        }
        var minBeat = first.orig.beat
        var left = 255.0
        var right = 0.0
        for t in targets {
            let n = t.orig
            if n.beat < minBeat { minBeat = n.beat }
            for s in n.segs {
                let sb = n.beat + s.beat                    // seg は始点より前 (マイナス側) にもある
                if sb < minBeat { minBeat = sb }
            }
            var minX = n.x
            var maxX = n.x
            for s in n.segs {
                let sx = n.x + s.x
                minX = min(minX, sx)
                maxX = max(maxX, sx)
            }
            // 「はみ出せる」がオンなら、ノーツの端ではなく中心 (始点・seg の点) で数える。オフなら、ノーツの端 (中心 ± 幅の半分) で数える
            let half = allowNoteOverflow ? 0.0 : Double(n.w) / 2.0
            left = min(left, Double(minX) - half)
            right = max(right, Double(maxX) + half)
        }
        moveTargets = targets
        moveAnchorBeat = anchor
        moveMinBeat = minBeat
        moveLeftEdge = left
        moveRightEdge = right
        moveLastDelta = .zero
        moveLastDX = 0
        pushUndo()
        dragMode = .moving
    }

    /// 移動前の位置を基準に、指の移動量ぶんだけ動かす。
    /// 縦: 触れたノーツがスナップ(1/n拍)に乗るよう移動量を決め、選択中の全ノーツを同じ量だけ動かす (ノーツ同士の相対位置は保つ)。
    /// 横: グリッド有効時は、SETTING の「常にノーツの中心を合わせる」がオンなら、始点の中心だけを最寄りのグリッド線へ吸着 (seg は始点との相対位置を保つ。applyCenteredMove)。
    ///     オフなら、移動量をグリッド1マス単位に丸めた固定変位。どちらも x:0...255 から (いまより) はみ出さないように止める。
    private func applyMove(start: CGPoint, current: CGPoint, g: LaneGeo) {
        // 対象のノーツが入れ替わっていたら (別の指で Undo された等) 中止する
        for t in moveTargets {
            if t.index >= chart.notes.count || chart.notes[t.index].id != t.orig.id {
                dragMode = .ignore
                moveTargets = []
                return
            }
        }

        let rawBeats = Double(start.y - current.y) / g.ppb          // 上へ動かすほど後ろの拍
        var delta: Beat
        if resnapExistingNotes {
            // オン (以前の動き): 触れたノーツが、動かした先でいちばん近い 1/n 拍の線に乗る量を移動量にする
            delta = snapBeat(moveAnchorBeat.value + rawBeats) - moveAnchorBeat
        } else {
            // オフ (初期値): 指の移動量を 1/n 拍の整数倍に丸めるだけ (固定変位)。もともとの LFB からのズレは保たれる
            delta = Beat.nearest(rawBeats, den: snapDen)
        }
        if clampToSongLength && !(moveMinBeat < Beat.zero) && (moveMinBeat + delta) < Beat.zero {
            delta = Beat.zero - moveMinBeat                           // 制限オン時は 0拍より前へは行かせない
        }

        let rawX = g.xOf(current.x) - g.xOf(start.x)

        // Grid align + 「常にノーツの中心を合わせる」: ノーツごとに、動かした先でいちばん近いグリッド線へ中心を吸着させる
        // (固定変位ではないので、どの位置から動かしても、置いたときと同じ座標になる)
        if gridAlign && gridLines >= 1 && gridCenterAlign {
            applyCenteredMove(rawX: rawX, delta: delta)
            return
        }

        var dx = snapDeltaX(rawX)
        let minDX = min(0, Int(ceil(-moveLeftEdge)))
        let maxDX = max(0, Int(floor(255.0 - moveRightEdge)))
        dx = max(minDX, min(maxDX, dx))

        if delta == moveLastDelta && dx == moveLastDX { return }
        moveLastDelta = delta
        moveLastDX = dx
        let targets = moveTargets
        document.mutateNotesInPlace { notes in
            for t in targets {
                notes[t.index].beat = movedBeat(t.orig.beat, by: delta)
                notes[t.index].x = t.orig.x + dx
            }
        }
    }

    /// 動かす前の拍 orig を delta だけ動かした拍。
    /// 「再スナップする」がオフのときは、足した結果を約分する (例: 1/24 − 1/32 = 1/96 拍は [0,1,96]。1/96 を 1/32 ぶん上へ戻して 4/96 になったら [0,1,24] に直す)。
    /// 動かしていない (delta が 0) ときは、もとの書き方のまま。オンのときも、これまでどおり約分しない
    private func movedBeat(_ orig: Beat, by delta: Beat) -> Beat {
        if delta == .zero { return orig }
        let b = orig + delta
        if resnapExistingNotes { return b }
        return b.reduced
    }

    /// 中心をグリッド線に合わせる移動 (gridCenterAlign がオン)。
    /// グリッドに吸着させるのは **始点 (ノーツ本体) の中心だけ**。
    /// スライドの seg は吸着させず、始点との相対位置 (seg.x) をそのまま保つ (始点が動いたぶん、seg も同じだけ平行移動する)。
    /// 拍 (縦) の移動は、これまでどおり 1/n 拍の移動量を全ノーツ共通で足す
    private func applyCenteredMove(rawX: Double, delta: Beat) {
        moveLastDelta = delta
        moveLastDX = 0
        // currentNotes を mutateNotesInPlace 前に確実に解放し、in-place 更新時の不要な CoW コピーを防ぐ
        let updates: [(index: Int, beat: Beat, x: Int)] = {
            var list: [(index: Int, beat: Beat, x: Int)] = []
            list.reserveCapacity(moveTargets.count)
            let currentNotes = chart.notes
            for t in moveTargets {
                let orig = t.orig
                var head = centeredMoveX(from: orig.x, rawX: rawX, widthUnits: orig.w)
                if !allowNoteOverflow {
                    // はみ出せない設定: 端が外枠を越えるなら、中心のグリッド吸着より端を外枠に合わせることを優先する
                    let span = segSpan(of: orig)
                    head = laneFittedHead(head, width: orig.w, relMin: span.min, relMax: span.max, origHead: orig.x)
                } else if !orig.segs.isEmpty {
                    head = keepSegsInLane(head: head, orig: orig)
                }
                let newBeat = movedBeat(orig.beat, by: delta)
                let cur = currentNotes[t.index]
                if cur.beat == newBeat && cur.x == head { continue } // 前の指の位置と結果が同じなら、書き込まない (高密度のスライドでも軽いように)
                list.append((index: t.index, beat: newBeat, x: head))
            }
            return list
        }()
        if updates.isEmpty { return }
        document.mutateNotesInPlace { notes in
            for u in updates {
                notes[u.index].beat = u.beat
                notes[u.index].x = u.x
                // seg は始点からの相対値なので書き換えない (segs は動かす前のまま)
            }
        }
    }

    /// seg の中心が、動かす前よりレーン (0...255) の外へはみ出さないように、始点の x を止める。
    /// 止めるときも、始点はグリッド線の上に置く (範囲に収まる、いちばん近いグリッド線)。
    /// 範囲は snapNote / centeredMoveX と同じ (中心が 0...255 の中。幅は関係ない)。
    /// もともと範囲の外にある seg は、いまの位置までは許す
    private func keepSegsInLane(head: Int, orig: Note) -> Int {
        var relMin = 0
        var relMax = 0
        for s in orig.segs {
            relMin = min(relMin, s.x)
            relMax = max(relMax, s.x)
        }
        let n = max(1, gridLines)

        let minAbs = min(0, orig.x + relMin)     // 点の中心として許される左端 (もともと外なら、いまの位置まで)
        let maxAbs = max(255, orig.x + relMax)   // 同じく右端
        func fits(_ h: Int) -> Bool { h + relMin >= minAbs && h + relMax <= maxAbs }

        if fits(head) { return head }
        var idx = nearestGridIndex(Double(head))
        while idx > 0 && gridLineX(idx) + relMax > maxAbs { idx -= 1 }
        while idx < n && gridLineX(idx) + relMin < minAbs { idx += 1 }
        let h = gridLineX(idx)
        return fits(h) ? h : orig.x // どのグリッド線も収まらないとき (もともとグリッド外のスライド) は動かさない
    }

    /// 動かす前の中心 origX (絶対座標) を、指の移動量 rawX だけ動かした位置の、いちばん近いグリッド線の x にする。
    /// ・指がまだ横へ半マス分も動いていないあいだは、動かさない (縦にだけ動かしたとき、グリッドに乗っていないノーツの x が勝手にずれないように)
    /// ・**中心** がレーン (0...255) の外へ出る線は選ばない。ノーツの端 (幅の半分) のはみ出しは気にしない (幅は関係ない)
    private func centeredMoveX(from origX: Int, rawX: Double, widthUnits wu: Int) -> Int {
        let n = max(1, gridLines)
        let cell = 255.0 / Double(n)
        if abs(rawX) < cell / 2 { return origX }
        let idx = nearestGridIndex(Double(origX) + rawX)    // 0 ... n に収まる
        return gridLineX(idx)
    }

    private func snapDeltaX(_ raw: Double) -> Int {
        if gridAlign && gridLines >= 1 {
            let cell = 255.0 / Double(gridLines)
            return Int(((raw / cell).rounded() * cell).rounded())
        }
        return Int(raw.rounded())
    }

    private func finishMove() {
        var changed = !(moveLastDelta == .zero && moveLastDX == 0)
        if !changed {
            // 中心吸着の移動は moveLastDX を使わないので、動かす前と見比べる (横にだけ動いた場合もここで分かる)
            for t in moveTargets where t.index < chart.notes.count {
                let n = chart.notes[t.index]
                if n.x != t.orig.x || n.beat != t.orig.beat || n.segs.count != t.orig.segs.count {
                    changed = true
                    break
                }
                for k in n.segs.indices where n.segs[k].x != t.orig.segs[k].x { changed = true; break }
                if changed { break }
            }
        }
        moveTargets = []
        if changed {
            chartChanged()
        } else {
            dropLastUndo()                  // 元の位置に戻して離した → 何も変わっていないので Undo も積まない
        }
    }

    // MARK: - 幅スライダー → 選択中のノーツの幅

    /// 幅スライダーに指を置いた瞬間。選択中のノーツがあれば、その幅を変える準備をする
    func widthSliderBegan() {
        if bpmDetect.active {
            bpmDetectWidthSliderBegan()
            return
        }
        widthSliderEnded()                  // 前回が取り消されて終わっていなければ、ここで締める
        if selectedIDs.isEmpty { return }
        if isPlaying {
            showToast("再生中は選択中のノーツの幅を変えられません。停止してから操作してください")
            return
        }
        var skippedHost = false
        for i in chart.notes.indices where selectedIDs.contains(chart.notes[i].id) {
            let id = chart.notes[i].id
            if isNoteLocked(id) { continue }
            if isNoteEditProtected(id) {
                skippedHost = true
                continue
            }
            widthTargets.append((index: i, orig: chart.notes[i]))
        }
        if widthTargets.isEmpty && skippedHost {
            showToast("ホスト登録中のスライドは幅を変更できません（解除: More → Unset Trace Host）")
        }
    }

    /// 幅スライダーの値が変わったとき。選択中のノーツがあれば、その幅も同じ値にする
    func widthSliderMoved(_ v: Int) {
        if bpmDetect.active {
            bpmDetectWidthSliderMoved(v)
            return
        }
        widthUnits = v
        if widthTargets.isEmpty { return }
        // 対象のノーツが入れ替わっていたら (別の指で Undo された等) 中止する
        for t in widthTargets {
            if t.index >= chart.notes.count || chart.notes[t.index].id != t.orig.id {
                widthTargets = []
                widthUndoPushed = false
                return
            }
        }
        if !widthUndoPushed {
            pushUndo()                      // 変える前の状態を積む (指を離すまでの操作が Undo 1回分)
            widthUndoPushed = true
        }
        let targets = widthTargets
        document.mutateNotesInPlace { notes in
            for t in targets {
                notes[t.index] = resized(t.orig, widthUnits: v)
            }
        }
    }

    /// 幅スライダーから指を離した瞬間 (何度呼んでも安全)
    func widthSliderEnded() {
        if bpmDetect.active {
            bpmDetectWidthSliderEnded()
            return
        }
        let pushed = widthUndoPushed
        let targets = widthTargets
        widthTargets = []
        widthUndoPushed = false
        if pushed {
            var changed = false
            for t in targets where t.index < chart.notes.count {
                let n = chart.notes[t.index]
                if n.x != t.orig.x || n.w != t.orig.w { changed = true }
            }
            if changed {
                chartChanged()
            } else {
                dropLastUndo()              // 結局何も変わらなかった → Undo も積まない
            }
        }
    }

    /// ノーツの幅を wu にしたノーツを返す (元のノーツは変えない)。seg の相対位置は動かさない。
    /// 「はみ出せる」がオン: 位置 (x) も動かさない。左右の端が x:0...255 の枠からはみ出してもよい (譜面の表現としてよくある)。
    /// 「はみ出せる」がオフ: 広げた結果、端がレーンの外へ出るなら、端が外枠ぴったりになるまで始点の x を内側へずらす
    ///   (元の幅から計算し直すので、幅を戻せば位置も元に戻る)
    private func resized(_ orig: Note, widthUnits wu: Int) -> Note {
        var n = orig
        n.w = snapWidth(wu)
        if !allowNoteOverflow {
            let span = segSpan(of: orig)
            n.x = laneFittedHead(orig.x, width: n.w, relMin: span.min, relMax: span.max, origHead: nil)
        }
        return n
    }

    /// 幅だけを決める (位置は決めない)。グリッド有効時は、snapNote と同じく 1マスの整数倍に丸める
    func snapWidth(_ wu: Int) -> Int {
        if gridAlign && gridLines >= 1 {
            let cell = 255.0 / Double(gridLines)
            let cells = min(gridLines, max(1, Int((Double(wu) / cell).rounded())))
            return max(1, Int((cell * Double(cells)).rounded()))
        }
        return max(1, min(255, wu))
    }

    func toggleTool(_ t: EditTool) {
        if traceLayerActive && (t == .note || t == .wipe) {
            showToast("Trace タブではスライド系ツールのみ使用できます")
            return
        }
        tool = (tool == t) ? .unselected : t
    }

    /// EDIT の Remove ボタン。
    /// 選択中のノーツ (赤いノーツ) があれば、それをまとめて削除して、そのまま Remove ツール (タップで1個ずつ消す) に切り替える
    /// (Time range / LASSO などで範囲を選んで消したあと、続けて細かい消しゴム作業に移れる)。
    /// 何も選択していなければ、従来どおり Remove ツールの ON/OFF。
    /// Slide modify 中は、スライドを掴むと選択状態になるので、選択があっても Remove ツールに切り替えるだけにする
    /// (そのまま選択を削除すると、seg を消したいのにスライドごと消えてしまうため。切り替えると選択は外れる)
    func removeButtonTapped() {
        if selectedIDs.isEmpty || tool.isSlideEditTool {
            toggleTool(.remove)
        } else if removeSelected() {
            tool = .remove          // 削除したあとは、ツールも Remove に (選択は removeSelected で空になっている)
        }
    }

    /// 選択中のノーツをまとめて削除する。削除の処理を終えたら true (再生中で断ったときは false。選択は残す)
    @discardableResult
    func removeSelected() -> Bool {
        if isPlaying {
            showToast("再生中は編集できません。停止してから操作してください")
            return false
        }
        let hadProtectedHost = selectedIDs.contains { !isNoteLocked($0) && isNoteEditProtected($0) }
        let ids = selectedIDs.filter { !isNoteEditProtected($0) }
        let before = chart.notes.count
        if !chart.notes.contains(where: { ids.contains($0.id) }) {
            if hadProtectedHost {
                showToast("ホスト登録中のスライドは削除できません（解除: More → Unset Trace Host）")
                return false
            }
            selectedIDs = []
            return true
        }
        pushUndo()                                      // 1回の削除が Undo 1回分
        chart.notes.removeAll(where: { ids.contains($0.id) })
        let removed = before - chart.notes.count
        stashedSelectedIDs.removeAll()
        selectedIDs = []
        chartChanged()
        showToast("ノーツを \(removed) 個削除しました")
        return true
    }

    // MARK: - LASSO (なぞって囲んだ範囲のノーツを選択)

    /// LASSO ツールでレーンに触れている間の処理 (laneTouch から呼ばれる)。
    /// - なぞっている間: 指の軌跡を lassoPoints に溜める (Renderers.drawLasso が点線で描く)
    /// - 指を離したとき: 始点と終点を直線で結んで閉じ、中にあるノーツを **今の選択に追加** する
    ///   (レーンは LASSO 中は上下スライドできないので、帯・シークバーで動かしながら何回かに分けて囲める)
    /// - 10pt 以上動かさずに離した (タップ): ノーツの上なら、そのノーツの選択 ON/OFF。何も無い所なら全部の選択を解除
    func lassoTouch(current: CGPoint, g: LaneGeo, ended: Bool) {
        if !ended {
            if let last = lassoPoints.last, hypot(current.x - last.x, current.y - last.y) < 2 { return }
            lassoPoints.append(current)           // 2pt 未満の動きは捨てて、点が増えすぎないようにする
            return
        }
        let poly = lassoPoints
        lassoPoints = []
        if !dragMoved {
            lassoTap(at: current, g: g)
        } else {
            selectInLasso(poly, g: g)
        }
    }

    private func lassoTap(at p: CGPoint, g: LaneGeo) {
        stashedSelectedIDs.removeAll()
        if let i = hitNote(at: p, g: g) {
            let id = chart.notes[i].id
            if selectedIDs.contains(id) { selectedIDs.remove(id) } else { selectedIDs.insert(id) }
        } else if !selectedIDs.isEmpty {
            selectedIDs = []
        }
    }

    /// 囲んだ線 (画面座標) の中にあるノーツを、今の選択に追加する。
    /// 「中にある」の判定: タップ / ウィップは中心の点、スライドは始点か seg の点のどれかが中に入っていること。
    /// (スライド全体が選択される。リボンが線をまたいでいるだけでは選ばない)
    func selectInLasso(_ poly: [CGPoint], g: LaneGeo) {
        if poly.count < 3 {
            showToast("範囲内にノーツがありません")
            return
        }
        var minX = CGFloat.infinity, maxX = -CGFloat.infinity
        var minY = CGFloat.infinity, maxY = -CGFloat.infinity
        for q in poly {
            minX = min(minX, q.x); maxX = max(maxX, q.x)
            minY = min(minY, q.y); maxY = max(maxY, q.y)
        }
        let box = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)

        func inside(_ q: CGPoint) -> Bool {
            box.contains(q) && Self.windingContains(q, poly)     // 外接する四角で先にふるい落とす (点が多い譜面でも軽い)
        }

        var ids = selectedIDs
        var found = 0
        var added = 0
        let candIndices: [Int]
        if g.fx == nil && g.ppb.isFinite && g.ppb > 0 {
            let extraPx = Double(LaneRenderer.barTopReach(scale: g.noteScale)) + 8.0
            let bLo = g.beatOf(maxY + CGFloat(extraPx))
            let bHi = g.beatOf(minY - CGFloat(extraPx))
            candIndices = notesOverlapping(lo: min(bLo, bHi), hi: max(bLo, bHi))
        } else {
            candIndices = Array(chart.notes.indices)
        }
        let allNotes = chart.notes
        for idx in candIndices {
            let n = allNotes[idx]
            if isNoteLocked(n.id) { continue }
            // タップ / ウィップは、描かれている棒の真ん中 (「ノーツの縦幅」の倍率も反映) で判定する。スライドは始点の点の位置
            let yHead = n.isSlide
                ? g.py(n.beat.value)
                : LaneRenderer.barCenterY(lineY: g.py(n.beat.value), isWipe: n.isWipe, scale: g.noteScale)
            var hit = inside(CGPoint(x: g.px(Double(n.x)), y: yHead))
            if !hit {
                let sb = n.beat.value
                for s in n.segs where inside(CGPoint(x: g.px(Double(n.x + s.x)), y: g.py(sb + s.beat.value))) {
                    hit = true
                    break
                }
            }
            if !hit { continue }
            found += 1
            if ids.insert(n.id).inserted { added += 1 }
        }
        stashedSelectedIDs.removeAll()
        selectedIDs = ids
        if found == 0 {
            showToast("範囲内にノーツがありません")
        } else if added == 0 {
            showToast("範囲内のノーツはすべて選択済みです")
        } else {
            showToast("\(added) 個のノーツを選択に追加しました (選択中 \(ids.count) 個)")
        }
    }

    /// 点 p が多角形の内側か (巻き数が 0 でなければ内側)。
    /// 線が自分と交差しても (始点を少し行き過ぎて閉じた場合など)、囲んだ所はちゃんと内側になる
    static func windingContains(_ p: CGPoint, _ poly: [CGPoint]) -> Bool {
        var wn = 0
        var j = poly.count - 1
        for i in 0..<poly.count {
            let a = poly[j]
            let b = poly[i]
            let cross = (b.x - a.x) * (p.y - a.y) - (p.x - a.x) * (b.y - a.y)
            if a.y <= p.y {
                if b.y > p.y && cross > 0 { wn += 1 }
            } else if b.y <= p.y && cross < 0 {
                wn -= 1
            }
            j = i
        }
        return wn != 0
    }

    // MARK: - 長押しで選択解除 (ツール未選択のとき)

    /// ツール未選択のレーンに指を置いた瞬間に LaneView から呼ばれる。
    /// 選択中のノーツがあるときだけ、`holdDeselectSec` 秒後に選択を全部解除するタイマーを始める。
    /// 指が 10pt を超えて動いた / 離れた / ピンチが始まったときは `holdCancel` で取り消される (LaneView 側)
    func holdBegan() {
        holdCancel()
        if bpmDetect.active {
            if bpmDetect.selectedIDs.isEmpty { return }
        } else {
            if selectedIDs.isEmpty { return }
        }
        let w = DispatchWorkItem { [weak self] in
            self?.holdWork = nil
            self?.holdFired()
        }
        holdWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + holdDeselectSec, execute: w)
    }

    func holdCancel() {
        holdWork?.cancel()
        holdWork = nil
    }

    private func holdFired() {
        if bpmDetect.active {
            guard !laneToolActive, !bpmDetect.selectedIDs.isEmpty else { return }
            bpmDetect.selectedIDs = []
            showToast("選択を解除しました")
            return
        }
        // 押している間にツールを選んだ / 選択が無くなったときは何もしない
        guard !laneToolActive, !selectedIDs.isEmpty else { return }
        stashedSelectedIDs.removeAll()
        selectedIDs = []
        showToast("選択を解除しました")
    }

    /// レーンで編集ツール(配置/選択/削除など)を使う状態か。false のときは、上下スライドとピンチだけ
    /// (FX 表示のあいだは、見るだけなので、ツールを選んでいても false)
    var laneToolActive: Bool {
        if bpmDetect.active { return bpmDetect.tool != .unselected }
        return (editing || traceWipeMode) && tool != .unselected && !fxMode
    }

    // MARK: - 追加 / 削除

    func addNote(_ n: Note) {
        guard n.beat.value.isFinite else { return }
        if clampToSongLength && n.beat.value < 0 { return }
        var note = n
        note.layer = currentPlacementLayer
        // 同じ位置・同じ幅・同じ種類のタップがもうあれば置かない。全ノーツを調べず、同じ拍にあるものだけを調べる
        // (スライドは対象外。タップ / ウィップは、始点の拍だけの範囲を持つので、同じ拍で探すと見つかる)
        if note.segs.isEmpty {
            let v = note.beat.value
            for i in notesOverlapping(lo: v - 1e-9, hi: v + 1e-9) {
                let e = chart.notes[i]
                if isNoteLocked(e) { continue }
                if e.beat == note.beat && e.x == note.x && e.w == note.w && e.type == note.type && e.segs.isEmpty { return }
            }
        }
        pushUndo()
        chart.notes.append(note)
        chartChanged()
    }

    func hitNote(at p: CGPoint, g: LaneGeo) -> Int? {
        let ppb = g.ppb
        guard ppb.isFinite, ppb > 0 else {
            for i in chart.notes.indices.reversed() where !isNoteLocked(chart.notes[i].id) && noteHit(chart.notes[i], at: p, g: g) { return i }
            return nil
        }
        // 触れた高さの前後 (棒の持ち上げ・当たり判定の幅・点の半径を足した分) に掛かるノーツだけを調べる。
        // 重なっているときは、後ろにあるもの (上に描かれているもの) を優先する (以前と同じ)
        // 「ノーツの縦幅」を伸ばすと、棒の真ん中が上へ動き、当たり判定の幅も広がる。
        // 拍の線から触れた点までの最大の距離 = barLift + (棒の伸び) + 14 × 倍率。100% で 22pt、240% で約 50pt。余白込みで、倍率が 1 増えるごとに 20pt 広げる
        let b = g.beatOf(p.y)
        let compactExtra: Double = compactLayout ? 16.0 : 0.0
        let m = (32.0 + Double(LaneRenderer.barLift) + compactExtra + 20.0 * Double(g.noteScale - 1)) / ppb
        let allNotes = chart.notes
        for i in notesOverlapping(lo: b - m, hi: b + m).reversed() {
            if isNoteLocked(allNotes[i].id) { continue }
            if noteHit(allNotes[i], at: p, g: g, monotone: isNoteSegMonotone(at: i)) {
                return i
            }
        }
        return nil
    }

    /// 1つのノーツ (スライドはリボン・点を含む) の当たり判定 (ゼロアロケーション)。
    /// `monotone == true` かつ通常表示の大きいスライドは拍の二分探索で `p.y ± 16pt` 近傍の seg のみ O(log M) 走査する。
    func noteHit(_ n: Note, at p: CGPoint, g: LaneGeo, monotone: Bool = false) -> Bool {
        let sb = n.beat.value
        let y0 = g.py(sb)
        let cx = g.px(Double(n.x))
        // 幅が細いノーツ (幅 8 未満) でも触れるように、当たり判定だけは最低でも幅 8 として扱う (見た目の幅は変えない)
        let minHitW: CGFloat = 8
        let hw = max(CGFloat(n.w), minHitW) / 255.0 * g.trackW / 2.0
        // タップ / ウィップの棒は、拍の線より barLift だけ上に描かれる (LaneRenderer.barLift)。当たり判定も棒に合わせる。
        // SETTING の「ノーツの縦幅」(g.noteScale) は、棒の見た目と、この縦の当たり判定 (真ん中から上下に 14pt × 倍率) に掛かる。
        // 当たり判定の真ん中は、見た目の棒の真ん中 (LaneRenderer.barCenterY)。
        // スライドの始点には棒が無いので、点の位置 (拍の線の上) のまま、倍率も掛けない
        let compact = compactLayout
        let yBar = n.isSlide ? y0 : LaneRenderer.barCenterY(lineY: y0, isWipe: n.isWipe, scale: g.noteScale)
        let baseHalfY = n.isSlide ? LaneRenderer.barHitHalfH : LaneRenderer.barHitHalfH * g.noteScale
        let halfY = compact ? baseHalfY * 1.5 : baseHalfY
        let tolX: CGFloat = compact ? 12 : 6
        if abs(p.y - yBar) <= halfY && abs(p.x - cx) <= hw + tolX { return true }
        guard n.isSlide else { return false }

        let ribbonHW = compact ? hw + 6 : hw
        let dotR: CGFloat = compact ? 24.0 : 16.0
        let dotR2: CGFloat = dotR * dotR
        let dx0 = cx - p.x
        let dy0 = y0 - p.y
        if dx0 * dx0 + dy0 * dy0 < dotR2 { return true }

        let segs = n.segs
        let segCount = segs.count
        if segCount == 0 { return false }

        // 単調増加スライド + 通常表示: 二分探索で p.y ± dotR に掛かる最初の seg へ直接ジャンプ
        if monotone && g.fx == nil && g.ppb.isFinite && g.ppb > 0 && segCount > 16 {
            let bLo = g.beatOf(p.y + dotR)
            let bHi = g.beatOf(p.y - dotR)
            var lo = 0
            var hi = segCount
            while lo < hi {
                let mid = (lo + hi) >> 1
                if sb + segs[mid].beat.value < bLo { lo = mid + 1 } else { hi = mid }
            }
            var prevB: Double
            var prevX: CGFloat
            var prevY: CGFloat
            if lo == 0 {
                prevB = sb
                prevX = cx
                prevY = y0
            } else {
                let ps = segs[lo - 1]
                prevB = sb + ps.beat.value
                prevX = g.px(Double(n.x + ps.x))
                prevY = g.py(prevB)
            }
            var k = lo
            while k < segCount {
                let s = segs[k]
                let curB = sb + s.beat.value
                let curX = g.px(Double(n.x + s.x))
                let curY = g.py(curB)
                if abs(curY - prevY) < 1e-3 {
                    let minX = min(prevX, curX) - ribbonHW
                    let maxX = max(prevX, curX) + ribbonHW
                    if p.x >= minX && p.x <= maxX && abs(p.y - prevY) <= halfY { return true }
                } else if Self.pointInHorizontalTrapezoid(p: p, ax: prevX, ay: prevY, bx: curX, by: curY, hw: ribbonHW) {
                    return true
                }
                let ddx = curX - p.x
                let ddy = curY - p.y
                if ddx * ddx + ddy * ddy < dotR2 { return true }
                if prevB > bHi { break }
                prevB = curB
                prevX = curX
                prevY = curY
                k += 1
            }
            return false
        }

        // 非単調または小規模スライド: ヒープ確保ゼロのインプレース走査
        var prevX = cx
        var prevY = y0
        for s in segs {
            let curX = g.px(Double(n.x + s.x))
            let curY = g.py(sb + s.beat.value)
            if abs(curY - prevY) < 1e-3 {
                let minX = min(prevX, curX) - ribbonHW
                let maxX = max(prevX, curX) + ribbonHW
                if p.x >= minX && p.x <= maxX && abs(p.y - prevY) <= halfY { return true }
            } else if Self.pointInHorizontalTrapezoid(p: p, ax: prevX, ay: prevY, bx: curX, by: curY, hw: ribbonHW) {
                return true
            }
            let ddx = curX - p.x
            let ddy = curY - p.y
            if ddx * ddx + ddy * ddy < dotR2 { return true }
            prevX = curX
            prevY = curY
        }
        return false
    }

    /// 水平な上底・下底を持つリボンの台形 `(ax ± hw, ay) - (bx ± hw, by)` の内包判定 (ヒープ確保 0・4 スカラー演算)。
    @inline(__always)
    static func pointInHorizontalTrapezoid(p: CGPoint, ax: CGFloat, ay: CGFloat, bx: CGFloat, by: CGFloat, hw: CGFloat) -> Bool {
        let dy = by - ay
        if dy == 0 { return false }
        let loY = ay < by ? ay : by
        let hiY = ay < by ? by : ay
        guard p.y >= loY && p.y <= hiY else { return false }
        let t = (p.y - ay) / dy
        let cx = ax + (bx - ax) * t
        return abs(p.x - cx) <= hw
    }

    static func pointInPolygon(_ p: CGPoint, _ poly: [CGPoint]) -> Bool {
        var inside = false
        var j = poly.count - 1
        for i in 0..<poly.count {
            let a = poly[i]
            let b = poly[j]
            if (a.y > p.y) != (b.y > p.y) {
                let t = (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x
                if p.x < t { inside.toggle() }
            }
            j = i
        }
        return inside
    }

    // MARK: - 選択 / コピー / ペースト / 反転 / 変換
    // Copy・Flip・Slide to Wipe・Wipe to Slide はすべて「選択状態のノーツ (selectedIDs)」が対象。
    // 選択は、ノーツに触れる (Note / Wipe / Slide ツール) か、Time range で作る。

    /// 選択中のノーツの添字 (譜面上の並び順)
    private func selectedIndices() -> [Int] {
        if selectedIDs.isEmpty { return [] }
        return chart.notes.indices.filter { !isNoteLocked(chart.notes[$0].id) && selectedIDs.contains(chart.notes[$0].id) }
    }

    /// Time range: 始点〜終点の拍 (両端を含む) にあるノーツを選択状態にする (ノーツの先頭の拍で判定)
    func selectNotes(lo: Beat, hi: Beat) {
        var ids = Set<NoteID>()
        let allNotes = chart.notes
        for i in notesOverlapping(lo: lo.value - 1e-9, hi: hi.value + 1e-9) {
            let n = allNotes[i]
            if isNoteLocked(n.id) { continue }
            if n.beat >= lo && n.beat <= hi {
                ids.insert(n.id)
            }
        }
        stashedSelectedIDs.removeAll()
        selectedIDs = ids
        showToast(ids.isEmpty ? "範囲内にノーツがありません" : "\(ids.count) 個のノーツを選択しました")
    }

    /// Time range ツールを始める (始点 → 終点の順にレーンをタップ)
    func beginSelectRange() {
        if !traceWipeMode { editing = true }
        tool = .selectRange
        rangeStart = nil
        rangeEnd = nil
        showToast("範囲の始点の拍をタップしてください")
    }

    /// Copy: 選択中のノーツを保存する。いちばん前のノーツの拍を 0 とした相対位置で持つ
    func copySelection() {
        let idx = selectedIndices()
        if idx.isEmpty {
            showToast("コピーするノーツが選択されていません")
            return
        }
        var base = chart.notes[idx[0]].beat
        for i in idx where chart.notes[i].beat < base {
            base = chart.notes[i].beat
        }
        // SETTING の「time rangeを用いたコピペで…」がオンで、Time range の始点・終点が出ているときは、基準を「範囲の始点の拍」にする。
        // Paste したとき、範囲の始点が再生ラインに来て、最初のノーツまでの縦のズレ (LFB に乗っていない分も) が保たれる。
        // 範囲の始点より前にノーツがある (= 範囲で選んだ状態ではない) ときは、これまでどおり最初のノーツが基準
        var keptRangeOffset = false
        if copyKeepsRangeOffset, let s = rangeStart, rangeEnd != nil, !(base < s) {
            keptRangeOffset = base != s
            base = s
        }
        var list: [Note] = []
        for i in idx {
            var m = chart.notes[i]
            m.beat = m.beat - base
            list.append(m)
        }
        clip = list
        showToast(keptRangeOffset
                  ? "\(list.count) 個のノーツをコピーしました (範囲の始点からのズレも保存)"
                  : "\(list.count) 個のノーツをコピーしました")
    }

    /// Paste: 保存したノーツを、表示中の位置 (再生ライン) にいちばん前のノーツが来るように貼り付ける。
    /// (SETTING の「time rangeを用いたコピペで…」をオンにして Copy したものは、Time range の始点が再生ラインに来る。始点から最初のノーツまでのズレも保たれる)
    /// 貼り付けたノーツは選択状態になるので、そのまま触って動かせる
    func paste() {
        if isPlaying { pause() }
        if clip.isEmpty {
            showToast("コピーされたノーツがありません")
            return
        }
        let source: [Note]
        if traceWipeMode {
            source = clip.filter { $0.isWipe && !$0.isSlide }
        } else if traceLayerActive {
            source = clip.filter { $0.isSlide }
        } else {
            source = clip
        }
        if source.isEmpty {
            showToast(traceLayerActive
                      ? "Trace タブではスライド以外のノーツを貼り付けできません"
                      : "トレースモード中はワイプ以外のノーツを貼り付けできません")
            return
        }
        let base = snapBeat(currentBeat())
        pushUndo()
        var pasted = Set<NoteID>()
        pasted.reserveCapacity(source.count)
        var newNotes: [Note] = []
        newNotes.reserveCapacity(source.count)
        let targetLayer = currentPlacementLayer
        for n in source {
            var m = n
            m.beat = base + n.beat
            m.id = NoteIDGen.next()          // 元のノーツと同じ id にならないように付け直す
            m.layer = targetLayer            // 貼り付け先は現在のアクティブレイヤー
            pasted.insert(m.id)
            newNotes.append(m)
        }
        document.mutateNotesInPlace { $0.append(contentsOf: newNotes) }
        stashedSelectedIDs.removeAll()
        selectedIDs = pasted
        chartChanged()
        if traceWipeMode && source.count < clip.count {
            showToast("ワイプ \(source.count) 個のみ貼り付けました")
        } else if traceLayerActive && source.count < clip.count {
            showToast("スライド \(source.count) 本のみ貼り付けました")
        } else {
            showToast("\(source.count) 個を貼り付けました")
        }
    }

    /// x がグリッド線の上にあるか (gridLineX と同じ丸め方で比べる)
    private func isOnGridLine(_ x: Int) -> Bool {
        gridLineX(nearestGridIndex(Double(x))) == x
    }

    /// レーンの真ん中 (x=127.5) を軸にした、中心 x の左右反転。
    /// レーンは x=0...255 なので、鏡の軸は 127.5 (x' = 255 - x)。以前は 127 (254 - x) を軸にしていて、反転後が 1 ずれていた。
    /// onGrid (選んだ点がすべてグリッド線の上にあるとき) は、反転後も **グリッド線 (j → gridLines - j) の上** に置く
    /// (255 - x の丸めで、線から 1 ずれることがないように。gridLineX は「置く」「動かす」ときと同じ丸め方)。
    /// onGrid でないときは、そのまま 255 - x
    private func flippedX(_ x: Int, onGrid: Bool) -> Int {
        if onGrid {
            return gridLineX(gridLines - nearestGridIndex(Double(x)))
        }
        return 255 - x
    }

    /// レーンの真ん中 (x=127.5) を軸に左右反転。選択中のノーツだけが対象。
    /// 選択が無いときは何もしない (全ノーツの反転は、大きい譜面で処理落ちするため行わない)。
    /// スライドは、始点と各 seg の中心を1点ずつ反転して、seg の相対 x を入れ直す。
    ///
    /// グリッド線に合わせて反転するのは、**選んだ点 (始点と seg) がすべてグリッド線の上にあるとき** だけ。
    /// 1 点でも線から外れていれば (プラグインが 1px 刻みで置いたスライド / ウィップなど)、全部 255 - x の純粋な鏡像にする。
    /// 点ごとに決めていると、1px 刻みの列のうち、たまたま線の上にあった 1 点 (レーン中央の x=128 など) だけが
    /// 「線の鏡像」へ飛んで、鏡像から 1 ずれていた (グリッド線が 127.5 のような半端な位置にあるため)
    func flipHorizontal() {
        if isPlaying { pause() }
        let rawTargets = selectedIndices()
        let targets = rawTargets.filter { !isNoteEditProtected(chart.notes[$0].id) }
        if targets.isEmpty {
            if !rawTargets.isEmpty {
                showToast("ホスト登録中のスライドは反転できません（解除: More → Unset Trace Host）")
            } else {
                showToast("ノーツが選択されていません。反転するノーツを選択してください")
            }
            return
        }
        var onGrid = gridAlign && gridLines >= 1
        if onGrid {
            search: for i in targets {
                let n = chart.notes[i]
                if !isOnGridLine(n.x) { onGrid = false; break search }
                for s in n.segs where !isOnGridLine(n.x + s.x) { onGrid = false; break search }
            }
        }
        pushUndo()
        document.mutateNotesInPlace { notes in
            for i in targets {
                let headX = notes[i].x
                let newHead = flippedX(headX, onGrid: onGrid)
                for j in notes[i].segs.indices {
                    let absX = headX + notes[i].segs[j].x      // seg の絶対 x (seg.x は始点からの相対値)
                    notes[i].segs[j].x = flippedX(absX, onGrid: onGrid) - newHead
                }
                notes[i].x = newHead
            }
        }
        chartChanged()
    }

    /// 選択中のスライドを Wipe に変換する (変換後の Wipe は選択状態)
    func slideToWipe() {
        if traceWipeMode {
            showToast("トレースモード中は使用できません")
            return
        }
        if traceLayerActive {
            showToast("Trace タブでは使用できません")
            return
        }
        if isPlaying { pause() }
        let r = selectedIndices()
        if r.isEmpty {
            showToast("先にノーツを選択してください (Time range で範囲選択もできます)")
            return
        }
        let allSlides = r.filter { chart.notes[$0].isSlide }
        let slides = allSlides.filter { !isNoteEditProtected(chart.notes[$0].id) }
        if slides.isEmpty {
            if !allSlides.isEmpty {
                showToast("ホスト登録中のスライドは変換できません（解除: More → Unset Trace Host）")
            } else {
                showToast("選択中のノーツにスライドがありません")
            }
            return
        }
        pushUndo()
        var created: [Note] = []
        for i in slides {
            let n = chart.notes[i]
            created.append(Note(beat: n.beat, x: n.x, w: n.w, type: 4, layer: n.layer))
            for s in n.segs {
                created.append(Note(beat: n.beat + s.beat, x: max(0, min(255, n.x + s.x)), w: n.w, type: 4, layer: n.layer))
            }
        }
        for i in slides.sorted(by: >) { chart.notes.remove(at: i) }
        chart.notes.append(contentsOf: created)
        for n in created { selectedIDs.insert(n.id) }      // 消えたスライドの分は chartChanged の中で選択から外れる
        chartChanged()
        showToast("\(slides.count) 個のスライドをWipeに変換しました")
    }

    /// 選択中の Wipe を、時間順に1本のスライドにつなぐ (変換後のスライドは選択状態)
    func wipeToSlide() {
        if traceWipeMode {
            showToast("トレースモード中は使用できません")
            return
        }
        if traceLayerActive {
            showToast("Trace タブでは使用できません")
            return
        }
        if isPlaying { pause() }
        let r = selectedIndices()
        if r.isEmpty {
            showToast("先にノーツを選択してください (Time range で範囲選択もできます)")
            return
        }
        let wipes = r.filter { chart.notes[$0].isWipe && !chart.notes[$0].isSlide }
        if wipes.count < 2 {
            showToast("選択中のWipeが2個以上必要です")
            return
        }
        let sorted = wipes.sorted { chart.notes[$0].beat < chart.notes[$1].beat }
        let first = chart.notes[sorted[0]]
        var segs: [Seg] = []
        for i in sorted.dropFirst() {
            let n = chart.notes[i]
            segs.append(Seg(beat: n.beat - first.beat, x: n.x - first.x))
        }
        pushUndo()
        let slide = Note(beat: first.beat, x: first.x, w: first.w, type: nil, segs: segs, layer: first.layer)
        for i in wipes.sorted(by: >) { chart.notes.remove(at: i) }
        chart.notes.append(slide)
        selectedIDs.insert(slide.id)                       // 消えたWipeの分は chartChanged の中で選択から外れる
        chartChanged()
        showToast("Wipe \(wipes.count) 個を1本のスライドにしました")
    }

    // MARK: - スライド作成 (Slide ツール。タップだけで作る)

    /// 作成中のスライドが、譜面に入っている位置 (最初の seg を置く前は nil)
    func slideDraftIndex() -> Int? {
        guard let d = slideDraft else { return nil }
        return indexOfNote(id: d.noteID)
    }

    /// 作成中のスライドの始点 (絶対位置) と幅。作成中でなければ nil
    func slideDraftBase() -> (beat: Beat, x: Int, w: Int)? {
        guard let d = slideDraft else { return nil }
        if let i = slideDraftIndex() {
            let n = chart.notes[i]
            return (n.beat, n.x, n.w)
        }
        return (d.beat, d.x, d.w)
    }

    /// 作成中のスライドの「いちばん最後に置いた点」(絶対位置)。seg がまだ無ければ始点
    func slideDraftLastPoint() -> (beat: Beat, x: Int)? {
        guard let base = slideDraftBase() else { return nil }
        if let i = slideDraftIndex(), let last = chart.notes[i].segs.last {
            return (base.beat + last.beat, base.x + last.x)
        }
        return (base.beat, base.x)
    }

    /// seg を 1 つ、最後に足す。置いた順がそのまま seg の順番になる (時系列で並べ替えない)。
    /// beat / x は始点からの相対値。始点より前なら beat は負になり、保存のときは [-12, 2, 4] のように整数部にマイナスがつく (Beat.json)
    private func appendDraftSeg(beat b: Beat, x: Int) {
        guard let d = slideDraft, let base = slideDraftBase(), let last = slideDraftLastPoint() else { return }
        if b == last.beat && x == last.x {
            showToast("直前の点と同じ位置です")
            return
        }
        let seg = Seg(beat: b - base.beat, x: x - base.x)
        if let i = slideDraftIndex() {
            guard !isNoteEditProtected(chart.notes[i].id) else {
                slideDraft = nil
                return
            }
            pushUndo()
            chart.notes[i].segs.append(seg)
        } else {
            pushUndo()
            var n = Note(beat: base.beat, x: base.x, w: base.w, type: nil, segs: [seg], layer: currentPlacementLayer)
            n.id = d.noteID
            chart.notes.append(n)
        }
        chartChanged()
    }

    /// 「完」: 1つの始点に対する seg の配置を終わる (Slide ツールのまま。次のタップから新しい始点)
    func finishSlide() {
        guard slideDraft != nil else { return }
        let count = slideDraftIndex().map { chart.notes[$0].segs.count } ?? 0
        slideDraft = nil
        if count == 0 {
            showToast("seg が無いので、始点を取り消しました")
        } else {
            showToast("スライドを作成しました (seg \(count) 個)")
        }
    }

    // MARK: - Slide modify (レーン上の操作)
    // 上の窓は無い。レーンで直接 seg を編集する (本家と同じ)。
    //   seg (点) を掴む            → 掴んだ点があるスライドが選択状態になり、そのまま動かせる (スライドを先に選ぶ必要はない)
    //                               動かせるのは横 (x) だけ。縦 (時間) にも動かすには SETTING の「allowSegVerticalMove」をオン
    //                               ドラッグ1回が Undo 1回分
    //   選択中のスライドの上 (始点・リボン・点のどこでも) をタップ → 選択を外す
    //   別のスライドの本体をタップ    → そのスライドを選ぶ
    //   選択中のスライドで、それ以外の空きをタップ → そのスライドの最後に seg を追加
    //                               (Slide ツールと同じく、置いた順が seg の順番。SETTING の「時系列順でないsegを許可」がオフのときは、
    //                                終点の seg より前の時間をタップしても、seg は足さずに選択を外す)
    // seg の削除は Remove ツール (removeTapped): タップした位置にいちばん近い seg と、それ以降の seg を消す

    /// 編集中のスライドの、譜面上のインデックス (無ければ nil)
    var modifySlideIndex: Int? {
        guard let id = modifySlideID, !isNoteEditProtected(id) else { return nil }
        return indexOfNote(id: id)
    }

    func selectModifySlide(_ id: NoteID) {
        modifySlideID = id
        modifyPoint = nil
        selectedIDs = [id]
    }

    /// 編集中のスライドの選択を外す (リボン部分のタップ)
    func deselectModifySlide() {
        if let id = modifySlideID { selectedIDs.remove(id) }
        modifySlideID = nil
        modifyPoint = nil
    }

    /// Slide modify 中にレーンをタップしたとき (点の掴み・ドラッグは beginTouch で別に扱う)。
    /// 選択中のスライドの上 (始点・リボン・点のどこでも) なら、選択を外す。
    /// 編集中でない別のスライドに触れたら、そちらを選ぶ。
    /// それ以外 (空き) は、選択中のスライドがあれば seg を足す。無ければ何もしない
    func slideModifyTap(at p: CGPoint, g: LaneGeo) {
        if let i = modifySlideIndex, chart.notes[i].isSlide,
           noteHit(chart.notes[i], at: p, g: g, monotone: isNoteSegMonotone(at: i)) {
            deselectModifySlide()
            return
        }
        let allNotes = chart.notes
        let candIndices: [Int]
        if g.fx == nil && g.ppb.isFinite && g.ppb > 0 {
            let b = g.beatOf(p.y)
            let m = (32.0 + Double(LaneRenderer.barLift) + 20.0 * Double(g.noteScale - 1)) / g.ppb
            candIndices = notesOverlapping(lo: b - m, hi: b + m)
        } else {
            candIndices = Array(allNotes.indices)
        }
        for i in candIndices.reversed() {
            let n = allNotes[i]
            if isNoteLocked(n.id) { continue }
            if n.isSlide && n.id != modifySlideID && noteHit(n, at: p, g: g, monotone: isNoteSegMonotone(at: i)) {
                if isNoteEditProtected(n.id) {
                    showToast("ホスト登録中のスライドは編集できません（解除: More → Unset Trace Host）")
                    return
                }
                selectModifySlide(n.id)
                return
            }
        }
        guard let i = modifySlideIndex, chart.notes[i].isSlide else { return }
        addSegAt(note: i, point: p, g: g)
    }

    /// タップした位置 (拍は 1/n に吸着、x はグリッドに吸着) に seg を足す
    private func addSegAt(note i: Int, point p: CGPoint, g: LaneGeo) {
        let n = chart.notes[i]
        let b = snapBeat(g.beatOf(p.y))
        let lastBeat = n.segs.last.map { n.beat + $0.beat } ?? n.beat      // 終点の seg (いちばん最後に置いた点) の時間
        if !allowUnorderedSeg && b < lastBeat {
            deselectModifySlide()                       // 時系列順でない位置は置けない設定のとき: 置かずに、選択を外す
            return
        }
        let q = snapNote(centerX: g.xOf(p.x), widthUnits: n.w)
        var same = (b == n.beat && q.x == n.x)
        for s in n.segs where n.beat + s.beat == b && n.x + s.x == q.x { same = true }
        if same {
            showToast("その位置には、すでに点があります")
            return
        }
        pushUndo()
        chart.notes[i].segs.append(Seg(beat: b - n.beat, x: q.x - n.x))
        chartChanged()
        showToast("seg #\(chart.notes[i].segs.count) を追加しました")
    }

    // MARK: - Add segment (選択中スライドの始点〜終点の間へ中継点挿入 + Slide modify 同等の点移動)

    private func slideTailBeat(_ n: Note) -> Beat {
        var maxBeat = n.beat
        for s in n.segs {
            let sb = n.beat + s.beat
            if sb > maxBeat { maxBeat = sb }
        }
        return maxBeat
    }

    private func hitOtherSlide(at p: CGPoint, g: LaneGeo, excluding excludeID: NoteID?) -> NoteID? {
        let allNotes = chart.notes
        let candIndices: [Int]
        if g.fx == nil && g.ppb.isFinite && g.ppb > 0 {
            let b = g.beatOf(p.y)
            let m = (32.0 + Double(LaneRenderer.barLift) + 20.0 * Double(g.noteScale - 1)) / g.ppb
            candIndices = notesOverlapping(lo: b - m, hi: b + m)
        } else {
            candIndices = Array(allNotes.indices)
        }
        for i in candIndices.reversed() {
            let n = allNotes[i]
            if isNoteEditProtected(n.id) { continue }
            if n.isSlide && n.id != excludeID && noteHit(n, at: p, g: g, monotone: isNoteSegMonotone(at: i)) {
                return n.id
            }
        }
        return nil
    }

    /// Add segment 中にレーンをタップしたとき (既存 seg の掴み・ドラッグは beginTouch で .segDrag として扱う)。
    /// - 対象スライドが未選択: タップ位置のスライドを選択してターゲット化する。
    /// - 対象スライドが選択中:
    ///   - 終点以降 (終点と同拍を含む) に別スライドがあれば選択を移す。終点より後ろの空きは延長せず選択解除。
    ///   - 始点より前: 別スライドなら選択を移す。空きは addSegPromoteHead がオンのときだけ始点繰り上げ、オフなら選択解除。
    ///   - 始点〜終点の間: タップ位置へ時系列順で中継点を挿入する。
    func addSegmentTap(at p: CGPoint, g: LaneGeo) {
        if let i = modifySlideIndex, chart.notes[i].isSlide {
            let n = chart.notes[i]
            let b = snapBeat(g.beatOf(p.y))
            let headBeat = n.beat
            let tailBeat = slideTailBeat(n)

            if b >= tailBeat {
                if let otherID = hitOtherSlide(at: p, g: g, excluding: n.id) {
                    selectModifySlide(otherID)
                    return
                }
                if b > tailBeat {
                    deselectModifySlide()
                    return
                }
            }

            if b < headBeat {
                if let otherID = hitOtherSlide(at: p, g: g, excluding: n.id) {
                    selectModifySlide(otherID)
                    return
                }
                if !addSegPromoteHead {
                    deselectModifySlide()
                    return
                }
            }

            let q = snapNote(centerX: g.xOf(p.x), widthUnits: n.w)
            _ = insertSegAt(note: i, beat: b, x: q.x)
            return
        }
        if let hitID = hitOtherSlide(at: p, g: g, excluding: nil) {
            selectModifySlide(hitID)
        }
    }

    /// 指定スライドの始点〜終点の間 (拍 b, 中心 x) に中継点を挿入する。追加できたら true。
    /// - 始点〜終点の間: 時系列順を保つ位置 (同じ拍・異なる x は既存点の直後) に挿入する。
    /// - 終点より後ろ: 延長は Slide modify の役割のため追加せず false を返す。
    /// - 始点より前: SETTING の `addSegPromoteHead` がオンなら新始点へ繰り上げ、オフなら false を返す。
    @discardableResult
    func insertSegAt(note i: Int, beat b: Beat, x: Int) -> Bool {
        guard i >= 0, i < chart.notes.count, chart.notes[i].isSlide else { return false }
        let n = chart.notes[i]
        var same = (b == n.beat && x == n.x)
        if !same {
            for s in n.segs where n.beat + s.beat == b && n.x + s.x == x {
                same = true
                break
            }
        }
        if same {
            showToast("その位置には、すでに点があります")
            return false
        }
        let tailBeat = slideTailBeat(n)
        if b > tailBeat {
            return false
        }
        if b < n.beat {
            if addSegPromoteHead {
                let deltaBeat = n.beat - b
                let deltaX = n.x - x
                var newSegs: [Seg] = []
                newSegs.reserveCapacity(n.segs.count + 1)
                newSegs.append(Seg(beat: deltaBeat, x: deltaX))
                for s in n.segs {
                    newSegs.append(Seg(beat: s.beat + deltaBeat, x: s.x + deltaX))
                }
                pushUndo()
                chart.notes[i].beat = b
                chart.notes[i].x = x
                chart.notes[i].segs = newSegs
                chartChanged()
                showToast("始点を繰り上げました (seg \(newSegs.count) 個)")
                return true
            }
            showToast("始点より前には追加できません (SETTING で変更可)")
            return false
        }
        let idx = n.segs.firstIndex { n.beat + $0.beat > b } ?? n.segs.count
        pushUndo()
        chart.notes[i].segs.insert(Seg(beat: b - n.beat, x: x - n.x), at: idx)
        chartChanged()
        showToast("中継点を追加しました (seg #\(idx + 1) / 計 \(chart.notes[i].segs.count) 個)")
        return true
    }

    /// 触れた位置にいちばん近い点 (始点または seg) を、NoteIndex で近傍スライドに絞り込んで探す (26pt 以内)。
    /// ほぼ同じ距離なら、選択中のスライドの点を優先する (重なっていても、いま触っているスライドを動かせるように)
    private func hitSegAny(at p: CGPoint, g: LaneGeo) -> (Int, SlideModifyPoint)? {
        let reach: CGFloat = compactLayout ? 38 : 26
        var best: (Int, SlideModifyPoint)? = nil
        var bestScore = CGFloat.greatestFiniteMagnitude
        let allNotes = chart.notes
        let useSpatial = (g.fx == nil && g.ppb.isFinite && g.ppb > 0)
        let bLo = useSpatial ? g.beatOf(p.y + reach) : -Double.infinity
        let bHi = useSpatial ? g.beatOf(p.y - reach) : Double.infinity
        let candIndices: [Int]
        if useSpatial {
            let b = g.beatOf(p.y)
            let m = (Double(reach) + 4.0) / g.ppb
            candIndices = notesOverlapping(lo: b - m, hi: b + m)
        } else {
            candIndices = Array(allNotes.indices)
        }
        for i in candIndices.reversed() {
            let n = allNotes[i]
            if isNoteEditProtected(n.id) || !n.isSlide { continue }
            let sb = n.beat.value
            let bonus: CGFloat = (n.id == modifySlideID) ? 3 : 0

            // 始点 (二分探索の外で判定する)
            let hy = g.py(sb)
            if abs(hy - p.y) <= reach {
                let hx = g.px(Double(n.x))
                let d = hypot(hx - p.x, hy - p.y)
                if d < reach {
                    let score = d - bonus
                    if score < bestScore {
                        bestScore = score
                        best = (i, .head)
                    }
                }
            }

            let segs = n.segs
            var startJ = 0
            let mono = useSpatial && segs.count > 16 && isNoteSegMonotone(at: i)
            if mono {
                var lo = 0
                var hi = segs.count
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    if sb + segs[mid].beat.value < bLo { lo = mid + 1 } else { hi = mid }
                }
                startJ = lo
            }
            for j in startJ..<segs.count {
                let s = segs[j]
                let curB = sb + s.beat.value
                if mono && curB > bHi { break }
                let qy = g.py(curB)
                if abs(qy - p.y) > reach { continue }       // 譜面に点が何万個あっても軽いように、縦に遠いものは先に外す
                let qx = g.px(Double(n.x + s.x))
                let d = hypot(qx - p.x, qy - p.y)
                if d >= reach { continue }
                let score = d - bonus
                if score < bestScore {
                    bestScore = score
                    best = (i, .seg(j))
                }
            }
        }
        return best
    }

    /// 始点または seg を指に合わせて動かす (10pt 以上動かしてから)。
    /// 縦 (時間) は、SETTING の allowSegVerticalMove がオンのときだけ動かす。オフのときは掴んだ時の拍のまま、横だけ動く
    private func dragSeg(current: CGPoint, g: LaneGeo) {
        guard let id = segDragNoteID,
              !isNoteEditProtected(id),
              let i = indexOfNote(id: id),
              let snap = segDragOrig else {
            finishSegDrag()                             // 対象が入れ替わった・ロックされたら安全に確定して中止する
            dragMode = .ignore
            return
        }
        let n = chart.notes[i]
        switch segDragPoint {
        case .head:
            guard n.segs.count == snap.segs.count else {
                finishSegDrag()
                dragMode = .ignore
                return
            }
            var newBeat = snap.headBeat                 // 縦を許可しないときは、掴んだ時の拍 (吸着もさせない)
            if allowSegVerticalMove {
                var b = snapBeat(g.beatOf(current.y + segDragGrab.height))
                if !allowUnorderedSeg, let first = snap.segs.first {
                    // 時系列順でない位置には動かせない: 最初の seg (segs[0]) の時間を越えないように止める。
                    // もともと順番が崩れている側は縛らない (動かして直せるように)
                    let firstAbs = snap.headBeat + first.beat
                    if firstAbs >= snap.headBeat && b > firstAbs { b = firstAbs }
                }
                newBeat = b
            }
            let q = snapNote(centerX: g.xOf(current.x + segDragGrab.width), widthUnits: n.w)
            if newBeat == n.beat && q.x == n.x { return }
            if !segDragUndoPushed {
                pushUndo()                              // 動かす前の状態を積む (指を離すまでが Undo 1回分)
                segDragUndoPushed = true
            }
            let dBeat = newBeat - snap.headBeat
            let dX = q.x - snap.headX
            document.mutateNotesInPlace { notes in
                notes[i].beat = newBeat
                notes[i].x = q.x
                for k in notes[i].segs.indices {
                    notes[i].segs[k].beat = snap.segs[k].beat - dBeat
                    notes[i].segs[k].x = snap.segs[k].x - dX
                }
            }

        case .seg(let segIdx):
            guard segIdx < n.segs.count, segIdx < snap.segs.count else {
                finishSegDrag()
                dragMode = .ignore
                return
            }
            let cur = n.segs[segIdx]
            var segBeat = snap.segs[segIdx].beat        // 縦を許可しないときは、掴んだ時の拍 (吸着もさせない)
            if allowSegVerticalMove {
                var b = snapBeat(g.beatOf(current.y + segDragGrab.height))
                if !allowUnorderedSeg {
                    // 時系列順でない位置には動かせない: 1つ前の点 (j == 0 なら始点) と、1つ後ろの seg の時間のあいだで止まる。
                    // もともと順番が崩れている側は縛らない (動かして直せるように)
                    let myBeat = n.beat + cur.beat
                    let prevBeat = segIdx == 0 ? n.beat : n.beat + n.segs[segIdx - 1].beat
                    if prevBeat <= myBeat && b < prevBeat { b = prevBeat }
                    if segIdx + 1 < n.segs.count {
                        let nextBeat = n.beat + n.segs[segIdx + 1].beat
                        if nextBeat >= myBeat && b > nextBeat { b = nextBeat }
                    }
                }
                segBeat = b - n.beat
            }
            let q = snapNote(centerX: g.xOf(current.x + segDragGrab.width), widthUnits: n.w)
            let newX = q.x - n.x
            if segBeat == cur.beat && newX == cur.x { return }
            if !segDragUndoPushed {
                pushUndo()                              // 動かす前の状態を積む (指を離すまでが Undo 1回分)
                segDragUndoPushed = true
            }
            document.mutateNotesInPlace { notes in
                notes[i].segs[segIdx].beat = segBeat
                notes[i].segs[segIdx].x = newX
            }
        }
    }

    private func finishSegDrag() {
        modifyPoint = nil                               // 掴んでいた点の目印 (白い輪) を消す
        let pushed = segDragUndoPushed
        let orig = segDragOrig
        let id = segDragNoteID
        let pt = segDragPoint
        segDragNoteID = nil
        segDragOrig = nil
        segDragUndoPushed = false
        if !pushed { return }
        if let id = id, let o = orig, let i = indexOfNote(id: id) {
            let n = chart.notes[i]
            switch pt {
            case .head:
                if n.beat == o.headBeat && n.x == o.headX {
                    dropLastUndo()                      // 元の位置に戻して離した → 何も変わっていない
                    return
                }
            case .seg(let segIdx):
                if segIdx < n.segs.count, segIdx < o.segs.count {
                    let s = n.segs[segIdx]
                    let os = o.segs[segIdx]
                    if s.beat == os.beat && s.x == os.x {
                        dropLastUndo()                  // 元の位置に戻して離した → 何も変わっていない
                        return
                    }
                }
            }
        }
        chartChanged()
    }

    // MARK: - Remove ツール (タップで削除)

    /// Remove ツールで、ノーツ (chart.notes[i]) をタップしたときの削除 (ゼロアロケーション)。
    /// タップ / ウィップ: そのノーツを消す。
    /// スライド: 触れた位置にいちばん近い点 (始点 / seg) を探して、
    ///   ・始点か 1 番目の seg (segs[0]) がいちばん近い → スライド全体を消す (始点だけ残っても意味がないため)
    ///   ・2 番目以降の seg がいちばん近い → その seg と、それ以降の seg を消す。
    ///     「それ以降」は時間の順ではなく、譜面に記録されている seg の並び (置いた順) で数える
    /// 点までの近さは、点の高さ (拍) はそのまま、横はスライドの幅の中なら 0 として測る (幅の広いスライドで、帯の端を触っても縦でいちばん近い点が選ばれる)
    func removeTapped(note i: Int, at p: CGPoint, g: LaneGeo) {
        guard i < chart.notes.count else { return }
        let n = chart.notes[i]
        if isNoteEditProtected(n.id) {
            showToast("ホスト登録中のスライドは削除できません（解除: More → Unset Trace Host）")
            return
        }
        if !n.isSlide {
            pushUndo()
            chart.notes.remove(at: i)
            chartChanged()
            return
        }
        let hw = CGFloat(n.w) / 255.0 * g.trackW / 2.0
        let sb = n.beat.value
        var bestK = 0
        var bestScore = CGFloat.greatestFiniteMagnitude

        @inline(__always)
        func checkPoint(k: Int, qx: CGFloat, qy: CGFloat) {
            let dx = max(0, abs(qx - p.x) - hw)
            let dy = qy - p.y
            let score = hypot(dx, dy) + 0.001 * hypot(qx - p.x, dy) // 同じ近さのときは、点の中心にいちばん近いもの
            if score < bestScore {
                bestScore = score
                bestK = k
            }
        }

        checkPoint(k: 0, qx: g.px(Double(n.x)), qy: g.py(sb))
        for j in n.segs.indices {
            let s = n.segs[j]
            checkPoint(k: j + 1, qx: g.px(Double(n.x + s.x)), qy: g.py(sb + s.beat.value))
        }
        if bestK <= 1 {
            pushUndo()
            chart.notes.remove(at: i)
            chartChanged()
            return
        }
        let removed = n.segs.count - (bestK - 1)
        pushUndo()
        chart.notes[i].segs.removeSubrange((bestK - 1)...)
        chartChanged()
        showToast("seg #\(bestK) 以降 (\(removed) 個) を削除しました")
    }

    // MARK: - BPM

    func addOrReplaceBPM(beat: Beat, bpm: Double) {
        if traceLayerActive {
            showToast("Trace タブでは BPM を編集できません")
            return
        }
        if beat.value < 0 || !bpm.isFinite { return }
        if isPlaying { pause() }
        let v = max(10, min(3000, bpm))
        pushUndo()
        if let idx = chart.times.firstIndex(where: { $0.beat == beat }) {
            chart.times[idx].bpm = v
        } else {
            chart.times.append(TimePoint(beat: beat, bpm: v))
        }
        chart.times.sort { $0.beat < $1.beat }
        chartChanged()
    }

    func removeBPM(at idx: Int) {
        if traceLayerActive {
            showToast("Trace タブでは BPM を編集できません")
            return
        }
        guard idx > 0, idx < chart.times.count else {
            showToast("先頭のBPMは削除できません")
            return
        }
        if isPlaying { pause() }
        pushUndo()
        chart.times.remove(at: idx)
        chartChanged()
    }

    // MARK: - Effect (scroll / jump)

    /// 同じ拍・同じ種類の effect があれば値を置き換え、無ければ追加する (scroll と jump は同じ拍に並べてよい)
    func addOrReplaceEffect(beat: Beat, kind: EffectPoint.Kind, value: Double) {
        if traceLayerActive {
            showToast("Trace タブでは Effect を編集できません")
            return
        }
        if !value.isFinite { return }        // 拍はマイナスも可 (曲の頭より前の effect)
        if isPlaying { pause() }
        pushUndo()
        if let idx = chart.effects.firstIndex(where: { $0.beat == beat && $0.kind == kind }) {
            chart.effects[idx].value = value
        } else {
            chart.effects.append(EffectPoint(beat: beat, kind: kind, value: value))
        }
        chart.effects.sort { $0.beat < $1.beat }
        chartChanged()
    }

    func removeEffect(at idx: Int) {
        if traceLayerActive {
            showToast("Trace タブでは Effect を編集できません")
            return
        }
        guard idx >= 0, idx < chart.effects.count else { return }
        if isPlaying { pause() }
        pushUndo()
        chart.effects.remove(at: idx)
        chartChanged()
    }
}
