import UIKit
import AVFoundation
import Metal
import MetalKit
import simd

// MARK: - テストプレイの画面 (Metal 3D 単一パス 120fps レンダラ)
//
// 判定・スコア・時間・スクロールの計算は SlideCore.swift、画面の幾何は SlideLayout.swift、
// GPU テクスチャは SlideSkinMetal.swift (元 PNG は SlideSkin.swift)。
// 1 本の 120Hz CADisplayLink で判定更新 → Metal 単一 RenderPass 描画を同期実行し、
// 曲終了＋全エフェクトフェード完了後は CADisplayLink を自動停止する。
//
// 描画順 (奥 → 手前):
//   1. 背景画像 (aspect-fill) + 暗幕 (bgDim)               ・・・ 2D flat
//   2. 3D 透視投影平面 (`plane.metalProjectionMatrix`):
//      fieldBG / underBG → 左右枠 (bar0) → スライド帯 (O(N) GPU α 合成)
//      → 判定線 (judge) → ノーツ (3 スライス UV) → 判定文字 (score0...3)
//   3. ヒット光 light2 (GPU ネイティブ Screen Blend)       ・・・ 2D flat
//   4. HUD (HP 枠/中身・Score 青・Combo・Acc 赤)           ・・・ 2D flat
//   5. ヒット光 light (GPU ネイティブ Screen Blend)        ・・・ 2D flat
//   6. UIView オーバーレイ (pauseButton / resultLabel)     ・・・ 最前面

// MARK: ヒット光エフェクト状態

private final class HitFX {
    var born: Double = 0
    var x: Int = 0                            // 0...255 (判定線の上の位置)
    var loop = false                          // 保持中 (hit-3): ぐるぐる回す
    weak var note: SlideNote?
}

// MARK: HUD 文字列キャッシュ (変化時のみグリフ番号列を再生成)

private struct CachedGlyphRow {
    private var lastIntKey: Int = Int.min
    private(set) var indices: [Int] = []

    mutating func updateInt(_ value: Int, force: Bool = false) {
        if !force && value == lastIntKey { return }
        lastIntKey = value
        indices = SlideHUD.indices(String(value))
    }

    mutating func updatePercentCenti(_ centiPercent: Int, force: Bool = false) {
        if !force && centiPercent == lastIntKey { return }
        lastIntKey = centiPercent
        let clamped = max(0, centiPercent)
        let whole = clamped / 100
        let frac = clamped % 100
        let text = String(format: "%d.%02d%%", whole, frac)
        indices = SlideHUD.indices(text)
    }
}

// MARK: GameView

final class GameView: UIView, MTKViewDelegate {
    // ---- 調整用 ----
    private static let countIn = 0.0          // 秒: 待機時間なし (即座に開始)

    /// 譜面オフセット (曲内時間) とポーズ画面オフセット (実時間 ms) を再生速度に応じて合成する (Web 版と同じ + 方向)
    nonisolated static func effectiveOffsetSec(chartOffset: Double, userOffsetMs: Double, playbackRate: Double) -> Double {
        chartOffset + (userOffsetMs / 1000.0) * playbackRate
    }

    /// wipe の表示 Y: 未判定かつ判定線直下の先読み 1 フレーム差だけ判定バーに留め、見逃し後の復活点滅を防ぐ
    nonisolated static func wipeDisplayY(rawY: Double, noteStartMs: Int, nowMs: Double,
                             judged: Bool, autoPlay: Bool, touchCovering: Bool) -> Double {
        if !autoPlay && !judged && rawY < 0 && rawY >= -40.0 &&
            Double(noteStartMs) > nowMs - 25.0 && touchCovering {
            return 0.0
        }
        return rawY
    }

    /// ヒット光の同時表示上限と近接統合しきい値 (GPU オーバードロー削減)
    static let maxLiveHitFX = 8
    static let hitFXCoalesceX = 18
    static let hitFXCoalesceSec = 0.04

    nonisolated static func shouldCoalesceHitFX(existingX: Int, existingBorn: Double, newX: Int, newWall: Double) -> Bool {
        abs(existingX - newX) <= hitFXCoalesceX && (newWall - existingBorn) < hitFXCoalesceSec
    }
    private static let autoKeyLookahead = 0.25 // 秒: オートプレイ時のキー音先読み時間 (エディタと同じ)
    private static let wipeKeyLookahead = 0.08 // 秒: wipe 先読み SE 予約の窓
    // ----------------

    private struct ScheduledWipeGroup {
        let startMs: Int
        let noteIndices: [Int]
        let token: UInt64
    }

    private let chart: MalodyChart
    private let slide: SlideChart
    private var engine: SlideEngine
    private let audio: GameAudio?
    private let session: GameSession
    private let startAt: Double               // 譜面時刻(秒): テストを始める位置 (0 = 最初から)
    private let startAtMs: Int?               // nil = 曲の最初から / Int = この ms より前をスキップ
    private let background: UIImage?
    private let bgDim: Double

    private var link: CADisplayLink?
    private var running = false
    private var pausedT = 0.0
    private var silentHost = 0.0              // 無音時の時計: この時刻に譜面時刻 silentChart
    private var silentChart = 0.0
    private var observers: [NSObjectProtocol] = []

    // 幾何
    private var plane = SlidePlane(width: 1, height: 1)
    private var laidOutSize = CGSize.zero
    private var pendingRedrawOnForeground = false

    // Metal ビュー & バッファ
    private let mtkView: MTKView
    private let frameArena: MetalFrameArena?
    private let inflightSem = DispatchSemaphore(value: 3)
    private var frameSlot = 0
    private var bgTexture: MTLTexture?

    // 最前面 UIView (タップ可能なポーズボタン。終了画面は SwiftUI FinishOverlay で表示)
    private let pauseButton = UIButton(type: .custom)
    private var finishTriggered = false

    // キー音先読み予約状態 (オートプレイ & wipe 曲同期 SE)
    private var lastAudioClockRevision = 0
    private var autoKeyCursor = 0
    private var autoKeyMinStartMs = Int.min
    private var scheduledWipeGroups: [ScheduledWipeGroup] = []
    private var scheduledWipeNoteSet: Set<Int> = []

    // フレーム再利用頂点配列 (毎フレームのヒープ再割当をゼロ化)
    private var ribbonVerts: [SolidVertex] = []
    private var tapVerts: [TexturedVertex] = []
    private var wipeVerts: [TexturedVertex] = []
    private var headVerts: [TexturedVertex] = []
    private var planeSolidVerts: [SolidVertex] = []
    private var flatSolidVerts: [SolidVertex] = []
    private var scratchTexVerts: [TexturedVertex] = []
    private var holdingSet = Set<ObjectIdentifier>()
    private var numBuckets: [[TexturedVertex]] = Array(repeating: [], count: 13)
    private var comboBuckets: [[TexturedVertex]] = Array(repeating: [], count: 10)
    private var fxBuckets: [[TexturedVertex]] = Array(repeating: [], count: 16)

    // 描画の状態
    private var drawHead = 0                  // まだ退場していない先頭のノーツ
    private var fxLive: [HitFX] = []
    private var fxFree: [HitFX] = []
    private var holdFX: [ObjectIdentifier: HitFX] = [:]
    private var judgeGrade = -1
    private var judgeBorn = 0.0
    private var scoreFrom = 0.0, scoreTo = 0.0, scoreBorn = 0.0
    private var accFrom = 0.0, accTo = 0.0, accBorn = 0.0
    private var scoreGlyphs = CachedGlyphRow()
    private var comboGlyphs = CachedGlyphRow()
    private var accGlyphs = CachedGlyphRow()

    // 最新フレーム時刻 (MTKViewDelegate.draw(in:) で参照)
    private var curTViewMs: Double = 0
    private var curNowMs: Double = 0
    private var curWall: Double = 0

    private var firstTime: Double { startAt - Self.countIn }

    init(chart: MalodyChart, audio: GameAudio?, session: GameSession, startAt: Double = 0,
         skipBeforeMs: Int? = nil, background: UIImage? = nil, bgDim: Double = 0.7) {
        self.chart = chart
        self.slide = chart.slide
        self.audio = audio
        self.session = session
        self.startAt = startAt
        self.startAtMs = skipBeforeMs
        self.background = background
        self.bgDim = bgDim
        self.engine = SlideEngine(chart: chart.slide, level: session.judgeLevel,
                                  startAtMs: skipBeforeMs)

        let dev = MetalContext.shared?.device
        self.mtkView = MTKView(frame: .zero, device: dev)
        self.frameArena = dev.map { MetalFrameArena(device: $0) }

        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = true

        ribbonVerts.reserveCapacity(4096)
        tapVerts.reserveCapacity(1024)
        wipeVerts.reserveCapacity(512)
        headVerts.reserveCapacity(512)
        planeSolidVerts.reserveCapacity(32)
        flatSolidVerts.reserveCapacity(32)
        scratchTexVerts.reserveCapacity(64)

        setupViews()
        attachEngine()

        // 全スキン PNG の GPU テクスチャ化をバックグラウンドで先行実行
        SlideSkinMetal.shared.prepareAsync()
        if let cg = background?.cgImage, let ctx = MetalContext.shared {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let tex = ctx.makeTexture(from: cg)
                DispatchQueue.main.async { self?.bgTexture = tex }
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: ビュー組み立て

    private func setupViews() {
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        mtkView.isOpaque = true
        mtkView.framebufferOnly = true
        mtkView.isPaused = true
        mtkView.enableSetNeedsDisplay = false
        mtkView.isUserInteractionEnabled = false
        mtkView.delegate = self
        addSubview(mtkView)

        pauseButton.setImage(SlideSkin.shared.image("pause").map { UIImage(cgImage: $0) }, for: .normal)
        pauseButton.imageView?.contentMode = .scaleAspectFit
        pauseButton.addTarget(self, action: #selector(pauseTapped), for: .touchUpInside)
        addSubview(pauseButton)


    }

    @objc private func pauseTapped() {
        if session.paused {
            if session.pauseMenuHidden {
                session.showPauseMenu()
            }
            return
        }
        pause()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width, h = bounds.height
        guard w > 1, h > 1 else { return }
        if CGSize(width: w, height: h) != laidOutSize {
            laidOutSize = CGSize(width: w, height: h)
            mtkView.frame = bounds
            plane = SlidePlane(width: Double(w), height: Double(h))
            let u = CGFloat(plane.unit)
            pauseButton.frame = CGRect(x: 0, y: 8 * u, width: 120 * u, height: 100 * u)
            engine.areaWidth = Float(w)
            engine.fieldWidth = Float(w)
            refreshHUDCaches(wall: uptime(), force: true)
            if MetalContext.isForegroundDrawable(for: mtkView) {
                mtkView.draw()
            } else if window != nil {
                pendingRedrawOnForeground = true
            }
        }
    }

    // MARK: エンジンとの接続

    private func attachEngine() {
        engine.areaWidth = Float(max(bounds.width, 1))
        engine.fieldWidth = Float(max(bounds.width, 1))
        engine.onHitSound = { [weak self] note in
            guard let s = self, s.session.hitSound else { return }
            if s.session.autoPlay { return }
            if note.isType4 && note.startMs < -2170 { return }
            if note.isType4 && s.scheduledWipeNoteSet.contains(note.index) { return }
            KeySound.shared.playNow()
        }
        engine.onJudge = { [weak self] ev in self?.handle(ev) }
    }

    private func handle(_ ev: SlideJudgeEvent) {
        let wall = curWall > 0 ? curWall : uptime()
        switch ev.kind {
        case .head:
            judgeGrade = SlideJudgeText.frame(grade: ev.grade)
            judgeBorn = wall
            if ev.grade != 1 { spawnHit(x: ev.x, loop: false, note: nil, wall: wall) }
        case .wipe:
            spawnHit(x: ev.x, loop: false, note: nil, wall: wall)
        case .tick, .releasePenalty:
            break
        }
    }

    // MARK: 開始・停止・ポーズ

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            if link == nil { startGame() }
        } else {
            teardown()
        }
    }

    private func startGame() {
        session.view = self
        let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.willResignActiveNotification,
                                        object: nil, queue: .main) { [weak self] _ in self?.pause() })
        observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                        object: nil, queue: .main) { [weak self] _ in
            guard let self = self, self.pendingRedrawOnForeground else { return }
            self.pendingRedrawOnForeground = false
            if MetalContext.isForegroundDrawable(for: self.mtkView) {
                self.mtkView.draw()
            }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification,
                                        object: nil, queue: .main) { [weak self] _ in self?.pause() })
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification,
                                        object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            if AudioEngineHost.shouldRebuildForRouteChange(reasonRaw: raw) {
                self?.pause()
            }
        })
        observers.append(nc.addObserver(forName: AudioEngineHost.routeOrConfigChangedNotification,
                                        object: nil, queue: .main) { [weak self] _ in
            self?.pause()
        })
        begin(at: firstTime)
    }

    private func teardown() {
        link?.invalidate()
        link = nil
        running = false
        clearScheduledKeySounds(futureOnly: false)
        audio?.shutdown()
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers.removeAll()
    }

    private func uptime() -> Double { MonotonicClock.now() }

    /// 譜面時刻 tc から(音も含めて)再生を始める。最初・コンティニュー・リトライ共通。
    private func begin(at tc: Double) {
        clearScheduledKeySounds(futureOnly: false)
        let off = Self.effectiveOffsetSec(chartOffset: chart.offset, userOffsetMs: session.offsetMs, playbackRate: session.playbackRate)
        if let a = audio {
            a.setRate(session.playbackRate)
            a.begin(chartTime: tc, offsetTotal: off)
            lastAudioClockRevision = a.clockRevision
        } else {
            silentHost = uptime() + 0.05
            silentChart = tc
            lastAudioClockRevision = 0
        }
        engine.setLevel(session.judgeLevel)
        engine.setAutoPlay(session.autoPlay)
        autoKeyCursor = engine.head
        autoKeyMinStartMs = Int.min
        running = true
        link?.isPaused = false
        if session.pauseMenuHidden { session.pauseMenuHidden = false }
        if session.paused { session.paused = false }
    }

    private func chartTime(at h: Double) -> Double {
        if let a = audio { return a.chartTime(atUptime: h) }
        return silentChart + (h - silentHost) * session.playbackRate
    }

    func pause() {
        guard running, !finishTriggered else { return }
        pausedT = chartTime(at: uptime())
        running = false
        link?.isPaused = true
        engine.releaseAllTouches()
        clearScheduledKeySounds(futureOnly: false)
        audio?.halt()
        session.pauseMenuHidden = false
        session.paused = true
    }

    func redrawPausedFrame() {
        guard !running, bounds.width > 1, bounds.height > 1 else { return }
        let nowMs = pausedT * 1000.0
        curTViewMs = nowMs
        curNowMs = nowMs
        updateLogicAndHUD(nowMs: nowMs, wall: uptime())
        if MetalContext.isForegroundDrawable(for: mtkView) {
            mtkView.draw()
        }
    }

    func resume() {
        guard !running else { return }
        begin(at: pausedT)
    }

    func updatePlaybackRate(_ rate: Double) {
        guard !running else { return }
        audio?.setRate(rate)
    }

    func retry() {
        audio?.halt()
        engine.setLevel(session.judgeLevel)         // reset はレベルを引き継ぐので、先に変えておく
        engine.reset(startAtMs: startAtMs)
        drawHead = 0
        clearEffects()
        finishTriggered = false
        if session.finishSummary != nil { session.finishSummary = nil }
        judgeGrade = -1
        scoreFrom = 0; scoreTo = 0; accFrom = 0; accTo = 0
        refreshHUDCaches(wall: uptime(), force: true)
        begin(at: firstTime)
    }

    private func clearEffects() {
        for fx in fxLive { fxFree.append(fx) }
        for fx in holdFX.values { fxFree.append(fx) }
        fxLive.removeAll(keepingCapacity: true)
        holdFX.removeAll(keepingCapacity: true)
    }

    // MARK: 先読みキー音予約 (オートプレイ & wipe 曲同期 SE)

    private func clearScheduledKeySounds(futureOnly: Bool) {
        KeySound.shared.cancelScheduled(futureOnly: futureOnly)
        scheduledWipeGroups.removeAll(keepingCapacity: true)
        scheduledWipeNoteSet.removeAll(keepingCapacity: true)
    }

    /// オートプレイ時: 全ノーツの SE をエディタと同じ `renderHost(atChartTime:)` で先読み予約する
    private func scheduleAutoKeySounds(now: Double) {
        guard session.hitSound, session.autoPlay else { return }
        let horizonMs: Double
        if let a = audio {
            guard a.isClockCommitted else { return }
            horizonMs = a.renderChartTime(atRenderHost: now + Self.autoKeyLookahead) * 1000.0
        } else {
            horizonMs = (silentChart + (now + Self.autoKeyLookahead - silentHost) * session.playbackRate) * 1000.0
        }

        let notes = slide.notes
        if autoKeyCursor < engine.head { autoKeyCursor = engine.head }
        while autoKeyCursor < notes.count {
            let n = notes[autoKeyCursor]
            if n.skipped || n.judged || n.startMs < autoKeyMinStartMs || (n.isType4 && n.startMs < -2170) {
                autoKeyCursor += 1
                continue
            }
            if Double(n.startMs) > horizonMs { break }
            let tMs = n.startMs
            var count = 0
            while autoKeyCursor < notes.count {
                let m = notes[autoKeyCursor]
                if m.startMs != tMs { break }
                if !m.skipped && !m.judged && m.startMs >= autoKeyMinStartMs && !(m.isType4 && m.startMs < -2170) {
                    count += 1
                }
                autoKeyCursor += 1
            }
            guard count > 0 else { continue }
            let tSec = Double(tMs) / 1000.0
            let host: Double
            if let a = audio {
                host = a.renderHost(atChartTime: tSec)
            } else {
                host = silentHost + (tSec - silentChart) / session.playbackRate
            }
            if host > now - 0.08 {
                KeySound.shared.play(atTime: host, count: count)
            }
        }
    }

    /// 手動プレイ時: 画面を押しっぱなし／なぞって先行接触している wipe ノーツの SE を曲の `startMs` にピッタリ予約する
    private func updateWipeKeySounds(now: Double) {
        guard session.hitSound, !session.autoPlay else { return }
        guard let a = audio, a.isClockCommitted else { return }

        let notes = slide.notes
        let renderNowMs = a.renderChartTime(atRenderHost: now) * 1000.0
        let horizonMs = a.renderChartTime(atRenderHost: now + Self.wipeKeyLookahead) * 1000.0

        // 1) 予約済み wipe グループの後始末 & 途中離脱キャンセル
        if !scheduledWipeGroups.isEmpty {
            var kept: [ScheduledWipeGroup] = []
            kept.reserveCapacity(scheduledWipeGroups.count)
            for g in scheduledWipeGroups {
                let allDone = g.noteIndices.allSatisfy { notes[$0].judged }
                if allDone || Double(g.startMs) < curNowMs - 50.0 {
                    for idx in g.noteIndices { scheduledWipeNoteSet.remove(idx) }
                    continue
                }
                if Double(g.startMs) > renderNowMs {
                    let stillCovered = g.noteIndices.allSatisfy { engine.isTouchCovering(notes[$0]) }
                    if !stillCovered {
                        KeySound.shared.cancelScheduled(token: g.token, futureOnly: true)
                        for idx in g.noteIndices { scheduledWipeNoteSet.remove(idx) }
                        continue
                    }
                }
                kept.append(g)
            }
            scheduledWipeGroups = kept
        }

        // 2) 先読み窓に入った wipe ノーツのうち、すでに指が乗っているものを `renderHost` で曲同期予約
        var i = engine.head
        while i < notes.count {
            let n = notes[i]
            if Double(n.startMs) > horizonMs { break }
            if !n.isType4 || n.startMs < -2170 || n.skipped || n.judged || scheduledWipeNoteSet.contains(n.index) || Double(n.startMs) <= renderNowMs {
                i += 1
                continue
            }
            let tMs = n.startMs
            var coveredIndices: [Int] = []
            while i < notes.count && notes[i].startMs == tMs {
                let m = notes[i]
                if m.isType4 && m.startMs >= -2170 && !m.skipped && !m.judged && !scheduledWipeNoteSet.contains(m.index) && engine.isTouchCovering(m) {
                    coveredIndices.append(m.index)
                }
                i += 1
            }
            if !coveredIndices.isEmpty {
                let host = a.renderHost(atChartTime: Double(tMs) / 1000.0)
                let token = KeySound.shared.play(atTime: host, count: coveredIndices.count)
                if token != 0 {
                    scheduledWipeGroups.append(ScheduledWipeGroup(startMs: tMs, noteIndices: coveredIndices, token: token))
                    for idx in coveredIndices { scheduledWipeNoteSet.insert(idx) }
                }
            }
        }
    }

    // MARK: 毎フレーム (単一 120Hz CADisplayLink)

    @objc private func tick(_ l: CADisplayLink) {
        guard running else { return }
        let now = uptime()
        curWall = now
        if let a = audio {
            a.refreshAnchor()
            let rev = a.clockRevision
            if rev != lastAudioClockRevision {
                lastAudioClockRevision = rev
                clearScheduledKeySounds(futureOnly: true)
                autoKeyCursor = engine.head
                autoKeyMinStartMs = Int((a.renderChartTime(atRenderHost: MonotonicClock.now()) * 1000.0).rounded())
            }
        }
        let tJudge = chartTime(at: now) * 1000
        let tView = max(tJudge, chartTime(at: l.targetTimestamp) * 1000)
        let effectiveJudge = session.autoPlay ? tView : tJudge
        engine.update(now: effectiveJudge)

        curTViewMs = tView
        curNowMs = effectiveJudge

        let mediaNow = MonotonicClock.now()
        if session.autoPlay {
            scheduleAutoKeySounds(now: mediaNow)
        } else {
            updateWipeKeySounds(now: mediaNow)
        }

        updateLogicAndHUD(nowMs: effectiveJudge, wall: now)
        if bounds.width > 1 && bounds.height > 1 {
            mtkView.draw()
        }

        // 終了画面表示＋全エフェクト・フェード・HUD 追従完了後は 120Hz ループを自動停止
        if finishTriggered && fxLive.isEmpty && holdFX.isEmpty {
            let judgeDone = judgeGrade < 0 || (now - judgeBorn) >= 0.35
            let hudDone = (now - scoreBorn) >= 0.35 && (now - accBorn) >= 0.35
            if judgeDone && hudDone {
                link?.isPaused = true
            }
        }
    }

    // MARK: 入力 (タッチが起きた時刻そのもので判定する)

    private func judgeMs(_ tc: UITouch) -> Double { chartTime(at: tc.timestamp) * 1000 }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard running, !session.autoPlay else { return }
        for tc in touches {
            engine.touchBegan(id: ObjectIdentifier(tc).hashValue, x: Float(tc.location(in: self).x), now: judgeMs(tc))
        }
        updateWipeKeySounds(now: MonotonicClock.now())
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard running, !session.autoPlay else { return }
        for tc in touches {
            engine.touchMoved(id: ObjectIdentifier(tc).hashValue, x: Float(tc.location(in: self).x), now: judgeMs(tc))
        }
        updateWipeKeySounds(now: MonotonicClock.now())
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !session.autoPlay else { return }
        for tc in touches {
            engine.touchEnded(id: ObjectIdentifier(tc).hashValue, x: Float(tc.location(in: self).x), now: judgeMs(tc))
        }
        if running {
            updateWipeKeySounds(now: MonotonicClock.now())
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchesEnded(touches, with: event)
    }

    // MARK: ロジック更新 (ノーツ・エフェクト・HUD)

    private func updateLogicAndHUD(nowMs: Double, wall: Double) {
        let n = session.speedN
        let scale = SlideScroll.planeUnitsPerP(n: n)
        let spawn = SlideScroll.spawnDistance(n: n)
        let pNow = slide.pNow(curTViewMs)
        let fw = plane.fieldWidth
        let toLX = fw / 255.0

        ribbonVerts.removeAll(keepingCapacity: true)
        tapVerts.removeAll(keepingCapacity: true)
        wipeVerts.removeAll(keepingCapacity: true)
        headVerts.removeAll(keepingCapacity: true)

        holdingSet.removeAll(keepingCapacity: true)
        let notes = slide.notes
        var i = drawHead
        while i < notes.count {
            let note = notes[i]
            let dist = note.pStart - pNow
            // 生成条件: 時間 (開始 − 170ms) か 位置 (窓の内側)。先頭で満たさなければそこで止まる (本家と同じ)
            if !(Double(note.startMs) <= nowMs + 170 || dist <= spawn) {
                if !slide.hasNonMonotonePStart && !(note.isType4 && note.startMs < -2170) { break }
                i += 1
                continue
            }
            i += 1
            if note.skipped { if i - 1 == drawHead { drawHead += 1 }; continue }
            // 退場: 終了 (通常ノーツは開始) < 現在 かつ P_end < P_now − 1000
            // 装飾付きスライド (hasDecor) は全 seg の最大時刻・最大 P が通過するまで描画を維持する
            let endPassed: Bool
            let cullP: Double
            if note.isSlide {
                endPassed = Double(note.hasDecor ? note.maxDecorMs : note.endMs) < nowMs
                cullP = note.hasDecor ? note.maxDecorP : note.pEnd
            } else {
                endPassed = Double(note.startMs) < nowMs
                cullP = note.pEnd
            }
            if endPassed && cullP < pNow - 1000 {
                if i - 1 == drawHead { drawHead += 1 }
                continue
            }
            if note.isSlide {
                collectSlide(note, pNow: pNow, scale: scale, toLX: toLX, holding: &holdingSet)
            } else if note.isType4 {
                if note.hit { if i - 1 == drawHead && note.judged { drawHead += 1 }; continue }
                let rawY = dist * scale
                let y = Self.wipeDisplayY(rawY: rawY, noteStartMs: note.startMs, nowMs: nowMs,
                                          judged: note.judged, autoPlay: session.autoPlay,
                                          touchCovering: engine.isTouchCovering(note))
                if y >= -80 && y <= 1080 + 80 {
                    Self.append3SliceNote(
                        &wipeVerts,
                        cx: Float(Double(engine.displayX(note.x)) * toLX),
                        cy: Float(1080.0 - y),
                        width: Float(Double(note.w) * toLX),
                        height: Float(SlideFrame.wipeHeight),
                        uL: Float(21.0 / 46.0),
                        uR: Float(25.0 / 46.0),
                        capL: Float(21.0 * SlideFrame.wipeHeight / SlideFrame.wipeImagePx),
                        capR: Float(21.0 * SlideFrame.wipeHeight / SlideFrame.wipeImagePx)
                    )
                }
            } else {
                if note.hit { if i - 1 == drawHead && note.judged { drawHead += 1 }; continue }
                let y = dist * scale
                if y >= -80 && y <= 1080 + 80 {
                    Self.append3SliceNote(
                        &tapVerts,
                        cx: Float(Double(engine.displayX(note.x)) * toLX),
                        cy: Float(1080.0 - y),
                        width: Float(Double(note.w) * toLX),
                        height: 24.0,
                        uL: Float(80.0 / 243.0),
                        uR: Float(166.0 / 243.0),
                        capL: Float(80.0 * 24.0 / 56.0),
                        capR: Float(77.0 * 24.0 / 56.0)
                    )
                }
            }
        }

        updateHold(holding: holdingSet, nowMs: nowMs, wall: wall)
        pruneEffects(wall: wall)
        refreshHUDCaches(wall: wall, force: false)

        if engine.isFinished(now: nowMs) && !finishTriggered {
            finishTriggered = true
            let s = engine.score
            session.finishSummary = SlideFinishSummary(
                score: s.total,
                maxCombo: s.maxCombo,
                acc: Double(s.accPercent),
                rank: s.rank,
                n2: s.n2,
                n4: s.n4,
                n8: s.n8,
                n1: s.n1
            )
        }
    }

    /// スライドの帯 + 頭 (キャップ) を O(N) で直接 GPU 頂点配列へ出力する。
    /// Metal の top-left ラスタライズ規則により隣接台形の共有辺は継ぎ目ゼロ、
    /// 逆走等で重なる区間はハードウェア α 合成 (102/255) で自然に濃くなるため、
    /// 旧 CAShapeLayer の O(N^2) レイヤー分割が完全に不要になる。
    private func collectSlide(_ note: SlideNote, pNow: Double, scale: Double, toLX: Double,
                              holding: inout Set<ObjectIdentifier>) {
        if note.completed && !note.hasDecor { return }
        if note.state & 4 != 0 && pNow > note.pStart {
            note.cutP = max(note.cutP, min(pNow, note.pEnd))
        }
        if note.state & 4 != 0 { holding.insert(ObjectIdentifier(note)) }
        if note.cutP >= note.pEnd && note.pEnd > note.pStart && !note.hasDecor { return }

        let m = note.segRel.count
        let fw = plane.fieldWidth
        let bandW = Double(note.w) * toLX
        let hw = Float(bandW * 0.5)
        let ribbonColor = RGBA8(r: 255, g: 255, b: 255, a: 102)

        let baseScale = SlideScroll.basePlaneScale
        let speedFactor = SlideScroll.speedFactor(n: session.speedN)
        let nowLen64 = (pNow - note.pStart) * baseScale

        @inline(__always)
        func point(_ j: Int) -> (x: Double, p: Double, len32: Float) {
            j == 0 ? (Double(note.x) * toLX, note.pStart, 0)
                   : (Double(note.drawX(segIndex: j - 1)) * toLX, note.segP[j - 1], note.segCumLen32[j - 1])
        }

        // Float32 量子化による最大ズレ幅を P 空間へ換算し、二分探索の下限・上限に余裕を持たせる
        let ulpP = Double(note.maxAbsCumLen32) * Double(Float.ulpOfOne) / baseScale * 2.0 + 2.0
        let pLow = pNow - 160 / max(scale, 1e-6) - ulpP
        let pHigh = pNow + 1200 / max(scale, 1e-6) + ulpP
        var k = 0
        if note.pMonotone && m > 16 {
            var lo = 0, hi = m
            while lo < hi {
                let mid = (lo + hi) >> 1
                if note.segP[mid] < pLow { lo = mid + 1 } else { hi = mid }
            }
            k = lo
        }

        let cut = note.cutP > note.pStart
        let cutLen64 = (note.cutP - note.pStart) * baseScale
        let cutLen32 = Float(cutLen64)
        var headX = Double(note.x) * toLX
        var gotHead = !cut

        let yMin = -160.0
        let yMax = SlidePlane.planeHeight + 160.0
        let xClampMin = -fw * 1.5
        let xClampMax = fw * 2.5
        let minDenom = 0.25
        var emitted = 0

        @inline(__always)
        func clampGuardX(_ v: Double) -> Double {
            if v.isNaN { return 0 }
            return min(max(v, xClampMin), xClampMax)
        }

        while k < m && emitted < 12_000 {
            var a = point(k)
            var b = point(k + 1)
            if note.pMonotone && a.p > pHigh { break }

            let origLenA = Double(a.len32)
            let origLenB = Double(b.len32)
            let dl32 = origLenB - origLenA
            let signedDenom = abs(dl32) >= minDenom ? dl32 : (b.p >= a.p ? minDenom : -minDenom)

            if note.completed {
                // ホスト本体が完了した後の装飾描画では、ホスト先頭区間 (k == 0) のみ省き、
                // 後ろのトレース枝を cutP で削ったり頭キャップを出したりしない
                if k == 0 { k += 1; continue }
            } else if k >= note.judgedSeg.count || note.judgedSeg[k] {
                if b.p <= note.cutP && note.cutP > -Double.infinity { k += 1; continue }
                if a.p < note.cutP && b.p > a.p {
                    // 丸められた継ぎ目長差分を分母に読み戻すため、短い seg では横位置が爆発しレーン枠を超える
                    let t = (cutLen64 - origLenA) / signedDenom
                    let cx = clampGuardX(a.x + (b.x - a.x) * t)
                    a = (cx, note.cutP, cutLen32)
                }
                if !gotHead { headX = a.x; gotHead = true }
            }

            var yA = (Double(a.len32) - nowLen64) * speedFactor
            var yB = (Double(b.len32) - nowLen64) * speedFactor
            k += 1

            // Float32 の目盛りより短い seg が同じ位置に潰れた場合 (yA == yB だが元の P 長 > 0 かつ横移動あり):
            // 継ぎ目読み戻し分母による横爆発を薄い帯片として可視化する
            if abs(yB - yA) < 1e-4 {
                let trueLen = (b.p - a.p) * baseScale
                if abs(trueLen) > 1e-6 && abs(b.x - a.x) > 1e-6 {
                    let explodedX = clampGuardX(a.x + (b.x - a.x) * (trueLen / signedDenom))
                    b.x = explodedX
                    yB = yA + (trueLen >= 0 ? 1.5 : -1.5)
                } else {
                    continue
                }
            }

            if max(yA, yB) < yMin || min(yA, yB) > yMax { continue }

            let lo = yA < yB ? (x: a.x, y: yA) : (x: b.x, y: yB)
            let hi = yA < yB ? (x: b.x, y: yB) : (x: a.x, y: yA)
            let span = hi.y - lo.y
            guard span > 1e-6 else { continue }
            let y0 = max(lo.y, yMin)
            let y1 = min(hi.y, yMax)
            let x0 = Float(clampGuardX(y0 == lo.y ? lo.x : lo.x + (hi.x - lo.x) * (y0 - lo.y) / span))
            let x1 = Float(clampGuardX(y1 == hi.y ? hi.x : lo.x + (hi.x - lo.x) * (y1 - lo.y) / span))
            let ly0 = Float(SlidePlane.planeHeight - y0)
            let ly1 = Float(SlidePlane.planeHeight - y1)

            let v0 = SolidVertex(x: x0 - hw, y: ly0, r: ribbonColor.r, g: ribbonColor.g, b: ribbonColor.b, a: ribbonColor.a)
            let v1 = SolidVertex(x: x0 + hw, y: ly0, r: ribbonColor.r, g: ribbonColor.g, b: ribbonColor.b, a: ribbonColor.a)
            let v2 = SolidVertex(x: x1 + hw, y: ly1, r: ribbonColor.r, g: ribbonColor.g, b: ribbonColor.b, a: ribbonColor.a)
            let v3 = SolidVertex(x: x1 - hw, y: ly1, r: ribbonColor.r, g: ribbonColor.g, b: ribbonColor.b, a: ribbonColor.a)
            ribbonVerts.append(v0); ribbonVerts.append(v1); ribbonVerts.append(v2)
            ribbonVerts.append(v0); ribbonVerts.append(v2); ribbonVerts.append(v3)
            emitted += 1
        }

        // 未保持の頭 (!cut) は倍精度で滑らかに移動させ、保持中のキャップ (cut) は Float32 累積長に沿って震わせる
        let yH = cut ? (Double(cutLen32) - nowLen64) * speedFactor : (note.pStart - pNow) * scale
        if !note.completed && gotHead && yH >= -80 && yH <= 1080 + 80 {
            Self.append3SliceNote(
                &headVerts,
                cx: Float(clampGuardX(headX)),
                cy: Float(1080.0 - yH),
                width: Float(bandW),
                height: 24.0,
                uL: Float(89.0 / 205.0),
                uR: Float(128.0 / 205.0),
                capL: Float(89.0 * 24.0 / 56.0),
                capR: Float(77.0 * 24.0 / 56.0)
            )
        }
    }

    // MARK: ヒット光管理

    private func makeFX() -> HitFX {
        fxFree.popLast() ?? HitFX()
    }

    private func spawnHit(x: Int, loop: Bool, note: SlideNote?, wall: Double) {
        if !loop {
            for existing in fxLive {
                if Self.shouldCoalesceHitFX(existingX: existing.x, existingBorn: existing.born, newX: x, newWall: wall) {
                    existing.x = x
                    existing.born = wall
                    return
                }
            }
            if fxLive.count >= Self.maxLiveHitFX {
                var oldestIdx = 0
                var oldestBorn = fxLive[0].born
                for i in 1..<fxLive.count where fxLive[i].born < oldestBorn {
                    oldestBorn = fxLive[i].born
                    oldestIdx = i
                }
                let reused = fxLive[oldestIdx]
                reused.x = x
                reused.born = wall
                reused.loop = false
                reused.note = nil
                return
            }
        }
        let fx = makeFX()
        fx.born = wall
        fx.x = x
        fx.loop = loop
        fx.note = note
        if loop, let n = note {
            holdFX[ObjectIdentifier(n)] = fx
        } else {
            fxLive.append(fx)
        }
    }

    private func updateHold(holding: Set<ObjectIdentifier>, nowMs: Double, wall: Double) {
        for (id, fx) in holdFX where !holding.contains(id) {
            fxFree.append(fx)
            holdFX[id] = nil
        }
        for note in slide.notes[drawHead...] {
            if Double(note.startMs) > nowMs + 200 { break }
            let id = ObjectIdentifier(note)
            guard note.isSlide, holding.contains(id) else { continue }
            let x = engine.displayX(note.trajectoryX(slideTrunc(curTViewMs)))
            if let fx = holdFX[id] {
                fx.x = x
            } else {
                spawnHit(x: x, loop: true, note: note, wall: wall)
            }
        }
    }

    private func pruneEffects(wall: Double) {
        if fxLive.isEmpty { return }
        let maxAge2 = SlideHitLight.frameMs2 * Double(SlideHitLight.count2)
        let maxAge1 = SlideHitLight.frameMs * Double(SlideHitLight.count - 1)
        let maxAge = max(maxAge2, maxAge1)
        var writeIdx = 0
        for readIdx in 0..<fxLive.count {
            let fx = fxLive[readIdx]
            if (wall - fx.born) * 1000 >= maxAge {
                fxFree.append(fx)
            } else {
                fxLive[writeIdx] = fx
                writeIdx += 1
            }
        }
        if writeIdx < fxLive.count {
            fxLive.removeSubrange(writeIdx..<fxLive.count)
        }
    }

    // MARK: HUD キャッシュ更新

    private func refreshHUDCaches(wall: Double, force: Bool) {
        let s = engine.score
        if Double(s.total) != scoreTo {
            scoreFrom = currentScore(wall)
            scoreTo = Double(s.total)
            scoreBorn = wall
        }
        let acc = Double(s.accPercent)
        if acc != accTo {
            accFrom = currentAcc(wall)
            accTo = acc
            accBorn = wall
        }
        scoreGlyphs.updateInt(Int(currentScore(wall).rounded()), force: force)
        accGlyphs.updatePercentCenti(Int((currentAcc(wall) * 100.0).rounded()), force: force)
        comboGlyphs.updateInt(s.combo, force: force)
    }

    private func currentScore(_ wall: Double) -> Double {
        let t = min(1, max(0, (wall - scoreBorn) / 0.3))
        return scoreFrom + (scoreTo - scoreFrom) * t
    }

    private func currentAcc(_ wall: Double) -> Double {
        let t = min(1, max(0, (wall - accBorn) / 0.3))
        return accFrom + (accTo - accFrom) * t
    }

    // MARK: - MTKViewDelegate (Metal 単一パス 3D + 2D 描画)

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard MetalContext.isForegroundDrawable(for: view) else {
            pendingRedrawOnForeground = true
            return
        }
        guard let ctx = MetalContext.shared,
              let arena = frameArena,
              view.bounds.width > 1, view.bounds.height > 1 else { return }

        guard inflightSem.wait(timeout: .now() + 0.05) == .success else { return }
        var committed = false
        defer { if !committed { inflightSem.signal() } }

        guard let passDesc = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cmdBuf = ctx.commandQueue.makeCommandBuffer(),
              let enc = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) else { return }

        let slot = frameSlot
        frameSlot = (frameSlot + 1) % 3
        arena.beginFrame(slot: slot)

        let w = Float(view.bounds.width)
        let h = Float(view.bounds.height)
        let fw = Float(plane.fieldWidth)
        let u = Float(plane.unit)
        let skin = SlideSkinMetal.shared
        let snap = skin.snapshot()

        var ortho = MatrixUniform(matrix: MetalContext.orthoMatrix(width: w, height: h))
        var proj3D = MatrixUniform(matrix: plane.metalProjectionMatrix)

        // 1) 背景画像 (aspect-fill) + 暗幕 (flat)
        if let bgTex = bgTexture {
            let imgAspect = Float(bgTex.width) / max(Float(bgTex.height), 1)
            let viewAspect = w / max(h, 1)
            var u0: Float = 0, u1: Float = 1, v0: Float = 0, v1: Float = 1
            if imgAspect > viewAspect {
                let frac = viewAspect / imgAspect
                u0 = (1 - frac) * 0.5
                u1 = 1 - u0
            } else {
                let frac = imgAspect / viewAspect
                v0 = (1 - frac) * 0.5
                v1 = 1 - v0
            }
            scratchTexVerts.removeAll(keepingCapacity: true)
            Self.appendTexturedQuad(&scratchTexVerts, x0: 0, y0: 0, x1: w, y1: h, u0: u0, v0: v0, u1: u1, v1: v1, tint: .white)
            enc.setRenderPipelineState(ctx.texturedPremulPipeline)
            enc.setVertexBytes(scratchTexVerts, length: scratchTexVerts.count * MemoryLayout<TexturedVertex>.stride, index: 0)
            enc.setVertexBytes(&ortho, length: MemoryLayout<MatrixUniform>.stride, index: 1)
            enc.setFragmentTexture(bgTex, index: 0)
            enc.setFragmentSamplerState(ctx.linearSampler, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)

            if bgDim > 0.001 {
                flatSolidVerts.removeAll(keepingCapacity: true)
                Self.appendSolidRect(&flatSolidVerts, x: 0, y: 0, w: w, h: h, color: RGBA8.float(0, 0, 0, Float(bgDim)))
                enc.setRenderPipelineState(ctx.solidPipeline)
                enc.setVertexBytes(flatSolidVerts, length: flatSolidVerts.count * MemoryLayout<SolidVertex>.stride, index: 0)
                enc.setVertexBytes(&ortho, length: MemoryLayout<MatrixUniform>.stride, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }
        }

        // 2-a) 3D フィールド暗幕 (fieldBG + underBG: #09090C 85%)
        planeSolidVerts.removeAll(keepingCapacity: true)
        let fieldDark = RGBA8(r: 0x09, g: 0x09, b: 0x0C, a: 217)
        Self.appendSolidRect(&planeSolidVerts, x: 0, y: 0, w: fw, h: 1200, color: fieldDark)
        enc.setRenderPipelineState(ctx.solidPipeline)
        enc.setVertexBytes(planeSolidVerts, length: planeSolidVerts.count * MemoryLayout<SolidVertex>.stride, index: 0)
        enc.setVertexBytes(&proj3D, length: MemoryLayout<MatrixUniform>.stride, index: 1)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)

        // 2-b) 左右の枠 (bar0)
        if let barTex = snap.bar0 ?? skin.texture("bar0") {
            let barW = Float(SlideFrame.barWidth)
            let inset = Float(SlideFrame.barInset)
            scratchTexVerts.removeAll(keepingCapacity: true)
            // 左枠: 右端が x = inset
            Self.appendTexturedQuad(&scratchTexVerts, x0: inset - barW, y0: 0, x1: inset, y1: 1080, u0: 0, v0: 0, u1: 1, v1: 1, tint: .white)
            // 右枠: 左端が x = fw - inset、左右反転 (u0 = 1, u1 = 0)
            Self.appendTexturedQuad(&scratchTexVerts, x0: fw - inset, y0: 0, x1: fw - inset + barW, y1: 1080, u0: 1, v0: 0, u1: 0, v1: 1, tint: .white)
            enc.setRenderPipelineState(ctx.texturedPremulPipeline)
            enc.setVertexBytes(scratchTexVerts, length: scratchTexVerts.count * MemoryLayout<TexturedVertex>.stride, index: 0)
            enc.setVertexBytes(&proj3D, length: MemoryLayout<MatrixUniform>.stride, index: 1)
            enc.setFragmentTexture(barTex, index: 0)
            enc.setFragmentSamplerState(ctx.linearSampler, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 12)
        }

        // 2-c) スライド帯 (1 ドローコール・GPU ハードウェア α 合成)
        if !ribbonVerts.isEmpty, let slice = arena.write(ribbonVerts, slot: slot) {
            enc.setRenderPipelineState(ctx.solidPipeline)
            enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
            enc.setVertexBytes(&proj3D, length: MemoryLayout<MatrixUniform>.stride, index: 1)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: ribbonVerts.count)
        }

        // 2-d) 判定線 (judge: 帯の上・ノーツの下)
        enc.setRenderPipelineState(ctx.texturedPremulPipeline)
        enc.setVertexBytes(&proj3D, length: MemoryLayout<MatrixUniform>.stride, index: 1)
        enc.setFragmentSamplerState(ctx.linearSampler, index: 0)
        if let judgeTex = snap.judgeLine ?? skin.texture("judge") {
            scratchTexVerts.removeAll(keepingCapacity: true)
            Self.appendTexturedQuad(&scratchTexVerts, x0: 0, y0: 1080 - 14, x1: fw, y1: 1080 + 14, u0: 0, v0: 0, u1: 1, v1: 1, tint: .white)
            enc.setVertexBytes(scratchTexVerts, length: scratchTexVerts.count * MemoryLayout<TexturedVertex>.stride, index: 0)
            enc.setFragmentTexture(judgeTex, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }

        // 2-e) ノーツ (タップ / ウィップ / スライド頭: 種類ごとに 1 ドローコール)
        if !tapVerts.isEmpty, let tex = snap.note0 ?? skin.texture("note0"), let slice = arena.write(tapVerts, slot: slot) {
            enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
            enc.setFragmentTexture(tex, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: tapVerts.count)
        }
        if !wipeVerts.isEmpty, let tex = snap.note1 ?? skin.texture("note1"), let slice = arena.write(wipeVerts, slot: slot) {
            enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
            enc.setFragmentTexture(tex, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: wipeVerts.count)
        }
        if !headVerts.isEmpty, let tex = snap.note3 ?? skin.texture("note3"), let slice = arena.write(headVerts, slot: slot) {
            enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
            enc.setFragmentTexture(tex, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: headVerts.count)
        }

        // 2-f) 判定文字 (score0...3: 3D 平面上の (fw/2, 1080 - 100))
        if judgeGrade >= 0, let jtTex = (judgeGrade < snap.judges.count ? snap.judges[judgeGrade] : nil) ?? skin.judge(judgeGrade) {
            let age = max(0.0, curWall - judgeBorn)
            let hold = 0.165, fade = 0.165
            let alpha = age < hold ? 1.0 : max(0.0, 1.0 - (age - hold) / fade)
            if alpha > 0.001 {
                let pop = age < hold ? 1.0 + 0.15 * (1.0 - age / hold) : 1.0
                let jw = Float(SlideJudgeText.size.w * pop)
                let jh = Float(SlideJudgeText.size.h * pop)
                let jx = fw * 0.5
                let jy = Float(1080.0 - SlideJudgeText.centerY)
                let tint = RGBA8.float(1, 1, 1, Float(alpha))
                scratchTexVerts.removeAll(keepingCapacity: true)
                Self.appendTexturedQuad(&scratchTexVerts, x0: jx - jw * 0.5, y0: jy - jh * 0.5, x1: jx + jw * 0.5, y1: jy + jh * 0.5, u0: 0, v0: 0, u1: 1, v1: 1, tint: tint)
                enc.setVertexBytes(scratchTexVerts, length: scratchTexVerts.count * MemoryLayout<TexturedVertex>.stride, index: 0)
                enc.setFragmentTexture(jtTex, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }
        }

        // 3) ヒット光 light2 (横に流れる光: 3D 平面上・HUD の奥・GPU ネイティブ Screen Blend)
        drawHitLights(enc: enc, ctx: ctx, skin: skin, snap: snap, arena: arena, slot: slot, matrix: &proj3D, isHex: false, u: u)

        // 4) HUD (flat: HP バー + Score 青 / Combo 白 / Acc 赤)
        enc.setRenderPipelineState(ctx.texturedPremulPipeline)
        enc.setVertexBytes(&ortho, length: MemoryLayout<MatrixUniform>.stride, index: 1)
        enc.setFragmentSamplerState(ctx.linearSampler, index: 0)

        if let hp0 = snap.hp0 ?? skin.texture("hp0") {
            let fwHP = 538 * u
            let fhHP = 54 * u
            let cx = w - fwHP * 0.5
            let cy = 37 * u
            scratchTexVerts.removeAll(keepingCapacity: true)
            Self.appendTexturedQuad(&scratchTexVerts, x0: cx - fwHP * 0.5, y0: cy - fhHP * 0.5, x1: cx + fwHP * 0.5, y1: cy + fhHP * 0.5, u0: 0, v0: 0, u1: 1, v1: 1, tint: .white)
            enc.setVertexBytes(scratchTexVerts, length: scratchTexVerts.count * MemoryLayout<TexturedVertex>.stride, index: 0)
            enc.setFragmentTexture(hp0, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }
        let hpRatio = Float(min(max(engine.score.gaugeB, 0), 1))
        if hpRatio > 0.001, let hp1 = snap.hp1 ?? skin.texture("hp1") {
            let full = 469 * u
            let barW = full * hpRatio
            let barH = 28 * u
            let right = w - 18 * u
            let cy = 37 * u
            scratchTexVerts.removeAll(keepingCapacity: true)
            Self.appendTexturedQuad(
                &scratchTexVerts,
                x0: right - barW, y0: cy - barH * 0.5,
                x1: right, y1: cy + barH * 0.5,
                u0: 1.0 - hpRatio, v0: 0, u1: 1.0, v1: 1,
                tint: .white
            )
            enc.setVertexBytes(scratchTexVerts, length: scratchTexVerts.count * MemoryLayout<TexturedVertex>.stride, index: 0)
            enc.setFragmentTexture(hp1, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }

        // Score (青 #6ECAEE) + Acc (赤 #C24954): 同一数字テクスチャごとにバッチ描画
        for b in numBuckets.indices { numBuckets[b].removeAll(keepingCapacity: true) }
        appendGlyphRow(
            to: &numBuckets, indices: scoreGlyphs.indices,
            centerX: w * 0.5, centerY: Float(SlideHUD.scoreY) * u,
            unit: u, isCombo: false,
            tint: RGBA8(r: 0x6E, g: 0xCA, b: 0xEE, a: 255)
        )
        appendGlyphRow(
            to: &numBuckets, indices: accGlyphs.indices,
            centerX: w * 0.5, centerY: Float(SlideHUD.accY) * u,
            unit: u, isCombo: false,
            tint: RGBA8(r: 0xC2, g: 0x49, b: 0x54, a: 255)
        )
        for gIdx in numBuckets.indices where !numBuckets[gIdx].isEmpty {
            guard let tex = snap.numbers[gIdx] ?? skin.number(gIdx),
                  let slice = arena.write(numBuckets[gIdx], slot: slot) else { continue }
            enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
            enc.setFragmentTexture(tex, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: numBuckets[gIdx].count)
        }

        // Combo (白): 同一数字テクスチャごとにバッチ描画
        if !comboGlyphs.indices.isEmpty {
            for b in comboBuckets.indices { comboBuckets[b].removeAll(keepingCapacity: true) }
            appendGlyphRow(
                to: &comboBuckets, indices: comboGlyphs.indices,
                centerX: w * 0.5, centerY: Float(SlideHUD.comboY) * u,
                unit: u, isCombo: true,
                tint: .white
            )
            for gIdx in comboBuckets.indices where !comboBuckets[gIdx].isEmpty {
                guard let tex = snap.combos[gIdx] ?? skin.combo(gIdx),
                      let slice = arena.write(comboBuckets[gIdx], slot: slot) else { continue }
                enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
                enc.setFragmentTexture(tex, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: comboBuckets[gIdx].count)
            }
        }

        // 5) ヒット光 light (六角形: 2D 最前面・GPU ネイティブ Screen Blend)
        drawHitLights(enc: enc, ctx: ctx, skin: skin, snap: snap, arena: arena, slot: slot, matrix: &ortho, isHex: true, u: u)

        enc.endEncoding()
        cmdBuf.present(drawable)
        let sem = inflightSem
        cmdBuf.addCompletedHandler { _ in
            sem.signal()
        }
        cmdBuf.commit()
        committed = true
    }

    private func appendGlyphRow(
        to buckets: inout [[TexturedVertex]],
        indices: [Int],
        centerX: Float,
        centerY: Float,
        unit u: Float,
        isCombo: Bool,
        tint: RGBA8
    ) {
        guard !indices.isEmpty else { return }
        let font = isCombo ? SlideHUD.combo : SlideHUD.number
        let cellW: Double = isCombo ? 136 : 70
        let cellH: Double = isCombo ? 159 : 79
        let gw = Float(cellW * font.glyphScale) * u
        let gh = Float(cellH * font.glyphScale) * u
        let count = indices.count

        for (i, gIdx) in indices.enumerated() {
            guard gIdx >= 0, gIdx < buckets.count else { continue }
            let gx = centerX + Float(SlideHUD.glyphCenterX(index: i, count: count, font: font)) * u
            Self.appendTexturedQuad(
                &buckets[gIdx],
                x0: gx - gw * 0.5, y0: centerY - gh * 0.5,
                x1: gx + gw * 0.5, y1: centerY + gh * 0.5,
                u0: 0, v0: 0, u1: 1, v1: 1,
                tint: tint
            )
        }
    }

    private func drawHitLights(
        enc: MTLRenderCommandEncoder,
        ctx: MetalContext,
        skin: SlideSkinMetal,
        snap: SlideSkinMetal.Snapshot,
        arena: MetalFrameArena,
        slot: Int,
        matrix: inout MatrixUniform,
        isHex: Bool,
        u: Float
    ) {
        if fxLive.isEmpty && holdFX.isEmpty { return }
        let bucketCount = isHex ? SlideHitLight.count : SlideHitLight.count2
        for b in 0..<bucketCount { fxBuckets[b].removeAll(keepingCapacity: true) }

        let fw = plane.fieldWidth
        let wall = curWall
        let k = Float(SlideHitLight.visualScale)
        let wHex = Float(SlideHitLight.size.w) * k * u
        let hHex = Float(SlideHitLight.size.h) * k * u
        let yOffHex = Float(SlideHitLight.offsetY2D) * u
        let wLight2 = Float(SlideHitLight.size2.w)
        let hLight2 = Float(SlideHitLight.size2.h)
        let lyJudge = Float(SlidePlane.planeHeight) // 3D 平面上の Y = 0 (判定線)

        func collect(_ fx: HitFX) {
            let age = max(0, (wall - fx.born) * 1000)
            let frameIdx: Int
            if isHex {
                if fx.loop {
                    let span = SlideHitLight.count - SlideHitLight.holdLoopFrom
                    frameIdx = SlideHitLight.holdLoopFrom + Int(age / SlideHitLight.frameMs) % span
                } else {
                    // light0 は微細ドットのみで六角形がないため、単発ヒットは light1 から即座に開始する
                    frameIdx = 1 + Int(age / SlideHitLight.frameMs)
                }
                guard frameIdx < SlideHitLight.count else { return }
            } else {
                var f2 = Int(age / SlideHitLight.frameMs2)
                if fx.loop { f2 %= SlideHitLight.count2 }
                guard f2 < SlideHitLight.count2 else { return }
                frameIdx = f2
            }

            if isHex {
                let p = plane.screen(Double(fx.x) * fw / 255.0, 0)
                let px = Float(p.x)
                let py = Float(p.y) + yOffHex
                Self.appendTexturedQuad(
                    &fxBuckets[frameIdx],
                    x0: px - wHex * 0.5, y0: py - hHex * 0.5,
                    x1: px + wHex * 0.5, y1: py + hHex * 0.5,
                    u0: 0, v0: 0, u1: 1, v1: 1,
                    tint: .white
                )
            } else {
                // 3D 平面上の (X, Y = 0) に配置することで、輝線の下方オフセットと消失点への傾斜が本家と一致する
                let lx = Float(Double(fx.x) * fw / 255.0)
                Self.appendTexturedQuad(
                    &fxBuckets[frameIdx],
                    x0: lx - wLight2 * 0.5, y0: lyJudge - hLight2 * 0.5,
                    x1: lx + wLight2 * 0.5, y1: lyJudge + hLight2 * 0.5,
                    u0: 0, v0: 0, u1: 1, v1: 1,
                    tint: .white
                )
            }
        }

        for fx in fxLive { collect(fx) }
        for fx in holdFX.values { collect(fx) }

        var boundPipeline = false
        for frameIdx in 0..<bucketCount where !fxBuckets[frameIdx].isEmpty {
            let tex: MTLTexture? = isHex
                ? (snap.lights[frameIdx] ?? skin.light(frameIdx))
                : (snap.light2s[frameIdx] ?? skin.light2(frameIdx))
            guard let t = tex, let slice = arena.write(fxBuckets[frameIdx], slot: slot) else { continue }
            if !boundPipeline {
                enc.setRenderPipelineState(ctx.texturedScreenPipeline)
                enc.setVertexBytes(&matrix, length: MemoryLayout<MatrixUniform>.stride, index: 1)
                enc.setFragmentSamplerState(ctx.linearSampler, index: 0)
                boundPipeline = true
            }
            enc.setVertexBuffer(slice.buffer, offset: slice.offset, index: 0)
            enc.setFragmentTexture(t, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: fxBuckets[frameIdx].count)
        }
    }

    // MARK: - 頂点構築ヘルパ

    @inline(__always)
    private static func appendSolidRect(_ out: inout [SolidVertex], x: Float, y: Float, w: Float, h: Float, color c: RGBA8) {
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

    /// 3 スライス (本家 Malody FUN_003b49bc 準拠: 左右キャップ固定幅＋中央パーツ描画、w = 0 も描画)
    static func append3SliceNote(
        _ out: inout [TexturedVertex],
        cx: Float, cy: Float,
        width w: Float, height h: Float,
        uL: Float, uR: Float,
        capL: Float, capR: Float
    ) {
        let x0 = cx - w * 0.5
        let x3 = cx + w * 0.5
        let y0 = cy - h * 0.5
        let y1 = cy + h * 0.5
        let x1 = x0 + capL
        let x2 = x3 - capR
        appendTexturedQuad(&out, x0: x0, y0: y0, x1: x1, y1: y1, u0: 0, v0: 0, u1: uL, v1: 1, tint: .white)
        if x1 <= x2 {
            appendTexturedQuad(&out, x0: x1, y0: y0, x1: x2, y1: y1, u0: uL, v0: 0, u1: uR, v1: 1, tint: .white)
        } else {
            appendTexturedQuad(&out, x0: x2, y0: y0, x1: x1, y1: y1, u0: uR, v0: 0, u1: uL, v1: 1, tint: .white)
        }
        appendTexturedQuad(&out, x0: x2, y0: y0, x1: x3, y1: y1, u0: uR, v0: 0, u1: 1, v1: 1, tint: .white)
    }
}
