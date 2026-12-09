import Foundation
import Metal

// MARK: - Beat 空間 GPU ジオメトリキャッシュ (静的層 + 選択/ドラッグ動的オーバーレイ層)

/// 譜面の全スライドリボン・タップ・ウィップ・スライド点を Beat 空間のまま GPU バッファへ保持し、
/// 以下の最適化により 5 万 seg 規模の譜面でも 120Hz を維持するキャッシュ:
/// 1. 選択切替 (`notesRevision` 不変): 静的層を一切再構築せず、対象ノーツのスロットのみインプレースでマスクし動的オーバーレイ層を更新
/// 2. 単一/選択ノーツのドラッグ中 (`isDragging == true`): 毎フレーム `notesRevision` が増えても静的層は再構築せず動的オーバーレイ層のみ更新
/// 3. 容量成長型 3 スロットリング `MTLBuffer` により、再構築時の毎フレーム GPU バッファ再確保を排除
/// 4. タップ / ウィップを拍順ソートして保持し、二分探索で可視範囲のみをインスタンス描画 (カリング)
final class ChartGeometryCache {
    struct RibbonChunk {
        let vertexOffset: Int
        let vertexCount: Int
        let minBeat: Double
        let maxBeat: Double
    }

    struct DotPoint {
        let xNorm: Float
        let beat: Double
        let dimmed: Bool

        init(xNorm: Float, beat: Double, dimmed: Bool = false) {
            self.xNorm = xNorm
            self.beat = beat
            self.dimmed = dimmed
        }
    }

    struct DotChunk {
        let startIndex: Int
        let count: Int
        let minBeat: Double
        let maxBeat: Double
    }

    private struct NoteSlot {
        var ribbonRange: Range<Int>?
        var tapIndex: Int?
        var wipeIndex: Int?
        var dotRange: Range<Int>?
    }

    private let device: MTLDevice?

    private var cachedRevision: Int = -1
    private var cachedNoteCount: Int = -1
    private var cachedSelected: Set<NoteID> = []
    private var cachedLocked: Set<NoteID> = []
    private var hasStaticCache: Bool = false
    /// ドラッグ中の高速パスでオーバーレイのみ更新し、静的バッファが旧座標のまま未同期であることを示すフラグ
    private var staticDirty: Bool = false

    /// 静的層の全件再構築が行われた累計回数 (テスト・診断用)
    private(set) var buildCount: Int = 0
    /// 動的オーバーレイ層のみの部分更新が行われた累計回数 (テスト・診断用)
    private(set) var overlayBuildCount: Int = 0

    // 容量成長型 3 スロットリング GPU バッファ
    private var staticSlot: Int = 0
    private var ribbonRing: [MTLBuffer?] = [nil, nil, nil]
    private var ribbonCaps: [Int] = [0, 0, 0]
    private var tapRing: [MTLBuffer?] = [nil, nil, nil]
    private var tapCaps: [Int] = [0, 0, 0]
    private var wipeRing: [MTLBuffer?] = [nil, nil, nil]
    private var wipeCaps: [Int] = [0, 0, 0]

    // 公開 GPU バッファ & メタデータ (静的層)
    private(set) var ribbonBuffer: MTLBuffer?
    private(set) var ribbonVertexCount: Int = 0
    private(set) var ribbonChunks: [RibbonChunk] = []

    private(set) var tapBuffer: MTLBuffer?
    private(set) var tapCount: Int = 0
    private(set) var tapBeats: [Double] = []

    private(set) var wipeBuffer: MTLBuffer?
    private(set) var wipeCount: Int = 0
    private(set) var wipeBeats: [Double] = []

    // 静的層ドット (マスク済みノーツのドットは `dotHidden[i] == true` で O(1) スキップ)
    private(set) var normalDots: [DotPoint] = []
    private(set) var normalDotChunks: [DotChunk] = []
    private(set) var dotHidden: [Bool] = []

    // 動的オーバーレイ層 (選択中 / ドラッグ中ノーツのみ)
    private(set) var overlayRibbonVerts: [BeatRibbonVertex] = []
    private(set) var overlayTaps: [NoteInstance] = []
    private(set) var overlayWipes: [NoteInstance] = []
    private(set) var overlayNormalDots: [DotPoint] = []
    private(set) var selectedDots: [DotPoint] = []
    private(set) var selectedDotChunks: [DotChunk] = []

    // インプレースマスク用のスロット索引と現在マスク中の ID 集合
    private var noteSlots: [NoteID: NoteSlot] = [:]
    private var maskedIDs: Set<NoteID> = []

    private static let quadsPerChunk = 256
    private static let dotsPerChunk = 256
    private static let hiddenFlag: UInt32 = 8
    private static let dimmedFlag: UInt32 = 16

    init(device: MTLDevice? = MetalContext.shared?.device) {
        self.device = device
    }

    /// 必要時のみキャッシュを同期する。
    /// - Returns: 静的層またはオーバーレイ層のいずれかを更新した場合 true
    @discardableResult
    func sync(notes: [Note], notesRevision: Int, selectedIDs: Set<NoteID>, isDragging: Bool = false, lockedIDs: Set<NoteID> = []) -> Bool {
        let lockedChanged = (cachedLocked != lockedIDs)
        // ドラッグ終了後に静的層が未同期 (staticDirty == true) のままなら、必ず静的層を新座標で再構築する。
        // これを怠ると、選択解除時に静的層の旧座標がそのまま再表示 (テレポート戻り) してしまう。
        if (!isDragging && staticDirty) || lockedChanged {
            rebuildStatic(notes: notes, notesRevision: notesRevision, selectedIDs: selectedIDs, lockedIDs: lockedIDs)
            return true
        }

        if hasStaticCache && !staticDirty && cachedRevision == notesRevision && cachedNoteCount == notes.count && cachedSelected == selectedIDs {
            return false
        }

        // 高速パス 1: 選択状態だけが変わった (`notesRevision` 不変かつ静的層が最新) → 静的層を再構築せず差分マスク + オーバーレイのみ更新
        if hasStaticCache && !staticDirty && cachedRevision == notesRevision && cachedNoteCount == notes.count {
            updateSelectionMask(oldSelected: maskedIDs, newSelected: selectedIDs)
            rebuildOverlay(notes: notes, selectedIDs: selectedIDs)
            cachedSelected = selectedIDs
            overlayBuildCount += 1
            return true
        }

        // 高速パス 2: 単一/選択ノーツのドラッグ中 (`isDragging == true` かつノーツ数が維持) →
        // 静的層 (5万 seg) は一切触らず、動的オーバーレイのみ更新して staticDirty を立てる
        if hasStaticCache && isDragging && cachedNoteCount == notes.count && !selectedIDs.isEmpty {
            if selectedIDs == maskedIDs {
                if cachedRevision == notesRevision && cachedSelected == selectedIDs {
                    return false
                }
                cachedRevision = notesRevision
                cachedSelected = selectedIDs
                staticDirty = true
                rebuildOverlay(notes: notes, selectedIDs: selectedIDs)
                overlayBuildCount += 1
                return true
            } else if !staticDirty {
                // 未選択ノーツを触ってそのまま即ドラッグ開始し、初回描画前に isDragging == true になった場合も
                // 静的層が最新であれば O(選択数) のマスク更新だけで高速パスへ乗せる
                updateSelectionMask(oldSelected: maskedIDs, newSelected: selectedIDs)
                cachedRevision = notesRevision
                cachedSelected = selectedIDs
                staticDirty = true
                rebuildOverlay(notes: notes, selectedIDs: selectedIDs)
                overlayBuildCount += 1
                return true
            }
        }

        // フル再構築パス (譜面の追加・削除・Undo/Redo・ドラッグ確定など)
        rebuildStatic(notes: notes, notesRevision: notesRevision, selectedIDs: selectedIDs, lockedIDs: lockedIDs)
        return true
    }

    /// 可視拍範囲 `[loBeat, hiBeat]` に入る静的タップのインデックス範囲を O(log N) 二分探索で返す
    func visibleTapRange(loBeat: Double, hiBeat: Double) -> Range<Int> {
        Self.beatRange(in: tapBeats, lo: loBeat, hi: hiBeat)
    }

    /// 可視拍範囲 `[loBeat, hiBeat]` に入る静的ウィップのインデックス範囲を O(log N) 二分探索で返す
    func visibleWipeRange(loBeat: Double, hiBeat: Double) -> Range<Int> {
        Self.beatRange(in: wipeBeats, lo: loBeat, hi: hiBeat)
    }

    /// 強制的にキャッシュを破棄する (メモリ警告時など)
    func invalidate() {
        cachedRevision = -1
        cachedNoteCount = -1
        cachedSelected.removeAll()
        cachedLocked.removeAll()
        hasStaticCache = false
        staticDirty = false
        maskedIDs.removeAll(keepingCapacity: false)
        noteSlots.removeAll(keepingCapacity: false)
        ribbonRing = [nil, nil, nil]
        ribbonCaps = [0, 0, 0]
        tapRing = [nil, nil, nil]
        tapCaps = [0, 0, 0]
        wipeRing = [nil, nil, nil]
        wipeCaps = [0, 0, 0]
        ribbonBuffer = nil
        ribbonVertexCount = 0
        ribbonChunks.removeAll(keepingCapacity: false)
        tapBuffer = nil
        tapCount = 0
        tapBeats.removeAll(keepingCapacity: false)
        wipeBuffer = nil
        wipeCount = 0
        wipeBeats.removeAll(keepingCapacity: false)
        normalDots.removeAll(keepingCapacity: false)
        normalDotChunks.removeAll(keepingCapacity: false)
        dotHidden.removeAll(keepingCapacity: false)
        overlayRibbonVerts.removeAll(keepingCapacity: false)
        overlayTaps.removeAll(keepingCapacity: false)
        overlayWipes.removeAll(keepingCapacity: false)
        overlayNormalDots.removeAll(keepingCapacity: false)
        selectedDots.removeAll(keepingCapacity: false)
        selectedDotChunks.removeAll(keepingCapacity: false)
    }

    // MARK: - 静的層フル再構築 (3 スロット容量成長型バッファ再利用)

    private func rebuildStatic(notes: [Note], notesRevision: Int, selectedIDs: Set<NoteID>, lockedIDs: Set<NoteID>) {
        cachedRevision = notesRevision
        cachedNoteCount = notes.count
        cachedSelected = selectedIDs
        cachedLocked = lockedIDs
        hasStaticCache = true
        staticDirty = false
        buildCount += 1

        var ribbonVerts: [BeatRibbonVertex] = []
        var rChunks: [RibbonChunk] = []
        var tapEntries: [(beat: Double, id: NoteID, inst: NoteInstance)] = []
        var wipeEntries: [(beat: Double, id: NoteID, inst: NoteInstance)] = []
        var nDots: [DotPoint] = []
        var hiddenFlags: [Bool] = []
        var slots: [NoteID: NoteSlot] = [:]
        slots.reserveCapacity(notes.count)

        var estSegs = 0
        for n in notes { estSegs += n.segs.count }
        ribbonVerts.reserveCapacity(estSegs * 6)
        rChunks.reserveCapacity(max(1, estSegs / Self.quadsPerChunk + 1))
        tapEntries.reserveCapacity(notes.count)
        nDots.reserveCapacity(estSegs + notes.count / 4)
        hiddenFlags.reserveCapacity(estSegs + notes.count / 4)

        var chunkStartVert = 0
        var chunkQuads = 0
        var chunkMinB = Double.infinity
        var chunkMaxB = -Double.infinity

        func flushRibbonChunk() {
            let count = ribbonVerts.count - chunkStartVert
            if count > 0 {
                rChunks.append(RibbonChunk(
                    vertexOffset: chunkStartVert,
                    vertexCount: count,
                    minBeat: chunkMinB,
                    maxBeat: chunkMaxB
                ))
            }
            chunkStartVert = ribbonVerts.count
            chunkQuads = 0
            chunkMinB = Double.infinity
            chunkMaxB = -Double.infinity
        }

        let hasSel = !selectedIDs.isEmpty
        let hasLocked = !lockedIDs.isEmpty
        let dimmedRibbonAlpha = UInt8(round(Double(RGBA8.ribbonNormal.a) * 0.28))
        let ribbonDimmed = RGBA8(r: RGBA8.ribbonNormal.r, g: RGBA8.ribbonNormal.g, b: RGBA8.ribbonNormal.b, a: dimmedRibbonAlpha)
        for n in notes {
            let isMasked = hasSel && selectedIDs.contains(n.id)
            let isDimmed = hasLocked && lockedIDs.contains(n.id)
            if n.isSlide {
                let baseCol = isDimmed ? ribbonDimmed : RGBA8.ribbonNormal
                let col = isMasked ? RGBA8(r: baseCol.r, g: baseCol.g, b: baseCol.b, a: 0) : baseCol
                let sb = n.beat.value
                let hwNorm = Float(n.w) * 0.5
                var prevB = sb
                var prevX = Float(n.x)
                var prevSplit = SplitBeat.split(prevB)

                let dotStart = nDots.count
                nDots.append(DotPoint(xNorm: prevX, beat: prevB, dimmed: isDimmed))
                hiddenFlags.append(isMasked)

                let vertStart = ribbonVerts.count
                for s in n.segs {
                    let curB = sb + s.beat.value
                    let curX = Float(n.x + s.x)
                    let curSplit = SplitBeat.split(curB)
                    nDots.append(DotPoint(xNorm: curX, beat: curB, dimmed: isDimmed))
                    hiddenFlags.append(isMasked)

                    if abs(curB - prevB) > 1e-12 {
                        let loB = min(prevB, curB)
                        let hiB = max(prevB, curB)
                        if loB < chunkMinB { chunkMinB = loB }
                        if hiB > chunkMaxB { chunkMaxB = hiB }

                        let v0 = BeatRibbonVertex(xNorm: prevX, halfW: -hwNorm, beatInt: prevSplit.int, beatFrac: prevSplit.frac, r: col.r, g: col.g, b: col.b, a: col.a)
                        let v1 = BeatRibbonVertex(xNorm: prevX, halfW:  hwNorm, beatInt: prevSplit.int, beatFrac: prevSplit.frac, r: col.r, g: col.g, b: col.b, a: col.a)
                        let v2 = BeatRibbonVertex(xNorm: curX,  halfW:  hwNorm, beatInt: curSplit.int,  beatFrac: curSplit.frac,  r: col.r, g: col.g, b: col.b, a: col.a)
                        let v3 = BeatRibbonVertex(xNorm: curX,  halfW: -hwNorm, beatInt: curSplit.int,  beatFrac: curSplit.frac,  r: col.r, g: col.g, b: col.b, a: col.a)

                        ribbonVerts.append(v0)
                        ribbonVerts.append(v1)
                        ribbonVerts.append(v2)
                        ribbonVerts.append(v0)
                        ribbonVerts.append(v2)
                        ribbonVerts.append(v3)

                        chunkQuads += 1
                        if chunkQuads >= Self.quadsPerChunk {
                            flushRibbonChunk()
                        }
                    }

                    prevB = curB
                    prevX = curX
                    prevSplit = curSplit
                }
                let vertEnd = ribbonVerts.count
                let dotEnd = nDots.count
                slots[n.id] = NoteSlot(
                    ribbonRange: vertEnd > vertStart ? (vertStart..<vertEnd) : nil,
                    tapIndex: nil,
                    wipeIndex: nil,
                    dotRange: dotEnd > dotStart ? (dotStart..<dotEnd) : nil
                )
            } else {
                let b = n.beat.value
                let sp = SplitBeat.split(b)
                let baseFlags: UInt32 = isDimmed ? Self.dimmedFlag : 0
                let inst = NoteInstance(
                    xNorm: Float(n.x),
                    wNorm: Float(n.w),
                    beatInt: sp.int,
                    beatFrac: sp.frac,
                    flags: isMasked ? (baseFlags | Self.hiddenFlag) : baseFlags
                )
                if n.isWipe {
                    wipeEntries.append((beat: b, id: n.id, inst: inst))
                } else {
                    tapEntries.append((beat: b, id: n.id, inst: inst))
                }
            }
        }
        flushRibbonChunk()

        // タップ・ウィップを拍順ソートして可視範囲二分探索カリングを有効化
        tapEntries.sort { $0.beat < $1.beat }
        wipeEntries.sort { $0.beat < $1.beat }

        var taps: [NoteInstance] = []
        var tBeats: [Double] = []
        taps.reserveCapacity(tapEntries.count)
        tBeats.reserveCapacity(tapEntries.count)
        for (idx, e) in tapEntries.enumerated() {
            taps.append(e.inst)
            tBeats.append(e.beat)
            slots[e.id] = NoteSlot(ribbonRange: nil, tapIndex: idx, wipeIndex: nil, dotRange: nil)
        }

        var wipes: [NoteInstance] = []
        var wBeats: [Double] = []
        wipes.reserveCapacity(wipeEntries.count)
        wBeats.reserveCapacity(wipeEntries.count)
        for (idx, e) in wipeEntries.enumerated() {
            wipes.append(e.inst)
            wBeats.append(e.beat)
            slots[e.id] = NoteSlot(ribbonRange: nil, tapIndex: nil, wipeIndex: idx, dotRange: nil)
        }

        self.ribbonVertexCount = ribbonVerts.count
        self.ribbonChunks = rChunks
        self.tapCount = taps.count
        self.tapBeats = tBeats
        self.wipeCount = wipes.count
        self.wipeBeats = wBeats
        self.normalDots = nDots
        self.normalDotChunks = Self.buildDotChunks(nDots)
        self.dotHidden = hiddenFlags
        self.noteSlots = slots
        self.maskedIDs = selectedIDs

        // 3 スロットリングの次スロットへ容量成長型バッファでアップロード (インフライト GPU と競合しない)
        staticSlot = (staticSlot + 1) % 3
        let s = staticSlot
        self.ribbonBuffer = uploadRing(ribbonVerts, ring: &ribbonRing, caps: &ribbonCaps, slot: s)
        self.tapBuffer = uploadRing(taps, ring: &tapRing, caps: &tapCaps, slot: s)
        self.wipeBuffer = uploadRing(wipes, ring: &wipeRing, caps: &wipeCaps, slot: s)

        rebuildOverlay(notes: notes, selectedIDs: selectedIDs)
    }

    // MARK: - インプレース選択マスク更新 (O(選択差分))

    private func updateSelectionMask(oldSelected: Set<NoteID>, newSelected: Set<NoteID>) {
        // GPU が直前フレームで参照中の静的バッファを直接書き換えないよう、次リングスロットへ複製してからマスク更新する
        rotateStaticSlotForMaskUpdate()
        // 選択解除されたノーツを静的層で再表示
        for id in oldSelected where !newSelected.contains(id) {
            applyMask(noteID: id, hidden: false)
        }
        // 新たに選択されたノーツを静的層で非表示 (動的オーバーレイ側で選択色描画)
        for id in newSelected where !oldSelected.contains(id) {
            applyMask(noteID: id, hidden: true)
        }
        maskedIDs = newSelected
    }

    private func copyBufferToSlot(
        src: MTLBuffer?,
        byteCount: Int,
        ring: inout [MTLBuffer?],
        caps: inout [Int],
        slot: Int
    ) -> MTLBuffer? {
        guard let dev = device, let src = src, byteCount > 0 else { return src }
        if ring[slot] == nil || caps[slot] < byteCount {
            let cap = max(byteCount, 4096)
            ring[slot] = dev.makeBuffer(length: cap, options: .storageModeShared)
            caps[slot] = cap
        }
        guard let dst = ring[slot] else { return src }
        memcpy(dst.contents(), src.contents(), byteCount)
        return dst
    }

    private func rotateStaticSlotForMaskUpdate() {
        guard device != nil else { return }
        let nextSlot = (staticSlot + 1) % 3
        let rBytes = ribbonVertexCount * MemoryLayout<BeatRibbonVertex>.stride
        let tBytes = tapCount * MemoryLayout<NoteInstance>.stride
        let wBytes = wipeCount * MemoryLayout<NoteInstance>.stride
        ribbonBuffer = copyBufferToSlot(src: ribbonBuffer, byteCount: rBytes, ring: &ribbonRing, caps: &ribbonCaps, slot: nextSlot)
        tapBuffer = copyBufferToSlot(src: tapBuffer, byteCount: tBytes, ring: &tapRing, caps: &tapCaps, slot: nextSlot)
        wipeBuffer = copyBufferToSlot(src: wipeBuffer, byteCount: wBytes, ring: &wipeRing, caps: &wipeCaps, slot: nextSlot)
        staticSlot = nextSlot
    }

    private func applyMask(noteID: NoteID, hidden: Bool) {
        guard let slot = noteSlots[noteID] else { return }
        if let range = slot.ribbonRange, let buf = ribbonBuffer {
            let ptr = buf.contents().assumingMemoryBound(to: BeatRibbonVertex.self)
            let normalAlpha: UInt8 = cachedLocked.contains(noteID) ? UInt8(round(Double(RGBA8.ribbonNormal.a) * 0.28)) : RGBA8.ribbonNormal.a
            let alpha: UInt8 = hidden ? 0 : normalAlpha
            for i in range {
                ptr[i].a = alpha
            }
        }
        if let idx = slot.tapIndex, let buf = tapBuffer {
            let ptr = buf.contents().assumingMemoryBound(to: NoteInstance.self)
            if hidden {
                ptr[idx].flags |= Self.hiddenFlag
            } else {
                ptr[idx].flags &= ~Self.hiddenFlag
            }
        }
        if let idx = slot.wipeIndex, let buf = wipeBuffer {
            let ptr = buf.contents().assumingMemoryBound(to: NoteInstance.self)
            if hidden {
                ptr[idx].flags |= Self.hiddenFlag
            } else {
                ptr[idx].flags &= ~Self.hiddenFlag
            }
        }
        if let dRange = slot.dotRange {
            for i in dRange where i < dotHidden.count {
                dotHidden[i] = hidden
            }
        }
    }

    // MARK: - 動的オーバーレイ構築 (選択 / ドラッグ中ノーツのみ O(選択数))

    private func rebuildOverlay(notes: [Note], selectedIDs: Set<NoteID>) {
        overlayRibbonVerts.removeAll(keepingCapacity: true)
        overlayTaps.removeAll(keepingCapacity: true)
        overlayWipes.removeAll(keepingCapacity: true)
        overlayNormalDots.removeAll(keepingCapacity: true)
        selectedDots.removeAll(keepingCapacity: true)

        guard !selectedIDs.isEmpty else {
            selectedDotChunks.removeAll(keepingCapacity: true)
            return
        }

        let col = RGBA8.ribbonSelected
        for n in notes where selectedIDs.contains(n.id) {
            if n.isSlide {
                let sb = n.beat.value
                let hwNorm = Float(n.w) * 0.5
                var prevB = sb
                var prevX = Float(n.x)
                var prevSplit = SplitBeat.split(prevB)

                // 選択中スライドの始点のみ赤ドット
                selectedDots.append(DotPoint(xNorm: prevX, beat: prevB))

                for s in n.segs {
                    let curB = sb + s.beat.value
                    let curX = Float(n.x + s.x)
                    let curSplit = SplitBeat.split(curB)
                    // seg の点は選択中でも通常色
                    overlayNormalDots.append(DotPoint(xNorm: curX, beat: curB))

                    if abs(curB - prevB) > 1e-12 {
                        let v0 = BeatRibbonVertex(xNorm: prevX, halfW: -hwNorm, beatInt: prevSplit.int, beatFrac: prevSplit.frac, r: col.r, g: col.g, b: col.b, a: col.a)
                        let v1 = BeatRibbonVertex(xNorm: prevX, halfW:  hwNorm, beatInt: prevSplit.int, beatFrac: prevSplit.frac, r: col.r, g: col.g, b: col.b, a: col.a)
                        let v2 = BeatRibbonVertex(xNorm: curX,  halfW:  hwNorm, beatInt: curSplit.int,  beatFrac: curSplit.frac,  r: col.r, g: col.g, b: col.b, a: col.a)
                        let v3 = BeatRibbonVertex(xNorm: curX,  halfW: -hwNorm, beatInt: curSplit.int,  beatFrac: curSplit.frac,  r: col.r, g: col.g, b: col.b, a: col.a)

                        overlayRibbonVerts.append(v0)
                        overlayRibbonVerts.append(v1)
                        overlayRibbonVerts.append(v2)
                        overlayRibbonVerts.append(v0)
                        overlayRibbonVerts.append(v2)
                        overlayRibbonVerts.append(v3)
                    }

                    prevB = curB
                    prevX = curX
                    prevSplit = curSplit
                }
            } else {
                let sp = SplitBeat.split(n.beat.value)
                let inst = NoteInstance(
                    xNorm: Float(n.x),
                    wNorm: Float(n.w),
                    beatInt: sp.int,
                    beatFrac: sp.frac,
                    flags: 1
                )
                if n.isWipe {
                    overlayWipes.append(inst)
                } else {
                    overlayTaps.append(inst)
                }
            }
        }
        selectedDotChunks = Self.buildDotChunks(selectedDots)
    }

    // MARK: - ヘルパー

    private func uploadRing<T>(_ array: [T], ring: inout [MTLBuffer?], caps: inout [Int], slot: Int) -> MTLBuffer? {
        guard let dev = device, !array.isEmpty else { return nil }
        let byteLen = array.count * MemoryLayout<T>.stride
        if ring[slot] == nil || caps[slot] < byteLen {
            let nextCap = max(byteLen, max(caps[slot] * 2, 4096))
            ring[slot] = dev.makeBuffer(length: nextCap, options: .storageModeShared)
            caps[slot] = ring[slot] != nil ? nextCap : 0
        }
        guard let buf = ring[slot] else { return nil }
        array.withUnsafeBytes { ptr in
            if let src = ptr.baseAddress {
                memcpy(buf.contents(), src, byteLen)
            }
        }
        return buf
    }

    private static func beatRange(in sortedBeats: [Double], lo: Double, hi: Double) -> Range<Int> {
        let n = sortedBeats.count
        guard n > 0, lo <= hi else { return 0..<0 }
        // lower_bound(lo)
        var l = 0, r = n
        while l < r {
            let m = (l + r) >> 1
            if sortedBeats[m] < lo { l = m + 1 } else { r = m }
        }
        let start = l
        // upper_bound(hi)
        l = start; r = n
        while l < r {
            let m = (l + r) >> 1
            if sortedBeats[m] <= hi { l = m + 1 } else { r = m }
        }
        return start..<l
    }

    private static func buildDotChunks(_ dots: [DotPoint]) -> [DotChunk] {
        guard !dots.isEmpty else { return [] }
        var chunks: [DotChunk] = []
        chunks.reserveCapacity(dots.count / dotsPerChunk + 1)
        var i = 0
        while i < dots.count {
            let end = min(dots.count, i + dotsPerChunk)
            var lo = Double.infinity
            var hi = -Double.infinity
            for k in i..<end {
                let b = dots[k].beat
                if b < lo { lo = b }
                if b > hi { hi = b }
            }
            chunks.append(DotChunk(startIndex: i, count: end - i, minBeat: lo, maxBeat: hi))
            i = end
        }
        return chunks
    }
}
