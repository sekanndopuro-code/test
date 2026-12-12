import XCTest
@testable import MalodySlideEditor

final class TraceWipeTests: XCTestCase {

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

    // MARK: - 1. 基本変換（単一 BPM）

    func testCommitPlacesTraceWipesBeforeMinus3500AndMatchesVisualPosition() throws {
        let normal = Note(beat: Beat(8, 0, 1), x: 128, w: 64, type: nil)
        let trace1 = Note(beat: Beat(4, 0, 1), x: 64, w: 48, type: 4)
        let trace2 = Note(beat: Beat(16, 1, 2), x: 192, w: 64, type: 4)

        let editing = makeChart(notes: [normal, trace1, trace2])
        let locked: Set<NoteID> = [normal.id]

        let committed = TraceWipeConverter.commit(editingChart: editing, lockedNoteIDs: locked)

        // +jump / -jump ペアがちょうど 1 組生成される
        let jumps = committed.effects.filter { $0.kind == .jump }.sorted { $0.beat < $1.beat }
        XCTAssertEqual(jumps.count, 2)
        XCTAssertGreaterThan(jumps[0].value, 0)
        XCTAssertEqual(jumps[0].value + jumps[1].value, 0, accuracy: 1e-6)

        let tm = TimeMap(committed.times)
        XCTAssertLessThan(tm.sec(atBeat: jumps[1].beat.value), -2.0)

        // SlideChart 上で視覚位置 P が目標と一致し、startMs <= -3500ms に収まる
        let slide = try MalodyChart.make(from: committed).slide
        let wipes = slide.notes.filter { $0.isType4 }
        XCTAssertEqual(wipes.count, 2)

        for w in wipes {
            XCTAssertLessThanOrEqual(Double(w.startMs), -3500.0 + 1.0)
        }
        XCTAssertEqual(wipes[0].pStart, slide.pNow(tm.sec(atBeat: 4.0) * 1000.0), accuracy: 2.0)
        XCTAssertEqual(wipes[1].pStart, slide.pNow(tm.sec(atBeat: 16.5) * 1000.0), accuracy: 2.0)

        // 通常ノーツは元の拍・位置をそのまま維持
        let normals = slide.notes.filter { $0.isNormal }
        XCTAssertEqual(normals.count, 1)
        XCTAssertEqual(normals[0].startMs, 4000)
        XCTAssertEqual(normals[0].pStart, slide.pNow(4000.0), accuracy: 1.0)
    }

    // MARK: - 2. BPM変化・scroll・jump 混在譜面での視覚位置一致

    func testCommitWithBPMScrollAndJumpMatchesVisualPosition() throws {
        let times = [
            TimePoint(beat: .zero, bpm: 120),
            TimePoint(beat: Beat(8, 0, 1), bpm: 180)
        ]
        let effects = [
            EffectPoint(beat: Beat(4, 0, 1), kind: .scroll, value: 0.5),
            EffectPoint(beat: Beat(8, 0, 1), kind: .scroll, value: 1.5),
            EffectPoint(beat: Beat(12, 0, 1), kind: .jump, value: 1000)
        ]
        let normal = Note(beat: Beat(20, 0, 1), x: 100, w: 64, type: nil)
        let trace = Note(beat: Beat(16, 0, 1), x: 150, w: 48, type: 4)

        let editing = makeChart(times: times, notes: [normal, trace], effects: effects)
        let committed = TraceWipeConverter.commit(editingChart: editing, lockedNoteIDs: [normal.id])

        let slide = try MalodyChart.make(from: committed).slide
        let tm = TimeMap(committed.times)
        let targetMs = tm.sec(atBeat: 16.0) * 1000.0

        let wipe = try XCTUnwrap(slide.notes.first(where: { $0.isType4 }))
        XCTAssertLessThanOrEqual(Double(wipe.startMs), -3500.0 + 1.0)
        XCTAssertEqual(wipe.pStart, slide.pNow(targetMs), accuracy: 2.5)
    }

    // MARK: - 3. 再編集ラウンドトリップ（jump 重複なし / 全削除で jump 除去）

    func testExtractAndRecommitDoesNotDuplicateJumps() throws {
        let normal = Note(beat: Beat(8, 0, 1), x: 128, w: 64, type: nil)
        let trace1 = Note(beat: Beat(6, 1, 4), x: 80, w: 48, type: 4)

        let firstCommit = TraceWipeConverter.commit(
            editingChart: makeChart(notes: [normal, trace1]),
            lockedNoteIDs: [normal.id]
        )

        // 再編集: 曲中の元の拍へ戻り、古い jump ペアが除去される
        let extracted = TraceWipeConverter.extractForEditing(from: firstCommit)
        XCTAssertEqual(extracted.restoredCount, 1)
        XCTAssertEqual(extracted.lockedNoteIDs, [normal.id])
        XCTAssertTrue(extracted.editingChart.effects.isEmpty)

        let restoredWipe = try XCTUnwrap(extracted.editingChart.notes.first(where: { $0.isWipe }))
        XCTAssertEqual(restoredWipe.beat.value, 6.25, accuracy: 1e-4)

        // さらに 1 個追加して再変換しても jump ペアは 1 組のまま
        var nextEdit = extracted.editingChart
        nextEdit.notes.append(Note(beat: Beat(12, 0, 1), x: 200, w: 64, type: 4))
        let secondCommit = TraceWipeConverter.commit(editingChart: nextEdit, lockedNoteIDs: extracted.lockedNoteIDs)
        XCTAssertEqual(secondCommit.effects.filter { $0.kind == .jump }.count, 2)

        // 全削除して再変換すると jump ペアも消える
        var emptyEdit = extracted.editingChart
        emptyEdit.notes.removeAll { !extracted.lockedNoteIDs.contains($0.id) }
        let clearedCommit = TraceWipeConverter.commit(editingChart: emptyEdit, lockedNoteIDs: extracted.lockedNoteIDs)
        XCTAssertTrue(clearedCommit.effects.isEmpty)
        XCTAssertEqual(clearedCommit.notes.count, 1)
    }

    // MARK: - 4. テストプレイ: 途中再生 & オートプレイでのトレースワイプ挙動

    func testTestPlayMidSongAndAutoPlayForTraceWipe() throws {
        let normal = Note(beat: Beat(16, 0, 1), x: 128, w: 64, type: nil)
        let trace = Note(beat: Beat(12, 0, 1), x: 64, w: 48, type: 4)
        let committed = TraceWipeConverter.commit(
            editingChart: makeChart(notes: [normal, trace]),
            lockedNoteIDs: [normal.id]
        )
        let slide = try MalodyChart.make(from: committed).slide
        let engine = SlideEngine(chart: slide)

        // 途中位置 (2000ms = 4拍) から開始しても、12拍に降る予定のトレースワイプは skipped にならない
        engine.reset(startAtMs: 2000)
        let wipe = try XCTUnwrap(slide.notes.first(where: { $0.isType4 }))
        XCTAssertFalse(wipe.skipped)
        XCTAssertTrue(wipe.judged)

        // 最初からオートプレイで再生しても、-2170ms 未満のトレースワイプはコンボを増やさない
        engine.reset(startAtMs: nil)
        engine.setAutoPlay(true)
        engine.update(now: -2000.0)
        XCTAssertEqual(engine.score.combo, 0)
        XCTAssertTrue(wipe.judged)
        XCTAssertFalse(wipe.hit)
    }

    // MARK: - 5. EditorState 統合テスト: 2本/3本指 Undo/Redo & セッション単位 Undo

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "msd.tracewipe.test.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        addTeardownBlock {
            ud.removePersistentDomain(forName: suite)
        }
        return ud
    }

    private func makeTempMCURL() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir.appendingPathComponent("test.mc")
    }

    @MainActor
    private func makeEditorState(notes: [Note] = [], times: [TimePoint] = [TimePoint(beat: .zero, bpm: 120)]) -> EditorState {
        let chart = makeChart(times: times, notes: notes)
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

    @MainActor
    func testMultiFingerUndoRedoInTraceWipeMode() {
        let baseTap = Note(beat: Beat(4, 0, 1), x: 128, w: 64, type: nil)
        let state = makeEditorState(notes: [baseTap])
        state.twoFingerUndoRedo = true

        state.enterTraceWipeMode()
        XCTAssertTrue(state.traceWipeMode)
        XCTAssertTrue(state.multiFingerTapEnabled, "トレースモード中は 2本/3本指 Undo/Redo が有効であること")

        state.addNote(Note(beat: Beat(4, 0, 1), x: 64, w: 48, type: 4))
        state.addNote(Note(beat: Beat(6, 0, 1), x: 192, w: 48, type: 4))
        XCTAssertEqual(state.chart.notes.count, 3)
        XCTAssertEqual(state.undoCount, 2)

        // 2本指タップ = Undo
        state.multiFingerTapped(fingers: 2)
        XCTAssertEqual(state.chart.notes.count, 2)
        XCTAssertEqual(state.undoCount, 1)
        XCTAssertEqual(state.redoCount, 1)

        // 3本指タップ = Redo
        state.multiFingerTapped(fingers: 3)
        XCTAssertEqual(state.chart.notes.count, 3)
        XCTAssertEqual(state.undoCount, 2)
        XCTAssertEqual(state.redoCount, 0)

        // 終了後はモード全体の編集が 1 回分の Undo にまとまる
        state.leaveTraceWipeMode()
        XCTAssertFalse(state.traceWipeMode)
        XCTAssertEqual(state.chart.effects.filter { $0.kind == .jump }.count, 2)
        XCTAssertEqual(state.undoCount, 1)

        state.undo()
        XCTAssertEqual(state.chart.notes.count, 1)
        XCTAssertTrue(state.chart.effects.isEmpty)
    }

    // MARK: - 6. Time range / Lasso 選択 → コピー → ペースト → 反転の全数維持

    @MainActor
    func testTimeRangeAndLassoCopyPasteFlipInTraceWipeMode() throws {
        let lockedTap = Note(beat: Beat(5, 0, 1), x: 128, w: 64, type: nil)
        let state = makeEditorState(notes: [lockedTap])
        state.enterTraceWipeMode()

        // 4 個のワイプを配置
        let xs = [40, 60, 80, 100]
        for (idx, x) in xs.enumerated() {
            state.addNote(Note(beat: Beat(4 + idx, 0, 1), x: x, w: 48, type: 4))
        }
        XCTAssertEqual(state.chart.notes.filter { !$0.isSlide && $0.isWipe }.count, 4)

        // Time range で 4〜7 拍を選択（ロック中のタップは選ばれない）
        state.selectNotes(lo: Beat(4, 0, 1), hi: Beat(7, 0, 1))
        XCTAssertEqual(state.selectedIDs.count, 4)
        XCTAssertFalse(state.selectedIDs.contains(lockedTap.id))

        // Copy → Paste → Flip
        state.copySelection()
        XCTAssertEqual(state.clip.count, 4)
        state.setViewBeat(4.0)
        state.paste()
        XCTAssertEqual(state.selectedIDs.count, 4)
        XCTAssertEqual(state.chart.notes.filter { $0.isWipe }.count, 8)

        state.flipHorizontal()
        let pastedNotes = state.chart.notes.filter { state.selectedIDs.contains($0.id) }
        XCTAssertEqual(pastedNotes.count, 4)
        for n in pastedNotes {
            XCTAssertGreaterThan(n.x, 128, "反転後のペースト済みワイプはすべて右半分へ移ること")
        }

        // Lasso で 4〜7 拍の 8 個すべてを囲んで Copy → Paste
        state.selectedIDs = []
        state.setViewBeat(4.0)
        let g = state.geo(CGSize(width: 400, height: 800))
        let topY = g.py(8.0)
        let botY = g.py(3.0)
        let poly = [
            CGPoint(x: 0, y: botY),
            CGPoint(x: 400, y: botY),
            CGPoint(x: 400, y: topY),
            CGPoint(x: 0, y: topY)
        ]
        state.selectInLasso(poly, g: g)
        XCTAssertEqual(state.selectedIDs.count, 8)
        XCTAssertFalse(state.selectedIDs.contains(lockedTap.id))

        state.copySelection()
        state.setViewBeat(10.0)
        state.paste()
        XCTAssertEqual(state.selectedIDs.count, 8)
        XCTAssertEqual(state.chart.notes.filter { $0.isWipe }.count, 16)

        // 終了 → 再突入しても 16 個すべて復元される
        state.leaveTraceWipeMode()
        XCTAssertEqual(state.chart.notes.filter { $0.isWipe }.count, 16)
        state.enterTraceWipeMode()
        XCTAssertEqual(state.chart.notes.filter { !state.isNoteLocked($0.id) && $0.isWipe }.count, 16)
        XCTAssertTrue(state.isNoteLocked(lockedTap.id))
    }

    // MARK: - 7. ロック中ノーツ保護（移動・幅・はみ出し修正・プラグイン隔離）

    @MainActor
    func testLockedNotesProtectedAcrossToolsAndPlugins() {
        // 枠からはみ出した通常ノーツを用意
        let lockedOverflow = Note(beat: Beat(4, 0, 1), x: 2, w: 64, type: nil)
        let state = makeEditorState(notes: [lockedOverflow])
        state.enterTraceWipeMode()
        XCTAssertTrue(state.isNoteLocked(lockedOverflow.id))

        // はみ出し検出・修正がロックノーツを触らないこと
        XCTAssertEqual(state.overflowNotes().count, 0)
        state.fixOverflowNotes()
        XCTAssertEqual(state.chart.notes.first(where: { $0.id == lockedOverflow.id })?.x, 2)

        // 誤って selectedIDs に混入しても widthSlider / removeSelected がロックノーツを触らないこと
        state.selectedIDs = [lockedOverflow.id]
        state.widthSliderBegan()
        XCTAssertTrue(state.widthTargets.isEmpty)
        state.removeSelected()
        XCTAssertEqual(state.chart.notes.count, 1)

        // PluginBridge スナップショットがロックノーツを隔離・保護すること
        let bridge = PluginBridge(state: state, pluginName: "TraceWipeTest")
        bridge.captureSnapshot()
        XCTAssertEqual(bridge.snap?.chart.notes.count, 0)
        XCTAssertEqual(bridge.snap?.preservedLockedNotes.count, 1)
        bridge.snap?.chart.notes.append(Note(beat: Beat(8, 0, 1), x: 128, w: 48, type: 4))
        bridge.dirty = true
        bridge.flushMain()
        XCTAssertEqual(state.chart.notes.count, 2)
        XCTAssertNotNil(state.chart.notes.first(where: { $0.id == lockedOverflow.id }))
    }

    // MARK: - 8. 先頭 timing に delay がある譜面でのラウンドトリップ

    func testRoundTripWithNonZeroTimingDelay() throws {
        let t0 = TimePoint(beat: .zero, bpm: 120, extra: ["delay": .double(350)])
        let normal = Note(beat: Beat(8, 0, 1), x: 128, w: 64, type: nil)
        let trace = Note(beat: Beat(6, 1, 2), x: 96, w: 48, type: 4)
        let editing = makeChart(times: [t0], notes: [normal, trace])

        let committed = TraceWipeConverter.commit(editingChart: editing, lockedNoteIDs: [normal.id])
        let extracted = TraceWipeConverter.extractForEditing(from: committed)
        XCTAssertEqual(extracted.restoredCount, 1)
        let restored = try XCTUnwrap(extracted.editingChart.notes.first(where: { $0.isWipe }))
        XCTAssertEqual(restored.beat.value, 6.5, accuracy: 1e-4)
    }

    // MARK: - 9. エディタ再生のノーツ SE は本体ノーツのみ鳴らし、トレースwipeは鳴らさない

    @MainActor
    func testEditorKeySoundsPlayBaseChartOnlyAndMuteTraceWipes() {
        let baseTap = Note(beat: Beat(4, 0, 1), x: 128, w: 64, type: nil)       // 2.0s (BPM 120)
        let baseWipe = Note(beat: Beat(8, 0, 1), x: 192, w: 48, type: 4)        // 4.0s (通常ワイプ)
        let state = makeEditorState(notes: [baseTap, baseWipe])

        // トレースモードへ入り、曲中の 6 拍目 (3.0s) と 4 拍目同時 (2.0s) にトレースwipeを追加
        state.enterTraceWipeMode()
        state.addNote(Note(beat: Beat(6, 0, 1), x: 64, w: 48, type: 4))
        state.addNote(Note(beat: Beat(4, 0, 1), x: 256, w: 48, type: 4))

        // トレースモード中: 本体ノーツ (2.0s, 4.0s) だけが鳴り、トレースwipe (3.0s) や同時押し加算は入らない
        let inMode = state.editorKeySoundEvents()
        XCTAssertEqual(inMode.times.count, 2)
        XCTAssertEqual(inMode.times[0], 2.0, accuracy: 1e-4)
        XCTAssertEqual(inMode.times[1], 4.0, accuracy: 1e-4)
        XCTAssertEqual(inMode.counts, [1, 1])

        // トレースモード終了後: マイナス側へ退避されたトレースwipeは鳴らず、本体ノーツ (通常ワイプ含む) だけが鳴る
        state.leaveTraceWipeMode()
        let afterLeave = state.editorKeySoundEvents()
        XCTAssertEqual(afterLeave.times.count, 2)
        XCTAssertEqual(afterLeave.times[0], 2.0, accuracy: 1e-4)
        XCTAssertEqual(afterLeave.times[1], 4.0, accuracy: 1e-4)
        XCTAssertEqual(afterLeave.counts, [1, 1])
    }

    // MARK: - 10. 負拍ベースノーツ・負拍トレースワイプの境界保護 (#1)

    func testCommitAndExtractRespectNegativeBeatBaseNotesAndNegativeTraceWipe() throws {
        // BPM 120: 1拍 = 500ms。-6拍 = -3000ms、スライド seg 先端 -8拍 = -4000ms
        let negTap = Note(beat: Beat(-6, 0, 1), x: 64, w: 48, type: nil)
        let negSlide = Note(
            beat: Beat(-2, 0, 1),
            x: 128,
            w: 48,
            type: nil,
            segs: [Seg(beat: Beat(-6, 0, 1), x: 32)]
        )
        let tracePos = Note(beat: Beat(4, 0, 1), x: 80, w: 48, type: 4)
        let traceNeg = Note(beat: Beat(-5, 0, 1), x: 180, w: 48, type: 4) // -2500ms

        let editing = makeChart(notes: [negTap, negSlide, tracePos, traceNeg])
        let locked: Set<NoteID> = [negTap.id, negSlide.id]

        let committed = TraceWipeConverter.commit(editingChart: editing, lockedNoteIDs: locked)
        let tm = TimeMap(committed.times)
        let jumps = committed.effects.filter { $0.kind == .jump }.sorted { $0.beat < $1.beat }
        XCTAssertEqual(jumps.count, 2)
        // -jump は負拍ベースノーツ・seg 最先頭 (-4000ms) より厳密に手前であること
        XCTAssertLessThan(tm.sec(atBeat: jumps[1].beat.value) * 1000.0, -4000.0)

        let baseOnlySlide = try MalodyChart.make(from: makeChart(notes: [negTap, negSlide])).slide
        let committedSlide = try MalodyChart.make(from: committed).slide

        let baseNormals = baseOnlySlide.notes.filter { !$0.isType4 }.sorted { $0.startMs < $1.startMs }
        let committedNormals = committedSlide.notes.filter { !$0.isType4 }.sorted { $0.startMs < $1.startMs }
        XCTAssertEqual(baseNormals.count, committedNormals.count)
        for (b, c) in zip(baseNormals, committedNormals) {
            XCTAssertEqual(b.startMs, c.startMs)
            XCTAssertEqual(b.pStart, c.pStart, accuracy: 1.0)
        }

        // ヒント無しでも負拍 (-5拍 = -2500ms) と正拍 (4拍) がどちらも元位置へ復元されること
        let extracted = TraceWipeConverter.extractForEditing(from: committed)
        XCTAssertEqual(extracted.restoredCount, 2)
        let restoredBeats = extracted.editingChart.notes
            .filter { !extracted.lockedNoteIDs.contains($0.id) }
            .map { $0.beat.value }
            .sorted()
        XCTAssertEqual(restoredBeats.count, 2)
        XCTAssertEqual(restoredBeats[0], -5.0, accuracy: 1e-4)
        XCTAssertEqual(restoredBeats[1], 4.0, accuracy: 1e-4)
    }

    // MARK: - 11. トレースモード中の外部変更検知と競合上書き時のコミット保証 (#2)

    @MainActor
    func testExternalChangeAndConflictProtectionInTraceWipeMode() throws {
        let baseTap = Note(beat: Beat(4, 0, 1), x: 128, w: 64, type: nil)
        let state = makeEditorState(notes: [baseTap])

        // 既に diskConflict がある状態ではトレースモードへ入れないこと
        state.document.diskConflict = true
        state.enterTraceWipeMode()
        XCTAssertFalse(state.traceWipeMode)
        state.document.diskConflict = false

        // トレースモードへ入ってワイプを追加（suppressAutoSave 中でも未保存編集あり）
        state.enterTraceWipeMode()
        XCTAssertTrue(state.traceWipeMode)
        state.addNote(Note(beat: Beat(8, 0, 1), x: 96, w: 48, type: 4))
        XCTAssertEqual(state.undoCount, 1)

        // 外部変更が来ても編集内容を吹き飛ばさず diskConflict になること
        let externalChart = makeChart(notes: [Note(beat: Beat(2, 0, 1), x: 64, w: 48, type: nil)])
        let externalData = try externalChart.serialized()
        try externalData.write(to: state.document.mcURL, options: .atomic)
        state.handleExternalChange(diskData: externalData)
        XCTAssertTrue(state.document.diskConflict)
        XCTAssertTrue(state.traceWipeMode)
        XCTAssertEqual(state.chart.notes.count, 2)

        // 上書き解決すると一時盤面ではなくコミット済み譜面 (+jump/-jump 付き) が書き出されること
        state.resolveConflictOverwrite()
        XCTAssertFalse(state.traceWipeMode)
        XCTAssertFalse(state.document.diskConflict)
        let written = try Data(contentsOf: state.document.mcURL)
        let parsed = try ChartData.parse(written)
        XCTAssertEqual(parsed.effects.filter { $0.kind == .jump }.count, 2)
        let savedWipe = try XCTUnwrap(parsed.notes.first(where: { $0.isWipe }))
        let tm = TimeMap(parsed.times)
        XCTAssertLessThan(tm.sec(atBeat: savedWipe.beat.value) * 1000.0, -3499.0)
    }

    // MARK: - 12. トレースモード中の非ワイプ Paste / Wipe to Slide / プラグイン隔離 (#3)

    @MainActor
    func testTraceWipeModeBlocksNonWipePasteWipeToSlideAndPluginMutations() {
        let baseTap = Note(beat: Beat(2, 0, 1), x: 64, w: 48, type: nil)
        let baseWipe = Note(beat: Beat(4, 0, 1), x: 128, w: 48, type: 4)
        let state = makeEditorState(notes: [baseTap, baseWipe])

        // 通常モードで Tap + Wipe をクリップボードへコピー
        state.selectedIDs = [baseTap.id, baseWipe.id]
        state.copySelection()
        XCTAssertEqual(state.clip.count, 2)

        // トレースモードへ入って Paste → ワイプのみ貼り付けられ、タップは混入しない
        state.enterTraceWipeMode()
        state.setViewBeat(8.0)
        state.paste()
        let unlockedNotes = state.chart.notes.filter { !state.isNoteLocked($0.id) }
        XCTAssertEqual(unlockedNotes.count, 1)
        XCTAssertTrue(unlockedNotes[0].isWipe && !unlockedNotes[0].isSlide)

        // もう 1 個ワイプを足して Wipe to Slide を呼んでも拒否される
        state.addNote(Note(beat: Beat(10, 0, 1), x: 160, w: 48, type: 4))
        let unlockedIDs = Set(state.chart.notes.filter { !state.isNoteLocked($0.id) }.map(\.id))
        state.selectedIDs = unlockedIDs
        state.wipeToSlide()
        XCTAssertEqual(state.chart.notes.filter { $0.isSlide }.count, 0)

        // PluginBridge 経由で times/effects 変更・非ワイプ追加を試みても保護される
        let origTimes = state.chart.times
        let origEffects = state.chart.effects
        let bridge = PluginBridge(state: state, pluginName: "TraceWipeIsolationTest")
        bridge.captureSnapshot()
        bridge.snap?.chart.times.append(TimePoint(beat: Beat(16, 0, 1), bpm: 240))
        bridge.snap?.chart.effects.append(EffectPoint(beat: Beat(4, 0, 1), kind: .scroll, value: 2.0))
        bridge.snap?.chart.notes.append(Note(beat: Beat(12, 0, 1), x: 80, w: 48, type: nil))
        bridge.snap?.chart.notes.append(Note(beat: Beat(14, 0, 1), x: 96, w: 48, type: nil, segs: [Seg(beat: Beat(2, 0, 1), x: 16)]))
        bridge.snap?.chart.notes.append(Note(beat: Beat(16, 0, 1), x: 200, w: 48, type: 4))
        bridge.dirty = true
        bridge.flushMain()

        XCTAssertEqual(state.chart.times.map(\.id), origTimes.map(\.id))
        XCTAssertEqual(state.chart.effects.map(\.id), origEffects.map(\.id))
        let unlockedAfterPlugin = state.chart.notes.filter { !state.isNoteLocked($0.id) }
        XCTAssertTrue(unlockedAfterPlugin.allSatisfy { $0.isWipe && !$0.isSlide })
        XCTAssertEqual(unlockedAfterPlugin.count, 3)
    }

    // MARK: - 13. 逆走 (scroll < 0)・停止 (scroll == 0) 区間のヒント復元とフォールバック検知 (#9)

    @MainActor
    func testNonMonotoneScrollAndStopRegionRoundTripWithHintsAndAmbiguousFallback() throws {
        // 0..8拍: scroll=1, 8..16拍: scroll=-1 (逆走), 16..20拍: scroll=1, 20..24拍: scroll=0 (停止), 24..: scroll=1
        let effects = [
            EffectPoint(beat: Beat(8, 0, 1), kind: .scroll, value: -1.0),
            EffectPoint(beat: Beat(16, 0, 1), kind: .scroll, value: 1.0),
            EffectPoint(beat: Beat(20, 0, 1), kind: .scroll, value: 0.0),
            EffectPoint(beat: Beat(24, 0, 1), kind: .scroll, value: 1.0)
        ]
        let normal = Note(beat: Beat(4, 0, 1), x: 128, w: 64, type: nil)
        let reverseWipe = Note(beat: Beat(12, 0, 1), x: 64, w: 48, type: 4)
        let stopWipe = Note(beat: Beat(22, 0, 1), x: 192, w: 48, type: 4)

        let editing = makeChart(notes: [normal, reverseWipe, stopWipe], effects: effects)
        let committed = TraceWipeConverter.commitWithHints(editingChart: editing, lockedNoteIDs: [normal.id])
        XCTAssertEqual(committed.hints.count, 2)

        // ヒントあり: 逆走区間 (12拍) と停止区間中央 (22拍) がワープせず完全復元される
        let withHints = TraceWipeConverter.extractForEditing(from: committed.chart, hints: committed.hints)
        XCTAssertEqual(withHints.restoredCount, 2)
        XCTAssertEqual(withHints.ambiguousCount, 0)
        let restoredBeats = withHints.editingChart.notes
            .filter { !withHints.lockedNoteIDs.contains($0.id) }
            .map { $0.beat.value }
            .sorted()
        XCTAssertEqual(restoredBeats, [12.0, 22.0])

        // ヒントなし: 複数候補・停止区間として ambiguousCount == 2 が報告される
        let withoutHints = TraceWipeConverter.extractForEditing(from: committed.chart, hints: [])
        XCTAssertEqual(withoutHints.restoredCount, 2)
        XCTAssertEqual(withoutHints.ambiguousCount, 2)

        // EditorState の実運用ラウンドトリップでもサイドカー経由で 12拍・22拍が維持される
        let state = EditorState(
            chart: makeChart(notes: [normal], effects: effects),
            mcURL: makeTempMCURL(),
            mcName: "nonmonotone.mc",
            song: nil,
            oggURL: nil,
            oggFileName: "",
            bgURL: nil,
            bgFileName: "",
            defaults: makeIsolatedDefaults()
        )
        addTeardownBlock {
            TraceWipePersistence.delete(for: state.document.mcURL)
        }
        state.enterTraceWipeMode()
        state.addNote(Note(beat: Beat(12, 0, 1), x: 64, w: 48, type: 4))
        state.addNote(Note(beat: Beat(22, 0, 1), x: 192, w: 48, type: 4))
        state.leaveTraceWipeMode()

        state.enterTraceWipeMode()
        let reopenedBeats = state.chart.notes
            .filter { !state.isNoteLocked($0.id) }
            .map { $0.beat.value }
            .sorted()
        XCTAssertEqual(reopenedBeats, [12.0, 22.0])
    }
}
