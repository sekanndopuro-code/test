import SwiftUI
import UIKit
import Observation
import Metal
import MetalKit
import QuartzCore
import simd

// MARK: - トリプルバッファリング・バンパアロケータ動的 GPU バッファ

/// 1 フレーム内で何度頂点データを書き出しても同一スロットの前段ドローを上書きしない
/// 3 スロット式リニアアロケータ (`MTLBuffer` + `offset`)。
final class MetalFrameArena {
    private let device: MTLDevice
    private var buffers: [MTLBuffer?] = [nil, nil, nil]
    private var capacities: [Int] = [0, 0, 0]
    private var offsets: [Int] = [0, 0, 0]
    private var overflowBuffers: [[MTLBuffer]] = [[], [], []]

    init(device: MTLDevice) {
        self.device = device
    }

    /// フレーム開始時に該当スロットの書き込み位置を先頭へ戻す
    func beginFrame(slot: Int) {
        let idx = slot % 3
        offsets[idx] = 0
        overflowBuffers[idx].removeAll(keepingCapacity: true)
    }

    /// 配列を現在のスロットへ 16 バイト境界で追記し、(MTLBuffer, byteOffset) を返す
    func write<T>(_ array: [T], slot: Int) -> (buffer: MTLBuffer, offset: Int)? {
        guard !array.isEmpty else { return nil }
        let byteLen = array.count * MemoryLayout<T>.stride
        let alignedLen = (byteLen + 15) & ~15
        let idx = slot % 3

        if buffers[idx] == nil {
            let cap = max(alignedLen, 65536)
            buffers[idx] = device.makeBuffer(length: cap, options: .storageModeShared)
            capacities[idx] = cap
        }

        if offsets[idx] + alignedLen <= capacities[idx], let buf = buffers[idx] {
            let off = offsets[idx]
            array.withUnsafeBytes { raw in
                if let src = raw.baseAddress {
                    memcpy(buf.contents().advanced(by: off), src, byteLen)
                }
            }
            offsets[idx] = off + alignedLen
            return (buf, off)
        }

        // 容量不足時: 既存バッファは現フレームの描画用に overflow 側へ退避しつつ新バッファを確保
        if let old = buffers[idx] {
            overflowBuffers[idx].append(old)
        }
        let nextCap = max(alignedLen * 2, max(capacities[idx] * 2, 65536))
        guard let fresh = device.makeBuffer(length: nextCap, options: .storageModeShared) else { return nil }
        buffers[idx] = fresh
        capacities[idx] = nextCap
        array.withUnsafeBytes { raw in
            if let src = raw.baseAddress {
                memcpy(fresh.contents(), src, byteLen)
            }
        }
        offsets[idx] = alignedLen
        return (fresh, 0)
    }
}

// MARK: - プラグインスプライト用 MTLTexture キャッシュ

final class PluginMetalTextureCache {
    static let shared = PluginMetalTextureCache()
    private var textures: [ObjectIdentifier: MTLTexture] = [:]
    private var observer: NSObjectProtocol?

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.clear()
        }
    }

    deinit {
        if let o = observer { NotificationCenter.default.removeObserver(o) }
    }

    func clear() {
        textures.removeAll()
    }

    func texture(for image: UIImage, context: MetalContext) -> MTLTexture? {
        let key = ObjectIdentifier(image)
        if let cached = textures[key] { return cached }
        guard let cg = image.cgImage, let tex = context.makeTexture(from: cg) else { return nil }
        if textures.count > 64 { textures.removeAll() }
        textures[key] = tex
        return tex
    }
}

// MARK: - 軽量 CATextLayer プール (BPM / Effect / Order 番号 / FX HUD 用)

private struct LabelSpec: Equatable {
    enum Align: Equatable { case leading, center, trailing }
    let text: String
    let x: CGFloat
    let y: CGFloat
    let align: Align
    let fontSize: CGFloat
    let monospaced: Bool
    let bold: Bool
    let colorRGBA: UInt32
}

private final class EditorLabelOverlay {
    private weak var hostLayer: CALayer?
    private var layers: [CATextLayer] = []
    private var lastSpecs: [LabelSpec] = []

    init(host: CALayer) {
        self.hostLayer = host
    }

    func update(specs: [LabelSpec], scale: CGFloat) {
        if specs == lastSpecs { return }
        lastSpecs = specs
        guard let host = hostLayer else { return }

        let disabledActions: [String: CAAction] = [
            "position": NSNull(),
            "bounds": NSNull(),
            "frame": NSNull(),
            "hidden": NSNull(),
            "string": NSNull(),
            "font": NSNull(),
            "fontSize": NSNull(),
            "foregroundColor": NSNull(),
            "contents": NSNull()
        ]

        while layers.count < specs.count {
            let l = CATextLayer()
            l.contentsScale = scale
            l.actions = disabledActions
            l.isWrapped = false
            host.addSublayer(l)
            layers.append(l)
        }

        for i in 0..<layers.count {
            let l = layers[i]
            if i >= specs.count {
                if !l.isHidden { l.isHidden = true }
                continue
            }
            let s = specs[i]
            if l.isHidden { l.isHidden = false }
            l.contentsScale = scale

            let font: UIFont
            if s.monospaced {
                font = UIFont.monospacedSystemFont(ofSize: s.fontSize, weight: s.bold ? .semibold : .regular)
            } else {
                font = UIFont.systemFont(ofSize: s.fontSize, weight: s.bold ? .bold : .regular)
            }
            let r = CGFloat((s.colorRGBA >> 24) & 0xFF) / 255.0
            let g = CGFloat((s.colorRGBA >> 16) & 0xFF) / 255.0
            let b = CGFloat((s.colorRGBA >> 8) & 0xFF) / 255.0
            let a = CGFloat(s.colorRGBA & 0xFF) / 255.0
            let uiColor = UIColor(red: r, green: g, blue: b, alpha: a)

            let size = (s.text as NSString).size(withAttributes: [.font: font])
            let w = ceil(size.width) + 2
            let h = ceil(size.height) + 1
            let xPos: CGFloat
            switch s.align {
            case .leading:  xPos = s.x
            case .center:   xPos = s.x - w * 0.5
            case .trailing: xPos = s.x - w
            }

            l.font = font
            l.fontSize = s.fontSize
            l.foregroundColor = uiColor.cgColor
            l.string = s.text
            l.alignmentMode = (s.align == .center) ? .center : (s.align == .trailing ? .right : .left)
            l.frame = CGRect(x: xPos, y: s.y - h * 0.5, width: w, height: h)
        }
    }
}

// MARK: - レイアウト / ウィンドウ参加を通知する MTKView

/// SwiftUI は makeUIView → updateUIView を「まだウィンドウに載っていない・サイズ 0」の状態で呼ぶ。
/// `isPaused = true` / `enableSetNeedsDisplay = false` の MTKView は自動再描画しないため、
/// レイアウト確定・ウィンドウ参加を検知してコーディネータへ再描画を依頼する。
final class EditorLaneMTKView: MTKView {
    var onWindowJoined: (() -> Void)?
    var onBoundsChanged: (() -> Void)?
    private var lastLaidOutSize: CGSize = .zero

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onWindowJoined?() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let s = bounds.size
        guard s.width > 1, s.height > 1 else { return }
        if abs(s.width - lastLaidOutSize.width) > 0.5 || abs(s.height - lastLaidOutSize.height) > 0.5 {
            lastLaidOutSize = s
            onBoundsChanged?()
        }
    }
}

// MARK: - SwiftUI Representable

struct EditorLaneMetalView: UIViewRepresentable {
    let state: EditorState
    let laneSize: CGSize
    let spillL: CGFloat
    let spillR: CGFloat

    func makeCoordinator() -> EditorLaneMetalCoordinator {
        EditorLaneMetalCoordinator(state: state)
    }

    func makeUIView(context: Context) -> MTKView {
        let view = EditorLaneMTKView(frame: .zero, device: MetalContext.shared?.device)
        view.onWindowJoined = { [weak coordinator = context.coordinator] in
            coordinator?.requestRedraw(force: true)
        }
        view.onBoundsChanged = { [weak coordinator = context.coordinator] in
            coordinator?.requestRedraw(force: false)
        }
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.framebufferOnly = true
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.isUserInteractionEnabled = false
        view.delegate = context.coordinator
        context.coordinator.attach(view: view)
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.update(
            state: state,
            laneSize: laneSize,
            spillL: spillL,
            spillR: spillR,
            view: uiView
        )
    }

    static func dismantleUIView(_ uiView: MTKView, coordinator: EditorLaneMetalCoordinator) {
        coordinator.detach()
    }
}

// MARK: - Coordinator (MTKViewDelegate + 単一 120Hz CADisplayLink 同期フック)

final class EditorLaneMetalCoordinator: NSObject, MTKViewDelegate {
        private weak var state: EditorState?
        private weak var mtkView: MTKView?
        private var labelOverlay: EditorLabelOverlay?
        private var displayObserverID: Int?
        private var observingState = false
        private var memoryObserver: NSObjectProtocol?
        private var activeObserver: NSObjectProtocol?
        private var pendingRedrawOnForeground = false
        private var pendingRedrawAfterInflight = false

        private var laneSize: CGSize = .zero
        private var spillL: CGFloat = 0
        private var spillR: CGFloat = 0

        private let geometryCache = ChartGeometryCache()
        private let frameArena: MetalFrameArena?
        private let inflightSem = DispatchSemaphore(value: 3)
        private var frameSlot = 0

        // 再利用 CPU 配列 (毎フレームのヒープ再割当をゼロ化)
        private var bgSolidVerts: [SolidVertex] = []
        private var fgSolidVerts: [SolidVertex] = []
        private var fxRibbonVerts: [SolidVertex] = []
        private var fxTapInsts: [NoteInstance] = []
        private var fxWipeInsts: [NoteInstance] = []
        private var normalDotVerts: [TexturedVertex] = []
        private var selDotVerts: [TexturedVertex] = []
        private var digitVerts: [TexturedVertex] = []
        private var seenDotCells = Set<Int>()
        private var labels: [LabelSpec] = []
        private var backgroundObserver: NSObjectProtocol?
        private var isBackgrounded: Bool = false
        private var lastCommandBuffer: MTLCommandBuffer?

        init(state: EditorState) {
            self.state = state
            self.frameArena = MetalContext.shared.map { MetalFrameArena(device: $0.device) }
            super.init()
            bgSolidVerts.reserveCapacity(8192)
            fgSolidVerts.reserveCapacity(2048)
            normalDotVerts.reserveCapacity(2048)
            selDotVerts.reserveCapacity(512)
            digitVerts.reserveCapacity(1024)
            seenDotCells.reserveCapacity(512)
            labels.reserveCapacity(16)

            memoryObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.geometryCache.invalidate()
                self?.pendingRedrawOnForeground = true
            }
            backgroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self = self else { return }
                self.isBackgrounded = true
                self.pendingRedrawOnForeground = true
                self.lastCommandBuffer?.waitUntilCompleted()
                self.lastCommandBuffer = nil
            }
            activeObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self = self else { return }
                self.isBackgrounded = false
                self.pendingRedrawOnForeground = false
                self.requestRedraw(force: true)
            }
        }

        deinit {
            detach()
            if let o = memoryObserver { NotificationCenter.default.removeObserver(o) }
            if let o = backgroundObserver { NotificationCenter.default.removeObserver(o) }
            if let o = activeObserver { NotificationCenter.default.removeObserver(o) }
        }

        func attach(view: MTKView) {
            self.mtkView = view
            self.labelOverlay = EditorLabelOverlay(host: view.layer)
            registerDisplayHook()
            startObservingState()
        }

        func detach() {
            observingState = false
            if let id = displayObserverID {
                state?.removeFrameObserver(id)
                displayObserverID = nil
            }
            mtkView = nil
        }

        private func registerDisplayHook() {
            guard displayObserverID == nil, let st = state else { return }
            displayObserverID = st.addFrameObserver { [weak self] in
                self?.renderNow()
            }
        }

        /// SwiftUI の body 再評価を介さず `@Observable` ストアの変更を直接監視し、
        /// 変化があったフレームだけ MTKView へ再描画を依頼する。
        private func startObservingState() {
            guard !observingState else { return }
            observingState = true
            observeStateOnce()
        }

        private func observeStateOnce() {
            guard observingState, let st = state else { return }
            withObservationTracking {
                let vp = st.viewport
                let doc = st.document
                let t = st.tools
                let ov = st.overlay
                let s = st.settings
                let bd = st.bpmDetect
                _ = vp.viewBeat
                _ = vp.zoomLevel
                _ = vp.snapDen
                _ = vp.fxMode
                _ = vp.compactLayout
                _ = vp.audioVisualRevision
                _ = doc.revision
                _ = doc.chart.notesRevision
                _ = t.editing
                _ = t.traceWipeMode
                _ = t.traceLayerActive
                _ = t.traceHosts.count
                _ = t.traceSlides.count
                _ = t.lockedNoteIDs
                _ = t.hasLayer2
                _ = t.activeLayer
                _ = t.tool
                _ = t.selectedIDs
                _ = t.orderIDs
                _ = t.slideDraft
                _ = t.modifySlideID
                _ = t.modifyPoint
                _ = t.gridLines
                _ = t.lassoPoints
                _ = t.rangeStart
                _ = t.rangeEnd
                _ = ov.pluginSprites
                _ = s.clipNotesToTrack
                _ = s.noteHeightScale
                _ = s.showWaveform
                _ = s.waveformOpacity
                _ = s.waveformContrast
                _ = s.showSpectrogram
                _ = s.spectrogramMode
                _ = s.spectrogramChannel
                _ = s.spectrogramSuppressFlutter
                _ = s.spectrogramOpacity
                _ = s.spectrogramContrast
                _ = s.melodyStrength
                _ = s.melodyThreshold
                _ = s.edgeStrength
                _ = s.edgeThreshold
                _ = s.clampToSongLength
                _ = bd.active
                _ = bd.viewSec
                _ = bd.visibleSec
                _ = bd.tool
                _ = bd.revision
                _ = bd.rangeStartSec
                _ = bd.rangeEndSec
            } onChange: { [weak self] in
                DispatchQueue.main.async {
                    guard let self = self, self.observingState else { return }
                    self.observeStateOnce()
                    if self.hasRenderedFrame && (self.state?.viewport.isPlaying ?? false) {
                        return
                    }
                    if !self.redrawQueued {
                        if !self.hasRenderedFrame { self.retryCount = 0 }
                        self.renderNow()
                    }
                }
            }
        }

        func update(state: EditorState, laneSize: CGSize, spillL: CGFloat, spillR: CGFloat, view: MTKView) {
            if self.state !== state {
                if let id = displayObserverID {
                    self.state?.removeFrameObserver(id)
                    displayObserverID = nil
                }
                self.state = state
                registerDisplayHook()
                observingState = false
                startObservingState()
            }
            self.mtkView = view
            self.laneSize = laneSize
            self.spillL = spillL
            self.spillR = spillR
            // 再生中かつ初回描画済みなら 120Hz CADisplayLink が直接描くため重複ドローしない
            if hasRenderedFrame && state.viewport.isPlaying {
                return
            }
            requestRedraw(force: !hasRenderedFrame)
        }

        /// 初回起動直後のレイアウト確定待ち専用のリトライ管理 (初回コミット完了後は停止)
        private var hasRenderedFrame = false
        private var retryCount = 0
        private var retryScheduled = false
        private var redrawQueued = false
        private var lastDrawableSize: CGSize = .zero

        func renderNow() {
            guard let view = mtkView else { return }
            guard MetalContext.isForegroundDrawable(for: view) else {
                pendingRedrawOnForeground = true
                return
            }
            guard view.bounds.width > 1, view.bounds.height > 1,
                  laneSize.width > 1, laneSize.height > 1 else {
                if !hasRenderedFrame { scheduleRetry() }
                return
            }
            view.draw()
        }

        /// 同一ランループ内の複数回の再描画要求を 1 回にまとめる (重複 draw() による drawable 枯渇を防ぐ)
        func requestRedraw(force: Bool) {
            if !force && hasRenderedFrame && (state?.viewport.isPlaying ?? false) {
                return
            }
            guard !redrawQueued else { return }
            redrawQueued = true
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.redrawQueued = false
                if !self.hasRenderedFrame { self.retryCount = 0 }
                self.renderNow()
            }
        }

        private func scheduleRetry() {
            guard !hasRenderedFrame, mtkView != nil, !retryScheduled, retryCount < 60 else { return }
            retryScheduled = true
            retryCount += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                guard let self = self else { return }
                self.retryScheduled = false
                self.renderNow()
            }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            guard size.width > 1, size.height > 1 else { return }
            if abs(size.width - lastDrawableSize.width) > 0.5 || abs(size.height - lastDrawableSize.height) > 0.5 {
                lastDrawableSize = size
                requestRedraw(force: !hasRenderedFrame)
            }
        }

        func draw(in view: MTKView) {
            guard !isBackgrounded, MetalContext.isForegroundDrawable(for: view) else {
                pendingRedrawOnForeground = true
                return
            }
            guard let ctx = MetalContext.shared,
                  let st = state,
                  let arena = frameArena,
                  laneSize.width > 1, laneSize.height > 1,
                  view.bounds.width > 1, view.bounds.height > 1,
                  view.drawableSize.width > 1, view.drawableSize.height > 1 else {
                if !hasRenderedFrame { scheduleRetry() }
                return
            }

            // メインスレッドを長時間ブロックしない (GPU 3 フレーム埋まっていたらスキップし、直後に最新状態を必ず再描画)
            guard inflightSem.wait(timeout: .now() + 0.004) == .success else {
                if !pendingRedrawAfterInflight {
                    pendingRedrawAfterInflight = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.008) { [weak self] in
                        guard let self = self, self.pendingRedrawAfterInflight else { return }
                        self.pendingRedrawAfterInflight = false
                        self.requestRedraw(force: false)
                    }
                }
                return
            }
            var committed = false
            defer { if !committed { inflightSem.signal() } }

            guard let passDesc = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable else {
                if !hasRenderedFrame { scheduleRetry() }
                return
            }
            guard let cmdBuf = ctx.commandQueue.makeCommandBuffer(),
                  let enc = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) else { return }

            let slot = frameSlot
            frameSlot = (frameSlot + 1) % 3
            arena.beginFrame(slot: slot)

            let viewW = Float(view.bounds.width)
            let viewH = Float(view.bounds.height)
            let drawW = Int(view.drawableSize.width)
            let drawH = Int(view.drawableSize.height)
            let contentScale = max(1.0, view.contentScaleFactor)
            let ox = Float(spillL)
            let g = st.geo(laneSize)

            var ortho = MatrixUniform(matrix: MetalContext.orthoMatrix(width: viewW, height: viewH))
            let viewSplit = SplitBeat.split(g.viewBeat)
            var editorUniform = EditorUniforms(
                viewportSize: SIMD2<Float>(viewW, viewH),
                trackL: Float(g.trackL),
                trackW: Float(g.trackW),
                playY: Float(g.playY),
                ppb: Float(g.ppb),
                viewBeatInt: viewSplit.int,
                viewBeatFrac: viewSplit.frac,
                noteScale: Float(g.noteScale),
                barLift: Float(LaneRenderer.barLift),
                spillL: ox,
                pixelScale: Float(1.0 / contentScale)
            )

            let fullScissor = MTLScissorRect(x: 0, y: 0, width: max(1, drawW), height: max(1, drawH))
            let trackScissor = Self.clampedScissor(
                x: Double(spillL + g.trackL) * Double(contentScale),
                y: 0,
                w: Double(g.trackW) * Double(contentScale),
                h: Double(drawH),
                maxW: drawW,
                maxH: drawH
            )

            bgSolidVerts.removeAll(keepingCapacity: true)
            fgSolidVerts.removeAll(keepingCapacity: true)
            labels.removeAll(keepingCapacity: true)

            // 1) 左拍番号欄の半透明パネル (Color.timePanel)
            Self.appendRect(&bgSolidVerts, x: ox, y: 0, w: Float(g.trackL), h: Float(g.H), color: .timePanel)

            // まず左パネルを描画 (スペクトログラムの下)
            if let slice = arena.write(bgSolidVerts, slot: slot) {
                enc.setRenderPipelineState(ctx.solidPipeline)
                enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
                enc.setVertexBytes(&ortho, length: MemoryLayout<MatrixUniform>.stride, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: bgSolidVerts.count)
            }
            bgSolidVerts.removeAll(keepingCapacity: true)

            // 2) スペクトログラム & 波形 (トラック内にクリップ)
            let specOptions = st.spectrogramOptions
            let specMode = specOptions.mode
            let spec = st.showSpectrogram ? st.audioVisuals.spectrogram(for: specOptions) : nil
            let wave = st.showWaveform ? st.audioVisuals.waveform : nil
            if spec != nil || wave != nil {
                let segs = LaneRenderer.visualSegments(g, st)
                if !segs.isEmpty {
                    let offSec = Double(st.chart.offsetMs) / 1000.0
                    if let spec = spec, let ts = trackScissor {
                        let strength: Float
                        let threshold: Float
                        switch specMode {
                        case .standard:
                            strength = 0
                            threshold = 0
                        case .melody:
                            strength = Float(st.melodyStrength)
                            threshold = Float(st.melodyThreshold)
                        case .edge2D:
                            strength = Float(st.edgeStrength)
                            threshold = Float(st.edgeThreshold)
                        }
                        var specUniform = SpectrogramUniforms(
                            opacity: Float(st.spectrogramOpacity),
                            contrast: Float(st.spectrogramContrast),
                            strength: strength,
                            threshold: threshold,
                            mode: specMode.shaderModeID
                        )
                        enc.setScissorRect(ts)
                        drawSpectrogram(enc: enc, ctx: ctx, g: g, ox: ox, spec: spec, segs: segs, offSec: offSec, ortho: &ortho, uniform: &specUniform)
                        enc.setScissorRect(fullScissor)
                    }
                    if let wave = wave {
                        appendWaveform(into: &bgSolidVerts, g: g, ox: ox, wf: wave, segs: segs, offSec: offSec,
                                       opacity: st.waveformOpacity, contrast: st.waveformContrast)
                    }
                }
            }

            // 3) 縦グリッド線 + 4) 横拍分割線 + 5) BPM + 6) Effect + 7) Time range
            let fxRangesList: [FXRange] = (!g.bpmDetectMode ? g.fx.map { LaneRenderer.fxRanges(g, $0, minSec: st.minSec, totalSec: st.totalSec) } : nil) ?? []
            appendVLines(into: &bgSolidVerts, g: g, ox: ox, lines: st.gridLines)
            if g.bpmDetectMode {
                appendBPMDetectOverlays(into: &bgSolidVerts, labels: &labels, g: g, ox: ox, state: st)
            } else {
                if g.fx != nil {
                    for r in fxRangesList where r.pxPerBeat >= 1 {
                        appendHLines(into: &bgSolidVerts, g: g, ox: ox, den: st.snapDen, from: r.lo, to: r.hi, pxPerBeat: r.pxPerBeat, within: true)
                    }
                } else {
                    appendHLines(into: &bgSolidVerts, g: g, ox: ox, den: st.snapDen, from: g.beatOf(g.H), to: g.beatOf(0), pxPerBeat: g.ppb, within: false)
                }
                appendBPM(into: &bgSolidVerts, labels: &labels, g: g, ox: ox, state: st)
                appendEffects(into: &bgSolidVerts, labels: &labels, g: g, ox: ox, state: st)
                if g.fx == nil {
                    appendRange(into: &bgSolidVerts, g: g, ox: ox, state: st)
                }
            }

            // 背景ソリッド要素 (波形・グリッド・BPM/Effect点線・Range) を一括ドローコール
            if !bgSolidVerts.isEmpty, let slice = arena.write(bgSolidVerts, slot: slot) {
                enc.setRenderPipelineState(ctx.solidPipeline)
                enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
                enc.setVertexBytes(&ortho, length: MemoryLayout<MatrixUniform>.stride, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: bgSolidVerts.count)
            }

            // 8) ノーツ本体 (clipNotesToTrack 時は MTLScissorRect で切り抜き)
            let clippedNotes = st.clipNotesToTrack
            if clippedNotes {
                if let ts = trackScissor {
                    enc.setScissorRect(ts)
                }
            }
            if !clippedNotes || trackScissor != nil {
                if g.bpmDetectMode {
                    drawBPMDetectMarkers(
                        enc: enc, ctx: ctx, g: g, state: st, ox: ox, slot: slot,
                        editorUniform: &editorUniform, arena: arena
                    )
                } else if let fx = g.fx {
                    drawFXNotes(
                        enc: enc, ctx: ctx, g: g, fx: fx, state: st, ranges: fxRangesList,
                        ox: ox, slot: slot, ortho: &ortho, editorUniform: &editorUniform,
                        arena: arena
                    )
                } else {
                    drawNormalNotes(
                        enc: enc, ctx: ctx, g: g, state: st, ox: ox, slot: slot,
                        ortho: &ortho, editorUniform: &editorUniform, arena: arena
                    )
                }
            }
            if clippedNotes {
                enc.setScissorRect(fullScissor)
            }

            // 9) ツールオーバーレイ (通常モード / BPM特定モード)
            if g.bpmDetectMode {
                appendLasso(into: &fgSolidVerts, ox: ox, state: st)
            } else if g.fx == nil {
                appendTraceHostMarkers(into: &fgSolidVerts, labels: &labels, g: g, ox: ox, state: st)
                appendOrder(into: &fgSolidVerts, labels: &labels, g: g, ox: ox, state: st)
                drawPluginSprites(enc: enc, ctx: ctx, g: g, ox: ox, state: st, ortho: &ortho)
                appendSlideModify(into: &fgSolidVerts, g: g, ox: ox, state: st)
                drawSlideDraft(
                    enc: enc, ctx: ctx, fgVerts: &fgSolidVerts, g: g, ox: ox, state: st,
                    editorUniform: &editorUniform
                )
                appendLasso(into: &fgSolidVerts, ox: ox, state: st)
            }

            // 10) シアン再生ライン
            Self.appendRect(
                &fgSolidVerts,
                x: ox + Float(g.trackL),
                y: Float(g.playY) - 1.25,
                w: Float(g.trackW),
                h: 2.5,
                color: .laneCyan
            )

            // 12-a) FX HUD 背景プレート
            if let fx = g.fx {
                appendFXHud(into: &fgSolidVerts, labels: &labels, g: g, ox: ox, fx: fx)
            }

            // 前景ソリッド要素 (Order・SlideModify・Draft輪・Lasso・再生ライン・FX HUD板) を一括描画
            if !fgSolidVerts.isEmpty, let slice = arena.write(fgSolidVerts, slot: slot) {
                enc.setRenderPipelineState(ctx.solidPipeline)
                enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
                enc.setVertexBytes(&ortho, length: MemoryLayout<MatrixUniform>.stride, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: fgSolidVerts.count)
            }

            // 11) 左端の拍番号 (DigitAtlas で 1 ドローコール。BPM特定モードでは非表示)
            if !g.bpmDetectMode {
                drawBeatNumbers(
                    enc: enc, ctx: ctx, g: g, ox: ox, state: st,
                    fxRanges: fxRangesList, slot: slot, ortho: &ortho, arena: arena
                )
            }

            enc.endEncoding()
            cmdBuf.present(drawable)
            let sem = inflightSem
            cmdBuf.addCompletedHandler { _ in
                sem.signal()
            }
            cmdBuf.commit()
            lastCommandBuffer = cmdBuf
            committed = true
            hasRenderedFrame = true
            retryCount = 0

            // テキストオーバーレイ同期 (変更があるときのみ CATextLayer 更新)
            labelOverlay?.update(specs: labels, scale: contentScale)
        }

        // MARK: - 通常モードのノーツ GPU 描画

        private func drawNormalNotes(
            enc: MTLRenderCommandEncoder,
            ctx: MetalContext,
            g: LaneGeo,
            state: EditorState,
            ox: Float,
            slot: Int,
            ortho: inout MatrixUniform,
            editorUniform: inout EditorUniforms,
            arena: MetalFrameArena
        ) {
            let isDragging = (state.dragMode == .moving || state.dragMode == .segDrag || !state.tools.widthTargets.isEmpty)
            geometryCache.sync(
                notes: state.chart.notes,
                notesRevision: state.chart.notesRevision,
                selectedIDs: state.selectedIDs,
                isDragging: isDragging,
                lockedIDs: state.effectiveLockedNoteIDs
            )

            let loBeat = g.beatOf(g.H) - 0.1
            let hiBeat = g.beatOf(0) + 0.1
            let barMarginBeat = g.ppb > 0 ? Double(LaneRenderer.barTopReach(scale: g.noteScale) + 24.0) / g.ppb : 0.5
            let barLo = g.beatOf(g.H) - barMarginBeat
            let barHi = g.beatOf(0) + barMarginBeat

            // 1) スライドリボン (静的層チャンクカリング → 選択/ドラッグ動的オーバーレイ層)
            let hasStaticRibbon = (geometryCache.ribbonBuffer != nil && !geometryCache.ribbonChunks.isEmpty)
            let hasOverlayRibbon = !geometryCache.overlayRibbonVerts.isEmpty
            if hasStaticRibbon || hasOverlayRibbon {
                enc.setRenderPipelineState(ctx.beatRibbonPipeline)
                enc.setVertexBytes(&editorUniform, length: MemoryLayout<EditorUniforms>.stride, index: 1)

                if let rBuf = geometryCache.ribbonBuffer, !geometryCache.ribbonChunks.isEmpty {
                    enc.setVertexBuffer(rBuf, offset: 0, index: 0)
                    // 連続する可視チャンクを結合してドローコール数を最小化
                    var runStart = -1
                    var runCount = 0
                    for chunk in geometryCache.ribbonChunks {
                        if chunk.maxBeat >= loBeat && chunk.minBeat <= hiBeat {
                            if runStart < 0 {
                                runStart = chunk.vertexOffset
                                runCount = chunk.vertexCount
                            } else if runStart + runCount == chunk.vertexOffset {
                                runCount += chunk.vertexCount
                            } else {
                                enc.drawPrimitives(type: .triangle, vertexStart: runStart, vertexCount: runCount)
                                runStart = chunk.vertexOffset
                                runCount = chunk.vertexCount
                            }
                        } else if runStart >= 0 {
                            enc.drawPrimitives(type: .triangle, vertexStart: runStart, vertexCount: runCount)
                            runStart = -1
                            runCount = 0
                        }
                    }
                    if runStart >= 0 && runCount > 0 {
                        enc.drawPrimitives(type: .triangle, vertexStart: runStart, vertexCount: runCount)
                    }
                }

                if hasOverlayRibbon, let slice = arena.write(geometryCache.overlayRibbonVerts, slot: slot) {
                    enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: geometryCache.overlayRibbonVerts.count)
                }
            }

            // 2) タップ (静的層: 拍順二分探索カリング → 動的オーバーレイ層)
            let tapRange = geometryCache.visibleTapRange(loBeat: barLo, hiBeat: barHi)
            let hasStaticTap = (geometryCache.tapBuffer != nil && !tapRange.isEmpty)
            let hasOverlayTap = !geometryCache.overlayTaps.isEmpty
            if hasStaticTap || hasOverlayTap {
                enc.setRenderPipelineState(ctx.tapInstancePipeline)
                enc.setVertexBytes(&editorUniform, length: MemoryLayout<EditorUniforms>.stride, index: 1)
                if let tBuf = geometryCache.tapBuffer, !tapRange.isEmpty {
                    let byteOffset = tapRange.lowerBound * MemoryLayout<NoteInstance>.stride
                    enc.setVertexBuffer(tBuf, offset: byteOffset, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: tapRange.count)
                }
                if hasOverlayTap, let slice = arena.write(geometryCache.overlayTaps, slot: slot) {
                    enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: geometryCache.overlayTaps.count)
                }
            }

            // 3) ウィップ (静的層: 拍順二分探索カリング → 動的オーバーレイ層)
            let wipeRange = geometryCache.visibleWipeRange(loBeat: barLo, hiBeat: barHi)
            let hasStaticWipe = (geometryCache.wipeBuffer != nil && !wipeRange.isEmpty)
            let hasOverlayWipe = !geometryCache.overlayWipes.isEmpty
            if hasStaticWipe || hasOverlayWipe {
                enc.setRenderPipelineState(ctx.wipeInstancePipeline)
                enc.setVertexBytes(&editorUniform, length: MemoryLayout<EditorUniforms>.stride, index: 1)
                if let wBuf = geometryCache.wipeBuffer, !wipeRange.isEmpty {
                    let byteOffset = wipeRange.lowerBound * MemoryLayout<NoteInstance>.stride
                    enc.setVertexBuffer(wBuf, offset: byteOffset, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: wipeRange.count)
                }
                if hasOverlayWipe, let slice = arena.write(geometryCache.overlayWipes, slot: slot) {
                    enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: geometryCache.overlayWipes.count)
                }
            }

            // 4) スライドの点 (可視チャンクのみ 3pt 格子間引きして 1〜2 ドローコール)
            if let dotTex = ctx.dotTextures {
                let marginBeat = g.ppb > 0 ? 24.0 / g.ppb : 0.25
                let dotLo = g.beatOf(g.H) - marginBeat
                let dotHi = g.beatOf(0) + marginBeat
                let r = dotTex.radiusPt

                normalDotVerts.removeAll(keepingCapacity: true)
                selDotVerts.removeAll(keepingCapacity: true)

                collectDots(
                    dots: geometryCache.normalDots,
                    chunks: geometryCache.normalDotChunks,
                    hiddenFlags: geometryCache.dotHidden,
                    loBeat: dotLo,
                    hiBeat: dotHi,
                    g: g,
                    ox: ox,
                    r: r,
                    into: &normalDotVerts
                )
                if !geometryCache.overlayNormalDots.isEmpty {
                    collectDotList(
                        dots: geometryCache.overlayNormalDots,
                        loBeat: dotLo,
                        hiBeat: dotHi,
                        g: g,
                        ox: ox,
                        r: r,
                        into: &normalDotVerts
                    )
                }
                collectDots(
                    dots: geometryCache.selectedDots,
                    chunks: geometryCache.selectedDotChunks,
                    hiddenFlags: nil,
                    loBeat: dotLo,
                    hiBeat: dotHi,
                    g: g,
                    ox: ox,
                    r: r,
                    into: &selDotVerts
                )

                if !normalDotVerts.isEmpty || !selDotVerts.isEmpty {
                    enc.setRenderPipelineState(ctx.texturedPremulPipeline)
                    enc.setVertexBytes(&ortho, length: MemoryLayout<MatrixUniform>.stride, index: 1)
                    enc.setFragmentSamplerState(ctx.linearSampler, index: 0)
                    if !normalDotVerts.isEmpty, let slice = arena.write(normalDotVerts, slot: slot) {
                        enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
                        enc.setFragmentTexture(dotTex.normal, index: 0)
                        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: normalDotVerts.count)
                    }
                    if !selDotVerts.isEmpty, let slice = arena.write(selDotVerts, slot: slot) {
                        enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
                        enc.setFragmentTexture(dotTex.selected, index: 0)
                        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: selDotVerts.count)
                    }
                }
            }
        }

        private func collectDots(
            dots: [ChartGeometryCache.DotPoint],
            chunks: [ChartGeometryCache.DotChunk],
            hiddenFlags: [Bool]?,
            loBeat: Double,
            hiBeat: Double,
            g: LaneGeo,
            ox: Float,
            r: Float,
            into out: inout [TexturedVertex]
        ) {
            seenDotCells.removeAll(keepingCapacity: true)
            guard !chunks.isEmpty else { return }
            let hLim = Float(g.H) + 24.0
            let trackL = Float(g.trackL)
            let trackW = Float(g.trackW)
            let inv255 = trackW / 255.0
            for ch in chunks {
                if ch.maxBeat < loBeat || ch.minBeat > hiBeat { continue }
                let end = ch.startIndex + ch.count
                for idx in ch.startIndex..<end {
                    if let hidden = hiddenFlags, idx < hidden.count, hidden[idx] { continue }
                    let d = dots[idx]
                    if d.beat < loBeat || d.beat > hiBeat { continue }
                    let py = Float(g.py(d.beat))
                    if py < -24.0 || py > hLim { continue }
                    let px = ox + trackL + d.xNorm * inv255
                    let gx = Int(floor(px / 3.0))
                    let gy = Int(floor(py / 3.0))
                    if !seenDotCells.insert(gx &* 4096 &+ gy).inserted { continue }
                    Self.appendTexturedQuad(
                        &out,
                        x0: px - r, y0: py - r,
                        x1: px + r, y1: py + r,
                        u0: 0, v0: 0, u1: 1, v1: 1,
                        tint: d.dimmed ? RGBA8(r: 255, g: 255, b: 255, a: 72) : .white
                    )
                }
            }
        }

        private func collectDotList(
            dots: [ChartGeometryCache.DotPoint],
            loBeat: Double,
            hiBeat: Double,
            g: LaneGeo,
            ox: Float,
            r: Float,
            into out: inout [TexturedVertex]
        ) {
            guard !dots.isEmpty else { return }
            let hLim = Float(g.H) + 24.0
            let trackL = Float(g.trackL)
            let trackW = Float(g.trackW)
            let inv255 = trackW / 255.0
            for d in dots {
                if d.beat < loBeat || d.beat > hiBeat { continue }
                let py = Float(g.py(d.beat))
                if py < -24.0 || py > hLim { continue }
                let px = ox + trackL + d.xNorm * inv255
                let gx = Int(floor(px / 3.0))
                let gy = Int(floor(py / 3.0))
                if !seenDotCells.insert(gx &* 4096 &+ gy).inserted { continue }
                Self.appendTexturedQuad(
                    &out,
                    x0: px - r, y0: py - r,
                    x1: px + r, y1: py + r,
                    u0: 0, v0: 0, u1: 1, v1: 1,
                    tint: .white
                )
            }
        }

        // MARK: - FX モードのノーツ GPU 描画

        private func drawFXNotes(
            enc: MTLRenderCommandEncoder,
            ctx: MetalContext,
            g: LaneGeo,
            fx: FXWarp,
            state: EditorState,
            ranges: [FXRange],
            ox: Float,
            slot: Int,
            ortho: inout MatrixUniform,
            editorUniform: inout EditorUniforms,
            arena: MetalFrameArena
        ) {
            if ranges.isEmpty { return }
            let pps = g.fxPxPerSec(fx)
            let now = fx.nowSec
            let keep = LaneRenderer.fxKeepBeats > 0 ? fx.time.sec(atBeat: fx.time.beat(atSec: now) - LaneRenderer.fxKeepBeats) : now
            let useCompiledTrace = state.hasTraceHosts
            let notes = useCompiledTrace ? state.fxDisplayChart.notes : state.chart.notes

            var cand: [Int] = []
            if useCompiledTrace {
                cand.reserveCapacity(notes.count)
                for i in notes.indices {
                    let n = notes[i]
                    var loB = n.beat.value
                    var hiB = loB
                    if !n.segs.isEmpty {
                        for s in n.segs {
                            let sb = loB + s.beat.value
                            if sb < loB { loB = sb }
                            if sb > hiB { hiB = sb }
                        }
                    }
                    for r in ranges {
                        if hiB >= r.lo && loB <= r.hi {
                            cand.append(i)
                            break
                        }
                    }
                }
            } else if ranges.count == 1 {
                cand = state.notesOverlapping(lo: ranges[0].lo, hi: ranges[0].hi)
            } else {
                var seen = Set<Int>()
                for r in ranges {
                    for i in state.notesOverlapping(lo: r.lo, hi: r.hi) where seen.insert(i).inserted { cand.append(i) }
                }
                cand.sort()
            }
            if cand.isEmpty { return }

            @inline(__always)
            func yOf(_ p: Double) -> CGFloat { g.playY - CGFloat((p - fx.pNow) * pps) }

            fxRibbonVerts.removeAll(keepingCapacity: true)
            fxTapInsts.removeAll(keepingCapacity: true)
            fxWipeInsts.removeAll(keepingCapacity: true)

            let fxMaxQuads = 120_000
            let fxMaxBars = 600
            let topDist = Double(g.playY) / pps + 0.05
            let negFrom = fx.map.negFrom
            var xs: [CGFloat] = []
            var ys: [CGFloat] = []
            var ts: [Double] = []
            var quads = 0

            for i in cand where notes[i].isSlide {
                if quads >= fxMaxQuads { break }
                let n = notes[i]
                let sb = n.beat.value
                xs.removeAll(keepingCapacity: true)
                ys.removeAll(keepingCapacity: true)
                ts.removeAll(keepingCapacity: true)
                let headT = fx.time.sec(atBeat: sb)
                let headP = fx.map.p(headT)
                xs.append(g.px(Double(n.x)))
                ys.append(yOf(headP))
                ts.append(headT)
                var maxT = headT
                for s in n.segs {
                    let t = fx.time.sec(atBeat: sb + s.beat.value)
                    xs.append(g.px(Double(n.x + s.x)))
                    ys.append(yOf(fx.map.p(t)))
                    ts.append(t)
                    if t > maxT { maxT = t }
                }
                if maxT <= keep - 1e-4 { continue }
                if headT > now + 1e-4 && headP - fx.pNow > topDist { continue }
                let gated = maxT > negFrom
                let hw = Float(CGFloat(n.w) / 255.0 * g.trackW / 2.0)
                let col = RGBA8.ribbonNormal
                for k in 1..<xs.count {
                    if quads >= fxMaxQuads { break }
                    if gated && max(ts[k - 1], ts[k]) <= keep { continue }
                    guard let q = Self.clipQuad(ya: ys[k - 1], xa: xs[k - 1], yb: ys[k], xb: xs[k], yMin: -24, yMax: g.H + 24) else { continue }
                    let xa = ox + Float(q.xa)
                    let ya = Float(q.ya)
                    let xb = ox + Float(q.xb)
                    let yb = Float(q.yb)
                    Self.appendQuad(
                        &fxRibbonVerts,
                        x0: xa - hw, y0: ya,
                        x1: xa + hw, y1: ya,
                        x2: xb + hw, y2: yb,
                        x3: xb - hw, y3: yb,
                        color: col
                    )
                    quads += 1
                }
            }

            if !fxRibbonVerts.isEmpty, let slice = arena.write(fxRibbonVerts, slot: slot) {
                enc.setRenderPipelineState(ctx.solidPipeline)
                enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
                enc.setVertexBytes(&ortho, length: MemoryLayout<MatrixUniform>.stride, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: fxRibbonVerts.count)
            }

            var bars = 0
            let sc = g.noteScale
            for i in cand where !notes[i].isSlide {
                if bars >= fxMaxBars { break }
                let n = notes[i]
                let t = fx.time.sec(atBeat: n.beat.value)
                let isTraceWipe = n.isWipe && t < -2.17
                if !isTraceWipe && t < keep - 1e-4 { continue }
                let yMid = LaneRenderer.barCenterY(lineY: yOf(fx.map.p(t)), isWipe: n.isWipe, scale: sc)
                if yMid < -24 || yMid > g.H + 24 { continue }
                let inst = NoteInstance(xNorm: Float(n.x), wNorm: Float(n.w), beatInt: 0, beatFrac: Float(yMid), flags: 2)
                if n.isWipe { fxWipeInsts.append(inst) } else { fxTapInsts.append(inst) }
                bars += 1
            }

            if !fxTapInsts.isEmpty, let slice = arena.write(fxTapInsts, slot: slot) {
                enc.setRenderPipelineState(ctx.tapInstancePipeline)
                enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
                enc.setVertexBytes(&editorUniform, length: MemoryLayout<EditorUniforms>.stride, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: fxTapInsts.count)
            }
            if !fxWipeInsts.isEmpty, let slice = arena.write(fxWipeInsts, slot: slot) {
                enc.setRenderPipelineState(ctx.wipeInstancePipeline)
                enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
                enc.setVertexBytes(&editorUniform, length: MemoryLayout<EditorUniforms>.stride, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: fxWipeInsts.count)
            }
        }

        // MARK: - スペクトログラム & 波形

        private func drawSpectrogram(
            enc: MTLRenderCommandEncoder,
            ctx: MetalContext,
            g: LaneGeo,
            ox: Float,
            spec: SpectrogramData,
            segs: [VisualSegment],
            offSec: Double,
            ortho: inout MatrixUniform,
            uniform: inout SpectrogramUniforms
        ) {
            let placements = AudioVisualDSP.spectrogramPlacements(
                segs: segs,
                offSec: offSec,
                duration: spec.duration,
                tileSpans: spec.tileSpans
            )
            if placements.isEmpty { return }
            let x0 = ox + Float(g.trackL)
            let x1 = x0 + Float(g.trackW)
            let tint = RGBA8.white

            enc.setRenderPipelineState(ctx.spectrogramPipeline)
            enc.setVertexBytes(&ortho, length: MemoryLayout<MatrixUniform>.stride, index: 1)
            enc.setFragmentSamplerState(ctx.linearSampler, index: 0)
            enc.setFragmentTexture(ctx.spectrogramLUTTexture, index: 1)
            enc.setFragmentBytes(&uniform, length: MemoryLayout<SpectrogramUniforms>.stride, index: 0)

            var verts: [TexturedVertex] = []
            verts.reserveCapacity(6)
            for p in placements {
                guard let tex = spec.tiles[p.tileIndex].metalTexture(using: ctx) else { continue }
                let rectH = p.rectBottom - p.rectTop
                guard rectH > 1e-6 else { continue }
                let top = max(p.rectTop, p.clipTop)
                let bot = min(p.rectBottom, p.clipBottom)
                guard bot > top else { continue }
                let tTop = (top - p.rectTop) / rectH
                let tBot = (bot - p.rectTop) / rectH
                let v0 = Float(p.flipped ? (1.0 - tTop) : tTop)
                let v1 = Float(p.flipped ? (1.0 - tBot) : tBot)
                verts.removeAll(keepingCapacity: true)
                Self.appendTexturedQuad(&verts, x0: x0, y0: Float(top), x1: x1, y1: Float(bot), u0: 0, v0: v0, u1: 1, v1: v1, tint: tint)
                enc.setVertexBytes(verts, length: verts.count * MemoryLayout<TexturedVertex>.stride, index: 0)
                enc.setFragmentTexture(tex, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }
        }

        private func appendWaveform(
            into verts: inout [SolidVertex],
            g: LaneGeo,
            ox: Float,
            wf: WaveformData,
            segs: [VisualSegment],
            offSec: Double,
            opacity: Double,
            contrast: Double
        ) {
            let lines = AudioVisualDSP.waveformLines(segs: segs, offSec: offSec, wf: wf, height: Double(g.H))
            if lines.isEmpty { return }
            let cx = ox + Float(g.px(127.5))
            let maxHalfW = Float(g.trackW) * 0.48
            let minX = ox + Float(g.trackL)
            let maxX = minX + Float(g.trackW)
            let alpha8 = UInt8(min(max((opacity * 255.0).rounded(), 0), 255))
            let col = RGBA8(r: 72, g: 170, b: 214, a: alpha8)
            for l in lines {
                let shaped = AudioVisualDSP.applyContrast(l.frac, contrast: contrast)
                let hw = Float(shaped) * maxHalfW
                let x0 = max(minX, cx - hw)
                let x1 = min(maxX, cx + hw)
                if x1 <= x0 { continue }
                let y = Float(l.y)
                Self.appendRect(&verts, x: x0, y: y - 0.5, w: x1 - x0, h: 1.0, color: col)
            }
        }

        // MARK: - グリッド・BPM・Effect・TimeRange

        private func appendVLines(into verts: inout [SolidVertex], g: LaneGeo, ox: Float, lines: Int) {
            let n = max(1, lines)
            let h = Float(g.H)
            for k in 0...n {
                let x = ox + Float(g.px(255.0 * Double(k) / Double(n)))
                let edge = (k == 0 || k == n)
                let lw: Float = edge ? 1.2 : 0.8
                let col = RGBA8(r: 255, g: 255, b: 255, a: edge ? 204 : 158)
                Self.appendRect(&verts, x: x - lw * 0.5, y: 0, w: lw, h: h, color: col)
            }
            let cx = ox + Float(g.px(127.5))
            Self.appendRect(&verts, x: cx - 0.5, y: 0, w: 1.0, h: h, color: RGBA8(r: 255, g: 0, b: 0, a: 71))
        }

        private static func smallestPrime(_ d: Int) -> Int {
            if d < 4 { return max(d, 1) }
            var p = 2
            while p * p <= d {
                if d % p == 0 { return p }
                p += 1
            }
            return d
        }

        private static func hLineStyle(rem: Int, den: Int) -> (RGBA8, Float) {
            if rem == 0 { return (RGBA8(r: 255, g: 255, b: 255, a: 204), 1.4) }
            let g = gcdInt(rem, den)
            let rd = den / g
            switch rd {
            case 2: return (RGBA8(r: 0, g: 230, b: 230, a: 179), 1.1)
            case 4: return (RGBA8(r: 217, g: 77, b: 217, a: 153), 1.0)
            case 3, 6, 12: return (RGBA8(r: 102, g: 217, b: 128, a: 128), 1.0)
            case 8: return (RGBA8(r: 255, g: 255, b: 255, a: 77), 0.8)
            default: return (RGBA8(r: 255, g: 255, b: 255, a: 46), 0.7)
            }
        }

        private func appendHLines(
            into verts: inout [SolidVertex],
            g: LaneGeo,
            ox: Float,
            den: Int,
            from b0: Double,
            to b1: Double,
            pxPerBeat: Double,
            within: Bool
        ) {
            var d = max(1, den)
            while d > 1 && pxPerBeat / Double(d) < 6 { d = d / Self.smallestPrime(d) }
            let s0 = b0 * Double(d)
            let s1 = b1 * Double(d)
            guard s0.isFinite, s1.isFinite,
                  abs(s0) < 1e15, abs(s1) < 1e15 else { return }
            let t0 = Int(floor(s0))
            let t1 = Int(ceil(s1))
            if t1 < t0 || t1 - t0 > 800 { return }
            let x0 = ox + Float(g.trackL)
            let w = Float(g.trackW)
            for t in t0...t1 {
                if t < 0 && !g.showNegativeBeats { continue }
                let b = Double(t) / Double(d)
                if within && (b < b0 || b > b1) { continue }
                let y = Float(g.py(b))
                let rem = ((t % d) + d) % d
                let (col, lw) = Self.hLineStyle(rem: rem, den: d)
                Self.appendRect(&verts, x: x0, y: y - lw * 0.5, w: w, h: lw, color: col)
            }
        }

        private func appendBPM(into verts: inout [SolidVertex], labels: inout [LabelSpec], g: LaneGeo, ox: Float, state: EditorState) {
            let x0 = ox + Float(g.trackL)
            let x1 = x0 + Float(g.trackW)
            let col = RGBA8(r: 255, g: 255, b: 0, a: 89)
            let fs: CGFloat = state.compactLayout ? 16 : 11
            let dy: CGFloat = state.compactLayout ? 13 : 9
            for tp in state.chart.times where tp.beat.value > 0 {
                let y = g.py(tp.beat.value)
                if y < -20 || y > g.H + 20 { continue }
                Self.appendDashedHLine(&verts, x0: x0, x1: x1, y: Float(y), lineWidth: 1.0, dashOn: 6, dashOff: 4, phase: 0, color: col)
                labels.append(LabelSpec(
                    text: String(format: "BPM %.2f", tp.bpm),
                    x: CGFloat(ox) + g.trackL + g.trackW - 4,
                    y: y - dy,
                    align: .trailing,
                    fontSize: fs,
                    monospaced: true,
                    bold: false,
                    colorRGBA: 0xFFFF00CC
                ))
            }
        }

        private func appendEffects(into verts: inout [SolidVertex], labels: inout [LabelSpec], g: LaneGeo, ox: Float, state: EditorState) {
            if state.chart.effects.isEmpty { return }
            var rows: [(beat: Double, items: [EffectPoint])] = []
            for e in state.chart.effects {
                let b = e.beat.value
                let y = g.py(b)
                if y < -20 || y > g.H + 20 { continue }
                if let k = rows.firstIndex(where: { abs($0.beat - b) < 1e-9 }) {
                    rows[k].items.append(e)
                } else {
                    rows.append((beat: b, items: [e]))
                }
            }
            let x0 = ox + Float(g.trackL)
            let x1 = x0 + Float(g.trackW)
            let col = RGBA8(r: 89, g: 166, b: 255, a: 153)
            let fs: CGFloat = state.compactLayout ? 16 : 11
            let dy: CGFloat = state.compactLayout ? 13 : 9
            for row in rows {
                let y = g.py(row.beat)
                Self.appendDashedHLine(&verts, x0: x0, x1: x1, y: Float(y), lineWidth: 1.0, dashOn: 6, dashOff: 4, phase: 5, color: col)
                let items = row.items.sorted { $0.kind == .scroll && $1.kind != .scroll }
                let text = items.map { "\($0.kind.label) \($0.valueText)" }.joined(separator: " ")
                labels.append(LabelSpec(
                    text: text,
                    x: CGFloat(ox) + g.trackL + 4,
                    y: y - dy,
                    align: .leading,
                    fontSize: fs,
                    monospaced: true,
                    bold: false,
                    colorRGBA: 0x59A6FFF2
                ))
            }
        }

        private func appendRange(into verts: inout [SolidVertex], g: LaneGeo, ox: Float, state: EditorState) {
            guard let lo = state.rangeStart else { return }
            let hiB = state.rangeEnd ?? lo
            let yLo = Float(g.py(lo.value))
            let yHi = Float(g.py(hiB.value))
            let x0 = ox + Float(g.trackL)
            let w = Float(g.trackW)
            Self.appendRect(&verts, x: x0, y: min(yLo, yHi), w: w, h: max(2, abs(yLo - yHi)), color: RGBA8(r: 255, g: 149, b: 0, a: 36))
            let lineCol = RGBA8(r: 255, g: 149, b: 0, a: 230)
            Self.appendRect(&verts, x: x0, y: yLo - 1, w: w, h: 2, color: lineCol)
            Self.appendRect(&verts, x: x0, y: yHi - 1, w: w, h: 2, color: lineCol)
        }

        // MARK: - BPM特定モード描画 (仮グリッド・Time range・算出BPMラベル・測定用タップノーツ)

        private func appendBPMDetectOverlays(
            into verts: inout [SolidVertex],
            labels: inout [LabelSpec],
            g: LaneGeo,
            ox: Float,
            state: EditorState
        ) {
            let x0 = ox + Float(g.trackL)
            let w = Float(g.trackW)
            let loSec = g.beatOf(g.H)
            let hiSec = g.beatOf(0)

            let compact = state.compactLayout
            let fontScale: CGFloat = compact ? 1.55 : 1.0
            let rulerFontSize: CGFloat = (9.5 * (compact ? 1.25 : 1.0)).rounded()

            // 1) 左パネルの秒目盛り（1s / 2s / 5s 刻みで視認性確保）
            let stepSec: Double = g.ppb >= 90 ? 1.0 : (g.ppb >= 40 ? 2.0 : 5.0)
            if loSec.isFinite && hiSec.isFinite && abs(loSec) < 1e15 && abs(hiSec) < 1e15 {
            let sStart = max(0, Int(floor(loSec / stepSec)))
            let sEnd = max(sStart, Int(ceil(hiSec / stepSec)))
            if sEnd - sStart <= 120 {
                for k in sStart...sEnd {
                    let s = Double(k) * stepSec
                    let y = g.py(s)
                    if y < -14 || y > g.H + 14 { continue }
                    labels.append(LabelSpec(
                        text: String(format: "%ds", Int(s.rounded())),
                        x: CGFloat(ox) + g.trackL - 3,
                        y: y - rulerFontSize * 0.55,
                        align: .trailing,
                        fontSize: rulerFontSize,
                        monospaced: true,
                        bold: false,
                        colorRGBA: 0xFFFFFFC8
                    ))
                }
            }
            }

            let calc = state.bpmDetect.computed()
            let activeSeg = state.bpmDetectActiveSegment()

            // 2) 仮グリッド（仮クリック ON 時: 選択中は画面全体、未選択時は全区間を区間範囲でクリップ描画）
            if state.bpmDetect.previewClick {
                let hasSel = !state.bpmDetect.selectedIDs.isEmpty
                let targetSegs: [BPMDetectSegment] = (hasSel && activeSeg != nil) ? [activeSeg!] : calc.segments
                let gridCol = RGBA8(r: 80, g: 245, b: 190, a: 155)
                for (i, seg) in targetSegs.enumerated() {
                    let segLo = hasSel
                        ? max(0.0, loSec)
                        : max(0.0, max(loSec, seg.fromMs / 1000.0))
                    let segHi = (hasSel || i == targetSegs.count - 1)
                        ? max(0.0, hiSec)
                        : min(max(0.0, hiSec), seg.toMs / 1000.0)
                    if segHi < segLo { continue }
                    let times = seg.previewBeatTimes(clampedTo: segLo...segHi, maxCount: 512, allowStride: true)
                    for t in times {
                        let y = Float(g.py(t))
                        if y < -2 || y > Float(g.H) + 2 { continue }
                        Self.appendRect(&verts, x: x0, y: y - 0.75, w: w, h: 1.5, color: gridCol)
                    }
                }
            }

            // 3) 測定マーカーのタイミング基準線とラベル (アンカー Beat / 区間BPM)
            for (idx, m) in calc.ordered.enumerated() {
                let y = Float(g.py(m.timeSec))
                if y >= -20 && y <= Float(g.H) + 20 {
                    let isSel = state.bpmDetect.selectedIDs.contains(m.id)
                    let lineCol: RGBA8
                    if idx == 0 {
                        lineCol = RGBA8(r: 255, g: 215, b: 64, a: 190) // 1ノーツ目 (既存BPM基準) は金色
                    } else if isSel {
                        lineCol = RGBA8(r: 255, g: 110, b: 110, a: 170)
                    } else {
                        lineCol = RGBA8(r: 120, g: 225, b: 255, a: 110)
                    }
                    Self.appendRect(&verts, x: x0, y: y - 0.75, w: w, h: 1.5, color: lineCol)

                    if let b = calc.beatsByID[m.id] {
                        let prefix = idx == 0 ? "★" : ""
                        let beatFontSize = (10.5 * fontScale).rounded()
                        labels.append(LabelSpec(
                            text: "\(prefix)\(b.label)",
                            x: CGFloat(x0) + 4,
                            y: CGFloat(y) - beatFontSize - 3.5,
                            align: .leading,
                            fontSize: beatFontSize,
                            monospaced: true,
                            bold: idx == 0,
                            colorRGBA: idx == 0 ? 0xFFD740F5 : 0xD8F8FFEB
                        ))
                    }
                }
            }

            // 4) 各区間の中点に算出BPMラベルを表示
            for seg in calc.segments {
                guard let bpm = seg.bpm else { continue }
                let midSec = (seg.fromMs + seg.toMs) * 0.0005
                let y = g.py(midSec)
                if y < -16 || y > g.H + 16 { continue }
                let isActive = (activeSeg?.toID == seg.toID)
                let bpmFontSize = ((isActive ? 11.5 : 10.0) * fontScale).rounded()
                labels.append(LabelSpec(
                    text: String(format: "%.3f BPM (%@拍)", bpm, seg.spanText),
                    x: CGFloat(x0 + w) - 6,
                    y: y - bpmFontSize * 0.55,
                    align: .trailing,
                    fontSize: bpmFontSize,
                    monospaced: true,
                    bold: isActive,
                    colorRGBA: isActive ? 0x64FFDAFA : 0xFFFFFFCC
                ))
            }

            // 5) BPM特定モード用の Time range ハイライト
            if let s0 = state.bpmDetect.rangeStartSec {
                let s1 = state.bpmDetect.rangeEndSec ?? s0
                let yLo = Float(g.py(s0))
                let yHi = Float(g.py(s1))
                Self.appendRect(&verts, x: x0, y: min(yLo, yHi), w: w, h: max(2, abs(yLo - yHi)), color: RGBA8(r: 255, g: 149, b: 0, a: 36))
                let lineCol = RGBA8(r: 255, g: 149, b: 0, a: 230)
                Self.appendRect(&verts, x: x0, y: yLo - 1, w: w, h: 2, color: lineCol)
                Self.appendRect(&verts, x: x0, y: yHi - 1, w: w, h: 2, color: lineCol)
            }
        }

        private func drawBPMDetectMarkers(
            enc: MTLRenderCommandEncoder,
            ctx: MetalContext,
            g: LaneGeo,
            state: EditorState,
            ox: Float,
            slot: Int,
            editorUniform: inout EditorUniforms,
            arena: MetalFrameArena
        ) {
            let markers = state.bpmDetect.markers
            guard !markers.isEmpty else { return }

            let barMarginSec = g.ppb > 0 ? Double(LaneRenderer.barTopReach(scale: g.noteScale) + 24.0) / g.ppb : 0.25
            let loSec = g.beatOf(g.H) - barMarginSec
            let hiSec = g.beatOf(0) + barMarginSec

            var instances: [NoteInstance] = []
            instances.reserveCapacity(markers.count)
            for m in markers {
                let s = m.timeSec
                if s < loSec || s > hiSec { continue }
                let split = SplitBeat.split(s)
                let isSel = state.bpmDetect.selectedIDs.contains(m.id)
                instances.append(NoteInstance(
                    xNorm: Float(m.x),
                    wNorm: Float(m.w),
                    beatInt: split.int,
                    beatFrac: split.frac,
                    flags: isSel ? 1 : 0
                ))
            }
            guard !instances.isEmpty, let slice = arena.write(instances, slot: slot) else { return }
            enc.setRenderPipelineState(ctx.tapInstancePipeline)
            enc.setVertexBytes(&editorUniform, length: MemoryLayout<EditorUniforms>.stride, index: 1)
            enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: instances.count)
        }


        // MARK: - Trace ホスト目印 / Order / プラグインスプライト / SlideModify / SlideDraft / Lasso / FX HUD

        private func appendTraceHostMarkers(into verts: inout [SolidVertex], labels: inout [LabelSpec], g: LaneGeo, ox: Float, state: EditorState) {
            guard state.hasTraceHosts, !state.traceWipeMode else { return }
            let hosts = state.sortedTraceHostsForDisplay
            if hosts.isEmpty { return }
            let teal = RGBA8(r: 64, g: 224, b: 208, a: 225)
            let pillBg = RGBA8(r: 8, g: 24, b: 26, a: 215)
            let fontSize: CGFloat = state.compactLayout ? 15 : 11
            if state.traceLayerActive {
                let leftX = ox + Float(g.trackL)
                let trackW = Float(g.trackW)
                for h in hosts {
                    let y = g.py(h.beat)
                    guard y > -28 && y < g.H + 28 else { continue }
                    let fy = Float(y)
                    Self.appendRect(&verts, x: leftX, y: fy - 1.0, w: trackW, h: 2.0, color: teal)
                    let text = "Host #\(h.hostNumber)"
                    let pillW = Float(CGFloat(text.count) * fontSize * 0.65 + 12)
                    let pillH = Float(fontSize + 6)
                    Self.appendRect(&verts, x: leftX + 4, y: fy - pillH - 3, w: pillW, h: pillH, color: pillBg)
                    labels.append(LabelSpec(
                        text: text,
                        x: CGFloat(leftX + 10),
                        y: CGFloat(fy - pillH / 2 - 3),
                        align: .leading,
                        fontSize: fontSize,
                        monospaced: true,
                        bold: true,
                        colorRGBA: 0x40E0D0FF
                    ))
                }
            } else {
                for h in hosts {
                    let y = g.py(h.beat)
                    guard y > -28 && y < g.H + 28 else { continue }
                    let cx = ox + Float(g.px(Double(h.x)))
                    let fy = Float(y)
                    let text = "H#\(h.hostNumber)"
                    let pillW = Float(CGFloat(text.count) * fontSize * 0.68 + 10)
                    let pillH = Float(fontSize + 5)
                    Self.appendRect(&verts, x: cx - pillW / 2, y: fy - pillH - 6, w: pillW, h: pillH, color: pillBg)
                    Self.appendRect(&verts, x: cx - pillW / 2, y: fy - 7, w: pillW, h: 1.5, color: teal)
                    labels.append(LabelSpec(
                        text: text,
                        x: CGFloat(cx),
                        y: CGFloat(fy - pillH / 2 - 6),
                        align: .center,
                        fontSize: fontSize,
                        monospaced: true,
                        bold: true,
                        colorRGBA: 0x40E0D0FF
                    ))
                }
            }
        }

        private func appendOrder(into verts: inout [SolidVertex], labels: inout [LabelSpec], g: LaneGeo, ox: Float, state: EditorState) {
            guard state.editing || state.traceWipeMode, !state.orderIDs.isEmpty else { return }
            var rank: [NoteID: Int] = [:]
            for (k, id) in state.orderIDs.enumerated() { rank[id] = k }
            let lo = g.beatOf(g.H) - 0.05
            let hi = g.beatOf(0) + 0.05
            let allNotes = state.chart.notes
            for ni in state.visibleNoteIndices(g) {
                let n = allNotes[ni]
                guard n.isSlide, let k = rank[n.id] else { continue }
                let fillBase = k == 0 ? RGBA8(r: 255, g: 61, b: 61, a: 255) : RGBA8(r: 89, g: 199, b: 255, a: 255)
                let fillRibbon = RGBA8(r: fillBase.r, g: fillBase.g, b: fillBase.b, a: 107)
                let fillBar = RGBA8(r: fillBase.r, g: fillBase.g, b: fillBase.b, a: 230)
                let hw = Float(CGFloat(n.w) / 255.0 * g.trackW / 2.0)
                let sb = n.beat.value
                var prevB = sb
                var prevX = Double(n.x)
                for s in n.segs {
                    let curB = sb + s.beat.value
                    let curX = Double(n.x + s.x)
                    if max(prevB, curB) >= lo && min(prevB, curB) <= hi {
                        var ta = 0.0, tb = 1.0
                        let db = curB - prevB
                        if db != 0 {
                            let t1 = (lo - prevB) / db
                            let t2 = (hi - prevB) / db
                            ta = max(0.0, min(t1, t2))
                            tb = min(1.0, max(t1, t2))
                        }
                        if tb >= ta {
                            let xa = ox + Float(g.px(prevX + (curX - prevX) * ta))
                            let ya = Float(g.py(prevB + db * ta))
                            let xb = ox + Float(g.px(prevX + (curX - prevX) * tb))
                            let yb = Float(g.py(prevB + db * tb))
                            Self.appendQuad(&verts, x0: xa - hw, y0: ya, x1: xa + hw, y1: ya, x2: xb + hw, y2: yb, x3: xb - hw, y3: yb, color: fillRibbon)
                        }
                    }
                    prevB = curB
                    prevX = curX
                }
                let y0 = g.py(sb)
                if y0 > -20 && y0 < g.H + 20 {
                    let cx = ox + Float(g.px(Double(n.x)))
                    let fy0 = Float(y0)
                    Self.appendRect(&verts, x: cx - hw, y: fy0 - 4, w: hw * 2, h: 8, color: fillBar)
                    Self.appendFilledCircle(&verts, cx: cx, cy: fy0, radius: 12, segments: 24, color: RGBA8(r: 0, g: 0, b: 0, a: 191))
                    Self.appendCircleRing(&verts, cx: cx, cy: fy0, radius: 12, lineWidth: 2, segments: 24, color: fillBase)
                    labels.append(LabelSpec(
                        text: "\(k + 1)",
                        x: CGFloat(cx),
                        y: y0,
                        align: .center,
                        fontSize: state.compactLayout ? 18 : 13,
                        monospaced: false,
                        bold: true,
                        colorRGBA: 0xFFFFFFFF
                    ))
                }
            }
        }

        private func drawPluginSprites(
            enc: MTLRenderCommandEncoder,
            ctx: MetalContext,
            g: LaneGeo,
            ox: Float,
            state: EditorState,
            ortho: inout MatrixUniform
        ) {
            guard state.editing || state.traceWipeMode, !state.pluginSprites.isEmpty else { return }
            enc.setRenderPipelineState(ctx.texturedPremulPipeline)
            enc.setVertexBytes(&ortho, length: MemoryLayout<MatrixUniform>.stride, index: 1)
            enc.setFragmentSamplerState(ctx.linearSampler, index: 0)
            var verts: [TexturedVertex] = []
            verts.reserveCapacity(6)
            for sp in state.pluginSprites where sp.visible {
                guard let ui = PluginImageCache.shared.image(dir: sp.dir, name: sp.image),
                      let tex = PluginMetalTextureCache.shared.texture(for: ui, context: ctx) else { continue }
                let w = Float(g.trackW * CGFloat(sp.width / 100.0))
                let cx = ox + Float(g.trackL + g.trackW * CGFloat(sp.x / 100.0))
                let rectX0 = cx - w * 0.5
                let rectX1 = cx + w * 0.5
                let rectY0: Float
                let rectY1: Float
                if let eb = sp.endBeat {
                    let ya = g.py(sp.beat)
                    let yb = g.py(eb)
                    var top = min(ya, yb)
                    var bottom = max(ya, yb)
                    if bottom < 0 || top > g.H { continue }
                    if bottom - top > g.H * 6 {
                        top = max(top, -g.H * 2)
                        bottom = min(bottom, g.H * 3)
                    }
                    rectY0 = Float(top)
                    rectY1 = Float(max(bottom, top + 1))
                } else {
                    let aspect: CGFloat = ui.size.width > 0 ? ui.size.height / ui.size.width : 1.0
                    let h = w * Float(aspect)
                    let cy = Float(g.py(sp.beat))
                    if cy < -h || cy > Float(g.H) + h { continue }
                    rectY0 = cy - h * 0.5
                    rectY1 = cy + h * 0.5
                }
                verts.removeAll(keepingCapacity: true)
                Self.appendTexturedQuad(&verts, x0: rectX0, y0: rectY0, x1: rectX1, y1: rectY1, u0: 0, v0: 0, u1: 1, v1: 1, tint: .white)
                enc.setVertexBytes(verts, length: verts.count * MemoryLayout<TexturedVertex>.stride, index: 0)
                enc.setFragmentTexture(tex, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }
        }

        private func appendSlideModify(into verts: inout [SolidVertex], g: LaneGeo, ox: Float, state: EditorState) {
            guard state.tool.isSlideEditTool, let id = state.modifySlideID,
                  let ni = state.indexOfNote(id: id) else { return }
            let n = state.chart.notes[ni]
            let headGrabbed = (state.modifyPoint == .head)
            if headGrabbed || LaneRenderer.drawSegRings {
                let py = g.py(n.beat.value)
                if py >= -20 && py <= g.H + 20 {
                    let px = ox + Float(g.px(Double(n.x)))
                    Self.appendCircleRing(
                        &verts,
                        cx: px,
                        cy: Float(py),
                        radius: 15,
                        lineWidth: headGrabbed ? 3.0 : 2.0,
                        segments: 28,
                        color: headGrabbed ? .white : .laneCyan
                    )
                }
            }
            for j in n.segs.indices {
                let grabbed = (state.modifyPoint == .seg(j))
                if !grabbed && !LaneRenderer.drawSegRings { continue }
                let s = n.segs[j]
                let py = g.py(n.beat.value + s.beat.value)
                if py < -20 || py > g.H + 20 { continue }
                let px = ox + Float(g.px(Double(n.x + s.x)))
                Self.appendCircleRing(
                    &verts,
                    cx: px,
                    cy: Float(py),
                    radius: 15,
                    lineWidth: grabbed ? 3.0 : 2.0,
                    segments: 28,
                    color: grabbed ? .white : .laneCyan
                )
            }
        }

        private func drawSlideDraft(
            enc: MTLRenderCommandEncoder,
            ctx: MetalContext,
            fgVerts: inout [SolidVertex],
            g: LaneGeo,
            ox: Float,
            state: EditorState,
            editorUniform: inout EditorUniforms
        ) {
            guard let d = state.slideDraft, let last = state.slideDraftLastPoint() else { return }
            if state.indexOfNote(id: d.noteID) == nil {
                let sp = SplitBeat.split(d.beat.value)
                var inst = NoteInstance(xNorm: Float(d.x), wNorm: Float(d.w), beatInt: sp.int, beatFrac: sp.frac, flags: 4)
                enc.setRenderPipelineState(ctx.tapInstancePipeline)
                enc.setVertexBytes(&inst, length: MemoryLayout<NoteInstance>.stride, index: 0)
                enc.setVertexBytes(&editorUniform, length: MemoryLayout<EditorUniforms>.stride, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
            }
            let px = ox + Float(g.px(Double(last.x)))
            let py = Float(g.py(last.beat.value))
            Self.appendCircleRing(&fgVerts, cx: px, cy: py, radius: 14, lineWidth: 2.0, segments: 28, color: .laneCyan)
        }

        private func appendLasso(into verts: inout [SolidVertex], ox: Float, state: EditorState) {
            let pts = state.lassoPoints
            let isLasso = state.bpmDetectMode ? (state.bpmDetect.tool == .lasso) : (state.tool == .lasso)
            guard isLasso, pts.count >= 2 else { return }
            // うす白の塗り (3 点以上: 三角形分割)
            if pts.count >= 3 {
                let fillCol = RGBA8(r: 255, g: 255, b: 255, a: 26)
                Self.appendPolygonFill(&verts, pts: pts, ox: ox, color: fillCol)
            }
            // 終点 → 始点の閉じる点線
            let first = pts[0]
            let last = pts[pts.count - 1]
            Self.appendDashedSegment(
                &verts,
                x0: ox + Float(last.x), y0: Float(last.y),
                x1: ox + Float(first.x), y1: Float(first.y),
                lineWidth: 1.2, dashOn: 3, dashOff: 4,
                color: RGBA8(r: 255, g: 255, b: 255, a: 140)
            )
            // 暗い下線 4pt
            let dark = RGBA8(r: 0, g: 0, b: 0, a: 140)
            for i in 1..<pts.count {
                Self.appendSegment(
                    &verts,
                    x0: ox + Float(pts[i - 1].x), y0: Float(pts[i - 1].y),
                    x1: ox + Float(pts[i].x), y1: Float(pts[i].y),
                    lineWidth: 4.0, color: dark
                )
            }
            // 白い点線 2pt ([7, 5])
            var distCarry: Float = 0
            for i in 1..<pts.count {
                distCarry = Self.appendDashedSegmentCarry(
                    &verts,
                    x0: ox + Float(pts[i - 1].x), y0: Float(pts[i - 1].y),
                    x1: ox + Float(pts[i].x), y1: Float(pts[i].y),
                    lineWidth: 2.0, dashOn: 7, dashOff: 5, carry: distCarry,
                    color: .white
                )
            }
        }

        private func appendFXHud(into verts: inout [SolidVertex], labels: inout [LabelSpec], g: LaneGeo, ox: Float, fx: FXWarp) {
            let v = fx.map.scroll(at: fx.nowSec)
            let num: String
            if !v.isFinite {
                num = "-"
            } else if v == v.rounded() && abs(v) < 1e9 {
                num = String(Int(v))
            } else {
                var s = String(format: "%.3f", v)
                while s.hasSuffix("0") { s.removeLast() }
                if s.hasSuffix(".") { s.removeLast() }
                num = s
            }
            let label = "SC " + num
            let px = ox + Float(g.trackL) + 6
            let pw = Float(label.count) * 7.6 + 14
            Self.appendRect(&verts, x: px, y: 6, w: pw, h: 20, color: RGBA8(r: 0, g: 0, b: 0, a: 128))
            labels.append(LabelSpec(
                text: label,
                x: CGFloat(px + 7),
                y: 16,
                align: .leading,
                fontSize: 12,
                monospaced: true,
                bold: true,
                colorRGBA: 0xFFFFFFEB
            ))
        }

        // MARK: - 拍番号 (DigitAtlas 1 ドローコール)

        private func drawBeatNumbers(
            enc: MTLRenderCommandEncoder,
            ctx: MetalContext,
            g: LaneGeo,
            ox: Float,
            state: EditorState,
            fxRanges: [FXRange],
            slot: Int,
            ortho: inout MatrixUniform,
            arena: MetalFrameArena
        ) {
            guard let atlas = ctx.digitAtlas else { return }
            digitVerts.removeAll(keepingCapacity: true)
            let fontSize: CGFloat = state.compactLayout ? 28 : 20.5
            let scale = Float(fontSize / atlas.baseFontSize)
            let tint = RGBA8(r: 255, g: 255, b: 255, a: 191) // alpha 0.75

            func emitRange(lo: Double, hi: Double, pxPerBeat: Double, mid: ClosedRange<Double>?) {
                guard lo.isFinite, hi.isFinite, pxPerBeat.isFinite, pxPerBeat > 0,
                      abs(lo) < 1e15, abs(hi) < 1e15 else { return }
                var step = 1
                let minStepPx = Double(fontSize) * 0.88
                while pxPerBeat * Double(step) < minStepPx && step < (1 << 30) { step *= 2 }
                let b0 = g.showNegativeBeats ? Int(floor(lo)) - 1 : max(0, Int(floor(lo)) - 1)
                let b1 = Int(ceil(hi))
                if b1 < b0 { return }
                let rem = b0 % step
                let firstB = (rem == 0) ? b0 : (b0 >= 0 ? b0 + (step - rem) : b0 - rem)
                var b = firstB
                var emitted = 0
                while b <= b1 && emitted < 200 {
                    emitted += 1
                    defer { b += step }
                    let m = Double(b) + Double(step) / 2.0
                    if let r = mid, !r.contains(m) { continue }
                    let y = Float(g.py(m))
                    if y < -12 || y > Float(g.H) + 12 { continue }
                    var cursorX = ox + 6.5
                    for ch in String(b) {
                        guard let met = atlas.metric(for: ch) else { continue }
                        let gw = met.widthPt * scale
                        let gh = met.heightPt * scale
                        Self.appendTexturedQuad(
                            &digitVerts,
                            x0: cursorX - 1.0 * scale,
                            y0: y - gh * 0.5,
                            x1: cursorX - 1.0 * scale + gw,
                            y1: y + gh * 0.5,
                            u0: met.u0, v0: met.v0, u1: met.u1, v1: met.v1,
                            tint: tint
                        )
                        cursorX += met.advancePt * scale
                    }
                }
            }

            if g.fx != nil {
                for r in fxRanges where r.pxPerBeat >= 1 {
                    emitRange(lo: r.lo, hi: r.hi, pxPerBeat: r.pxPerBeat, mid: r.lo...max(r.lo, r.hi))
                }
            } else {
                emitRange(lo: g.beatOf(g.H), hi: g.beatOf(0), pxPerBeat: g.ppb, mid: nil)
            }

            if !digitVerts.isEmpty, let slice = arena.write(digitVerts, slot: slot) {
                enc.setRenderPipelineState(ctx.texturedPremulPipeline)
                enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
                enc.setVertexBytes(&ortho, length: MemoryLayout<MatrixUniform>.stride, index: 1)
                enc.setFragmentTexture(atlas.texture, index: 0)
                enc.setFragmentSamplerState(ctx.linearSampler, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: digitVerts.count)
            }
        }

        // MARK: - プリミティブ構築ヘルパ

        private static func clampedScissor(x: Double, y: Double, w: Double, h: Double, maxW: Int, maxH: Int) -> MTLScissorRect? {
            guard maxW > 0, maxH > 0 else { return nil }
            let x0 = max(0, min(maxW, Int(floor(x))))
            let y0 = max(0, min(maxH, Int(floor(y))))
            let x1 = max(x0, min(maxW, Int(ceil(x + w))))
            let y1 = max(y0, min(maxH, Int(ceil(y + h))))
            let sw = x1 - x0
            let sh = y1 - y0
            guard sw > 0, sh > 0 else { return nil }
            return MTLScissorRect(x: x0, y: y0, width: sw, height: sh)
        }

        @inline(__always)
        private static func appendRect(_ out: inout [SolidVertex], x: Float, y: Float, w: Float, h: Float, color c: RGBA8) {
            let x1 = x + w
            let y1 = y + h
            let v0 = SolidVertex(x: x, y: y, r: c.r, g: c.g, b: c.b, a: c.a)
            let v1 = SolidVertex(x: x1, y: y, r: c.r, g: c.g, b: c.b, a: c.a)
            let v2 = SolidVertex(x: x1, y: y1, r: c.r, g: c.g, b: c.b, a: c.a)
            let v3 = SolidVertex(x: x, y: y1, r: c.r, g: c.g, b: c.b, a: c.a)
            out.append(v0); out.append(v1); out.append(v2)
            out.append(v0); out.append(v2); out.append(v3)
        }

        @inline(__always)
        private static func appendQuad(
            _ out: inout [SolidVertex],
            x0: Float, y0: Float,
            x1: Float, y1: Float,
            x2: Float, y2: Float,
            x3: Float, y3: Float,
            color c: RGBA8
        ) {
            let v0 = SolidVertex(x: x0, y: y0, r: c.r, g: c.g, b: c.b, a: c.a)
            let v1 = SolidVertex(x: x1, y: y1, r: c.r, g: c.g, b: c.b, a: c.a)
            let v2 = SolidVertex(x: x2, y: y2, r: c.r, g: c.g, b: c.b, a: c.a)
            let v3 = SolidVertex(x: x3, y: y3, r: c.r, g: c.g, b: c.b, a: c.a)
            out.append(v0); out.append(v1); out.append(v2)
            out.append(v0); out.append(v2); out.append(v3)
        }

        @inline(__always)
        private static func appendTexturedQuad(
            _ out: inout [TexturedVertex],
            x0: Float, y0: Float,
            x1: Float, y1: Float,
            u0: Float, v0: Float,
            u1: Float, v1: Float,
            tint c: RGBA8
        ) {
            let a = TexturedVertex(x: x0, y: y0, u: u0, v: v0, r: c.r, g: c.g, b: c.b, a: c.a)
            let b = TexturedVertex(x: x1, y: y0, u: u1, v: v0, r: c.r, g: c.g, b: c.b, a: c.a)
            let d = TexturedVertex(x: x1, y: y1, u: u1, v: v1, r: c.r, g: c.g, b: c.b, a: c.a)
            let e = TexturedVertex(x: x0, y: y1, u: u0, v: v1, r: c.r, g: c.g, b: c.b, a: c.a)
            out.append(a); out.append(b); out.append(d)
            out.append(a); out.append(d); out.append(e)
        }

        private static func appendDashedHLine(
            _ out: inout [SolidVertex],
            x0: Float, x1: Float, y: Float,
            lineWidth: Float, dashOn: Float, dashOff: Float, phase: Float,
            color: RGBA8
        ) {
            let period = dashOn + dashOff
            var x = x0 - phase
            let y0 = y - lineWidth * 0.5
            while x < x1 {
                let s = max(x0, x)
                let e = min(x1, x + dashOn)
                if e > s {
                    appendRect(&out, x: s, y: y0, w: e - s, h: lineWidth, color: color)
                }
                x += period
            }
        }

        private static func appendSegment(
            _ out: inout [SolidVertex],
            x0: Float, y0: Float, x1: Float, y1: Float,
            lineWidth: Float, color: RGBA8
        ) {
            let dx = x1 - x0
            let dy = y1 - y0
            let len = hypot(dx, dy)
            guard len > 1e-4 else { return }
            let nx = -dy / len * (lineWidth * 0.5)
            let ny = dx / len * (lineWidth * 0.5)
            appendQuad(&out, x0: x0 - nx, y0: y0 - ny, x1: x0 + nx, y1: y0 + ny, x2: x1 + nx, y2: y1 + ny, x3: x1 - nx, y3: y1 - ny, color: color)
        }

        private static func appendDashedSegment(
            _ out: inout [SolidVertex],
            x0: Float, y0: Float, x1: Float, y1: Float,
            lineWidth: Float, dashOn: Float, dashOff: Float,
            color: RGBA8
        ) {
            _ = appendDashedSegmentCarry(&out, x0: x0, y0: y0, x1: x1, y1: y1, lineWidth: lineWidth, dashOn: dashOn, dashOff: dashOff, carry: 0, color: color)
        }

        private static func appendDashedSegmentCarry(
            _ out: inout [SolidVertex],
            x0: Float, y0: Float, x1: Float, y1: Float,
            lineWidth: Float, dashOn: Float, dashOff: Float,
            carry: Float, color: RGBA8
        ) -> Float {
            let dx = x1 - x0
            let dy = y1 - y0
            let len = hypot(dx, dy)
            guard len > 1e-4 else { return carry }
            let period = dashOn + dashOff
            let ux = dx / len
            let uy = dy / len
            var d: Float = 0
            var phase = carry.truncatingRemainder(dividingBy: period)
            if phase < 0 { phase += period }
            while d < len {
                if phase < dashOn {
                    let step = min(dashOn - phase, len - d)
                    appendSegment(&out, x0: x0 + ux * d, y0: y0 + uy * d, x1: x0 + ux * (d + step), y1: y0 + uy * (d + step), lineWidth: lineWidth, color: color)
                    d += step
                    phase += step
                } else {
                    let step = min(period - phase, len - d)
                    d += step
                    phase += step
                }
                if phase >= period - 1e-4 { phase = 0 }
            }
            return phase
        }

        private static func appendFilledCircle(_ out: inout [SolidVertex], cx: Float, cy: Float, radius: Float, segments: Int, color c: RGBA8) {
            let step = (Float.pi * 2) / Float(segments)
            let center = SolidVertex(x: cx, y: cy, r: c.r, g: c.g, b: c.b, a: c.a)
            for i in 0..<segments {
                let a0 = Float(i) * step
                let a1 = Float(i + 1) * step
                let v1 = SolidVertex(x: cx + cos(a0) * radius, y: cy + sin(a0) * radius, r: c.r, g: c.g, b: c.b, a: c.a)
                let v2 = SolidVertex(x: cx + cos(a1) * radius, y: cy + sin(a1) * radius, r: c.r, g: c.g, b: c.b, a: c.a)
                out.append(center); out.append(v1); out.append(v2)
            }
        }

        private static func appendCircleRing(_ out: inout [SolidVertex], cx: Float, cy: Float, radius: Float, lineWidth: Float, segments: Int, color c: RGBA8) {
            let rIn = max(0, radius - lineWidth * 0.5)
            let rOut = radius + lineWidth * 0.5
            let step = (Float.pi * 2) / Float(segments)
            for i in 0..<segments {
                let a0 = Float(i) * step
                let a1 = Float(i + 1) * step
                let c0 = cos(a0), s0 = sin(a0)
                let c1 = cos(a1), s1 = sin(a1)
                appendQuad(
                    &out,
                    x0: cx + c0 * rIn,  y0: cy + s0 * rIn,
                    x1: cx + c0 * rOut, y1: cy + s0 * rOut,
                    x2: cx + c1 * rOut, y2: cy + s1 * rOut,
                    x3: cx + c1 * rIn,  y3: cy + s1 * rIn,
                    color: c
                )
            }
        }

        /// 投げ縄多角形の塗りつぶし (Ear Clipping 三角形分割により凹多角形でも破綻しない)
        private static func appendPolygonFill(_ out: inout [SolidVertex], pts: [CGPoint], ox: Float, color c: RGBA8) {
            let tris = EditorPolygonTriangulator.triangulate(pts)
            guard !tris.isEmpty else { return }
            out.reserveCapacity(out.count + tris.count * 3)
            for tri in tris {
                let a = tri.0, b = tri.1, d = tri.2
                out.append(SolidVertex(x: ox + Float(a.x), y: Float(a.y), r: c.r, g: c.g, b: c.b, a: c.a))
                out.append(SolidVertex(x: ox + Float(b.x), y: Float(b.y), r: c.r, g: c.g, b: c.b, a: c.a))
                out.append(SolidVertex(x: ox + Float(d.x), y: Float(d.y), r: c.r, g: c.g, b: c.b, a: c.a))
            }
        }

        private static func clipQuad(ya: CGFloat, xa: CGFloat, yb: CGFloat, xb: CGFloat, yMin: CGFloat, yMax: CGFloat) -> (ya: CGFloat, xa: CGFloat, yb: CGFloat, xb: CGFloat)? {
            guard ya.isFinite, yb.isFinite, xa.isFinite, xb.isFinite else { return nil }
            if (ya < yMin && yb < yMin) || (ya > yMax && yb > yMax) { return nil }
            let dy = yb - ya
            var ta: CGFloat = 0
            var tb: CGFloat = 1
            if dy != 0 {
                let t1 = (yMin - ya) / dy
                let t2 = (yMax - ya) / dy
                ta = max(0, min(t1, t2))
                tb = min(1, max(t1, t2))
                if tb < ta { return nil }
            }
            let dx = xb - xa
            return (ya: ya + dy * ta, xa: xa + dx * ta, yb: ya + dy * tb, xb: xa + dx * tb)
        }
}

// MARK: - 凹多角形対応 Ear Clipping 三角形分割 (投げ縄塗りつぶし用)

enum EditorPolygonTriangulator {
    /// 単純多角形 (凹形状を含む) を Ear Clipping 法で三角形リストへ分割する。
    /// 自己交差などで耳が見つからない場合は無限ループを防いで安全に終了する。
    static func triangulate(_ rawPoints: [CGPoint]) -> [(CGPoint, CGPoint, CGPoint)] {
        // 連続する重複頂点を除去
        var pts: [CGPoint] = []
        pts.reserveCapacity(rawPoints.count)
        for p in rawPoints {
            if let last = pts.last {
                let dx = p.x - last.x, dy = p.y - last.y
                if dx * dx + dy * dy < 1e-4 { continue }
            }
            pts.append(p)
        }
        while pts.count >= 2 {
            let first = pts[0], last = pts[pts.count - 1]
            let dx = first.x - last.x, dy = first.y - last.y
            if dx * dx + dy * dy < 1e-4 {
                pts.removeLast()
            } else {
                break
            }
        }
        guard pts.count >= 3 else { return [] }
        if pts.count == 3 {
            return [(pts[0], pts[1], pts[2])]
        }

        // 符号付き面積で巻き方向を判定
        var signedArea2: CGFloat = 0
        for i in 0..<pts.count {
            let a = pts[i]
            let b = pts[(i + 1) % pts.count]
            signedArea2 += a.x * b.y - b.x * a.y
        }
        guard abs(signedArea2) > 1e-4 else { return [] }
        let orientation: CGFloat = signedArea2 > 0 ? 1 : -1

        var indices = Array(0..<pts.count)
        var triangles: [(CGPoint, CGPoint, CGPoint)] = []
        triangles.reserveCapacity(pts.count - 2)

        var guardLimit = pts.count * pts.count
        while indices.count > 3 && guardLimit > 0 {
            guardLimit -= 1
            var earFound = false
            let m = indices.count
            for i in 0..<m {
                let iPrev = indices[(i - 1 + m) % m]
                let iCurr = indices[i]
                let iNext = indices[(i + 1) % m]
                let a = pts[iPrev], b = pts[iCurr], c = pts[iNext]

                let cross = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
                if cross * orientation <= 1e-6 { continue }

                var containsOther = false
                for j in 0..<m {
                    let idx = indices[j]
                    if idx == iPrev || idx == iCurr || idx == iNext { continue }
                    if pointInTriangle(pts[idx], a, b, c, orientation: orientation) {
                        containsOther = true
                        break
                    }
                }
                if !containsOther {
                    triangles.append((a, b, c))
                    indices.remove(at: i)
                    earFound = true
                    break
                }
            }
            if !earFound {
                // 自己交差などで厳密な耳が見つからない場合は安全に打ち切る
                break
            }
        }

        if indices.count == 3 {
            triangles.append((pts[indices[0]], pts[indices[1]], pts[indices[2]]))
        }
        return triangles
    }

    @inline(__always)
    private static func pointInTriangle(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint, _ c: CGPoint, orientation: CGFloat) -> Bool {
        let eps: CGFloat = -1e-6
        let c1 = ((b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)) * orientation
        if c1 < eps { return false }
        let c2 = ((c.x - b.x) * (p.y - b.y) - (c.y - b.y) * (p.x - b.x)) * orientation
        if c2 < eps { return false }
        let c3 = ((a.x - c.x) * (p.y - c.y) - (a.y - c.y) * (p.x - c.x)) * orientation
        return c3 >= eps
    }
}
