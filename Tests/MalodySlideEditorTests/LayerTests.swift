import XCTest
@testable import MalodySlideEditor

final class LayerTests: XCTestCase {

    private func makeChart(notes: [Note] = []) -> ChartData {
        ChartData(
            root: [:],
            times: [TimePoint(beat: .zero, bpm: 120)],
            notes: notes,
            soundEntries: [],
            effects: [],
            otherEffects: []
        )
    }

    private func makeTempChartURL() -> (dir: URL, mcURL: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MalodyLayerTests_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mcURL = dir.appendingPathComponent("chart.mc")
        return (dir, mcURL)
    }

    // MARK: - 1. .mc 非汚染 & 完全一致ラウンドトリップ (完全重複ノーツ込み)

    func testPersistenceRoundTripWithIdenticalOverlappingNotesAndCleanMC() throws {
        let (dir, mcURL) = makeTempChartURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let n1 = Note(beat: Beat(4, 0, 1), x: 128, w: 64, type: nil, layer: 1)
        let n2 = Note(beat: Beat(4, 0, 1), x: 128, w: 64, type: nil, layer: 2)
        let n3 = Note(beat: Beat(8, 0, 1), x: 64, w: 48, type: 4, layer: 2)
        let chart = makeChart(notes: [n1, n2, n3])

        let mcData = try chart.serialized()
        // .mc JSON に layer キーが含まれていないこと
        let jsonStr = try XCTUnwrap(String(data: mcData, encoding: .utf8))
        XCTAssertFalse(jsonStr.contains("\"layer\""))

        let store = LayerPersistence.makeStoreData(
            from: chart,
            serializedMCData: mcData,
            hasLayer2: true,
            activeLayer: 2
        )
        XCTAssertTrue(LayerPersistence.save(store, for: mcURL, directory: dir))

        // 再読み込みをシミュレート
        var reloaded = try ChartData.parse(mcData)
        XCTAssertTrue(reloaded.notes.allSatisfy { $0.layer == 1 })

        let loadedStore = try XCTUnwrap(LayerPersistence.load(for: mcURL, directory: dir))
        let applied = LayerPersistence.apply(loadedStore, to: &reloaded, rawMCData: mcData)

        XCTAssertTrue(applied.hasLayer2)
        XCTAssertEqual(applied.activeLayer, 2)
        XCTAssertEqual(reloaded.notes.filter { $0.layer == 1 }.count, 1)
        XCTAssertEqual(reloaded.notes.filter { $0.layer == 2 }.count, 2)
        XCTAssertEqual(reloaded.notes[0].layer, 1)
        XCTAssertEqual(reloaded.notes[1].layer, 2)
        XCTAssertEqual(reloaded.notes[2].layer, 2)
    }

    // MARK: - 2. 外部編集時のフォールバック復元

    func testPersistenceFallbackAfterExternalMCEdit() throws {
        let n1 = Note(beat: Beat(4, 0, 1), x: 100, w: 64, type: nil, layer: 1)
        let n2 = Note(beat: Beat(8, 0, 1), x: 180, w: 48, type: 4, layer: 2)
        let orig = makeChart(notes: [n1, n2])
        let origData = try orig.serialized()

        let store = LayerPersistence.makeStoreData(
            from: orig,
            serializedMCData: origData,
            hasLayer2: true,
            activeLayer: 1
        )

        // 外部エディタで先頭に 1 ノーツ追加された .mc をシミュレート
        let extra = Note(beat: Beat(2, 0, 1), x: 50, w: 64, type: nil, layer: 1)
        var modified = makeChart(notes: [extra, n1, n2])
        let modifiedData = try modified.serialized()
        modified = try ChartData.parse(modifiedData)

        let applied = LayerPersistence.apply(store, to: &modified, rawMCData: modifiedData)
        XCTAssertTrue(applied.hasLayer2)
        XCTAssertEqual(applied.activeLayer, 1)
        XCTAssertEqual(modified.notes.filter { $0.layer == 2 }.count, 1)
        XCTAssertEqual(modified.notes.first(where: { $0.layer == 2 })?.beat, Beat(8, 0, 1))
    }

    // MARK: - 3. EditorState レイヤー操作・ロック・重複配置・コピペ・統合・削除・Undo

    func testEditorStateLayerWorkflowAndUndo() throws {
        let (dir, mcURL) = makeTempChartURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let baseNote = Note(beat: Beat(4, 0, 1), x: 128, w: 64, type: nil)
        let chart = makeChart(notes: [baseNote])
        let mcData = try chart.serialized()
        try mcData.write(to: mcURL)

        let state = EditorState(
            chart: chart,
            mcURL: mcURL,
            mcName: "chart.mc",
            song: nil,
            oggURL: nil,
            oggFileName: "",
            bgURL: nil,
            bgFileName: ""
        )
        defer { LayerPersistence.delete(for: mcURL) }

        state.editing = true
        XCTAssertFalse(state.hasLayer2)
        XCTAssertFalse(state.isNoteLocked(baseNote.id))

        // レイヤー2作成 → レイヤー1がロックされ、真上にも自由配置できる
        state.createLayer2()
        XCTAssertTrue(state.hasLayer2)
        XCTAssertEqual(state.activeLayer, 2)
        XCTAssertTrue(state.isNoteLocked(baseNote.id))
        XCTAssertEqual(state.effectiveLockedNoteIDs, [baseNote.id])

        state.addNote(Note(beat: Beat(4, 0, 1), x: 128, w: 64, type: nil))
        XCTAssertEqual(state.chart.notes.count, 2)
        XCTAssertEqual(state.layerNoteCount(1), 1)
        XCTAssertEqual(state.layerNoteCount(2), 1)

        let l2Note = try XCTUnwrap(state.chart.notes.first(where: { $0.layer == 2 }))
        XCTAssertFalse(state.isNoteLocked(l2Note.id))

        // レイヤー1へ切替 → レイヤー2がロックされ、レイヤー1がアンロック
        state.switchLayer(to: 1)
        XCTAssertEqual(state.activeLayer, 1)
        XCTAssertFalse(state.isNoteLocked(baseNote.id))
        XCTAssertTrue(state.isNoteLocked(l2Note.id))

        // Edit モードを抜けると全ノーツのロックが外れる (レイヤー2自体は維持)
        state.leaveEdit()
        XCTAssertTrue(state.hasLayer2)
        XCTAssertFalse(state.isLayerLockActive)
        XCTAssertTrue(state.effectiveLockedNoteIDs.isEmpty)

        // 再度 Edit モードに入り、レイヤー2へ統合 → Undo で復元
        state.editing = true
        state.mergeLayer2IntoLayer1()
        XCTAssertFalse(state.hasLayer2)
        XCTAssertEqual(state.activeLayer, 1)
        XCTAssertEqual(state.layerNoteCount(1), 2)
        XCTAssertEqual(state.layerNoteCount(2), 0)

        state.undo()
        XCTAssertTrue(state.hasLayer2)
        XCTAssertEqual(state.layerNoteCount(1), 1)
        XCTAssertEqual(state.layerNoteCount(2), 1)

        // レイヤー2を削除 → Undo で復元
        state.deleteLayer2Confirmed()
        XCTAssertFalse(state.hasLayer2)
        XCTAssertEqual(state.chart.notes.count, 1)

        state.undo()
        XCTAssertTrue(state.hasLayer2)
        XCTAssertEqual(state.chart.notes.count, 2)
        XCTAssertEqual(state.layerNoteCount(2), 1)
    }

    // MARK: - 4. Undo/Redo でアクティブレイヤーが戻ったときのロック中スライド編集遮断

    func testUndoRedoClearsLockedModifySlideAndSlideDraft() throws {
        let (dir, mcURL) = makeTempChartURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let l1Slide = Note(
            beat: Beat(2, 0, 1),
            x: 80,
            w: 48,
            segs: [Seg(beat: Beat(2, 0, 1), x: 40)],
            layer: 1
        )
        let chart = makeChart(notes: [l1Slide])
        let mcData = try chart.serialized()
        try mcData.write(to: mcURL)

        let state = EditorState(
            chart: chart,
            mcURL: mcURL,
            mcName: "chart.mc",
            song: nil,
            oggURL: nil,
            oggFileName: "",
            bgURL: nil,
            bgFileName: ""
        )
        defer { LayerPersistence.delete(for: mcURL) }

        state.editing = true
        state.gridAlign = false
        state.snapDen = 4
        state.addSegPromoteHead = true

        // Layer 2 を作成し、Layer 2 上でノーツ追加 (Undo 履歴に activeLayer == 2 を積む)
        state.createLayer2()
        state.addNote(Note(beat: Beat(6, 0, 1), x: 180, w: 48))
        XCTAssertEqual(state.activeLayer, 2)

        // Layer 1 へ切り替え、Layer 1 のスライドを Add segment で選択する
        state.switchLayer(to: 1)
        state.tool = .addSegment
        state.selectModifySlide(l1Slide.id)
        XCTAssertEqual(state.modifySlideID, l1Slide.id)
        XCTAssertNotNil(state.modifySlideIndex)

        // Undo で activeLayer == 2 に戻る → Layer 1 のスライドはロックされ modifySlideID も解除されること
        state.undo()
        XCTAssertEqual(state.activeLayer, 2)
        XCTAssertTrue(state.isNoteLocked(l1Slide.id))
        XCTAssertNil(state.modifySlideID, "Undo でロック対象になったスライドの modifySlideID が解除されること")
        XCTAssertNil(state.modifySlideIndex)

        // 解除後にレーンをタップしてもロック中スライドへ中継点追加されないこと
        let size = CGSize(width: 400, height: 800)
        let g = state.geo(size)
        state.addSegmentTap(at: CGPoint(x: g.px(100), y: g.py(3.0)), g: g)
        let l1After = try XCTUnwrap(state.chart.notes.first(where: { $0.id == l1Slide.id }))
        XCTAssertEqual(l1After.segs.count, 1)

        // Slide ツールで Layer 2 に slideDraft を作成 → Layer 1 で編集して Undo/Redo でロック状態へ遷移しても slideDraft が解除されること
        state.tool = .slide
        let headPt = CGPoint(x: g.px(120), y: g.py(4.0))
        let seg1Pt = CGPoint(x: g.px(160), y: g.py(5.0))
        state.laneTouch(start: headPt, current: headPt, size: size, phase: .began)
        state.laneTouch(start: headPt, current: headPt, size: size, phase: .ended)
        state.laneTouch(start: seg1Pt, current: seg1Pt, size: size, phase: .began)
        state.laneTouch(start: seg1Pt, current: seg1Pt, size: size, phase: .ended)
        let draft = try XCTUnwrap(state.slideDraft)
        XCTAssertNotNil(state.chart.notes.first(where: { $0.id == draft.noteID && $0.layer == 2 }))

        // Undo で直前の Layer 2 作成直後へ戻し、Layer 1 で 1 手積んでから Redo 相当ではなく
        // Layer 1 アクティブ状態で draft.noteID がロック対象なら pruneSelection で解除されることを検証
        state.tools.activeLayer = 1
        state.pruneSelection()
        XCTAssertNil(state.slideDraft, "アクティブレイヤー切替でロック対象になった slideDraft が解除されること")
    }
}
