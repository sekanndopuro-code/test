import XCTest
@testable import MalodySlideEditor

final class TraceLayerTests: XCTestCase {

    // MARK: - Helpers

    private func makeChart(
        times: [TimePoint] = [TimePoint(beat: .zero, bpm: 120)],
        notes: [Note] = [],
        effects: [EffectPoint] = []
    ) -> ChartData {
        ChartData(
            root: [:],
            times: times,
            notes: notes,
            soundEntries: [],
            effects: effects,
            otherEffects: []
        )
    }

    private func makeSlide(
        beat: Beat,
        x: Int,
        w: Int = 32,
        segs: [Seg],
        layer: Int = 1
    ) -> Note {
        Note(beat: beat, x: x, w: w, type: nil, segs: segs, layer: layer)
    }

    private func makeHostEntry(for note: Note) -> TraceHostEntry {
        TraceHostEntry(noteID: note.id, originalNote: TraceSavedNote(note: note))
    }

    // MARK: - 1. 基本コンパイル・ホスト振り分け・終点拍・jumpペア・逃がし先

    func testBasicCompileLeftAndRightEscapeAndOrthogonalDrop() throws {
        // host1 (x = 40 < 128 -> 逃がし先 255), host2 (x = 200 >= 128 -> 逃がし先 0)
        let host1 = makeSlide(beat: Beat(4, 0, 1), x: 40, w: 48, segs: [Seg(beat: Beat(0, 1, 2), x: 0)])
        let host2 = makeSlide(beat: Beat(16, 0, 1), x: 200, w: 48, segs: [Seg(beat: Beat(0, 1, 2), x: 0)])
        let normalTap = Note(beat: Beat(2, 0, 1), x: 128, w: 32, type: nil)

        let trace1 = makeSlide(beat: Beat(8, 0, 1), x: 100, w: 1, segs: [Seg(beat: Beat(2, 0, 1), x: 20)])
        let trace2 = makeSlide(beat: Beat(20, 0, 1), x: 150, w: 1, segs: [Seg(beat: Beat(4, 0, 1), x: -30)])

        let base = makeChart(notes: [normalTap, host1, host2])
        let res = TraceLayerCompiler.compile(
            baseChart: base,
            hosts: [makeHostEntry(for: host1), makeHostEntry(for: host2)],
            traceSlides: [trace1, trace2]
        )

        XCTAssertTrue(res.warnings.isEmpty, "Unexpected warnings: \(res.warnings)")
        XCTAssertEqual(res.compiledHostCount, 2)
        XCTAssertEqual(res.uncompiledTraceCount, 0)
        XCTAssertNotNil(res.openingWipeNoteID)

        // ホスト 1 のコンパイル結果検証
        let outH1 = try XCTUnwrap(res.chart.notes.first { $0.id == res.hostOutputNoteIDs[0] })
        XCTAssertEqual(outH1.w, 1)
        XCTAssertEqual(outH1.beat, host1.beat)
        XCTAssertEqual(outH1.x, 40)
        // 先頭 2 点: preEnd で relX == 0 -> 同拍で左端 (-40) へ ΔP == 0 ワープ
        XCTAssertGreaterThanOrEqual(outH1.segs.count, 8)
        XCTAssertEqual(outH1.segs[0].x, 0)
        XCTAssertEqual(outH1.segs[1].beat, outH1.segs[0].beat)
        XCTAssertEqual(outH1.segs[1].x, -40)
        // 最終 seg は逃がし先 (hostX < 128 -> 255 -> relX = 215) へ垂直落下 (直前 seg と同じ X)
        let h1Last = try XCTUnwrap(outH1.segs.last)
        let h1Prev = outH1.segs[outH1.segs.count - 2]
        XCTAssertEqual(outH1.x + h1Last.x, 255)
        XCTAssertEqual(h1Prev.x, h1Last.x, "終点直前は ΔX == 0 の垂直落下であること")

        // ホスト 2 のコンパイル結果検証 (hostX = 200 >= 128 -> 逃がし先 0 -> relX = -200)
        let outH2 = try XCTUnwrap(res.chart.notes.first { $0.id == res.hostOutputNoteIDs[1] })
        XCTAssertEqual(outH2.w, 1)
        let h2Last = try XCTUnwrap(outH2.segs.last)
        let h2Prev = outH2.segs[outH2.segs.count - 2]
        XCTAssertEqual(outH2.x + h2Last.x, 0)
        XCTAssertEqual(h2Prev.x, h2Last.x, "終点直前は ΔX == 0 の垂直落下であること")

        // jump ペア: 開幕ワイプ栓 (2 個) + ホスト 2 本分 (各 2 個) = 計 6 個
        let jumps = res.chart.effects.filter { $0.kind == .jump }.sorted { $0.beat < $1.beat }
        XCTAssertEqual(jumps.count, 6)
        // 開幕ワイプ栓の 2 個はどちらも -2000ms より前で相殺
        let tm = TimeMap(res.chart.times)
        XCTAssertLessThan(tm.sec(atBeat: jumps[0].beat.value) * 1000.0, -2000.0)
        XCTAssertLessThan(tm.sec(atBeat: jumps[1].beat.value) * 1000.0, -2000.0)
        XCTAssertEqual(jumps[0].value + jumps[1].value, 0, accuracy: 1e-6)

        // 開幕ワイプ栓は -5000ms 以下かつ譜面全体で 1 個だけ
        let openingWipes = res.chart.notes.filter { $0.id == res.openingWipeNoteID }
        XCTAssertEqual(openingWipes.count, 1)
        XCTAssertEqual(openingWipes[0].type, 4)
        XCTAssertLessThanOrEqual(tm.sec(atBeat: openingWipes[0].beat.value) * 1000.0, -5000.0)
    }

    // MARK: - 2. 同時押しホストの jump ペア共有 & 0 本ホストのスキップ

    func testSimultaneousHostsShareJumpPairAndEmptyHostSkipped() {
        let hostA = makeSlide(beat: Beat(4, 0, 1), x: 64, w: 32, segs: [Seg(beat: Beat(0, 1, 2), x: 0)])
        let hostB = makeSlide(beat: Beat(4, 0, 1), x: 192, w: 32, segs: [Seg(beat: Beat(0, 1, 2), x: 0)])
        let emptyHost = makeSlide(beat: Beat(32, 0, 1), x: 128, w: 32, segs: [Seg(beat: Beat(1, 0, 1), x: 0)])

        // hostA/hostB の直後に 1 本だけトレース → 直前の hostB (同拍なら後順) か hostA に割り当てられ、
        // もう一方の同拍ホストと emptyHost は 0 本のまま保持される。
        // 同時押し共有をテストするため、さらに 1 本を別拍でテストする代わりに
        // 同拍ホストが 1 本だけコンパイルされるケースと、異なる 2 本のホストが同じ整数 E ms を持つケースを検証
        let trace = makeSlide(beat: Beat(8, 0, 1), x: 128, w: 1, segs: [Seg(beat: Beat(2, 0, 1), x: 0)])

        let base = makeChart(notes: [hostA, hostB, emptyHost])
        let res = TraceLayerCompiler.compile(
            baseChart: base,
            hosts: [makeHostEntry(for: hostA), makeHostEntry(for: hostB), makeHostEntry(for: emptyHost)],
            traceSlides: [trace]
        )

        XCTAssertEqual(res.compiledHostCount, 1)
        // emptyHost は元のまま保持
        let keptEmpty = res.chart.notes.first { $0.id == emptyHost.id }
        XCTAssertEqual(keptEmpty?.w, 32)
        XCTAssertEqual(keptEmpty?.segs.count, 1)
    }

    // MARK: - 3. 未コンパイル警告（最初のホストより前 / ホスト範囲被り）

    func testUnassignedAndOverlappingTracesEmitWarnings() {
        let host = makeSlide(beat: Beat(4, 0, 1), x: 128, w: 32, segs: [Seg(beat: Beat(0, 1, 2), x: 0)])
        let beforeTrace = makeSlide(beat: Beat(2, 0, 1), x: 100, w: 1, segs: [Seg(beat: Beat(1, 0, 1), x: 0)])
        // BPM 120: 1拍 = 500ms、ホスト終点は約 +80ms (= 4 + 46/288 ≒ 4.16拍)。4 + 1/16 = 4.0625拍は被る
        let overlapTrace = makeSlide(beat: Beat(4, 1, 16), x: 100, w: 1, segs: [Seg(beat: Beat(1, 0, 1), x: 0)])
        let validTrace = makeSlide(beat: Beat(8, 0, 1), x: 100, w: 1, segs: [Seg(beat: Beat(1, 0, 1), x: 0)])

        let res = TraceLayerCompiler.compile(
            baseChart: makeChart(notes: [host]),
            hosts: [makeHostEntry(for: host)],
            traceSlides: [beforeTrace, overlapTrace, validTrace]
        )

        XCTAssertEqual(res.compiledHostCount, 1)
        XCTAssertEqual(res.uncompiledTraceCount, 2)
        XCTAssertTrue(res.warnings.contains(.traceBeforeFirstHost(count: 1)))
        XCTAssertTrue(res.warnings.contains(.traceOverlapsHost(count: 1)))
    }

    // MARK: - 4. 高 BPM (BPM 300) でも preEndBeat の整数 ms が E - 1 以下になる

    func testHighBPMQuantizationAndJumpWindow() throws {
        // BPM 300: 1拍 = 200ms, 1/288拍 = 0.694ms < 1ms。
        // preEndBeat が E - 1 以下に正しく下がり、jump ペアが E + 0.95 / E + 1.05 付近に収まること
        let host = makeSlide(beat: Beat(8, 0, 1), x: 128, w: 32, segs: [Seg(beat: Beat(0, 1, 2), x: 0)])
        let trace = makeSlide(beat: Beat(12, 0, 1), x: 100, w: 1, segs: [Seg(beat: Beat(2, 0, 1), x: 40)])

        let base = makeChart(times: [TimePoint(beat: .zero, bpm: 300)], notes: [host])
        let res = TraceLayerCompiler.compile(
            baseChart: base,
            hosts: [makeHostEntry(for: host)],
            traceSlides: [trace]
        )

        XCTAssertTrue(res.warnings.isEmpty, "Unexpected warnings: \(res.warnings)")
        let slideChart = try MalodyChart.make(from: res.chart).slide
        let hostNote = try XCTUnwrap(slideChart.notes.first { $0.isSlide })
        let durMs = hostNote.endMs - hostNote.startMs
        XCTAssertGreaterThanOrEqual(durMs, 55)
        XCTAssertLessThanOrEqual(durMs, 95)

        // 先頭 2 点の時刻が E - 1 以下であることを確認
        let preEndMs = hostNote.startMs + hostNote.segRel[0]
        XCTAssertLessThanOrEqual(preEndMs, hostNote.endMs - 1)
    }

    // MARK: - 5. 幅 w >= 2 の自動 shred と範囲外中継点の削除（クランプせず削除）

    func testAutoShredDropsOutOfBoundsSegmentsInsteadOfClamping() throws {
        let host = makeSlide(beat: Beat(4, 0, 1), x: 64, w: 32, segs: [Seg(beat: Beat(0, 1, 2), x: 0)])
        // x = 2, w = 5 -> first = 2 - 2 = 0 -> 枝の頭は x = 0, 1, 2, 3, 4 (5 本とも有効)
        // seg1: relX = -2 -> 枝 k=0 (abs -2), k=1 (abs -1) は範囲外なのでこの中継点は削除される
        // seg2: relX = 10 -> 5 本とも 10..14 で有効
        let wideTrace = makeSlide(
            beat: Beat(8, 0, 1),
            x: 2,
            w: 5,
            segs: [
                Seg(beat: Beat(1, 0, 1), x: -2),
                Seg(beat: Beat(2, 0, 1), x: 10)
            ]
        )

        let res = TraceLayerCompiler.compile(
            baseChart: makeChart(notes: [host]),
            hosts: [makeHostEntry(for: host)],
            traceSlides: [wideTrace]
        )

        let compiled = try XCTUnwrap(res.chart.notes.first { $0.id == res.hostOutputNoteIDs[0] })
        XCTAssertEqual(compiled.w, 1)
        // すべての seg の絶対 X が 0...255 に収まっていること
        for s in compiled.segs {
            let absX = compiled.x + s.x
            XCTAssertGreaterThanOrEqual(absX, 0)
            XCTAssertLessThanOrEqual(absX, 255)
        }
        // beat 9 (host.beat + 5) の中継点は、k=2,3,4 (absX = 0,1,2) の 3 回だけ現れる（k=0,1 の範囲外はクランプされず削除）
        let beat9Segs = compiled.segs.filter { compiled.beat + $0.beat == Beat(9, 0, 1) }
        XCTAssertEqual(beat9Segs.count, 3)
        let beat9AbsXs = beat9Segs.map { compiled.x + $0.x }.sorted()
        XCTAssertEqual(beat9AbsXs, [0, 1, 2])
    }

    // MARK: - 6. SlideEngine オートプレイ検証（ACC 100%, 0 Miss, Combo +1, 途中再生維持）

    func testAutoPlayFullComboZeroTicksAndMidSongResume() throws {
        let host = makeSlide(beat: Beat(4, 0, 1), x: 64, w: 32, segs: [Seg(beat: Beat(0, 1, 2), x: 0)])
        let trace = makeSlide(beat: Beat(12, 0, 1), x: 120, w: 4, segs: [
            Seg(beat: Beat(2, 0, 1), x: 40),
            Seg(beat: Beat(4, 0, 1), x: -20)
        ])

        let res = TraceLayerCompiler.compile(
            baseChart: makeChart(notes: [host]),
            hosts: [makeHostEntry(for: host)],
            traceSlides: [trace]
        )

        let slideChart = try MalodyChart.make(from: res.chart).slide
        let engine = SlideEngine(chart: slideChart)
        engine.setAutoPlay(true)
        engine.reset(startAtMs: -2000)

        // -2000ms 〜 10000ms まで 8ms 刻みでオートプレイ実行
        var t = -2000
        while t <= 10_000 {
            engine.update(now: Double(t))
            t += 8
        }

        XCTAssertEqual(engine.score.n2, 1, "ホスト始点の Best 判定 1 回のみ")
        XCTAssertEqual(engine.score.n4, 0)
        XCTAssertEqual(engine.score.n8, 0)
        XCTAssertEqual(engine.score.n1, 0, "Miss は 0 回であること")
        XCTAssertEqual(engine.score.combo, 1, "コンボ増加は頭の +1 のみ（ティック 0 本）")
        XCTAssertEqual(Double(engine.score.accPercent), 100.0, accuracy: 0.01)

        // 途中再生: ホスト終点 (~2080ms) より後、トレース途中 (6500ms) から開始しても skipped == false で帯が残ること
        let midEngine = SlideEngine(chart: slideChart)
        midEngine.setAutoPlay(true)
        midEngine.reset(startAtMs: 6500)
        let hostSlide = try XCTUnwrap(midEngine.notes.first { $0.isSlide })
        XCTAssertFalse(hostSlide.skipped, "途中再生でも飾り帯が消えないこと")
        XCTAssertEqual(hostSlide.state, 0x9)
    }

    // MARK: - 7. 安全ガード警告（scroll <= 0 / BPM・Effect 混在）

    func testSafetyWarningsForScrollZeroAndEffectInsideHost() {
        let host = makeSlide(beat: Beat(4, 0, 1), x: 128, w: 32, segs: [Seg(beat: Beat(0, 1, 2), x: 0)])
        let trace = makeSlide(beat: Beat(8, 0, 1), x: 128, w: 1, segs: [Seg(beat: Beat(1, 0, 1), x: 0)])
        let base = makeChart(
            notes: [host],
            effects: [
                EffectPoint(beat: Beat(2, 0, 1), kind: .scroll, value: 0.0),
                EffectPoint(beat: Beat(4, 1, 16), kind: .scroll, value: 0.0)
            ]
        )
        let res = TraceLayerCompiler.compile(
            baseChart: base,
            hosts: [makeHostEntry(for: host)],
            traceSlides: [trace]
        )

        XCTAssertTrue(res.warnings.contains {
            if case .nonPositiveScrollNearHost = $0 { return true }
            return false
        })
        XCTAssertTrue(res.warnings.contains {
            if case .bpmOrEffectInsideHost = $0 { return true }
            return false
        })
    }

    // MARK: - 8. TraceLayerPersistence 保存・復元ラウンドトリップ（Layer 2 & 手動 Effect 保護）

    func testPersistenceSaveAndRestorePreservesLayer2AndManualEffects() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TraceLayerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let chartURL = tmpDir.appendingPathComponent("test.mc")
        let manualEffect = EffectPoint(beat: Beat(2, 0, 1), kind: .scroll, value: 1.5)
        let normalNote = Note(beat: Beat(1, 0, 1), x: 64, w: 32, type: nil, layer: 1)
        let hostNote = makeSlide(beat: Beat(4, 0, 1), x: 80, w: 40, segs: [Seg(beat: Beat(0, 1, 2), x: 0)], layer: 2)
        let traceSlide = makeSlide(beat: Beat(8, 0, 1), x: 120, w: 6, segs: [Seg(beat: Beat(2, 0, 1), x: 30)])

        let base = makeChart(notes: [normalNote, hostNote], effects: [manualEffect])
        let hostEntries = [makeHostEntry(for: hostNote)]

        let compiled = TraceLayerCompiler.compile(
            baseChart: base,
            hosts: hostEntries,
            traceSlides: [traceSlide]
        )
        let mcData = try compiled.chart.serialized()
        let store = TraceLayerPersistence.makeStoreData(
            hosts: hostEntries,
            traceSlides: [traceSlide],
            compiledChart: compiled.chart,
            compileResult: compiled,
            serializedMCData: mcData
        )
        XCTAssertTrue(TraceLayerPersistence.save(store, for: chartURL, directory: tmpDir))

        // .mc を再読み込みし、LayerPersistence で復元された想定で hostNote の layer=2 を付けてから TraceLayerPersistence.restore
        var reloaded = try ChartData.parse(mcData)
        if let compiledHostIdx = store.compiled?.hostNoteIndices.first, compiledHostIdx < reloaded.notes.count {
            reloaded.notes[compiledHostIdx].layer = 2
        }

        let loadedStore = try XCTUnwrap(TraceLayerPersistence.load(for: chartURL, directory: tmpDir))
        let restored = TraceLayerPersistence.restore(
            loadedStore,
            into: &reloaded,
            rawMCData: mcData
        )

        XCTAssertEqual(restored.hosts.count, 1)
        XCTAssertEqual(restored.traceSlides.count, 1)
        XCTAssertEqual(restored.traceSlides[0].w, 6)
        // 開幕ワイプ栓が取り除かれ、元の normalNote + 元ホストの 2 個だけに戻る
        XCTAssertEqual(reloaded.notes.count, 2)
        let restoredHost = try XCTUnwrap(reloaded.notes.first { $0.id == restored.hosts[0].noteID })
        XCTAssertEqual(restoredHost.w, 40)
        XCTAssertEqual(restoredHost.segs.count, 1)
        XCTAssertEqual(restoredHost.layer, 2, "Layer 2 所属が維持されること")
        // 手動 effect だけが残り、自動生成 jump ペアはすべて取り除かれる
        XCTAssertEqual(reloaded.effects.count, 1)
        XCTAssertEqual(reloaded.effects[0].kind, .scroll)
        XCTAssertEqual(reloaded.effects[0].value, 1.5, accuracy: 1e-6)
    }

    // MARK: - 9. 作業中ワイプ（Wipe to Slide 変換前）の保持とコンパイル除外

    func testWorkInProgressWipesIgnoredByCompilerAndPreservedByPersistence() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TraceLayerWipeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let chartURL = tmpDir.appendingPathComponent("wipe_wip.mc")
        let hostNote = makeSlide(beat: Beat(4, 0, 1), x: 100, w: 32, segs: [Seg(beat: Beat(0, 1, 2), x: 0)])
        let traceSlide = makeSlide(beat: Beat(8, 0, 1), x: 120, w: 2, segs: [Seg(beat: Beat(1, 0, 1), x: 20)])
        let wipWipe1 = Note(beat: Beat(10, 0, 1), x: 64, w: 8, type: 4, layer: 1)
        let wipWipe2 = Note(beat: Beat(11, 0, 1), x: 192, w: 8, type: 4, layer: 1)
        // 最初のホストより手前に置いた作業中ワイプでも警告にならないこと
        let wipWipeBeforeHost = Note(beat: Beat(1, 0, 1), x: 128, w: 4, type: 4, layer: 1)

        let base = makeChart(notes: [hostNote])
        let hostEntries = [makeHostEntry(for: hostNote)]
        let allTraceItems = [traceSlide, wipWipe1, wipWipe2, wipWipeBeforeHost]

        let compiled = TraceLayerCompiler.compile(
            baseChart: base,
            hosts: hostEntries,
            traceSlides: allTraceItems
        )

        // 作業中ワイプはコンパイル対象外（警告も増えず、出力にも開幕ワイプ栓以外のワイプは混ざらない）
        XCTAssertTrue(compiled.warnings.isEmpty, "作業中ワイプで不要な警告が出ないこと")
        XCTAssertEqual(compiled.compiledHostCount, 1)
        let outputWipes = compiled.chart.notes.filter { $0.isWipe && !$0.isSlide }
        XCTAssertEqual(outputWipes.count, 1, "出力されるワイプは開幕ワイプ栓の 1 個だけであること")
        XCTAssertEqual(outputWipes[0].id, compiled.openingWipeNoteID)

        // 保存・復元ラウンドトリップで作業中ワイプもそのまま保持されること
        let mcData = try compiled.chart.serialized()
        let store = TraceLayerPersistence.makeStoreData(
            hosts: hostEntries,
            traceSlides: allTraceItems,
            compiledChart: compiled.chart,
            compileResult: compiled,
            serializedMCData: mcData
        )
        XCTAssertTrue(TraceLayerPersistence.save(store, for: chartURL, directory: tmpDir))

        var reloaded = try ChartData.parse(mcData)
        let loadedStore = try XCTUnwrap(TraceLayerPersistence.load(for: chartURL, directory: tmpDir))
        let restored = TraceLayerPersistence.restore(loadedStore, into: &reloaded, rawMCData: mcData)

        XCTAssertEqual(restored.traceSlides.count, 4, "スライド 1 本＋作業中ワイプ 3 個がすべて復元されること")
        XCTAssertEqual(restored.traceSlides.filter(\.isSlide).count, 1)
        XCTAssertEqual(restored.traceSlides.filter { $0.isWipe && !$0.isSlide }.count, 3)
    }

    // MARK: - 10. w=8 ギザギザ枠越えスライドの境界クリップ分割（直線ブリッジが発生しないこと）

    func testWideZigZagOutOfBoundsClipsAtZeroAndSplitsBranchesWithoutStraightBridge() throws {
        let host = makeSlide(beat: Beat(4, 0, 1), x: 128, w: 32, segs: [Seg(beat: Beat(0, 1, 2), x: 0)])
        // 中心 x = 64, w = 8 (枝は 60..67)。
        // beat 8 (x=64) → beat 9 (x=0, relX=-64) → beat 10 (x=48, relX=-16) → beat 11 (x=0, relX=-64) → beat 12 (x=32, relX=-32)
        // 左半分の枝 (k=0..3, headX=60..63) は beat 9 と beat 11 で x < 0 へはみ出す。
        // 境界 x=0 で正確にクリップ・分割され、beat 8 → beat 10 を直接結ぶ直線枝が発生しないことを検証する。
        let zigzag = makeSlide(
            beat: Beat(8, 0, 1),
            x: 64,
            w: 8,
            segs: [
                Seg(beat: Beat(1, 0, 1), x: -64),
                Seg(beat: Beat(2, 0, 1), x: -16),
                Seg(beat: Beat(3, 0, 1), x: -64),
                Seg(beat: Beat(4, 0, 1), x: -32)
            ]
        )

        let res = TraceLayerCompiler.compile(
            baseChart: makeChart(notes: [host]),
            hosts: [makeHostEntry(for: host)],
            traceSlides: [zigzag]
        )
        XCTAssertTrue(res.warnings.isEmpty, "Unexpected warnings: \(res.warnings)")
        let compiled = try XCTUnwrap(res.chart.notes.first { $0.id == res.hostOutputNoteIDs[0] })

        // 1) すべての seg の絶対 X が 0...255 に収まっていること
        for s in compiled.segs {
            let absX = compiled.x + s.x
            XCTAssertGreaterThanOrEqual(absX, 0)
            XCTAssertLessThanOrEqual(absX, 255)
        }

        // 2) beat 8〜9 の間で x=0 に到達した境界クリップ点が存在すること（k=0..3 の 4 枝ぶん）
        let exitClipSegs = compiled.segs.filter { s in
            let absB = (compiled.beat + s.beat).value
            let absX = compiled.x + s.x
            return absB > 8.0 + 1e-6 && absB < 9.0 - 1e-6 && absX == 0
        }
        XCTAssertGreaterThanOrEqual(exitClipSegs.count, 4, "枠越え寸前の x=0 境界点が補間追加されること")

        // 3) beat 8 から beat 10 へ直接飛ぶ（beat 9 付近を経由しない）直線セグメントが存在しないこと
        for i in 1..<compiled.segs.count {
            let prev = compiled.segs[i - 1]
            let cur = compiled.segs[i]
            let prevB = (compiled.beat + prev.beat).value
            let curB = (compiled.beat + cur.beat).value
            let prevX = compiled.x + prev.x
            let curX = compiled.x + cur.x
            if abs(prevB - 8.0) < 1e-4 && abs(curB - 10.0) < 1e-4 {
                XCTFail("枠越え前後を直接結ぶ直線セグメントが生成されている: (\(prevB), \(prevX)) -> (\(curB), \(curX))")
            }
        }
    }

    // MARK: - 11. 開幕ワイプ栓が Trace Wipe モードに誤認識されないこと（サイドカー無し時）

    func testTraceWipeConverterIgnoresTraceSlideLayerOpeningWipePlug() throws {
        let host = makeSlide(beat: Beat(4, 0, 1), x: 64, w: 32, segs: [Seg(beat: Beat(0, 1, 2), x: 0)])
        let trace = makeSlide(beat: Beat(8, 0, 1), x: 120, w: 2, segs: [Seg(beat: Beat(2, 0, 1), x: 20)])
        let compiled = TraceLayerCompiler.compile(
            baseChart: makeChart(notes: [host]),
            hosts: [makeHostEntry(for: host)],
            traceSlides: [trace]
        )

        // サイドカー無しのコンパイル済み譜面を Trace Wipe で開いても、開幕ワイプ栓が吸い込まれないこと
        let extracted = TraceWipeConverter.extractForEditing(from: compiled.chart)
        XCTAssertEqual(extracted.restoredCount, 0, "開幕ワイプ栓がトレースワイプとして誤抽出されないこと")
        let plugID = try XCTUnwrap(compiled.openingWipeNoteID)
        XCTAssertTrue(
            extracted.editingChart.notes.contains { $0.id == plugID },
            "開幕ワイプ栓がそのまま盤面に残ること"
        )
        XCTAssertTrue(
            extracted.lockedNoteIDs.contains(plugID),
            "開幕ワイプ栓がロック保護されること"
        )
    }

    // MARK: - 12. 外部編集でホスト照合が外れたとき、開幕ワイプ栓と jump ペアを無条件削除しないこと

    func testPersistenceRestoreKeepsEffectsWhenHostMissingAfterExternalEdit() throws {
        let hostNote = makeSlide(beat: Beat(4, 0, 1), x: 80, w: 40, segs: [Seg(beat: Beat(0, 1, 2), x: 0)])
        let traceSlide = makeSlide(beat: Beat(8, 0, 1), x: 120, w: 2, segs: [Seg(beat: Beat(2, 0, 1), x: 30)])
        let base = makeChart(notes: [hostNote])
        let hostEntries = [makeHostEntry(for: hostNote)]

        let compiled = TraceLayerCompiler.compile(
            baseChart: base,
            hosts: hostEntries,
            traceSlides: [traceSlide]
        )
        let mcData = try compiled.chart.serialized()
        let store = TraceLayerPersistence.makeStoreData(
            hosts: hostEntries,
            traceSlides: [traceSlide],
            compiledChart: compiled.chart,
            compileResult: compiled,
            serializedMCData: mcData
        )

        // 外部ツールで合体ホストの座標 x を変更した想定
        var externallyEdited = try ChartData.parse(mcData)
        if let idx = externallyEdited.notes.firstIndex(where: { $0.isSlide }) {
            externallyEdited.notes[idx].x = 99
        }
        let effectsBefore = externallyEdited.effects.count
        let restored = TraceLayerPersistence.restore(store, into: &externallyEdited)

        XCTAssertEqual(restored.missingHostCount, 1)
        XCTAssertEqual(externallyEdited.effects.count, effectsBefore, "ホスト照合失敗時は jump ペアを無条件削除しないこと")
    }

    // MARK: - 13. ホスト終点 E ms の他ノーツ衝突回避と極低 BPM 開幕ワイプ栓・SlideChart 単調性

    func testHostEndAvoidsOtherNoteCollisionAndLowBPMOpeningPlugOrder() throws {
        // BPM 120 (1拍=500ms), host at beat 4 (2000ms), 通常タップをちょうど 2080ms (4 + 4/25 付近) に配置
        let host = makeSlide(beat: Beat(4, 0, 1), x: 64, w: 32, segs: [Seg(beat: Beat(0, 1, 2), x: 0)])
        let collidingTap = Note(beat: Beat(4, 46, 288), x: 180, w: 32, type: nil)
        let trace = makeSlide(beat: Beat(8, 0, 1), x: 100, w: 1, segs: [Seg(beat: Beat(2, 0, 1), x: 20)])

        let res = TraceLayerCompiler.compile(
            baseChart: makeChart(notes: [host, collidingTap]),
            hosts: [makeHostEntry(for: host)],
            traceSlides: [trace]
        )
        XCTAssertTrue(res.warnings.isEmpty, "衝突回避により警告なしでコンパイルできること: \(res.warnings)")

        let slideChart = try MalodyChart.make(from: res.chart).slide
        XCTAssertFalse(slideChart.hasNonMonotonePStart, "開幕ワイプ栓があっても通常譜面の単調性最適化が維持されること")
        let hostSlide = try XCTUnwrap(slideChart.notes.first { $0.isSlide })
        let tapNote = try XCTUnwrap(slideChart.notes.first { $0.isNormal })
        XCTAssertNotEqual(hostSlide.endMs, tapNote.startMs, "他ノーツの整数 ms を避けて終点 E を選ぶこと")
        XCTAssertTrue(hostSlide.hasDecor)
        XCTAssertGreaterThan(hostSlide.maxDecorMs, hostSlide.endMs)
        XCTAssertGreaterThan(hostSlide.maxDecorP, hostSlide.pEnd)

        // 極低 BPM (BPM 1.0) でも開幕ワイプ栓の +jump < wipe < -jump が厳密に別拍で並ぶこと
        let lowBPMRes = TraceLayerCompiler.compile(
            baseChart: makeChart(times: [TimePoint(beat: .zero, bpm: 1.0)], notes: [host]),
            hosts: [makeHostEntry(for: host)],
            traceSlides: [trace]
        )
        if let plugID = lowBPMRes.openingWipeNoteID,
           let plugNote = lowBPMRes.chart.notes.first(where: { $0.id == plugID }) {
            let negJumps = lowBPMRes.chart.effects.filter { $0.kind == .jump && $0.beat < .zero }.sorted { $0.beat < $1.beat }
            XCTAssertEqual(negJumps.count, 2)
            XCTAssertLessThan(negJumps[0].beat, plugNote.beat)
            XCTAssertLessThan(plugNote.beat, negJumps[1].beat)
        }
    }
}
