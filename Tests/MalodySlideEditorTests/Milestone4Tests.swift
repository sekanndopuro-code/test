import XCTest
import UIKit
import AVFoundation
import Metal
import MetalKit
import simd
@testable import MalodySlideEditor

final class Milestone4Tests: XCTestCase {

    // MARK: - Helpers

    private func makeTempMCURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("msd-m4-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("test.mc")
        try? Data("{}".utf8).write(to: url)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return url
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "msd.m4.test.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        addTeardownBlock {
            ud.removePersistentDomain(forName: suite)
        }
        return ud
    }

    private func makeEditorState(notes: [Note]) -> EditorState {
        let chart = ChartData(
            root: [:],
            times: [TimePoint(beat: Beat(0, 0, 1), bpm: 120)],
            notes: notes,
            soundEntries: []
        )
        return EditorState(
            chart: chart,
            mcURL: makeTempMCURL(),
            mcName: "test.mc",
            song: nil,
            oggURL: nil,
            oggFileName: "",
            bgURL: nil,
            bgFileName: "",
            defaults: makeIsolatedDefaults()
        )
    }

    /// 従来の線形探索によるリファレンス `trajectoryX` 実装 (厳密一致検証用)
    private func linearTrajectoryX(note: SlideNote, tAbs: Int) -> Int {
        if tAbs < note.startMs { return note.x }
        if tAbs > note.endMs {
            guard let last = note.segX.last else { return note.x }
            return (note.x + (last & 0xFF)) & 0xFF
        }
        let rel = tAbs - note.startMs
        var i = 0
        while i < note.segRel.count {
            if rel <= note.segRel[i] { break }
            i += 1
        }
        if i >= note.segRel.count { return note.x }
        let rel0 = i == 0 ? 0 : note.segRel[i - 1]
        let x0 = i == 0 ? note.x : note.x + note.segX[i - 1]
        let rel1 = note.segRel[i]
        let x1 = note.x + note.segX[i]
        let r = Float(rel - rel0) / Float(rel1 - rel0)
        let v = Double(x0).addingProduct(Double(x1 - x0), Double(r))
        if v.isNaN || v <= 0 { return 0 }
        if v >= 4294967295 { return 0xFF }
        return Int(v.rounded(.toNearestOrAwayFromZero)) & 0xFF
    }

    // MARK: - 1. SlideNote.trajectoryX O(log N) 等価性テスト (単調 & 逆行カオス)

    func testTrajectoryXBinarySearchMatchesLinearOnMonotoneAndChaoticSlides() {
        // 1) 単調 10,000 seg スライド
        let count = 10_000
        var monoRel = [Int]()
        var monoX = [Int]()
        monoRel.reserveCapacity(count)
        monoX.reserveCapacity(count)
        for k in 1...count {
            monoRel.append(k * 10)
            monoX.append(((k * 17) % 180) - 90)
        }
        let monoNote = SlideNote(
            flags: SlideNote.flagSlide,
            x: 120,
            w: 40,
            startMs: 1000,
            endMs: 1000 + count * 10,
            segRel: monoRel,
            segX: monoX
        )
        let monoSamples = [950, 1000, 1005, 1010, 50_005, 50_010, 99_999, 101_000, 101_050]
        for t in monoSamples {
            XCTAssertEqual(
                monoNote.trajectoryX(t),
                linearTrajectoryX(note: monoNote, tAbs: t),
                "単調スライド t=\(t) で二分探索結果が線形探索と完全一致すること"
            )
        }

        // 2) 逆行・重複・負の相対時刻を含むカオススライド
        let chaoticRel = [100, 50, 200, 200, 120, -30, 400, 350, 600, 100, 900]
        let chaoticX   = [ 30, -20, 60, -40, 10,  50, -70,  25, 80,  -15,  45]
        let chaoticNote = SlideNote(
            flags: SlideNote.flagSlide,
            x: 100,
            w: 36,
            startMs: 500,
            endMs: 1400,
            segRel: chaoticRel,
            segX: chaoticX
        )
        for t in stride(from: 450, through: 1450, by: 7) {
            XCTAssertEqual(
                chaoticNote.trajectoryX(t),
                linearTrajectoryX(note: chaoticNote, tAbs: t),
                "カオススライド t=\(t) で prefixMaxSegRel 二分探索が線形探索と完全一致すること"
            )
        }
        // 境界値も全点検証
        for rel in chaoticRel {
            for delta in [-1, 0, 1] {
                let t = 500 + rel + delta
                XCTAssertEqual(
                    chaoticNote.trajectoryX(t),
                    linearTrajectoryX(note: chaoticNote, tAbs: t),
                    "境界 t=\(t) で一致すること"
                )
            }
        }
    }

    // MARK: - 2. SlidePlane.metalProjectionMatrix 射影一致テスト

    func testSlidePlaneMetalProjectionMatrixMatchesScreen() {
        let screens: [(Double, Double)] = [
            (1180, 820),  // iPad Air 4 横画面
            (874, 402)    // iPhone 16 Pro 横画面
        ]
        for (w, h) in screens {
            let plane = SlidePlane(width: w, height: h)
            let proj = plane.metalProjectionMatrix
            let fw = plane.fieldWidth
            let xs = [0.0, fw * 0.15, fw * 0.5, fw * 0.85, fw]
            let ys = [-80.0, 0.0, 100.0, 540.0, 1080.0]

            for X in xs {
                for Y in ys {
                    let expected = plane.screen(X, Y)
                    let lx = Float(X)
                    let ly = Float(SlidePlane.planeHeight - Y)
                    let clip = proj * SIMD4<Float>(lx, ly, 0, 1)
                    XCTAssertGreaterThan(clip.w, 0, "可視領域では clip.w > 0 であること")
                    let ndcX = Double(clip.x / clip.w)
                    let ndcY = Double(clip.y / clip.w)
                    let gotX = (ndcX + 1.0) * 0.5 * w
                    let gotY = (1.0 - ndcY) * 0.5 * h
                    XCTAssertEqual(gotX, expected.x, accuracy: 1e-3, "screenX mismatch at (\(X),\(Y)) on \(w)x\(h)")
                    XCTAssertEqual(gotY, expected.y, accuracy: 1e-3, "screenY mismatch at (\(X),\(Y)) on \(w)x\(h)")
                }
            }
        }
    }

    // MARK: - 3. 倍精度分割 Beat 座標 (SplitBeat) 精度テスト

    func testSplitBeatPrecisionAtHighBeatAndMaxZoom() {
        let ppb = 26_240.0 // 1/32 拍ズーム (820pt / (1/32) = 26240 pt/beat)
        let viewBeat = 100_000.123456
        let viewSplit = SplitBeat.split(viewBeat)

        let offsets: [Double] = [-0.02, -0.005, 0.0, 0.000123, 0.015625, 0.03125]
        for off in offsets {
            let b = viewBeat + off
            let bSplit = SplitBeat.split(b)
            let gpuDelta = Double(SplitBeat.delta(beat: bSplit, view: viewSplit))
            let gpuYDelta = gpuDelta * ppb
            let exactYDelta = (b - viewBeat) * ppb
            XCTAssertEqual(
                gpuYDelta, exactYDelta, accuracy: 0.01,
                "100,000 拍・1/32 ズームでも倍精度分割 Beat 座標の画面誤差は 0.01pt 未満であること"
            )
        }

        // 参考: 素の Float32 差分は 100,000 拍付近で数 pt 以上のジッタが出ることを確認
        let naiveB = Float(viewBeat + 0.000123)
        let naiveV = Float(viewBeat)
        let naiveErr = abs(Double(naiveB - naiveV) * ppb - 0.000123 * ppb)
        XCTAssertGreaterThan(naiveErr, 1.0, "素の Float32 は 100,000 拍・高ズームで大きく桁落ちするはず")
    }

    // MARK: - 4. ChartGeometryCache ビルド・カリング・リビジョンキャッシュテスト

    func testChartGeometryCacheBuildCullingAndRevisionCaching() {
        var segs: [Seg] = []
        segs.reserveCapacity(5000)
        for k in 1...5000 {
            segs.append(Seg(beat: Beat(k, 0, 4), x: (k % 2 == 0) ? 20 : -20))
        }
        let slide = Note(beat: Beat(0, 0, 4), x: 128, w: 40, segs: segs)
        let tap = Note(beat: Beat(10, 0, 4), x: 64, w: 32, type: nil, segs: [])
        let wipe = Note(beat: Beat(20, 0, 4), x: 192, w: 48, type: 4, segs: [])
        var notes = [slide, tap, wipe]

        let cache = ChartGeometryCache()
        let rebuilt1 = cache.sync(notes: notes, notesRevision: 1, selectedIDs: [])
        XCTAssertTrue(rebuilt1)
        XCTAssertEqual(cache.buildCount, 1)
        XCTAssertEqual(cache.ribbonVertexCount, 5000 * 6)
        XCTAssertEqual(cache.tapCount, 1)
        XCTAssertEqual(cache.wipeCount, 1)
        XCTAssertEqual(cache.normalDots.count, 5001) // 始点 + 5000 seg
        XCTAssertEqual(cache.selectedDots.count, 0)
        XCTAssertGreaterThan(cache.ribbonChunks.count, 10, "5000 seg はチャンク分割されてカリング可能であること")

        // 可視窓 [100, 104] に掛かるチャンクが全体のごく一部だけであること
        let visibleChunks = cache.ribbonChunks.filter { $0.maxBeat >= 100 && $0.minBeat <= 104 }
        XCTAssertFalse(visibleChunks.isEmpty)
        XCTAssertLessThan(visibleChunks.count, 4)

        // 同一 revision + 同一選択では再構築 0 回
        let rebuiltSame = cache.sync(notes: notes, notesRevision: 1, selectedIDs: [])
        XCTAssertFalse(rebuiltSame)
        XCTAssertEqual(cache.buildCount, 1)

        // 選択変更時のみ再構築
        let rebuiltSel = cache.sync(notes: notes, notesRevision: 1, selectedIDs: [slide.id])
        XCTAssertTrue(rebuiltSel)
        XCTAssertEqual(cache.buildCount, 2)
        XCTAssertEqual(cache.selectedDots.count, 1) // 選択スライドの始点のみ赤
        XCTAssertEqual(cache.normalDots.count, 5000)

        // 編集 (notesRevision 変更) 時のみ再構築
        notes.append(Note(beat: Beat(30, 0, 4), x: 100, w: 30, segs: []))
        let rebuiltEdit = cache.sync(notes: notes, notesRevision: 2, selectedIDs: [slide.id])
        XCTAssertTrue(rebuiltEdit)
        XCTAssertEqual(cache.buildCount, 3)
        XCTAssertEqual(cache.tapCount, 2)
    }

    // MARK: - 5. ゼロアロケーション当たり判定 (台形・noteScale・単調二分探索・Lasso)

    func testZeroAllocHitTestTrapezoidNoteScaleAndLasso() {
        // 1) pointInHorizontalTrapezoid が pointInPolygon と斜め台形の内側・外側で一致
        let ax: CGFloat = 100, ay: CGFloat = 500
        let bx: CGFloat = 220, by: CGFloat = 300
        let hw: CGFloat = 30
        let poly = [
            CGPoint(x: ax - hw, y: ay), CGPoint(x: ax + hw, y: ay),
            CGPoint(x: bx + hw, y: by), CGPoint(x: bx - hw, y: by)
        ]
        for y in stride(from: CGFloat(280), through: CGFloat(520), by: 15) {
            for x in stride(from: CGFloat(50), through: CGFloat(270), by: 15) {
                let p = CGPoint(x: x, y: y)
                // 厳密な辺上を避け、内外で比較
                let expected = EditorState.pointInPolygon(p, poly)
                let got = EditorState.pointInHorizontalTrapezoid(p: p, ax: ax, ay: ay, bx: bx, by: by, hw: hw)
                if y != ay && y != by {
                    XCTAssertEqual(got, expected, "台形判定 mismatch at \(p)")
                }
            }
        }
        // 水平ゼロ高さ区間は false
        XCTAssertFalse(EditorState.pointInHorizontalTrapezoid(p: CGPoint(x: 100, y: 300), ax: 90, ay: 300, bx: 150, by: 300, hw: 20))

        // 2) 単調 200 seg スライド + 細いタップ + noteScale=2.4 ウィップ
        var segs: [Seg] = []
        for k in 1...200 {
            segs.append(Seg(beat: Beat(k, 0, 4), x: (k % 2 == 0) ? 40 : -40))
        }
        let longSlide = Note(beat: Beat(0, 0, 4), x: 128, w: 32, segs: segs)
        let thinTap = Note(beat: Beat(10, 0, 4), x: 40, w: 2, type: nil, segs: [])
        let tallWipe = Note(beat: Beat(12, 0, 4), x: 200, w: 40, type: 4, segs: [])
        let state = makeEditorState(notes: [longSlide, thinTap, tallWipe])
        var g = LaneGeo(W: 800, H: 800, viewBeat: 10, ppb: 100)
        g.noteScale = 2.4

        // 長大単調スライドの中間点 (beat 10.5 = 42番目の seg 付近)
        let midBeat = 10.5
        let hitPt = CGPoint(x: g.px(128), y: g.py(midBeat))
        XCTAssertTrue(state.noteHit(longSlide, at: hitPt, g: g, monotone: true))
        XCTAssertTrue(state.noteHit(longSlide, at: hitPt, g: g, monotone: false))
        XCTAssertEqual(state.hitNote(at: hitPt, g: g), 0)

        // 遠く離れた x では当たらない
        let missPt = CGPoint(x: g.px(10), y: g.py(midBeat))
        XCTAssertFalse(state.noteHit(longSlide, at: missPt, g: g, monotone: true))

        // 極細タップ (w=2 -> 最低幅 8 扱いでヒット)
        let tapY = LaneRenderer.barCenterY(lineY: g.py(10.0), isWipe: false, scale: g.noteScale)
        XCTAssertTrue(state.noteHit(thinTap, at: CGPoint(x: g.px(40), y: tapY), g: g))

        // noteScale=2.4 のウィップ上端寄り (barCenterY より 25pt 上 = halfY 33.6pt 以内)
        let wipeY = LaneRenderer.barCenterY(lineY: g.py(12.0), isWipe: true, scale: g.noteScale)
        XCTAssertTrue(state.noteHit(tallWipe, at: CGPoint(x: g.px(200), y: wipeY - 25), g: g))
        XCTAssertFalse(state.noteHit(tallWipe, at: CGPoint(x: g.px(200), y: wipeY - 45), g: g))

        // 3) NoteIndex を使った selectInLasso が極細タップのみ正しく囲む
        let tx = g.px(40)
        let lasso = [
            CGPoint(x: tx - 30, y: tapY - 30),
            CGPoint(x: tx + 30, y: tapY - 30),
            CGPoint(x: tx + 30, y: tapY + 30),
            CGPoint(x: tx - 30, y: tapY + 30)
        ]
        state.selectInLasso(lasso, g: g)
        XCTAssertEqual(state.selectedIDs, [thinTap.id])
    }

    // MARK: - 6. Metal シェーダライブラリ・7 パイプライン・構造体ストライド検証

    func testMetalContextAndPipelinesInitialize() throws {
        // Swift / Metal 共有構造体のバイトストライド一致を厳密チェック
        XCTAssertEqual(MemoryLayout<SolidVertex>.stride, 12)
        XCTAssertEqual(MemoryLayout<TexturedVertex>.stride, 20)
        XCTAssertEqual(MemoryLayout<BeatRibbonVertex>.stride, 20)
        XCTAssertEqual(MemoryLayout<NoteInstance>.stride, 20)
        XCTAssertEqual(MemoryLayout<EditorUniforms>.stride, 48)

        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal デバイスが利用できない環境のためスキップ")
        }
        let ctx = try XCTUnwrap(MetalContext.shared, "MetalContext.shared (全 7 パイプライン) がエラーなく初期化できること")
        XCTAssertNotNil(ctx.solidPipeline)
        XCTAssertNotNil(ctx.beatRibbonPipeline)
        XCTAssertNotNil(ctx.tapInstancePipeline)
        XCTAssertNotNil(ctx.wipeInstancePipeline)
        XCTAssertNotNil(ctx.texturedAlphaPipeline)
        XCTAssertNotNil(ctx.texturedPremulPipeline)
        XCTAssertNotNil(ctx.texturedScreenPipeline)
        XCTAssertNotNil(ctx.digitAtlas, "DigitAtlas (@3x 拍番号アトラス) が生成できること")
        XCTAssertNotNil(ctx.dotTextures, "SlideDotTextures (通常/選択点テクスチャ) が生成できること")
    }

    // MARK: - 7. 音声経路変更フィルタ & GameAudio clockCommitted / dealloc 安全停止回帰テスト

    func testAudioRouteChangeFilterIgnoresSelfNotificationsAndDetectsHeadphones() {
        // 自分の AudioSessionSetup.activate() で発火する同一ポート通知は無視すること (再生停止・無音ループ防止)
        XCTAssertFalse(AudioEngineHost.shouldRebuildForRouteChange(reasonRaw: AVAudioSession.RouteChangeReason.categoryChange.rawValue))
        XCTAssertFalse(AudioEngineHost.shouldRebuildForRouteChange(reasonRaw: AVAudioSession.RouteChangeReason.routeConfigurationChange.rawValue))
        XCTAssertFalse(AudioEngineHost.shouldRebuildForRouteChange(reasonRaw: AVAudioSession.RouteChangeReason.override.rawValue))

        // コントロールセンター切替等で実際にポート構成が変わった場合は .override / .routeConfigurationChange でも再同期対象であること
        XCTAssertTrue(AudioEngineHost.shouldRebuildForRouteChange(reasonRaw: AVAudioSession.RouteChangeReason.override.rawValue, routeChanged: true))
        XCTAssertTrue(AudioEngineHost.shouldRebuildForRouteChange(reasonRaw: AVAudioSession.RouteChangeReason.routeConfigurationChange.rawValue, routeChanged: true))

        // イヤホン抜き差し等の実ハードウェア変更は必ず再構築・再同期対象であること
        XCTAssertTrue(AudioEngineHost.shouldRebuildForRouteChange(reasonRaw: AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue))
        XCTAssertTrue(AudioEngineHost.shouldRebuildForRouteChange(reasonRaw: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue))
        XCTAssertTrue(AudioEngineHost.shouldRebuildForRouteChange(reasonRaw: nil))
    }

    @MainActor
    func testGameAudioClockStartupShiftRebasingAndMTKViewBoundsGating() {
        // 1) Bluetooth / イヤホン抜き差し直後に musicPlayerNode が予定より 150ms 遅れて開始した場合:
        //    単発の applyAnchor は 50ms ガードで棄却しつつ、measuredStartShift -> rebaseAndApplyAnchor で
        //    実開始時刻へ再基準化し、キー音予約時刻 renderHost が実再生位置と完全に一致すること
        var clock = GameAudioClock(
            sampleRate: 48_000,
            baseFrame: 48_000,      // 1.000s
            audioStartHost: 100.0,  // 予定開始時刻
            rawOffset: 0.050,
            outputLatency: 0.200,
            rate: 1.0
        )
        // 実際には 100.150s から鳴り始め、100.250s 時点で 0.100s (4800 samples) 再生済み
        let hostLR = 100.250
        let sampleTime: Int64 = 4_800
        XCTAssertFalse(clock.applyAnchor(hostLR: hostLR, sampleTime: sampleTime, nodeSampleRate: 48_000))
        let shift = clock.measuredStartShift(hostLR: hostLR, sampleTime: sampleTime, nodeSampleRate: 48_000)
        XCTAssertEqual(shift ?? 0, 0.150, accuracy: 1e-9)
        XCTAssertTrue(clock.rebaseAndApplyAnchor(shiftSec: shift!, hostLR: hostLR, sampleTime: sampleTime, nodeSampleRate: 48_000))
        XCTAssertTrue(clock.hasAnchor)
        // 曲内 1.100s (= 譜面時刻 1.150s) のキー音予約時刻は実レンダリング時刻 100.250s と完全一致すること
        XCTAssertEqual(clock.renderHost(atChartTime: 1.150), 100.250, accuracy: 1e-9)

        // 2) EditorLaneMTKView.layoutSubviews() が同一サイズで何度呼ばれても再描画ストームを起こさないこと
        let mtk = EditorLaneMTKView(frame: .zero, device: MetalContext.shared?.device)
        var boundsChangeCount = 0
        mtk.onBoundsChanged = { boundsChangeCount += 1 }
        mtk.layoutSubviews() // サイズ 0 は無視
        XCTAssertEqual(boundsChangeCount, 0)

        mtk.frame = CGRect(x: 0, y: 0, width: 320, height: 640)
        mtk.layoutSubviews() // 初回確定で 1 回発火
        XCTAssertEqual(boundsChangeCount, 1)

        // 同一サイズのまま layoutSubviews が連続で呼ばれても再発火しないこと (ガクつき防止)
        for _ in 0..<20 {
            mtk.layoutSubviews()
        }
        XCTAssertEqual(boundsChangeCount, 1)

        // 実際にサイズが変わったときだけ再発火すること
        mtk.frame = CGRect(x: 0, y: 0, width: 400, height: 640)
        mtk.layoutSubviews()
        XCTAssertEqual(boundsChangeCount, 2)
    }

    func testGameAudioClockCommittedEpochAndDeallocSafeShutdown() throws {
        let url = try XCTUnwrap(KeySound.resourceURL(for: .hit))
        let song = try SongPCM.decode(url: url)
        let host = AudioEngineHost.shared

        // 1) GameAudio が音楽スロットを取得済みの状態で shutdown() 直後に解放されても (EditorState.deinit / Quit)、
        //    audioQueue 上で必ず所有権解放と musicEpoch 加算が行われること
        var epochAfterClaim = 0
        var epochAfterShutdown = 0
        var engineStarted = false
        do {
            let g1 = try GameAudio(song: song, host: host)
            g1.warm(chartTime: 0, offsetTotal: 0)
            let expWarm = expectation(description: "warm claimed music slot")
            host.audioQueue.async {
                epochAfterClaim = host.musicEpoch
                engineStarted = host.isEngineRunningOnQueue()
                expWarm.fulfill()
            }
            wait(for: [expWarm], timeout: 3.0)
            g1.shutdown()
        } // g1 はここで即座に解放される
        let expShutdown = expectation(description: "dealloc-safe shutdown")
        host.audioQueue.async {
            epochAfterShutdown = host.musicEpoch
            expShutdown.fulfill()
        }
        wait(for: [expShutdown], timeout: 3.0)
        if engineStarted {
            XCTAssertGreaterThan(epochAfterShutdown, epochAfterClaim, "GameAudio 即解放後も releaseMusicOnQueue で musicEpoch が進むこと")
        }

        // 2) begin() 直後は isClockCommitted == false、audioQueue 完了後に true、halt() で false に戻ること
        let g2 = try GameAudio(song: song, host: host)
        g2.setRate(0.5)
        let expCommit = expectation(description: "begin metrics callback")
        var beginMs: Double = -1
        g2.onBeginMetrics = { ms, _, _ in
            beginMs = ms
            expCommit.fulfill()
        }
        g2.begin(chartTime: 0, offsetTotal: 0)
        wait(for: [expCommit], timeout: 5.0)
        if beginMs >= 0 {
            XCTAssertTrue(g2.isClockCommitted, "begin 完了後に clockCommitted == true になること")
        }

        g2.halt()
        XCTAssertFalse(g2.isClockCommitted, "halt 直後に clockCommitted == false に戻ること")
        g2.shutdown()
        let expDone = expectation(description: "g2 shutdown")
        host.audioQueue.async { expDone.fulfill() }
        wait(for: [expDone], timeout: 3.0)
    }

    /// テストプレイ無音バグの回帰テスト:
    /// エディタ側セッションが先読み (warm) 済みのまま、テストプレイ側セッションが共有 musicPlayer を奪っても、
    /// 旧セッションの完了コールバック内 refill が無限ループせず audioQueue が応答し続けること。
    func testMusicOwnershipHandoffDoesNotFreezeAudioQueue() throws {
        let host = AudioEngineHost.shared
        let frames = 44_100 * 10       // 10 秒の無音 (warm で EOF に達しない長さ)
        let l = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        l.initialize(repeating: 0, count: frames)
        let song = SongPCM(left: l, right: nil, frames: frames, sampleRate: 44_100, info: "test")

        let editor = try GameAudio(song: song, host: host)
        let play = try GameAudio(song: song, host: host)
        editor.warm(chartTime: 1.0, offsetTotal: 0)
        let expWarm = expectation(description: "editor warmed")
        host.audioQueue.async { expWarm.fulfill() }
        wait(for: [expWarm], timeout: 3.0)

        // エディタ側を halt せずにテストプレイが所有権を奪う (修正前はここで audioQueue が永久に塞がった)
        play.begin(chartTime: 0, offsetTotal: 0)
        Thread.sleep(forTimeInterval: 0.3)     // player.stop() の完了コールバックが audioQueue に届くのを待つ
        let expAlive = expectation(description: "audioQueue still responsive")
        host.audioQueue.async { expAlive.fulfill() }
        wait(for: [expAlive], timeout: 3.0)

        play.shutdown()
        editor.shutdown()
        let expDone = expectation(description: "shutdown")
        host.audioQueue.async { expDone.fulfill() }
        wait(for: [expDone], timeout: 3.0)
    }
}
