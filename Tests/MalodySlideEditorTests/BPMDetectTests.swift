import XCTest
@testable import MalodySlideEditor

final class BPMDetectTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("msd-bpmdetect-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func makeTempMCURL() -> URL {
        let dir = makeTempDir()
        let url = dir.appendingPathComponent("test.mc")
        try? Data("{}".utf8).write(to: url)
        return url
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "msd.bpmdetect.test.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        addTeardownBlock {
            ud.removePersistentDomain(forName: suite)
        }
        return ud
    }

    private func makeEditorState(bpm: Double = 120, mcURL: URL? = nil) -> EditorState {
        let url = mcURL ?? makeTempMCURL()
        let chart = ChartData(
            root: [:],
            times: [TimePoint(beat: Beat(0, 0, 1), bpm: bpm)],
            notes: [],
            soundEntries: []
        )
        return EditorState(
            chart: chart,
            mcURL: url,
            mcName: "test.mc",
            song: nil,
            oggURL: nil,
            oggFileName: "",
            bgURL: nil,
            bgFileName: "",
            defaults: makeIsolatedDefaults()
        )
    }

    // MARK: - BPMBeatSpan & Anchor Parser

    func testBeatSpanParsingAndFractions() {
        XCTAssertEqual(BPMBeatSpan.parse("4") ?? -1, 4.0, accuracy: 1e-9)
        XCTAssertEqual(BPMBeatSpan.parse("1") ?? -1, 1.0, accuracy: 1e-9)
        XCTAssertEqual(BPMBeatSpan.parse("1/2") ?? -1, 0.5, accuracy: 1e-9)
        XCTAssertEqual(BPMBeatSpan.parse("3/4") ?? -1, 0.75, accuracy: 1e-9)
        XCTAssertEqual(BPMBeatSpan.parse("1/3") ?? -1, 1.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(BPMBeatSpan.parse("1/8") ?? -1, 0.125, accuracy: 1e-9)
        XCTAssertEqual(BPMBeatSpan.parse("1:1/2") ?? -1, 1.5, accuracy: 1e-9)
        XCTAssertEqual(BPMBeatSpan.parse("0.25") ?? -1, 0.25, accuracy: 1e-9)
        XCTAssertEqual(BPMBeatSpan.parse("１／２") ?? -1, 0.5, accuracy: 1e-9)

        XCTAssertNil(BPMBeatSpan.parse("0"))
        XCTAssertNil(BPMBeatSpan.parse("-1"))
        XCTAssertNil(BPMBeatSpan.parse("0/4"))
        XCTAssertNil(BPMBeatSpan.parse("1/0"))
        XCTAssertNil(BPMBeatSpan.parse("abc"))
    }

    func testBeatSpanExactAdditionAndAnchorParsing() {
        XCTAssertEqual(BPMBeatSpan.add("1/2", to: Beat(32, 0, 1)), Beat(32, 1, 2))
        XCTAssertEqual(BPMBeatSpan.add("1/2", to: Beat(32, 1, 2)), Beat(33, 0, 1))
        XCTAssertEqual(BPMBeatSpan.add("2/3", to: Beat(0, 1, 3)), Beat(1, 0, 1))
        XCTAssertEqual(BPMBeatSpan.add("1:3/4", to: Beat(4, 1, 4)), Beat(6, 0, 1))

        XCTAssertEqual(BPMBeatSpan.parseAnchorBeat("0")?.label, "0:0/1")
        XCTAssertEqual(BPMBeatSpan.parseAnchorBeat("32")?.label, "32:0/1")
        XCTAssertEqual(BPMBeatSpan.parseAnchorBeat("16:1/2")?.label, "16:1/2")
        XCTAssertEqual(BPMBeatSpan.parseAnchorBeat("１６：１／２")?.label, "16:1/2")
        XCTAssertEqual(BPMBeatSpan.parseAnchorBeat("1/4")?.label, "0:1/4")
        XCTAssertNil(BPMBeatSpan.parseAnchorBeat("-4"))
        XCTAssertNil(BPMBeatSpan.parseAnchorBeat("abc"))
    }

    // MARK: - BPMDetectCalculator & Rounding & High-BPM Preview

    func testSnapFirstMarkerToExistingTimeMap() {
        let tm = TimeMap([TimePoint(beat: Beat(0, 0, 1), bpm: 120)]) // 1拍 = 500ms
        let snapped = BPMDetectCalculator.snapFirstMarker(timeSec: 1.98, timeMap: tm, snapDen: 4)
        XCTAssertEqual(snapped.beat, Beat(4, 0, 1))
        XCTAssertEqual(snapped.timeMs, 2000.0, accuracy: 1e-6)
    }

    func testComputeSegmentsWithRoundingAndHighBPMPreview() {
        let m1 = BPMDetectMarker(timeMs: 16_000.0, x: 128, w: 64, beatsFromPrev: "4")
        let m2 = BPMDetectMarker(timeMs: 17_600.0, x: 128, w: 64, beatsFromPrev: "4")   // 4拍 / 1.6s = 150 BPM
        let m3 = BPMDetectMarker(timeMs: 17_850.0, x: 128, w: 64, beatsFromPrev: "1/2") // 0.5拍 / 0.25s = 120 BPM

        let result = BPMDetectCalculator.compute(markers: [m3, m1, m2], anchor: Beat(32, 0, 1))
        XCTAssertEqual(result.ordered.map(\.id), [m1.id, m2.id, m3.id])
        XCTAssertEqual(result.beatsByID[m1.id], Beat(32, 0, 1))
        XCTAssertEqual(result.beatsByID[m2.id], Beat(36, 0, 1))
        XCTAssertEqual(result.beatsByID[m3.id], Beat(36, 1, 2))

        XCTAssertEqual(result.segments.count, 2)
        XCTAssertEqual(result.segments[0].fromBeat, Beat(32, 0, 1))
        XCTAssertEqual(result.segments[0].bpm ?? -1, 150.0, accuracy: 1e-6)
        XCTAssertEqual(result.segments[1].fromBeat, Beat(36, 0, 1))
        XCTAssertEqual(result.segments[1].bpm ?? -1, 120.0, accuracy: 1e-6)

        // 仮グリッド/クリック生成: 150 BPM = 0.4s 間隔
        let preview = result.segments[0].previewBeatTimes(clampedTo: 16.0...17.6)
        XCTAssertEqual(preview.count, 5) // 16.0, 16.4, 16.8, 17.2, 17.6
        XCTAssertEqual(preview[0], 16.0, accuracy: 1e-6)
        XCTAssertEqual(preview[4], 17.6, accuracy: 1e-6)

        // 丸め候補
        XCTAssertEqual(BPMDetectCalculator.roundedCandidate(149.912), BPMRoundedCandidate(value: 150, label: "150"))
        XCTAssertEqual(BPMDetectCalculator.roundedCandidate(150.48), BPMRoundedCandidate(value: 150.5, label: "150.5"))
        XCTAssertNil(BPMDetectCalculator.roundedCandidate(150.0))

        // 512拍上限を超える高BPM・広範囲でも空にならず間引き/上限内出力されること
        let fastSeg = BPMDetectSegment(
            index: 0,
            fromID: m1.id,
            toID: m2.id,
            fromBeat: .zero,
            toBeat: Beat(4, 0, 1),
            fromMs: 0,
            toMs: 133.333,
            spanBeats: 4,
            spanText: "4",
            bpm: 1800
        )
        let strided = fastSeg.previewBeatTimes(clampedTo: 0.0...25.0, maxCount: 512, allowStride: true)
        XCTAssertFalse(strided.isEmpty)
        XCTAssertLessThanOrEqual(strided.count, 512)
        let cappedSE = fastSeg.previewBeatTimes(clampedTo: 0.0...25.0, maxCount: 4096, allowStride: false)
        XCTAssertGreaterThan(cappedSE.count, 512)
    }

    // MARK: - Persistence & Backward Compatibility

    func testPersistenceRoundTripAndLegacyDecode() throws {
        let dir = makeTempDir()
        let chartURL = dir.appendingPathComponent("song_a.mc")
        let store = BPMDetectStoreData(
            anchor: BPMDetectAnchor(Beat(16, 1, 2)),
            markers: [
                BPMDetectMarker(timeMs: 8250.0, x: 100, w: 64, beatsFromPrev: "4"),
                BPMDetectMarker(timeMs: 9850.0, x: 150, w: 80, beatsFromPrev: "3/4")
            ],
            previewClick: true,
            snapFirstMarker: true
        )

        XCTAssertTrue(BPMDetectPersistence.save(store, for: chartURL, directory: dir))
        let loaded = BPMDetectPersistence.load(for: chartURL, directory: dir)
        XCTAssertEqual(loaded, store)

        // 旧形式 JSON（snapFirstMarker キーなし）も壊れず snapFirstMarker == false で復元できること
        let legacyJSON = """
        {
          "version": 1,
          "anchor": { "m": 8, "n": 0, "d": 1 },
          "markers": [
            { "id": "\(UUID().uuidString)", "timeMs": 4000.0, "x": 128, "w": 64, "beatsFromPrev": "4" }
          ],
          "previewClick": false
        }
        """
        let decodedLegacy = try JSONDecoder().decode(BPMDetectStoreData.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.anchor.beat, Beat(8, 0, 1))
        XCTAssertEqual(decodedLegacy.markers.count, 1)
        XCTAssertFalse(decodedLegacy.snapFirstMarker)
    }

    // MARK: - EditorState Integration (Web Parity & Bug Fixes)

    func testSnapFirstMarkerDefaultOffAndPrependAnchorConsistency() {
        let state = makeEditorState(bpm: 120)
        state.enterBPMDetectMode()
        XCTAssertTrue(state.bpmDetectMode)
        XCTAssertFalse(state.bpmDetect.snapFirstMarker)

        // デフォルト OFF（自由配置）: 1.99s はスナップされず 1990ms のまま
        let first = state.addBPMDetectMarker(atSec: 1.99, rawX: 128)
        XCTAssertEqual(first.timeMs, 1990.0, accuracy: 1e-4)
        XCTAssertEqual(state.bpmDetect.anchor.beat, Beat(4, 0, 1))

        // 既存1個目（1990ms）より前（1000ms）に自由配置したとき、anchor が 2:0/1 へ更新され既存Beatと矛盾しないこと
        let earlier = state.addBPMDetectMarker(atSec: 1.0, rawX: 128)
        XCTAssertEqual(earlier.timeMs, 1000.0, accuracy: 1e-4)
        XCTAssertEqual(state.bpmDetect.anchor.beat, Beat(2, 0, 1))

        // クリアして基準スナップ ON に切替
        state.clearAllBPMMarkers()
        state.toggleBPMDetectSnapFirstMarker()
        XCTAssertTrue(state.bpmDetect.snapFirstMarker)

        let snappedFirst = state.addBPMDetectMarker(atSec: 1.99, rawX: 128)
        XCTAssertEqual(snappedFirst.timeMs, 2000.0, accuracy: 1e-4)
        XCTAssertEqual(state.bpmDetect.anchor.beat, Beat(4, 0, 1))
    }

    func testBug1DeleteFirstMarkerPreservesRemainingBeats() {
        let state = makeEditorState(bpm: 120)
        state.enterBPMDetectMode()
        let m1 = state.addBPMDetectMarker(atSec: 2.0, rawX: 128) // anchor 4:0/1
        let m2 = state.addBPMDetectMarker(atSec: 3.6, rawX: 128) // +4拍 -> 8:0/1
        let m3 = state.addBPMDetectMarker(atSec: 5.2, rawX: 128) // +4拍 -> 12:0/1

        XCTAssertEqual(state.bpmDetect.computed().beatsByID[m2.id]?.label, "8:0/1")
        XCTAssertEqual(state.bpmDetect.computed().beatsByID[m3.id]?.label, "12:0/1")

        state.bpmDetect.selectedIDs = [m1.id]
        XCTAssertEqual(state.removeSelectedBPMMarkers(), 1)

        let calc = state.bpmDetect.computed()
        XCTAssertEqual(calc.ordered.map(\.id), [m2.id, m3.id])
        XCTAssertEqual(state.bpmDetect.anchor.beat.label, "8:0/1")
        XCTAssertEqual(calc.beatsByID[m2.id]?.label, "8:0/1")
        XCTAssertEqual(calc.beatsByID[m3.id]?.label, "12:0/1")
    }

    func testBug2And3PinchCancelRestoresTimeAndAnchorWithoutCorruptingHistory() {
        let state = makeEditorState(bpm: 120)
        state.enterBPMDetectMode()
        state.toggleBPMDetectSnapFirstMarker() // ON にして1個目ドラッグで anchor が動く状態にする
        let m1 = state.addBPMDetectMarker(atSec: 2.0, rawX: 128) // 4:0/1 (2000ms)
        let undoBeforeDrag = state.undoCount

        let size = CGSize(width: 400, height: 800)
        let g = state.geo(size)
        let startPt = CGPoint(x: g.px(Double(m1.x)), y: LaneRenderer.barCenterY(lineY: g.py(2.0), isWipe: false, scale: g.noteScale))
        let movedPt = CGPoint(x: startPt.x, y: startPt.y - 120)

        state.laneTouch(start: startPt, current: startPt, size: size, phase: .began)
        state.laneTouch(start: startPt, current: movedPt, size: size, phase: .changed)
        XCTAssertGreaterThan(abs(state.bpmDetect.markers[0].timeMs - 2000.0), 1.0)

        // ピンチ開始でキャンセル -> timeMs・anchor・Undo件数が完全復元
        state.cancelBPMDetectTouchForPinch()
        XCTAssertEqual(state.bpmDetect.markers[0].timeMs, 2000.0, accuracy: 1e-4)
        XCTAssertEqual(state.bpmDetect.anchor.beat.label, "4:0/1")
        XCTAssertEqual(state.undoCount, undoBeforeDrag)
    }

    func testMultiFingerCancelRestoresSelectionAndAvoidsAccidentalPlace() {
        let state = makeEditorState(bpm: 120)
        state.enterBPMDetectMode()
        let m1 = state.addBPMDetectMarker(atSec: 2.0, rawX: 128)
        XCTAssertEqual(state.bpmDetect.selectedIDs, [m1.id])

        // 2本指タップの1本目が空き領域に触れた想定
        let size = CGSize(width: 400, height: 800)
        let emptyPt = CGPoint(x: 200, y: 200)
        state.laneTouch(start: emptyPt, current: emptyPt, size: size, phase: .began)
        XCTAssertTrue(state.cancelLaneTouchForMultiFinger())
        XCTAssertEqual(state.bpmDetect.markers.count, 1)
        XCTAssertEqual(state.bpmDetect.selectedIDs, [m1.id])
    }

    func testBug4UndoRedoOnlyAffectsMarkersAndWidthSliderUndo() {
        let state = makeEditorState(bpm: 120)
        // メイン譜面に1件 BPM 変更を追加しておく
        state.addOrReplaceBPM(beat: Beat(8, 0, 1), bpm: 140)
        XCTAssertEqual(state.chart.times.count, 2)

        state.enterBPMDetectMode()
        _ = state.addBPMDetectMarker(atSec: 1.0, rawX: 128)
        _ = state.addBPMDetectMarker(atSec: 2.6, rawX: 128)
        XCTAssertEqual(state.bpmDetect.markers.count, 2)
        XCTAssertGreaterThan(state.undoCount, 0)

        // BPM特定モード内の Undo はマーカーだけ戻し、裏のメイン譜面には触れない
        state.undo()
        XCTAssertEqual(state.bpmDetect.markers.count, 1)
        XCTAssertEqual(state.chart.times.count, 2)

        state.redo()
        XCTAssertEqual(state.bpmDetect.markers.count, 2)
        XCTAssertEqual(state.chart.times.count, 2)

        // 幅スライダー変更も専用 Undo/Redo に対応
        let origW = state.bpmDetect.markers[1].w
        state.widthSliderBegan()
        state.widthSliderMoved(120)
        state.widthSliderEnded()
        XCTAssertEqual(state.bpmDetect.markers[1].w, state.snapWidth(120))
        state.undo()
        XCTAssertEqual(state.bpmDetect.markers[1].w, origW)

        // Clear all も Undo で全復元できる
        state.clearAllBPMMarkers()
        XCTAssertTrue(state.bpmDetect.markers.isEmpty)
        state.undo()
        XCTAssertEqual(state.bpmDetect.markers.count, 2)
    }

    func testBug5PreviewClickSchedulesAllValidSegmentsWhenUnselected() {
        let state = makeEditorState(bpm: 120)
        state.enterBPMDetectMode()
        _ = state.addBPMDetectMarker(atSec: 1.0, rawX: 128)
        _ = state.addBPMDetectMarker(atSec: 2.6, rawX: 128) // seg 1: 4拍/1.6s = 150 BPM (0.4s間隔)
        _ = state.addBPMDetectMarker(atSec: 4.6, rawX: 128) // seg 2: 4拍/2.0s = 120 BPM (0.5s間隔)
        state.bpmDetect.selectedIDs = []
        state.toggleBPMDetectPreviewClick()

        let times = state.bpmDetectKeySoundTimes()
        XCTAssertTrue(times.contains(where: { abs($0 - 1.4) < 1e-4 }))
        XCTAssertTrue(times.contains(where: { abs($0 - 3.1) < 1e-4 }))
        XCTAssertTrue(times.contains(where: { abs($0 - 4.1) < 1e-4 }))
    }

    func testUXEmptySpaceScrollNudgeAnchorAndRoundedCommit() {
        let state = makeEditorState(bpm: 120)
        state.settings.clampToSongLength = false
        state.enterBPMDetectMode()
        state.bpmDetect.viewSec = 2.0

        // 通常 Edit モードと統一: Note ツール選択中の空きドラッグでは時間軸は動かず、誤配置もされない
        let size = CGSize(width: 400, height: 800)
        let startPt = CGPoint(x: 200, y: 400)
        let dragPt = CGPoint(x: 200, y: 500)
        state.laneTouch(start: startPt, current: startPt, size: size, phase: .began)
        state.laneTouch(start: startPt, current: dragPt, size: size, phase: .changed)
        state.laneTouch(start: startPt, current: dragPt, size: size, phase: .ended)
        XCTAssertTrue(state.bpmDetect.markers.isEmpty)
        XCTAssertEqual(state.bpmDetect.viewSec, 2.0, accuracy: 1e-4)

        // 削除ツールで指を大きく滑らせた場合は削除がキャンセルされる
        let temp = state.addBPMDetectMarker(atSec: 2.0, rawX: 128)
        state.bpmDetect.tool = .remove
        let g = state.geo(size)
        let hitPt = CGPoint(x: g.px(Double(temp.x)), y: g.py(2.0) - 7.5 * g.noteScale)
        state.laneTouch(start: hitPt, current: CGPoint(x: hitPt.x + 60, y: hitPt.y), size: size, phase: .ended)
        XCTAssertEqual(state.bpmDetect.markers.count, 1)
        state.laneTouch(start: hitPt, current: hitPt, size: size, phase: .ended)
        XCTAssertTrue(state.bpmDetect.markers.isEmpty)
        state.bpmDetect.tool = .note

        // 2マーカー配置 -> msナッジ -> 基準Beat編集 -> 丸め値確定 -> 退出後にメイン譜面 Undo
        _ = state.addBPMDetectMarker(atSec: 10.0, rawX: 128)
        _ = state.addBPMDetectMarker(atSec: 11.602, rawX: 128) // 149.813 BPM
        XCTAssertTrue(state.nudgeFocusedBPMMarker(-2.0))
        XCTAssertEqual(state.bpmDetectFocusedMarker()?.marker.timeMs ?? -1, 11_600.0, accuracy: 1e-4)

        XCTAssertTrue(state.setFocusedBPMMarkerMs(11_602.0))
        XCTAssertEqual(state.bpmDetectFocusedMarker()?.marker.timeMs ?? -1, 11_602.0, accuracy: 1e-4)

        XCTAssertTrue(state.updateBPMDetectAnchorBeat("32:0/1"))
        XCTAssertEqual(state.bpmDetect.anchor.beat.label, "32:0/1")

        XCTAssertTrue(state.commitSelectedBPMSegment(overrideBpm: 150.0))
        XCTAssertTrue(state.chart.times.contains(where: { $0.beat == Beat(32, 0, 1) && abs($0.bpm - 150.0) < 1e-6 }))

        state.leaveBPMDetectMode()
        XCTAssertFalse(state.bpmDetectMode)
        state.undo()
        XCTAssertFalse(state.chart.times.contains(where: { $0.beat == Beat(32, 0, 1) }))
    }
}
