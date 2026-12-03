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

    // MARK: - BPMBeatSpan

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

    func testBeatSpanExactAddition() {
        XCTAssertEqual(BPMBeatSpan.add("1/2", to: Beat(32, 0, 1)), Beat(32, 1, 2))
        XCTAssertEqual(BPMBeatSpan.add("1/2", to: Beat(32, 1, 2)), Beat(33, 0, 1))
        XCTAssertEqual(BPMBeatSpan.add("2/3", to: Beat(0, 1, 3)), Beat(1, 0, 1))
        XCTAssertEqual(BPMBeatSpan.add("1:3/4", to: Beat(4, 1, 4)), Beat(6, 0, 1))
    }

    // MARK: - BPMDetectCalculator

    func testSnapFirstMarkerToExistingTimeMap() {
        let tm = TimeMap([TimePoint(beat: Beat(0, 0, 1), bpm: 120)]) // 1拍 = 500ms
        let snapped = BPMDetectCalculator.snapFirstMarker(timeSec: 1.98, timeMap: tm, snapDen: 4)
        XCTAssertEqual(snapped.beat, Beat(4, 0, 1))
        XCTAssertEqual(snapped.timeMs, 2000.0, accuracy: 1e-6)
    }

    func testComputeSegmentsWithIntegerAndSubBeatFractions() {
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
        XCTAssertEqual(preview[1], 16.4, accuracy: 1e-6)
        XCTAssertEqual(preview[4], 17.6, accuracy: 1e-6)
    }

    // MARK: - Persistence

    func testPersistenceRoundTrip() {
        let dir = makeTempDir()
        let chartURL = dir.appendingPathComponent("song_a.mc")
        let store = BPMDetectStoreData(
            anchor: BPMDetectAnchor(Beat(16, 1, 2)),
            markers: [
                BPMDetectMarker(timeMs: 8250.0, x: 100, w: 64, beatsFromPrev: "4"),
                BPMDetectMarker(timeMs: 9850.0, x: 150, w: 80, beatsFromPrev: "3/4")
            ],
            previewClick: true
        )

        XCTAssertTrue(BPMDetectPersistence.save(store, for: chartURL, directory: dir))
        let loaded = BPMDetectPersistence.load(for: chartURL, directory: dir)
        XCTAssertEqual(loaded, store)
    }

    // MARK: - EditorState Integration

    func testEditorStateBPMDetectWorkflowAndCommitUndo() {
        let mcURL = makeTempMCURL()
        let state = makeEditorState(bpm: 120, mcURL: mcURL)

        state.enterBPMDetectMode()
        XCTAssertTrue(state.bpmDetectMode)
        XCTAssertEqual(state.bpmDetect.tool, .note)

        // 1ノーツ目: 既存BPM=120 (1拍=0.5s) に対して 1.99s に置くと 4:0/1 (2000ms) へピタッと揃う
        let first = state.addBPMDetectMarker(atSec: 1.99, rawX: 128)
        XCTAssertEqual(first.timeMs, 2000.0, accuracy: 1e-6)
        XCTAssertEqual(state.bpmDetect.anchor.beat, Beat(4, 0, 1))

        // 2ノーツ目: 3.6s (3600ms) に自由配置。デフォルト4拍 → 4 / 1.6s * 60 = 150 BPM
        let second = state.addBPMDetectMarker(atSec: 3.6, rawX: 128)
        XCTAssertEqual(second.timeMs, 3600.0, accuracy: 1e-6)

        // 1区間確定
        XCTAssertTrue(state.commitSelectedBPMSegment())
        XCTAssertEqual(state.chart.times.count, 2)
        XCTAssertEqual(state.chart.times[1].beat, Beat(4, 0, 1))
        XCTAssertEqual(state.chart.times[1].bpm, 150.0, accuracy: 1e-6)

        // Undo で元に戻る
        state.undo()
        XCTAssertEqual(state.chart.times.count, 1)

        // 3ノーツ目追加（拍数を 1/2 に変更）→ 3.85s (Δ0.25s → 120 BPM)
        let third = state.addBPMDetectMarker(atSec: 3.85, rawX: 128)
        XCTAssertTrue(state.updateBPMDetectSegmentSpan(toMarkerID: third.id, spanText: "1/2"))

        // 全区間一括確定
        let committed = state.commitAllBPMSegments()
        XCTAssertEqual(committed, 2)
        XCTAssertEqual(state.chart.times.count, 3)
        XCTAssertEqual(state.chart.times[1].beat, Beat(4, 0, 1))
        XCTAssertEqual(state.chart.times[1].bpm, 150.0, accuracy: 1e-6)
        XCTAssertEqual(state.chart.times[2].beat, Beat(8, 0, 1))
        XCTAssertEqual(state.chart.times[2].bpm, 120.0, accuracy: 1e-6)

        // 1回の Undo で全区間確定が元に戻る
        state.undo()
        XCTAssertEqual(state.chart.times.count, 1)

        // 仮クリック ON 時に SE 時刻が増えること
        let baseSE = state.bpmDetectKeySoundTimes()
        XCTAssertEqual(baseSE.count, 3)
        state.toggleBPMDetectPreviewClick()
        let withPreviewSE = state.bpmDetectKeySoundTimes()
        XCTAssertGreaterThan(withPreviewSE.count, baseSE.count)

        // +/- ズームイン・ズームアウトおよびピンチズームが bpmDetect.visibleSec に効くこと
        let initialVisible = state.bpmDetect.visibleSec
        state.zoomIn()
        XCTAssertLessThan(state.bpmDetect.visibleSec, initialVisible)
        state.zoomOut()
        XCTAssertEqual(state.bpmDetect.visibleSec, initialVisible, accuracy: 1e-6)
        state.bpmDetect.pinchZoom(startVisibleSec: 4.0, scale: 2.0)
        XCTAssertEqual(state.bpmDetect.visibleSec, 2.0, accuracy: 1e-6)

        // モード終了後も再入時にマーカーが残っていること
        state.leaveBPMDetectMode()
        XCTAssertFalse(state.bpmDetectMode)
        state.enterBPMDetectMode()
        XCTAssertEqual(state.bpmDetect.markers.count, 3)
    }
}
