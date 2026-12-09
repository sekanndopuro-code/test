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
}
