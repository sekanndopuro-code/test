import XCTest
import UIKit
import AVFoundation
import QuartzCore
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
            return min(max(note.x + last, 0), 255)
        }
        let rel = tAbs - note.startMs
        var i = 0
        while i < note.segRel.count {
            if rel <= note.segRel[i] { break }
            i += 1
        }
        if i >= note.segRel.count { return note.x }
        let rel0 = i == 0 ? 0 : note.segRel[i - 1]
        let x0 = i == 0 ? note.x : min(max(note.x + note.segX[i - 1], 0), 255)
        let rel1 = note.segRel[i]
        let x1 = min(max(note.x + note.segX[i], 0), 255)
        let r = Float(rel - rel0) / Float(rel1 - rel0)
        let v = Double(x0).addingProduct(Double(x1 - x0), Double(r))
        if v.isNaN || v <= 0 { return 0 }
        if v >= 255 { return 255 }
        return Int(v.rounded(.toNearestOrAwayFromZero))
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

        // 選択変更時は静的層を再構築せず (buildCount == 1 のまま)、オーバーレイ層のみ差分更新
        let rebuiltSel = cache.sync(notes: notes, notesRevision: 1, selectedIDs: [slide.id])
        XCTAssertTrue(rebuiltSel)
        XCTAssertEqual(cache.buildCount, 1)
        XCTAssertEqual(cache.overlayBuildCount, 1)
        XCTAssertEqual(cache.selectedDots.count, 1) // 選択スライドの始点のみ赤
        XCTAssertEqual(cache.overlayNormalDots.count, 5000)
        XCTAssertEqual(cache.dotHidden.filter { $0 }.count, 5001)

        // ドラッグ中 (isDragging == true で notesRevision 変化) も静的層を再構築せずオーバーレイのみ更新
        notes[0].x = 140
        let rebuiltDrag = cache.sync(notes: notes, notesRevision: 2, selectedIDs: [slide.id], isDragging: true)
        XCTAssertTrue(rebuiltDrag)
        XCTAssertEqual(cache.buildCount, 1)
        XCTAssertEqual(cache.overlayBuildCount, 2)

        // ドラッグ終了 (isDragging == false・同一 notesRevision) で静的層が必ず新座標へ再構築されること
        let rebuiltAfterDrag = cache.sync(notes: notes, notesRevision: 2, selectedIDs: [slide.id], isDragging: false)
        XCTAssertTrue(rebuiltAfterDrag)
        XCTAssertEqual(cache.buildCount, 2, "ドラッグ終了後に静的層が再構築され、選択解除で旧位置へ戻らないこと")

        // 選択解除時は静的層を再構築せず高速マスク解除のみで新座標を表示
        let rebuiltDesel = cache.sync(notes: notes, notesRevision: 2, selectedIDs: [], isDragging: false)
        XCTAssertTrue(rebuiltDesel)
        XCTAssertEqual(cache.buildCount, 2)

        // 未選択状態から即ドラッグ開始 (selectedIDs != maskedIDs かつ isDragging == true) でも高速パスに乗ること
        notes[1].beat = Beat(14, 0, 4)
        notes[1].x = 180
        let rebuiltQuickDrag = cache.sync(notes: notes, notesRevision: 3, selectedIDs: [tap.id], isDragging: true)
        XCTAssertTrue(rebuiltQuickDrag)
        XCTAssertEqual(cache.buildCount, 2, "即ドラッグ開始でも静的層フル再構築を走らせないこと")

        // ドラッグ確定で静的層を再構築し、タップの拍範囲カリングが新しい拍 (14) に追従していること
        let rebuiltQuickEnd = cache.sync(notes: notes, notesRevision: 3, selectedIDs: [tap.id], isDragging: false)
        XCTAssertTrue(rebuiltQuickEnd)
        XCTAssertEqual(cache.buildCount, 3)
        XCTAssertEqual(cache.visibleTapRange(loBeat: 8, hiBeat: 12).count, 0, "移動前の拍 10 に残っていないこと")
        XCTAssertEqual(cache.visibleTapRange(loBeat: 13, hiBeat: 15).count, 1, "移動後の拍 14 に反映されていること")

        // 編集 (ノーツ追加) で静的層を再構築 + タップ/ウィップ拍範囲カリング確認
        notes.append(Note(beat: Beat(30, 0, 4), x: 100, w: 30, segs: []))
        let rebuiltEdit = cache.sync(notes: notes, notesRevision: 4, selectedIDs: [slide.id])
        XCTAssertTrue(rebuiltEdit)
        XCTAssertEqual(cache.buildCount, 4)
        XCTAssertEqual(cache.tapCount, 2)
        XCTAssertEqual(cache.visibleTapRange(loBeat: 13, hiBeat: 15).count, 1)
        XCTAssertEqual(cache.visibleTapRange(loBeat: 25, hiBeat: 35).count, 1)
        XCTAssertEqual(cache.visibleWipeRange(loBeat: 18, hiBeat: 22).count, 1)
        XCTAssertEqual(cache.visibleWipeRange(loBeat: 0, hiBeat: 5).count, 0)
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
            let expClaim = expectation(description: "begin claimed music slot")
            g1.onBeginMetrics = { _, _, _ in
                expClaim.fulfill()
            }
            g1.begin(chartTime: 0, offsetTotal: 0)
            wait(for: [expClaim], timeout: 5.0)
            let expState = expectation(description: "read epoch after claim")
            host.audioQueue.async {
                epochAfterClaim = host.musicEpoch
                engineStarted = host.isEngineRunningOnQueue()
                expState.fulfill()
            }
            wait(for: [expState], timeout: 3.0)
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

    private func makeSilentSong(seconds: Int, sampleRate: Double = 44_100) throws -> SongPCM {
        let frames = Int(sampleRate) * seconds
        let raw = try XCTUnwrap(calloc(frames, MemoryLayout<Float>.size))
        let ptr = raw.assumingMemoryBound(to: Float.self)
        return SongPCM(left: ptr, right: nil, frames: frames, sampleRate: sampleRate, info: "test")
    }

    /// テストプレイ無音バグの回帰テスト:
    /// エディタ側セッションが再生中・先読み済みのまま、テストプレイ側セッションが共有 musicPlayer を奪っても、
    /// 旧セッションの完了コールバック内 refill が無限ループせず audioQueue が応答し続けること。
    func testMusicOwnershipHandoffDoesNotFreezeAudioQueue() throws {
        let host = AudioEngineHost.shared
        let song = try makeSilentSong(seconds: 10)

        let editor = try GameAudio(song: song, host: host)
        let play = try GameAudio(song: song, host: host)
        let expEditor = expectation(description: "editor began")
        editor.onBeginMetrics = { _, _, _ in expEditor.fulfill() }
        editor.begin(chartTime: 1.0, offsetTotal: 0)
        wait(for: [expEditor], timeout: 5.0)

        // エディタ側を halt せずにテストプレイが所有権を奪う (修正前はここで audioQueue が永久に塞がった)
        let expPlay = expectation(description: "play began")
        play.onBeginMetrics = { _, _, _ in expPlay.fulfill() }
        play.begin(chartTime: 0, offsetTotal: 0)
        wait(for: [expPlay], timeout: 5.0)
        Thread.sleep(forTimeInterval: 0.2)
        let expAlive = expectation(description: "audioQueue still responsive")
        host.audioQueue.async { expAlive.fulfill() }
        wait(for: [expAlive], timeout: 3.0)

        play.shutdown()
        editor.shutdown()
        let expDone = expectation(description: "shutdown")
        host.audioQueue.async { expDone.fulfill() }
        wait(for: [expDone], timeout: 3.0)
    }

    /// スロー再生 → テストプレイ → エディタ復帰時の同期回帰テスト:
    /// 1) warm() が共有 musicPlayer の所有権や musicEpoch を汚さず decodeQueue 上で完結すること
    /// 2) 復帰後のスロー再生開始直後に 24 チャンク先読みが走っても、共有 audioQueue (キー音予約側) が
    ///    Rubber Band に塞がれず即座に応答すること
    /// 3) スロー再生用の時計 (0.5x / 0.25x) のアンカー・再基準化が正確に一致すること
    func testSlowPlaybackTestPlayReturnSyncAndAudioQueueResponsiveness() throws {
        let host = AudioEngineHost.shared
        let song = try makeSilentSong(seconds: 15)

        let editor = try GameAudio(song: song, host: host)
        editor.setRate(0.5)

        // 1) エディタでスロー再生開始
        let expSlow1 = expectation(description: "initial slow begin")
        editor.onBeginMetrics = { _, _, _ in expSlow1.fulfill() }
        editor.begin(chartTime: 2.0, offsetTotal: 0.05)
        wait(for: [expSlow1], timeout: 5.0)

        // 2) スロー再生中のまま停止 → テストプレイ (1.0x) を実行して終了
        editor.halt()
        let testPlay = try GameAudio(song: song, host: host)
        let expTP = expectation(description: "testplay begin")
        testPlay.onBeginMetrics = { _, _, _ in expTP.fulfill() }
        testPlay.begin(chartTime: 0.0, offsetTotal: 0.05)
        wait(for: [expTP], timeout: 5.0)
        testPlay.shutdown()

        // 3) テストプレイ終了後の epoch を記録し、editor.warm() が共有 musicPlayer を触らないことを確認
        var epochBeforeWarm = 0
        let expE1 = expectation(description: "epoch before warm")
        host.audioQueue.async {
            epochBeforeWarm = host.musicEpoch
            expE1.fulfill()
        }
        wait(for: [expE1], timeout: 3.0)

        editor.warm(chartTime: 2.0, offsetTotal: 0.05)
        Thread.sleep(forTimeInterval: 0.35) // decodeQueue 上の warm 完了を待つ

        var epochAfterWarm = 0
        let expE2 = expectation(description: "epoch after warm")
        host.audioQueue.async {
            epochAfterWarm = host.musicEpoch
            expE2.fulfill()
        }
        wait(for: [expE2], timeout: 3.0)
        XCTAssertEqual(epochAfterWarm, epochBeforeWarm, "warm() は共有 musicPlayer を触らず musicEpoch を進めないこと")

        // 4) エディタ復帰後にスロー再生を再開: 24 チャンク先読み中でも audioQueue が詰まらないこと
        let expSlow2 = expectation(description: "return slow begin")
        var returnedMs: Double = -1
        var returnedWarm = false
        editor.onBeginMetrics = { ms, warmed, _ in
            returnedMs = ms
            returnedWarm = warmed
            expSlow2.fulfill()
        }
        editor.begin(chartTime: 2.0, offsetTotal: 0.05)
        wait(for: [expSlow2], timeout: 5.0)

        let probeStart = CACurrentMediaTime()
        let expQueueFast = expectation(description: "audioQueue stays unblocked during slow refill")
        host.audioQueue.async { expQueueFast.fulfill() }
        wait(for: [expQueueFast], timeout: 2.0)
        let probeElapsed = CACurrentMediaTime() - probeStart
        XCTAssertLessThan(probeElapsed, 0.15, "スロー再生の残余先読み中でも audioQueue (キー音予約側) が塞がれないこと")
        if returnedMs >= 0 {
            XCTAssertTrue(editor.isClockCommitted)
            XCTAssertTrue(returnedWarm, "decodeQueue 上のメモリ先読みがテストプレイ復帰後も再利用されること")
        }

        // 5) コールド 0.25x でも audioQueue を塞がず clockCommitted になること
        editor.halt()
        editor.setRate(0.25)
        let expQuarter = expectation(description: "cold 0.25x begin")
        editor.onBeginMetrics = { _, _, _ in expQuarter.fulfill() }
        editor.begin(chartTime: 3.0, offsetTotal: 0.05)
        wait(for: [expQuarter], timeout: 5.0)
        let expQueueFast2 = expectation(description: "audioQueue fast on 0.25x")
        host.audioQueue.async { expQueueFast2.fulfill() }
        wait(for: [expQueueFast2], timeout: 2.0)

        editor.shutdown()
        let expDone = expectation(description: "final shutdown")
        host.audioQueue.async { expDone.fulfill() }
        wait(for: [expDone], timeout: 3.0)
    }

    /// RubberBandPCMSource のシーク後インパルス位置検証 (0.5x / 0.25x, R3 / R2):
    /// 複数回 seek を繰り返した後も出力サンプル位置が `(impulse - seek) / rate` に一致すること。
    func testRubberBandImpulseTimingAfterRepeatedSeeks() throws {
        let sr = 44_100.0
        let totalFrames = Int(sr) * 4
        let raw = try XCTUnwrap(calloc(totalFrames, MemoryLayout<Float>.size))
        let ptr = raw.assumingMemoryBound(to: Float.self)
        let impulseFrame = Int(sr) * 2 // 2.000s に短いインパルス (4 サンプル) を配置
        for i in 0..<4 {
            ptr[impulseFrame + i] = 1.0
        }
        let song = SongPCM(left: ptr, right: nil, frames: totalFrames, sampleRate: sr, info: "impulse")

        for (rate, sharp) in [(0.5, false), (0.5, true), (0.25, false)] {
            let src = SongPCMSource(song)
            let rb = try XCTUnwrap(RubberBandPCMSource(base: src, rate: rate, sharp: sharp))

            // 1 回目のシーク (スロー再生中を模擬) → 途中まで読む → 2 回目のシーク (テストプレイ復帰後を模擬)
            rb.seek(to: Int64(sr * 0.5))
            var tmpL = [Float](repeating: 0, count: 8192)
            var tmpR = [Float](repeating: 0, count: 8192)
            _ = rb.read(into: &tmpL, &tmpR, frames: 8192)

            let seekFrame = Int(sr * 1.5) // 1.500s から再開 → 0.500s 先にインパルス
            rb.seek(to: Int64(seekFrame))

            let expectedOutFrame = Double(impulseFrame - seekFrame) / rate
            let readTotal = Int(expectedOutFrame) + Int(sr * 0.4)
            var outL = [Float](repeating: 0, count: readTotal)
            var outR = [Float](repeating: 0, count: readTotal)
            var got = 0
            while got < readTotal {
                let n = outL.withUnsafeMutableBufferPointer { lp in
                    outR.withUnsafeMutableBufferPointer { rp in
                        rb.read(into: lp.baseAddress! + got, rp.baseAddress! + got, frames: min(4096, readTotal - got))
                    }
                }
                if n <= 0 { break }
                got += n
            }

            var peakIdx = 0
            var peakVal: Float = 0
            for i in 0..<got {
                let v = abs(outL[i])
                if v > peakVal {
                    peakVal = v
                    peakIdx = i
                }
            }
            XCTAssertGreaterThan(peakVal, 0.05, "rate=\(rate) sharp=\(sharp) でインパルスが検出できること")
            let errSec = abs(Double(peakIdx) - expectedOutFrame) / sr
            XCTAssertLessThan(errSec, 0.030, "rate=\(rate) sharp=\(sharp) の再シーク後出力位置誤差が 30ms 未満であること (実測 \(errSec * 1000)ms)")
        }
    }

    // MARK: - Test Start Dialog & Launch Mode Branching (追加要件 F)

    func testOpenTestPlayDialogAndStartModeBranching() {
        let emptyState = makeEditorState(notes: [])
        emptyState.openTestPlayDialog()
        XCTAssertFalse(emptyState.showTestDialog, "ノーツが空のときはダイアログを開かないこと")

        let state = makeEditorState(notes: [
            Note(beat: Beat(2, 0, 1), x: 100, w: 48),
            Note(beat: Beat(6, 0, 1), x: 140, w: 48)
        ])
        state.openTestPlayDialog()
        XCTAssertTrue(state.showTestDialog, "テストボタン押下で選択ダイアログが開くこと")

        // 1) 曲の最初からテストする
        state.startTestPlay(fromBeginning: true)
        XCTAssertFalse(state.showTestDialog)
        XCTAssertNotNil(state.testLaunch)
        XCTAssertNil(state.testLaunch?.skipBeforeMs, "曲の最初からモードでは skipBeforeMs が nil であること")

        // 2) この位置からテストする (BPM 120 で viewBeat = 4.0 -> 2000ms)
        state.testLaunch = nil
        state.viewport.viewBeat = 4.0
        state.startTestPlay(fromBeginning: false)
        XCTAssertFalse(state.showTestDialog)
        XCTAssertEqual(state.testLaunch?.skipBeforeMs, 2000, "BPM 120 の 4.0 拍から開始したとき skipBeforeMs == 2000 であること")
    }

    // MARK: - Edit Undo / Redo 時の選択状態保持テスト

    func testUndoRedoPreservesSelectedNotesAndRestoresStashedSelection() {
        let n1 = Note(beat: Beat(1, 0, 1), x: 64, w: 48)
        let state = makeEditorState(notes: [n1])
        state.editing = true
        state.tool = .note

        // 別のノーツを追加してから、n1 を選択状態にする (選択は Undo 履歴に含まれない)
        let n2 = Note(beat: Beat(2, 0, 1), x: 180, w: 48)
        state.addNote(n2)
        state.selectedIDs = [n1.id, n2.id]

        // 1) Undo (n2 が盤面から消える) → n1 は選択されたまま、n2 は退避される
        state.undo()
        XCTAssertEqual(state.chart.notes.map(\.id), [n1.id])
        XCTAssertEqual(state.selectedIDs, [n1.id], "Undo 後も盤面に残る n1 の選択が解除されないこと")

        // 2) Redo (n2 が盤面に戻る) → n1 に加えて n2 の選択も復帰する
        state.redo()
        XCTAssertEqual(Set(state.chart.notes.map(\.id)), [n1.id, n2.id])
        XCTAssertEqual(state.selectedIDs, [n1.id, n2.id], "Redo で戻った n2 の選択も維持されること")
    }

    func testMultiFingerUndoRedoOnEmptySpaceOrSmallJitterPreservesSelection() {
        let n1 = Note(beat: Beat(1, 0, 1), x: 64, w: 48)
        let n2 = Note(beat: Beat(2, 0, 1), x: 180, w: 48)
        let state = makeEditorState(notes: [n1])
        state.editing = true
        state.tool = .note
        state.twoFingerUndoRedo = true

        state.addNote(n2)
        state.selectedIDs = [n1.id]

        let size = CGSize(width: 800, height: 800)
        let g = state.geo(size)
        let emptyPt = CGPoint(x: g.px(220), y: g.py(4.0))

        // 1) 空きスペースで 2 本指タップ Undo (1 本目の指が空きスペースに 14pt ずれて着地しても選択が消えない)
        state.multiFingerSequenceBegan()
        state.laneTouch(start: emptyPt, current: emptyPt, size: size, phase: .began)
        XCTAssertEqual(state.selectedIDs, [n1.id], "空きスペースに触れた瞬間に選択が即解除されないこと")
        state.laneTouch(start: emptyPt, current: CGPoint(x: emptyPt.x + 14, y: emptyPt.y), size: size, phase: .changed)
        state.multiFingerSecondFingerLanded()
        state.multiFingerTapped(fingers: 2)
        XCTAssertEqual(state.chart.notes.map(\.id), [n1.id], "2 本指タップで Undo が実行されること")
        XCTAssertEqual(state.selectedIDs, [n1.id], "10〜20pt 動いた 2 本指タップでも選択が維持されること")

        // 2) 3 本指タップ Redo の途中で既存ノーツに触れてしまった場合も元の選択が保たれること
        let n1Pt = CGPoint(x: g.px(Double(n1.x)), y: g.py(n1.beat.value))
        state.multiFingerSequenceBegan()
        state.laneTouch(start: n1Pt, current: n1Pt, size: size, phase: .began)
        state.multiFingerSecondFingerLanded()
        state.multiFingerTapped(fingers: 3)
        XCTAssertEqual(Set(state.chart.notes.map(\.id)), [n1.id, n2.id], "3 本指タップで Redo が実行されること")
        XCTAssertEqual(state.selectedIDs, [n1.id], "3 本指タップ Redo 後も n1 の選択状態が維持されること")

        // 3) 通常の単指空きスペースタップではこれまで通り選択解除されること
        state.multiFingerSequenceBegan()
        state.laneTouch(start: emptyPt, current: emptyPt, size: size, phase: .began)
        state.laneTouch(start: emptyPt, current: emptyPt, size: size, phase: .ended)
        XCTAssertTrue(state.selectedIDs.isEmpty, "単指の空きスペースタップでは選択解除されること")

        // 4) 選択後にレーン外 or 高速2本指タップ (dragMode == .idle) で Undo しても
        //    前回の selectionBeforeLaneTouch ([]) に巻き戻されて選択解除されないこと
        state.laneTouch(start: n1Pt, current: n1Pt, size: size, phase: .began)
        state.laneTouch(start: n1Pt, current: n1Pt, size: size, phase: .ended)
        XCTAssertEqual(state.selectedIDs, [n1.id], "単指タップで n1 を選択できること")
        state.multiFingerSequenceBegan()
        state.multiFingerSecondFingerLanded()
        state.multiFingerTapped(fingers: 2)
        XCTAssertEqual(state.selectedIDs, [n1.id], "dragMode == .idle の 2 本指 Undo で過去の selectionBeforeLaneTouch に上書きされないこと")
    }

    func testUndoRedoRestoresSelectionAfterDeleteAndConversions() {
        // 1) 選択削除 → Undo で削除前の選択ノーツが復帰すること
        let a = Note(beat: Beat(1, 0, 1), x: 64, w: 48)
        let b = Note(beat: Beat(2, 0, 1), x: 160, w: 48)
        let state = makeEditorState(notes: [a, b])
        state.editing = true
        state.tool = .note
        state.selectedIDs = [a.id, b.id]

        XCTAssertTrue(state.removeSelected())
        XCTAssertTrue(state.chart.notes.isEmpty)
        XCTAssertTrue(state.selectedIDs.isEmpty)

        state.undo()
        XCTAssertEqual(Set(state.chart.notes.map(\.id)), [a.id, b.id])
        XCTAssertEqual(state.selectedIDs, [a.id, b.id], "選択削除の Undo で元の選択が復帰すること")

        state.redo()
        XCTAssertTrue(state.chart.notes.isEmpty)
        XCTAssertTrue(state.selectedIDs.isEmpty)

        state.undo()
        XCTAssertEqual(state.selectedIDs, [a.id, b.id], "Redo 後の再 Undo でも選択が復帰すること")

        // 2) Slide → Wipe 変換の Undo / Redo で選択が維持されること
        let slide = Note(beat: Beat(3, 0, 1), x: 80, w: 48, segs: [Seg(beat: Beat(1, 0, 1), x: 40)])
        let convState = makeEditorState(notes: [slide])
        convState.editing = true
        convState.tool = .note
        convState.selectedIDs = [slide.id]

        convState.slideToWipe()
        let wipeIDs = Set(convState.chart.notes.map(\.id))
        XCTAssertEqual(wipeIDs.count, 2)
        XCTAssertEqual(convState.selectedIDs, wipeIDs)

        convState.undo()
        XCTAssertEqual(convState.chart.notes.map(\.id), [slide.id])
        XCTAssertEqual(convState.selectedIDs, [slide.id], "Slide→Wipe の Undo で元のスライド選択が復帰すること")

        convState.redo()
        XCTAssertEqual(Set(convState.chart.notes.map(\.id)), wipeIDs)
        XCTAssertEqual(convState.selectedIDs, wipeIDs, "Slide→Wipe の Redo で変換後 Wipe 選択が復帰すること")
    }

    func testUndoRedoRestoresPartialDeleteSelectionAndOrderIDs() {
        let s1 = Note(beat: Beat(1, 0, 1), x: 64, w: 48, segs: [Seg(beat: Beat(1, 0, 1), x: 20)])
        let s2 = Note(beat: Beat(2, 0, 1), x: 128, w: 48, segs: [Seg(beat: Beat(1, 0, 1), x: 20)])
        let s3 = Note(beat: Beat(3, 0, 1), x: 192, w: 48, segs: [Seg(beat: Beat(1, 0, 1), x: -20)])
        let state = makeEditorState(notes: [s1, s2, s3])
        state.editing = true
        state.tool = .note
        state.selectedIDs = [s1.id, s2.id, s3.id]
        state.orderIDs = [s2.id, s1.id, s3.id]

        // 結合系プラグインのように s1 だけ残して s2, s3 を削除する操作を模擬
        state.pushUndo()
        state.chart.notes = [s1]
        state.selectedIDs = [s1.id]
        state.chartChanged()
        XCTAssertEqual(state.selectedIDs, [s1.id])
        XCTAssertEqual(state.orderIDs, [s1.id])

        // Undo で s2, s3 が盤面へ戻ると、selectedIDs と orderIDs (元のタップ順) が両方復帰すること
        state.undo()
        XCTAssertEqual(state.selectedIDs, [s1.id, s2.id, s3.id], "部分削除の Undo で消えた側の選択も復帰すること")
        XCTAssertEqual(state.orderIDs, [s2.id, s1.id, s3.id], "部分削除の Undo で orderIDs が元の順で復帰すること")

        // Redo で再び s1 のみに絞られること
        state.redo()
        XCTAssertEqual(state.selectedIDs, [s1.id])
        XCTAssertEqual(state.orderIDs, [s1.id])

        // 再 Undo でも復帰すること
        state.undo()
        XCTAssertEqual(state.selectedIDs, [s1.id, s2.id, s3.id])
        XCTAssertEqual(state.orderIDs, [s2.id, s1.id, s3.id])

        // 一方、盤面に残っていたノーツを手動で選択解除した後に別操作を Undo しても、勝手に再選択されないこと
        state.selectedIDs = [s1.id]
        let extra = Note(beat: Beat(5, 0, 1), x: 100, w: 48)
        state.addNote(extra)
        state.selectedIDs = [s3.id]
        state.undo()
        XCTAssertEqual(state.selectedIDs, [s3.id], "手動で外した既存ノーツ s1 が別操作の Undo で再選択されないこと")
    }

    func testAddSegmentToolInsertionAndHeadPromotion() {
        let slide = Note(
            beat: Beat(1, 0, 1),
            x: 64,
            w: 48,
            segs: [Seg(beat: Beat(3, 0, 1), x: 128)] // 絶対拍 4, 絶対 x 192
        )
        let state = makeEditorState(notes: [slide])
        state.editing = true
        state.selectedIDs = [slide.id]
        state.tool = .addSegment
        XCTAssertEqual(state.modifySlideID, slide.id, "Add segment 突入で単一選択スライドが自動ターゲット化されること")

        // 1) 中間への時系列挿入 (beat 2, x 160)
        XCTAssertTrue(state.insertSegAt(note: 0, beat: Beat(2, 0, 1), x: 160))
        XCTAssertEqual(state.chart.notes[0].segs.count, 2)
        XCTAssertEqual(state.chart.notes[0].segs[0].beat, Beat(1, 0, 1))
        XCTAssertEqual(state.chart.notes[0].segs[0].x, 96)
        XCTAssertEqual(state.chart.notes[0].segs[1].beat, Beat(3, 0, 1))
        XCTAssertEqual(state.chart.notes[0].segs[1].x, 128)

        // 2) 同一拍・異なる X の挿入を許可 (beat 2, x 200 -> 既存 beat 2 の直後)
        XCTAssertTrue(state.insertSegAt(note: 0, beat: Beat(2, 0, 1), x: 200))
        XCTAssertEqual(state.chart.notes[0].segs.count, 3)
        XCTAssertEqual(state.chart.notes[0].segs[1].beat, Beat(1, 0, 1))
        XCTAssertEqual(state.chart.notes[0].segs[1].x, 136)

        // 3) 完全一致の重複位置は拒否 (Undo も積まれない)
        let undoBeforeDup = state.undoCount
        XCTAssertFalse(state.insertSegAt(note: 0, beat: Beat(2, 0, 1), x: 160))
        XCTAssertEqual(state.undoCount, undoBeforeDup)
        XCTAssertEqual(state.chart.notes[0].segs.count, 3)

        // 4) 終点より後ろへの延長は Add segment では拒否 (延長は Slide modify の役割)
        XCTAssertFalse(state.insertSegAt(note: 0, beat: Beat(5, 0, 1), x: 80))
        XCTAssertEqual(state.chart.notes[0].segs.count, 3)

        // 5) 始点より前: 初期設定 (addSegPromoteHead=false) では拒否
        XCTAssertFalse(state.addSegPromoteHead)
        XCTAssertFalse(state.insertSegAt(note: 0, beat: Beat(0, 2, 4), x: 32))
        XCTAssertEqual(state.chart.notes[0].segs.count, 3)

        // 6) 始点より前: addSegPromoteHead=true なら新始点へ繰り上げ、既存点の絶対座標を保存
        state.addSegPromoteHead = true
        let origAbsPoints: [(Beat, Int)] = [(state.chart.notes[0].beat, state.chart.notes[0].x)]
            + state.chart.notes[0].segs.map { (state.chart.notes[0].beat + $0.beat, state.chart.notes[0].x + $0.x) }
        XCTAssertTrue(state.insertSegAt(note: 0, beat: Beat(0, 2, 4), x: 32))
        let promoted = state.chart.notes[0]
        XCTAssertEqual(promoted.beat, Beat(0, 2, 4))
        XCTAssertEqual(promoted.x, 32)
        XCTAssertEqual(promoted.segs.count, 4)
        let shiftedAbsPoints = promoted.segs.map { (promoted.beat + $0.beat, promoted.x + $0.x) }
        for (expected, actual) in zip(origAbsPoints, shiftedAbsPoints) {
            XCTAssertEqual(actual.0, expected.0, "始点繰り上げ後も絶対拍が一致すること")
            XCTAssertEqual(actual.1, expected.1, "始点繰り上げ後も絶対 X が一致すること")
        }
        state.undo()
        XCTAssertEqual(state.chart.notes[0].beat, Beat(1, 0, 1))
        XCTAssertEqual(state.chart.notes[0].x, 64)
        XCTAssertEqual(state.chart.notes[0].segs.count, 3)

        // 7) Add segment 中の Remove ボタンはスライドを削除せず Remove ツールへ切り替えるだけ
        state.removeButtonTapped()
        XCTAssertEqual(state.tool, .remove)
        XCTAssertEqual(state.chart.notes.count, 1)
    }

    func testAddSegmentDragAndSelectionSwitchAfterTail() {
        let slide1 = Note(
            beat: Beat(1, 0, 1),
            x: 80,
            w: 40,
            segs: [Seg(beat: Beat(2, 0, 1), x: 40)] // 絶対拍 3, 絶対 x 120
        )
        let slide2 = Note(
            beat: Beat(4, 0, 1),
            x: 160,
            w: 40,
            segs: [Seg(beat: Beat(2, 0, 1), x: -20)] // 絶対拍 6, 絶対 x 140
        )
        let state = makeEditorState(notes: [slide1, slide2])
        state.editing = true
        state.gridAlign = false
        state.snapDen = 4
        state.selectedIDs = [slide1.id]
        state.tool = .addSegment
        XCTAssertEqual(state.modifySlideID, slide1.id)

        let size = CGSize(width: 400, height: 800)
        let g = state.geo(size)

        // 1) 始点〜終点の間をタップして中継点追加 (beat 2, x 100)
        let tapPt = CGPoint(x: g.px(100), y: g.py(2))
        state.laneTouch(start: tapPt, current: tapPt, size: size, phase: .began)
        state.laneTouch(start: tapPt, current: tapPt, size: size, phase: .ended)
        XCTAssertEqual(state.chart.notes[0].segs.count, 2)
        XCTAssertEqual(state.chart.notes[0].segs[0].beat, Beat(1, 0, 1))
        XCTAssertEqual(state.chart.notes[0].segs[0].x, 20)

        // 2) 追加した中継点を Slide modify と同様にドラッグ移動 (x: 100 -> 150)
        let dragStart = CGPoint(x: g.px(100), y: g.py(2))
        let dragEnd = CGPoint(x: g.px(150), y: g.py(2))
        state.laneTouch(start: dragStart, current: dragStart, size: size, phase: .began)
        XCTAssertEqual(state.modifyPoint, .seg(0))
        state.laneTouch(start: dragStart, current: dragEnd, size: size, phase: .changed)
        state.laneTouch(start: dragStart, current: dragEnd, size: size, phase: .ended)
        XCTAssertNil(state.modifyPoint)
        XCTAssertEqual(state.chart.notes[0].segs[0].x, 70)

        // 3) Undo で移動→追加の順に戻る
        state.undo()
        XCTAssertEqual(state.chart.notes[0].segs[0].x, 20)
        state.undo()
        XCTAssertEqual(state.chart.notes[0].segs.count, 1)

        // 4) 終点より後ろにある別スライド (slide2) をタップ → 延長せず選択移動
        let otherHead = CGPoint(x: g.px(160), y: g.py(4))
        state.laneTouch(start: otherHead, current: otherHead, size: size, phase: .began)
        state.laneTouch(start: otherHead, current: otherHead, size: size, phase: .ended)
        XCTAssertEqual(state.modifySlideID, slide2.id)
        XCTAssertEqual(state.chart.notes[0].segs.count, 1)

        // 5) 終点より後ろの空きスペースをタップ → 延長せず選択解除
        let emptyAfterTail = CGPoint(x: g.px(100), y: g.py(7))
        state.laneTouch(start: emptyAfterTail, current: emptyAfterTail, size: size, phase: .began)
        state.laneTouch(start: emptyAfterTail, current: emptyAfterTail, size: size, phase: .ended)
        XCTAssertNil(state.modifySlideID)
        XCTAssertEqual(state.chart.notes[1].segs.count, 1)

        // 6) 始点より前の空きスペースタップ: promote=false なら選択解除、true なら始点繰り上げ
        state.selectModifySlide(slide1.id)
        let emptyBeforeHead = CGPoint(x: g.px(60), y: g.py(0.5))
        state.laneTouch(start: emptyBeforeHead, current: emptyBeforeHead, size: size, phase: .began)
        state.laneTouch(start: emptyBeforeHead, current: emptyBeforeHead, size: size, phase: .ended)
        XCTAssertNil(state.modifySlideID)
        XCTAssertEqual(state.chart.notes[0].beat, Beat(1, 0, 1))

        state.selectModifySlide(slide1.id)
        state.addSegPromoteHead = true
        state.laneTouch(start: emptyBeforeHead, current: emptyBeforeHead, size: size, phase: .began)
        state.laneTouch(start: emptyBeforeHead, current: emptyBeforeHead, size: size, phase: .ended)
        XCTAssertEqual(state.chart.notes[0].beat, Beat(0, 2, 4))
        XCTAssertEqual(state.chart.notes[0].segs.count, 2)
    }
}


// MARK: - Negative Beat Editing & FX Range Tests

final class NegativeBeatEditingTests: XCTestCase {

    private func makeTempMCURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("msd-negbeat-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("test.mc")
        try? Data("{}".utf8).write(to: url)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return url
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "msd.negbeat.test.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        addTeardownBlock {
            ud.removePersistentDomain(forName: suite)
        }
        return ud
    }

    private func makeEditorState(notes: [Note] = [], effects: [EffectPoint] = [], bpm: Double = 120) -> EditorState {
        let chart = ChartData(
            root: [:],
            times: [TimePoint(beat: Beat(0, 0, 1), bpm: bpm)],
            notes: notes,
            soundEntries: [],
            effects: effects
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

    func testClampOnBlocksNegativeBeatPlacementAndSnap() {
        let state = makeEditorState()
        state.clampToSongLength = true
        state.snapDen = 4

        XCTAssertEqual(state.snapBeat(-1.25), Beat.zero)

        state.addNote(Note(beat: Beat(-2, 3, 4), x: 128, w: 48))
        XCTAssertTrue(state.chart.notes.isEmpty)
    }

    func testClampOffAllowsNegativeBeatNoteEffectPasteAndKeepsBPMNonNegative() {
        let state = makeEditorState()
        state.clampToSongLength = false
        state.snapDen = 4

        // snapBeat allows negative beats normalized as [negativeInt, nonNegativeNum, den]
        let snapped = state.snapBeat(-1.25)
        XCTAssertEqual(snapped, Beat(-2, 3, 4))
        XCTAssertEqual(snapped.json, [-2, 3, 4])

        // addNote accepts negative beat when clamp is off
        state.addNote(Note(beat: snapped, x: 128, w: 48))
        XCTAssertEqual(state.chart.notes.count, 1)
        XCTAssertEqual(state.chart.notes[0].beat, Beat(-2, 3, 4))

        // addOrReplaceEffect accepts negative beat
        state.addOrReplaceEffect(beat: Beat(-4, 0, 1), kind: .scroll, value: 0.5)
        XCTAssertEqual(state.chart.effects.count, 1)
        XCTAssertEqual(state.chart.effects[0].beat, Beat(-4, 0, 1))

        // BPM remains >= 0
        state.addOrReplaceBPM(beat: Beat(-1, 0, 1), bpm: 180)
        XCTAssertEqual(state.chart.times.count, 1)

        // Paste at negative viewBeat places notes into negative beats
        state.selectedIDs = [state.chart.notes[0].id]
        state.copySelection()
        state.setViewBeat(-6.0)
        state.paste()
        XCTAssertEqual(state.chart.notes.count, 2)
        XCTAssertEqual(state.chart.notes[1].beat, Beat(-6, 0, 1))

        // minSec reflects the earliest negative beat (BPM 120 => -6 beats = -3.0 sec)
        XCTAssertEqual(state.minSec, -3.0, accuracy: 1e-6)
    }

    func testFXRangesCoversNegativeMinSec() {
        let timeMap = TimeMap([TimePoint(beat: .zero, bpm: 120)]) // 0.5 sec/beat
        let effectMap = EffectMap.make([EffectMap.Event(t: -10.0, scroll: 1.0, jumpMs: 0)])
        let fx = FXWarp(map: effectMap, time: timeMap, nowSec: -10.0)
        var g = LaneGeo(W: 400, H: 800, viewBeat: -20.0, ppb: 100)
        g.showNegativeBeats = true
        g.fx = fx

        let ranges = LaneRenderer.fxRanges(g, fx, minSec: -10.0, totalSec: 60.0)
        XCTAssertFalse(ranges.isEmpty)
        XCTAssertTrue(ranges.contains { $0.lo <= -20.0 && $0.hi >= -20.0 })
    }

    func testSlideModifyAndAddSegmentHeadDragRecalculatesSegs() {
        let slide = Note(
            beat: Beat(2, 0, 1),
            x: 80,
            w: 40,
            segs: [
                Seg(beat: Beat(2, 0, 1), x: 40, extra: ["tag": .string("keep")]), // 絶対拍 4, 絶対 x 120
                Seg(beat: Beat(4, 0, 1), x: 80)                                   // 絶対拍 6, 絶対 x 160
            ]
        )
        let state = makeEditorState(notes: [slide])
        state.editing = true
        state.gridAlign = false
        state.snapDen = 4
        state.allowSegVerticalMove = false
        state.allowUnorderedSeg = false
        state.tool = .slideModify

        let size = CGSize(width: 400, height: 800)
        let g = state.geo(size)

        // 1) allowSegVerticalMove = false: 始点ドラッグは横だけ動き、seg 群の絶対座標と extra が保たれる
        let headStart = CGPoint(x: g.px(80), y: g.py(2))
        let headHorizTarget = CGPoint(x: g.px(110), y: g.py(3)) // 縦にもずらすが縦移動オフなので拍は維持
        state.laneTouch(start: headStart, current: headStart, size: size, phase: .began)
        XCTAssertEqual(state.modifySlideID, slide.id)
        XCTAssertEqual(state.modifyPoint, .head)
        state.laneTouch(start: headStart, current: headHorizTarget, size: size, phase: .changed)
        state.laneTouch(start: headStart, current: headHorizTarget, size: size, phase: .ended)
        XCTAssertNil(state.modifyPoint)
        XCTAssertEqual(state.chart.notes[0].beat, Beat(2, 0, 1))
        XCTAssertEqual(state.chart.notes[0].x, 110)
        XCTAssertEqual(state.chart.notes[0].segs[0].beat, Beat(2, 0, 1))
        XCTAssertEqual(state.chart.notes[0].segs[0].x, 10)  // 110 + 10 == 120
        XCTAssertEqual(state.chart.notes[0].segs[0].extra["tag"], .string("keep"))
        XCTAssertEqual(state.chart.notes[0].segs[1].beat, Beat(4, 0, 1))
        XCTAssertEqual(state.chart.notes[0].segs[1].x, 50)  // 110 + 50 == 160

        // Undo で始点と seg 列が元に戻る
        state.undo()
        XCTAssertEqual(state.chart.notes[0].x, 80)
        XCTAssertEqual(state.chart.notes[0].segs[0].x, 40)
        XCTAssertEqual(state.chart.notes[0].segs[1].x, 80)

        // 2) allowSegVerticalMove = true, allowUnorderedSeg = false: 縦移動可・segs[0] の拍 (4) で止まる
        state.allowSegVerticalMove = true
        let headVertOver = CGPoint(x: g.px(100), y: g.py(5)) // segs[0] の拍 4 を越えてドラッグ
        state.laneTouch(start: headStart, current: headStart, size: size, phase: .began)
        state.laneTouch(start: headStart, current: headVertOver, size: size, phase: .changed)
        state.laneTouch(start: headStart, current: headVertOver, size: size, phase: .ended)
        XCTAssertEqual(state.chart.notes[0].beat, Beat(4, 0, 1))
        XCTAssertEqual(state.chart.notes[0].x, 100)
        XCTAssertEqual(state.chart.notes[0].segs[0].beat, Beat(0, 0, 1)) // 絶対拍 4 を維持
        XCTAssertEqual(state.chart.notes[0].segs[0].x, 20)               // 絶対 x 120 を維持
        XCTAssertEqual(state.chart.notes[0].segs[1].beat, Beat(2, 0, 1)) // 絶対拍 6 を維持
        XCTAssertEqual(state.chart.notes[0].segs[1].x, 60)               // 絶対 x 160 を維持

        // 3) allowUnorderedSeg = true: segs[0] の拍を越えて動かせる (segs[0].beat がマイナスになる)
        state.allowUnorderedSeg = true
        let headFrom4 = CGPoint(x: g.px(100), y: g.py(4))
        let headTo5 = CGPoint(x: g.px(100), y: g.py(5))
        state.laneTouch(start: headFrom4, current: headFrom4, size: size, phase: .began)
        state.laneTouch(start: headFrom4, current: headTo5, size: size, phase: .changed)
        state.laneTouch(start: headFrom4, current: headTo5, size: size, phase: .ended)
        XCTAssertEqual(state.chart.notes[0].beat, Beat(5, 0, 1))
        XCTAssertEqual(state.chart.notes[0].segs[0].beat, Beat(-1, 0, 1)) // 絶対拍 4 を維持
        XCTAssertEqual(state.chart.notes[0].segs[1].beat, Beat(1, 0, 1))  // 絶対拍 6 を維持

        // 4) Add segment ツールでも始点単体ドラッグが動作する
        state.tool = .addSegment
        let headAt5 = CGPoint(x: g.px(100), y: g.py(5))
        let headBackTo3 = CGPoint(x: g.px(90), y: g.py(3))
        state.laneTouch(start: headAt5, current: headAt5, size: size, phase: .began)
        XCTAssertEqual(state.modifyPoint, .head)
        state.laneTouch(start: headAt5, current: headBackTo3, size: size, phase: .changed)
        state.laneTouch(start: headAt5, current: headBackTo3, size: size, phase: .ended)
        XCTAssertEqual(state.chart.notes[0].beat, Beat(3, 0, 1))
        XCTAssertEqual(state.chart.notes[0].x, 90)
        XCTAssertEqual(state.chart.notes[0].segs[0].beat, Beat(1, 0, 1))  // 絶対拍 4 を維持
        XCTAssertEqual(state.chart.notes[0].segs[0].x, 30)                // 絶対 x 120 を維持
        XCTAssertEqual(state.chart.notes[0].segs[1].beat, Beat(3, 0, 1))  // 絶対拍 6 を維持
        XCTAssertEqual(state.chart.notes[0].segs[1].x, 70)                // 絶対 x 160 を維持
    }

    func testSlideHeadDragUndoDuringDragDoesNotCorruptHistory() {
        let slide = Note(
            beat: Beat(2, 0, 1),
            x: 80,
            w: 40,
            segs: [Seg(beat: Beat(2, 0, 1), x: 40)]
        )
        let state = makeEditorState(notes: [slide])
        state.editing = true
        state.gridAlign = false
        state.snapDen = 4
        state.allowSegVerticalMove = false
        state.tool = .slideModify

        // 先に 1 手分の正常な Undo 履歴を積む
        state.addNote(Note(beat: Beat(6, 0, 1), x: 180, w: 40))
        XCTAssertEqual(state.undoCount, 1)

        let size = CGSize(width: 400, height: 800)
        let g = state.geo(size)
        let headStart = CGPoint(x: g.px(80), y: g.py(2))
        let headMoved = CGPoint(x: g.px(120), y: g.py(2))
        let headFurther = CGPoint(x: g.px(150), y: g.py(2))

        // 始点ドラッグ中に指を離さず undo() を実行する
        state.laneTouch(start: headStart, current: headStart, size: size, phase: .began)
        state.laneTouch(start: headStart, current: headMoved, size: size, phase: .changed)
        XCTAssertEqual(state.chart.notes[0].x, 120)
        XCTAssertEqual(state.undoCount, 2)

        state.undo()
        XCTAssertEqual(state.chart.notes[0].x, 80, "ドラッグ中の undo で始点が元位置へ戻ること")
        XCTAssertEqual(state.undoCount, 1, "直前の正常な Undo 履歴が維持されること")
        XCTAssertNil(state.modifyPoint)

        // そのまま指を動かして離しても、Undo 無しの上書きや dropLastUndo による履歴破壊が起きないこと
        state.laneTouch(start: headStart, current: headFurther, size: size, phase: .changed)
        state.laneTouch(start: headStart, current: headFurther, size: size, phase: .ended)
        XCTAssertEqual(state.chart.notes[0].x, 80, "undo 後の残留タッチで始点が上書きされないこと")
        XCTAssertEqual(state.undoCount, 1, "指を離したときに正常な Undo 履歴が誤削除されないこと")
    }

    func testAddSegmentTapNearHeadPromotesHeadAndShortSlideDeselects() {
        // 1) Add segment: 始点直前 (reach 以内) の単タップで addSegPromoteHead が発火すること
        let slide = Note(
            beat: Beat(2, 0, 1),
            x: 100,
            w: 40,
            segs: [Seg(beat: Beat(2, 0, 1), x: 20)]
        )
        let state = makeEditorState(notes: [slide])
        state.editing = true
        state.gridAlign = false
        state.snapDen = 16
        state.addSegPromoteHead = true
        state.tool = .addSegment
        state.selectModifySlide(slide.id)

        let size = CGSize(width: 400, height: 800)
        let g = state.geo(size)
        // 拍 1 + 15/16 (始点 2.0 の 1/16 拍手前) が reach (26pt) 以内にあることを確認して単タップ
        let headPt = CGPoint(x: g.px(100), y: g.py(2.0))
        let nearBeforeHead = CGPoint(x: g.px(100), y: g.py(1.9375))
        let dist = hypot(nearBeforeHead.x - headPt.x, nearBeforeHead.y - headPt.y)
        XCTAssertLessThan(dist, 26.0, "テスト前提: タップ位置が始点の hitSegAny 半径内であること")

        state.laneTouch(start: nearBeforeHead, current: nearBeforeHead, size: size, phase: .began)
        state.laneTouch(start: nearBeforeHead, current: nearBeforeHead, size: size, phase: .ended)
        XCTAssertEqual(state.chart.notes[0].beat, Beat(1, 15, 16), "始点近傍の単タップで始点繰り上げが発火すること")
        XCTAssertEqual(state.chart.notes[0].segs.count, 2)

        // 2) Slide modify: 短いスライドの始点/リボン上を単タップしたときに選択解除できること
        let shortSlide = Note(
            beat: Beat(2, 0, 1),
            x: 100,
            w: 40,
            segs: [Seg(beat: Beat(0, 1, 16), x: 0)]
        )
        let st2 = makeEditorState(notes: [shortSlide])
        st2.editing = true
        st2.gridAlign = false
        st2.allowUnorderedSeg = true
        st2.tool = .slideModify
        st2.selectModifySlide(shortSlide.id)

        let g2 = st2.geo(size)
        let shortHeadPt = CGPoint(x: g2.px(100), y: g2.py(2.0))
        st2.laneTouch(start: shortHeadPt, current: shortHeadPt, size: size, phase: .began)
        st2.laneTouch(start: shortHeadPt, current: shortHeadPt, size: size, phase: .ended)
        XCTAssertNil(st2.modifySlideID, "選択中の短いスライドを単タップしたときに選択解除できること")
    }
}
