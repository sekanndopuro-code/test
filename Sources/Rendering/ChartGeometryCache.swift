import Foundation
import Metal

// MARK: - Beat 空間 GPU ジオメトリキャッシュ (編集・選択変更時のみ再構築)

/// 譜面の全スライドリボン・タップ・ウィップ・スライド点を Beat 空間のまま GPU バッファへ変換し、
/// `notesRevision` と `selectedIDs` が変わらない限り再生中・スクロール中は一切再構築しないキャッシュ。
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
    }

    struct DotChunk {
        let startIndex: Int
        let count: Int
        let minBeat: Double
        let maxBeat: Double
    }

    private let device: MTLDevice?

    private var cachedRevision: Int = -1
    private var cachedNoteCount: Int = -1
    private var cachedSelected: Set<NoteID> = []

    /// 再構築が行われた累計回数 (テスト・診断用)
    private(set) var buildCount: Int = 0

    // GPU バッファ & メタデータ
    private(set) var ribbonBuffer: MTLBuffer?
    private(set) var ribbonVertexCount: Int = 0
    private(set) var ribbonChunks: [RibbonChunk] = []

    private(set) var tapBuffer: MTLBuffer?
    private(set) var tapCount: Int = 0

    private(set) var wipeBuffer: MTLBuffer?
    private(set) var wipeCount: Int = 0

    // スライド点 (可視チャンクのみ 3pt 格子間引きして描画するため、チャンク付き配列で保持)
    private(set) var normalDots: [DotPoint] = []
    private(set) var normalDotChunks: [DotChunk] = []
    private(set) var selectedDots: [DotPoint] = []
    private(set) var selectedDotChunks: [DotChunk] = []

    private static let quadsPerChunk = 256
    private static let dotsPerChunk = 256

    init(device: MTLDevice? = MetalContext.shared?.device) {
        self.device = device
    }

    /// 必要時 (`notesRevision` または `selectedIDs` が変化したとき) のみキャッシュを再構築する。
    /// - Returns: 再構築を実行した場合 true
    @discardableResult
    func sync(notes: [Note], notesRevision: Int, selectedIDs: Set<NoteID>) -> Bool {
        if cachedRevision == notesRevision && cachedNoteCount == notes.count && cachedSelected == selectedIDs {
            return false
        }
        rebuild(notes: notes, notesRevision: notesRevision, selectedIDs: selectedIDs)
        return true
    }

    /// 強制的にキャッシュを破棄する (メモリ警告時など)
    func invalidate() {
        cachedRevision = -1
        cachedNoteCount = -1
        cachedSelected.removeAll()
        ribbonBuffer = nil
        ribbonVertexCount = 0
        ribbonChunks.removeAll(keepingCapacity: false)
        tapBuffer = nil
        tapCount = 0
        wipeBuffer = nil
        wipeCount = 0
        normalDots.removeAll(keepingCapacity: false)
        normalDotChunks.removeAll(keepingCapacity: false)
        selectedDots.removeAll(keepingCapacity: false)
        selectedDotChunks.removeAll(keepingCapacity: false)
    }

    private func rebuild(notes: [Note], notesRevision: Int, selectedIDs: Set<NoteID>) {
        cachedRevision = notesRevision
        cachedNoteCount = notes.count
        cachedSelected = selectedIDs
        buildCount += 1

        var ribbonVerts: [BeatRibbonVertex] = []
        var rChunks: [RibbonChunk] = []
        var taps: [NoteInstance] = []
        var wipes: [NoteInstance] = []
        var nDots: [DotPoint] = []
        var sDots: [DotPoint] = []

        // おおよその事前確保で再割当を抑制
        var estSegs = 0
        for n in notes { estSegs += n.segs.count }
        ribbonVerts.reserveCapacity(estSegs * 6)
        rChunks.reserveCapacity(max(1, estSegs / Self.quadsPerChunk + 1))
        taps.reserveCapacity(notes.count)
        nDots.reserveCapacity(estSegs + notes.count / 4)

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
        for n in notes {
            let isSel = hasSel && selectedIDs.contains(n.id)
            if n.isSlide {
                let col = isSel ? RGBA8.ribbonSelected : RGBA8.ribbonNormal
                let sb = n.beat.value
                let hwNorm = Float(n.w) * 0.5
                var prevB = sb
                var prevX = Float(n.x)
                var prevSplit = SplitBeat.split(prevB)

                if isSel {
                    sDots.append(DotPoint(xNorm: prevX, beat: prevB))
                } else {
                    nDots.append(DotPoint(xNorm: prevX, beat: prevB))
                }

                for s in n.segs {
                    let curB = sb + s.beat.value
                    let curX = Float(n.x + s.x)
                    let curSplit = SplitBeat.split(curB)
                    // seg の点は選択中でも通常色 (本家・Renderers.swift と一致)
                    nDots.append(DotPoint(xNorm: curX, beat: curB))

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
            } else {
                let sp = SplitBeat.split(n.beat.value)
                let inst = NoteInstance(
                    xNorm: Float(n.x),
                    wNorm: Float(n.w),
                    beatInt: sp.int,
                    beatFrac: sp.frac,
                    flags: isSel ? 1 : 0
                )
                if n.isWipe {
                    wipes.append(inst)
                } else {
                    taps.append(inst)
                }
            }
        }
        flushRibbonChunk()

        self.ribbonVertexCount = ribbonVerts.count
        self.ribbonChunks = rChunks
        self.tapCount = taps.count
        self.wipeCount = wipes.count
        self.normalDots = nDots
        self.normalDotChunks = Self.buildDotChunks(nDots)
        self.selectedDots = sDots
        self.selectedDotChunks = Self.buildDotChunks(sDots)

        if let dev = device {
            if !ribbonVerts.isEmpty {
                let len = ribbonVerts.count * MemoryLayout<BeatRibbonVertex>.stride
                self.ribbonBuffer = ribbonVerts.withUnsafeBytes { ptr in
                    dev.makeBuffer(bytes: ptr.baseAddress!, length: len, options: .storageModeShared)
                }
            } else {
                self.ribbonBuffer = nil
            }
            if !taps.isEmpty {
                let len = taps.count * MemoryLayout<NoteInstance>.stride
                self.tapBuffer = taps.withUnsafeBytes { ptr in
                    dev.makeBuffer(bytes: ptr.baseAddress!, length: len, options: .storageModeShared)
                }
            } else {
                self.tapBuffer = nil
            }
            if !wipes.isEmpty {
                let len = wipes.count * MemoryLayout<NoteInstance>.stride
                self.wipeBuffer = wipes.withUnsafeBytes { ptr in
                    dev.makeBuffer(bytes: ptr.baseAddress!, length: len, options: .storageModeShared)
                }
            } else {
                self.wipeBuffer = nil
            }
        } else {
            self.ribbonBuffer = nil
            self.tapBuffer = nil
            self.wipeBuffer = nil
        }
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
