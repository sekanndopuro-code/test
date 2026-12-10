import XCTest
@testable import MalodySlideEditor

final class BeatTests: XCTestCase {
    func testNormalizationAndNegativeBeats() {
        let a = Beat(0, -2, 4)
        XCTAssertEqual(a.normalized.m, -1)
        XCTAssertEqual(a.normalized.n, 2)
        XCTAssertEqual(a.normalized.d, 4)
        XCTAssertEqual(a.json, [-1, 2, 4])

        let b = Beat(1, 4, 4)
        XCTAssertEqual(b, Beat(2, 0, 1))
        XCTAssertEqual(b.normalized.m, 2)
        XCTAssertEqual(b.normalized.n, 0)

        let t = Beat.ticks(-5, den: 4)
        XCTAssertEqual(t.m, -2)
        XCTAssertEqual(t.n, 3)
        XCTAssertEqual(t.d, 4)
    }

    func testLargeDenominatorComparisonAndHashing() {
        let d = 4_294_967_296
        let a = Beat(2, 2_147_483_648, d)      // 2.5
        let b = Beat(2, 1, 2)                  // 2.5
        let c = Beat(2, 2_147_483_649, d)      // 2.5 + 1/2^32

        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, c)
        XCTAssertTrue(a < c)
        XCTAssertFalse(c < a)

        let set: Set<Beat> = [a, b, c]
        XCTAssertEqual(set.count, 2)
    }

    func testArithmetic() {
        XCTAssertEqual(Beat(1, 1, 4) + Beat(0, 3, 4), Beat(2, 0, 1))
        XCTAssertEqual(Beat(1, 0, 1) - Beat(0, 1, 3), Beat(0, 2, 3))
        XCTAssertEqual(Beat(2, 1, 3) + Beat(0, 1, 6), Beat(2, 1, 2))
    }
}

final class ChartModelTests: XCTestCase {
    func testJSONRoundTripPreservesExtraAndNormalizesNegativeBeats() throws {
        let raw = """
        {
          "meta": {"version": "Test", "creator": "Unit"},
          "time": [{"beat": [0, 0, 1], "bpm": 150}],
          "note": [
            {"beat": [0, -1, 4], "x": 64, "w": 48, "custom": "keep"},
            {"beat": [2, 0, 1], "x": 100, "w": 64, "seg": [{"beat": [1, 0, 1], "x": 20}]},
            {"beat": [0, 0, 1], "sound": "song.ogg", "offset": 120, "type": 1}
          ],
          "effect": [
            {"beat": [1, 0, 1], "scroll": 0.5, "jump": 250}
          ]
        }
        """
        let chart = try ChartData.parse(Data(raw.utf8))
        XCTAssertEqual(chart.times.count, 1)
        XCTAssertEqual(chart.notes.count, 2)
        XCTAssertEqual(chart.soundEntries.count, 1)
        XCTAssertEqual(chart.effects.count, 2)
        XCTAssertEqual(chart.offsetMs, 120)

        let out = try chart.serialized()
        let reparsed = try ChartData.parse(out)
        XCTAssertEqual(reparsed.notes.count, 2)
        XCTAssertEqual(reparsed.notes[0].beat, Beat(-1, 3, 4))
        XCTAssertEqual(reparsed.notes[0].extra["custom"]?.stringValue, "keep")
        XCTAssertEqual(reparsed.notes[1].segs.count, 1)
        XCTAssertEqual(reparsed.effects.count, 2)
    }
}

final class NoteIndexTests: XCTestCase {
    func testRangeQueryAndRebuildSafety() {
        let idx = NoteIndex()
        var notes: [Note] = [
            Note(beat: Beat(1, 0, 1), x: 64, w: 48),
            Note(beat: Beat(5, 0, 1), x: 100, w: 48, segs: [Seg(beat: Beat(-3, 0, 1), x: 10)]), // span [2, 5]
            Note(beat: Beat(10, 0, 1), x: 120, w: 48)
        ]

        XCTAssertEqual(idx.indices(lo: 2.5, hi: 3.5, in: notes), [1])
        XCTAssertEqual(idx.position(ofID: notes[2].id, in: notes), 2)

        // Rebuild on resized array must clear previous arrays (no doubling)
        notes.append(Note(beat: Beat(3, 0, 1), x: 80, w: 48))
        XCTAssertEqual(idx.indices(lo: 2.5, hi: 3.5, in: notes), [1, 3])
        XCTAssertEqual(idx.position(ofID: notes[3].id, in: notes), 3)
    }
}

final class SegDedupTests: XCTestCase {
    func testBasicThreePointNonAdjacentAndHeadZero() {
        var notes: [Note] = [
            // seg[0] == [0,0,1] should NOT collide with head
            Note(beat: Beat(1, 0, 1), x: 64, w: 48, segs: [
                Seg(beat: Beat(0, 0, 1), x: 0),
                Seg(beat: Beat(2, 0, 1), x: 10)
            ]),
            // 3+ duplicates + non-adjacent duplicate + 1/3 denominator
            Note(beat: Beat(4, 0, 1), x: 100, w: 48, segs: [
                Seg(beat: Beat(2, 0, 1), x: -20),
                Seg(beat: Beat(4, 0, 1), x: 0),
                Seg(beat: Beat(2, 0, 1), x: 20),
                Seg(beat: Beat(2, 0, 1), x: 40),
                Seg(beat: Beat(2, 1, 3), x: 10),
                Seg(beat: Beat(2, 1, 3), x: 30)
            ])
        ]

        let res = EditorState.deduplicateSegBeats(in: &notes)
        XCTAssertEqual(res.slides, 1)
        XCTAssertEqual(res.segs, 3)

        // Slide 0 untouched
        XCTAssertEqual(notes[0].segs[0].beat, Beat(0, 0, 1))
        XCTAssertEqual(notes[0].segs[1].beat, Beat(2, 0, 1))

        // Slide 1: all beats unique and denominator <= 65536
        let s1 = notes[1].segs
        XCTAssertEqual(s1[0].beat, Beat(2, 0, 1))
        XCTAssertEqual(s1[2].beat, Beat(2, 1, 65_536))
        XCTAssertEqual(s1[3].beat, Beat(2, 2, 65_536))
        XCTAssertTrue(s1[5].beat > s1[4].beat)
        XCTAssertLessThanOrEqual(s1[5].beat.d, 65_536)
        XCTAssertEqual(Set(s1.map(\.beat)).count, s1.count)

        // Idempotent
        let res2 = EditorState.deduplicateSegBeats(in: &notes)
        XCTAssertEqual(res2.slides, 0)
        XCTAssertEqual(res2.segs, 0)
    }

    func testLargeDuplicateStressLinearTime() {
        let count = 20_000
        var segs: [Seg] = []
        segs.reserveCapacity(count)
        for i in 0..<count {
            segs.append(Seg(beat: Beat(2, 0, 1), x: i % 64))
        }
        var notes = [Note(beat: Beat(0, 0, 1), x: 128, w: 48, segs: segs)]
        let res = EditorState.deduplicateSegBeats(in: &notes)
        XCTAssertEqual(res.slides, 1)
        XCTAssertEqual(res.segs, count - 1)
        XCTAssertEqual(Set(notes[0].segs.map(\.beat)).count, count)
    }
}

final class ZipTests: XCTestCase {
    func testDeflateAndStoredRoundTrip() throws {
        let jsonText = String(repeating: "{\"beat\":[2,0,1],\"x\":64,\"w\":48},", count: 500)
        let jsonData = Data(jsonText.utf8)
        let tinyData = Data([1, 2, 3, 4, 5])

        var writer = ZipWriter()
        writer.add(name: "chart.mc", data: jsonData, compress: true)
        writer.add(name: "tiny.bin", data: tinyData, compress: true)
        let archive = writer.finish()

        // JSON payload should actually compress well
        XCTAssertLessThan(archive.count, jsonData.count / 3)

        let reader = try ZipReader(data: archive)
        XCTAssertEqual(reader.entries.count, 2)
        XCTAssertEqual(reader.entries[0].method, 8)
        XCTAssertEqual(reader.entries[1].method, 0)
        XCTAssertEqual(try reader.extract(reader.entries[0]), jsonData)
        XCTAssertEqual(try reader.extract(reader.entries[1]), tinyData)
    }

    func testRejectsTooLargeAndCorruptedCRC() throws {
        let payload = Data(repeating: 0x41, count: 2048)
        var writer = ZipWriter()
        writer.add(name: "a.txt", data: payload, compress: false)
        var archive = writer.finish()

        let reader = try ZipReader(data: archive)
        XCTAssertThrowsError(try reader.extract(reader.entries[0], maxSize: 1024)) { err in
            XCTAssertEqual(err as? ZipReader.ZipError, .tooLarge(1024))
        }

        // Flip 1 byte in stored payload to corrupt CRC
        let payloadOffset = 30 + "a.txt".utf8.count
        archive[payloadOffset] ^= 0xFF
        let corruptReader = try ZipReader(data: archive)
        XCTAssertThrowsError(try corruptReader.extract(corruptReader.entries[0])) { err in
            XCTAssertEqual(err as? ZipReader.ZipError, .checksumMismatch)
        }
    }
}

final class SlideCoreTests: XCTestCase {
    func testBasicTimingAndChartBuild() {
        var raw = SlideRawChart()
        raw.times = [SlideRawChart.Time(beat: SlideBeat(0, 0, 1), bpm: 120)]
        raw.notes = [
            SlideRawChart.Note(beat: SlideBeat(2, 0, 1), x: 64, w: 48, type: nil, segs: []),
            SlideRawChart.Note(beat: SlideBeat(4, 0, 1), x: 100, w: 48, type: nil, segs: [
                SlideRawChart.Seg(beat: SlideBeat(2, 0, 1), x: 40)
            ])
        ]
        guard let chart = SlideChart(raw: raw) else {
            XCTFail("SlideChart should build")
            return
        }
        XCTAssertEqual(chart.notes.count, 2)
        XCTAssertEqual(chart.notes[0].startMs, 1000)   // 2 beats at 120 BPM = 1000 ms
        XCTAssertEqual(chart.notes[1].startMs, 2000)
        XCTAssertEqual(chart.notes[1].endMs, 3000)

        let engine = SlideEngine(chart: chart)
        XCTAssertEqual(engine.score.combo, 0)
    }

    func testSlideEngineAutoPlayJudgesAllNoteTypesPerfectly() {
        var raw = SlideRawChart()
        raw.times = [SlideRawChart.Time(beat: SlideBeat(0), bpm: 120)]
        raw.notes = [
            // Tap at 1000 ms
            SlideRawChart.Note(beat: SlideBeat(2), x: 64, w: 32, type: nil, segs: []),
            // Wipe (type 4) at 1500 ms
            SlideRawChart.Note(beat: SlideBeat(3), x: 128, w: 32, type: 4, segs: []),
            // Slide from 2000 ms to 2500 ms (5 ticks: 2100, 2200, 2300, 2400, 2500)
            SlideRawChart.Note(beat: SlideBeat(4), x: 180, w: 40, type: nil,
                               segs: [SlideRawChart.Seg(beat: SlideBeat(1), x: -20)])
        ]
        guard let chart = SlideChart(raw: raw) else {
            XCTFail("SlideChart initialization failed")
            return
        }
        let engine = SlideEngine(chart: chart)
        engine.setAutoPlay(true)

        var hitNoteIndices: [Int] = []
        engine.onHitSound = { note in hitNoteIndices.append(note.index) }

        // オートプレイ中の手動タッチは無視されること
        engine.areaWidth = 1000
        engine.fieldWidth = 1000
        engine.touchBegan(id: 1, x: 250, now: 900)
        XCTAssertEqual(engine.activeTouches, 0)

        // 8ms 刻みで 0 -> 3000 ms を進行
        var t = 0.0
        while t <= 3000.0 {
            engine.update(now: t)
            t += 8.0
        }

        XCTAssertEqual(engine.score.n2, 2, "タップとスライド頭が両方 BEST であること")
        XCTAssertEqual(engine.score.n4, 0)
        XCTAssertEqual(engine.score.n8, 0)
        XCTAssertEqual(engine.score.n1, 0)
        XCTAssertEqual(engine.score.accPercent, 100.0, accuracy: 0.001)
        XCTAssertEqual(engine.score.rank, 1, "SS ランクであること")
        XCTAssertTrue(chart.notes.allSatisfy { $0.judged })
        XCTAssertTrue(chart.notes[2].completed, "スライドが完了していること")
        XCTAssertEqual(hitNoteIndices, [0, 1, 2], "タップ・wipe・スライド頭すべてでヒット音通知が出ること")
    }

    func testSlideEngineIsTouchCoveringRespectsThresholdAndMirror() {
        var raw = SlideRawChart()
        raw.times = [SlideRawChart.Time(beat: SlideBeat(0), bpm: 120)]
        raw.notes = [
            SlideRawChart.Note(beat: SlideBeat(2), x: 60, w: 40, type: 4, segs: [])
        ]
        guard let chart = SlideChart(raw: raw) else {
            XCTFail("SlideChart initialization failed")
            return
        }
        let engine = SlideEngine(chart: chart)
        engine.areaWidth = 255
        engine.fieldWidth = 255
        let wipe = chart.notes[0] // x = 60, threshold = max(18, 20) = 20

        XCTAssertFalse(engine.isTouchCovering(wipe))
        engine.touchBegan(id: 1, x: 75, now: 500) // |75 - 60| = 15 < 20
        XCTAssertTrue(engine.isTouchCovering(wipe))

        engine.touchMoved(id: 1, x: 80, now: 510) // |80 - 60| = 20 (not < 20)
        XCTAssertFalse(engine.isTouchCovering(wipe))

        engine.mirror = true // displayX(60) = 195
        engine.touchMoved(id: 1, x: 195, now: 520)
        XCTAssertTrue(engine.isTouchCovering(wipe))
    }

    func testEffectiveOffsetSecMatchesWebSignAndScalesWithPlaybackRate() {
        // Web版と同一の + 方向かつ実時間オフセットが倍速に比例して曲内時間へ換算されること
        XCTAssertEqual(GameView.effectiveOffsetSec(chartOffset: 0.2, userOffsetMs: 80, playbackRate: 1.0), 0.28, accuracy: 1e-9)
        XCTAssertEqual(GameView.effectiveOffsetSec(chartOffset: 0.2, userOffsetMs: 80, playbackRate: 0.5), 0.24, accuracy: 1e-9)
        XCTAssertEqual(GameView.effectiveOffsetSec(chartOffset: 0.2, userOffsetMs: 80, playbackRate: 0.25), 0.22, accuracy: 1e-9)
        XCTAssertEqual(GameView.effectiveOffsetSec(chartOffset: 0.2, userOffsetMs: -60, playbackRate: 0.5), 0.17, accuracy: 1e-9)
    }

    func testWipeDisplayYPreventsMissedWipeFlashingAtJudgeBar() {
        // 先読み 1 フレーム差 (未判定・判定線直下・指接触中) のみ 0.0 に留める
        XCTAssertEqual(
            GameView.wipeDisplayY(rawY: -12.0, noteStartMs: 1000, nowMs: 992.0,
                                  judged: false, autoPlay: false, touchCovering: true),
            0.0, accuracy: 1e-9
        )
        // 見逃し済み (judged == true) の過去 wipe は指が乗っても 0.0 へワープしないこと
        XCTAssertEqual(
            GameView.wipeDisplayY(rawY: -350.0, noteStartMs: 1000, nowMs: 1250.0,
                                  judged: true, autoPlay: false, touchCovering: true),
            -350.0, accuracy: 1e-9
        )
        // 未判定でも判定線から大きく過ぎた wipe は 0.0 へ戻さないこと
        XCTAssertEqual(
            GameView.wipeDisplayY(rawY: -120.0, noteStartMs: 1000, nowMs: 1080.0,
                                  judged: false, autoPlay: false, touchCovering: true),
            -120.0, accuracy: 1e-9
        )
    }

    func testHitFXCoalescingAndCapConstants() {
        XCTAssertEqual(GameView.maxLiveHitFX, 8)
        XCTAssertTrue(GameView.shouldCoalesceHitFX(existingX: 120, existingBorn: 1.0, newX: 138, newWall: 1.02))
        XCTAssertFalse(GameView.shouldCoalesceHitFX(existingX: 120, existingBorn: 1.0, newX: 139, newWall: 1.0))
        XCTAssertFalse(GameView.shouldCoalesceHitFX(existingX: 120, existingBorn: 1.0, newX: 120, newWall: 1.05))
    }

    func testAppend3SliceNoteMatchesMalodySpec() {
        let uL: Float = 0.25
        let uR: Float = 0.75
        let capL: Float = 30.0
        let capR: Float = 20.0

        // 1. 通常幅 (w > capL + capR)
        var wide: [TexturedVertex] = []
        GameView.append3SliceNote(&wide, cx: 100, cy: 50, width: 100, height: 24, uL: uL, uR: uR, capL: capL, capR: capR)
        XCTAssertEqual(wide.count, 18)
        // 左キャップ: [50, 80], UV 0...uL
        XCTAssertEqual(wide[0].x, 50, accuracy: 1e-4)
        XCTAssertEqual(wide[1].x, 80, accuracy: 1e-4)
        XCTAssertEqual(wide[0].u, 0, accuracy: 1e-4)
        XCTAssertEqual(wide[1].u, uL, accuracy: 1e-4)
        // 中央: [80, 130], UV uL...uR
        XCTAssertEqual(wide[6].x, 80, accuracy: 1e-4)
        XCTAssertEqual(wide[7].x, 130, accuracy: 1e-4)
        XCTAssertEqual(wide[6].u, uL, accuracy: 1e-4)
        XCTAssertEqual(wide[7].u, uR, accuracy: 1e-4)
        // 右キャップ: [130, 150], UV uR...1
        XCTAssertEqual(wide[12].x, 130, accuracy: 1e-4)
        XCTAssertEqual(wide[13].x, 150, accuracy: 1e-4)
        XCTAssertEqual(wide[12].u, uR, accuracy: 1e-4)
        XCTAssertEqual(wide[13].u, 1, accuracy: 1e-4)

        // 2. 狭い幅 (w < capL + capR): キャップを縮小せず、中央は頂点順を正規化しつつ UV 反転
        var narrow: [TexturedVertex] = []
        GameView.append3SliceNote(&narrow, cx: 100, cy: 50, width: 10, height: 24, uL: uL, uR: uR, capL: capL, capR: capR)
        XCTAssertEqual(narrow.count, 18)
        // x0 = 95, x3 = 105, x1 = 125, x2 = 85
        XCTAssertEqual(narrow[0].x, 95, accuracy: 1e-4)
        XCTAssertEqual(narrow[1].x, 125, accuracy: 1e-4)
        XCTAssertEqual(narrow[6].x, 85, accuracy: 1e-4)
        XCTAssertEqual(narrow[7].x, 125, accuracy: 1e-4)
        XCTAssertEqual(narrow[6].u, uR, accuracy: 1e-4)
        XCTAssertEqual(narrow[7].u, uL, accuracy: 1e-4)
        XCTAssertEqual(narrow[12].x, 85, accuracy: 1e-4)
        XCTAssertEqual(narrow[13].x, 105, accuracy: 1e-4)

        // 3. w == 0 でも非表示にせず描画する
        var zero: [TexturedVertex] = []
        GameView.append3SliceNote(&zero, cx: 100, cy: 50, width: 0, height: 24, uL: uL, uR: uR, capL: capL, capR: capR)
        XCTAssertEqual(zero.count, 18)
        // x0 = 100, x3 = 100, x1 = 130, x2 = 80
        XCTAssertEqual(zero[0].x, 100, accuracy: 1e-4)
        XCTAssertEqual(zero[1].x, 130, accuracy: 1e-4)
        XCTAssertEqual(zero[6].x, 80, accuracy: 1e-4)
        XCTAssertEqual(zero[7].x, 130, accuracy: 1e-4)
        XCTAssertEqual(zero[6].u, uR, accuracy: 1e-4)
        XCTAssertEqual(zero[7].u, uL, accuracy: 1e-4)
        XCTAssertEqual(zero[12].x, 80, accuracy: 1e-4)
        XCTAssertEqual(zero[13].x, 100, accuracy: 1e-4)
    }

    func testSlideFinishSummaryRankLabels() {
        let ss = SlideFinishSummary(score: 100000, maxCombo: 50, acc: 100.0, rank: 1, n2: 50, n4: 0, n8: 0, n1: 0)
        XCTAssertEqual(ss.rankLabel, "SS")
        let none = SlideFinishSummary(score: 0, maxCombo: 0, acc: 0.0, rank: 0, n2: 0, n4: 0, n8: 0, n1: 10)
        XCTAssertEqual(none.rankLabel, "-")
        let clamped = SlideFinishSummary(score: 0, maxCombo: 0, acc: 72.0, rank: 99, n2: 0, n4: 0, n8: 0, n1: 0)
        XCTAssertEqual(clamped.rankLabel, "C")
    }

    func testMidSlideStartInitializesAndAutoPlaysWithoutMiss() {
        var raw = SlideRawChart()
        raw.times = [SlideRawChart.Time(beat: SlideBeat(0), bpm: 120)]
        // 1000ms〜3000ms のスライド (beat 2 〜 beat 6)
        raw.notes = [
            SlideRawChart.Note(
                beat: SlideBeat(2), x: 100, w: 48, type: nil,
                segs: [SlideRawChart.Seg(beat: SlideBeat(4), x: 40)]
            )
        ]
        guard let chart = SlideChart(raw: raw) else {
            XCTFail("SlideChart initialization failed")
            return
        }
        let slideNote = chart.notes[0]
        XCTAssertEqual(slideNote.startMs, 1000)
        XCTAssertEqual(slideNote.endMs, 3000)

        // 途中開始 (1800ms): スキップされず、頭のみ処理済み (0x1)・未完了・cutP == pNow(1800)
        let engine = SlideEngine(chart: chart, startAtMs: 1800)
        XCTAssertFalse(slideNote.skipped)
        XCTAssertTrue(slideNote.judged)
        XCTAssertEqual(slideNote.state, 0x1)
        XCTAssertFalse(slideNote.completed)
        XCTAssertEqual(slideNote.cutP, chart.pNow(1800.0), accuracy: 1e-9)

        // オートプレイで 1800ms -> 3200ms 進行: MISS なしで 1900ms 以降のティックが加算され完了すること
        engine.setAutoPlay(true)
        var t = 1800.0
        while t <= 3200.0 {
            engine.update(now: t)
            t += 8.0
        }
        XCTAssertEqual(engine.score.n1, 0, "途中開始スライドで MISS が発生しないこと")
        XCTAssertGreaterThan(engine.score.combo, 0, "1900ms 以降のティックが加算されること")
        XCTAssertTrue(slideNote.completed, "3000ms 通過で完了すること")

        // 終点以前 (startAtMs: 3000) ではスキップかつ完了になること
        engine.reset(startAtMs: 3000)
        XCTAssertTrue(slideNote.skipped)
        XCTAssertTrue(slideNote.completed)
    }

    func testDrawXAndTrajectoryXSaturateClampSymmetry() {
        // 左端オーバーフロー: x = 32, segX = -68 -> -36 => 0 にクランプ (220 にラップしない)
        let leftSlide = SlideNote(
            flags: SlideNote.flagSlide, x: 32, w: 40, startMs: 1000, endMs: 2000,
            segRel: [1000], segX: [-68]
        )
        XCTAssertEqual(leftSlide.drawX(segIndex: 0), 0)
        XCTAssertEqual(leftSlide.trajectoryX(2000), 0)
        XCTAssertEqual(leftSlide.trajectoryX(2500), 0)

        // 右端オーバーフロー: x = 223, segX = +68 -> 291 => 255 にクランプ (35 にラップしない)
        let rightSlide = SlideNote(
            flags: SlideNote.flagSlide, x: 223, w: 40, startMs: 1000, endMs: 2000,
            segRel: [1000], segX: [68]
        )
        XCTAssertEqual(rightSlide.drawX(segIndex: 0), 255)
        XCTAssertEqual(rightSlide.trajectoryX(2000), 255)
        XCTAssertEqual(rightSlide.trajectoryX(2500), 255)
    }

    func testLongSlideSegCumLen32PrecisionAndQuantization() {
        let basePlaneScale = 1080.0 / 632.5

        // 1) 通常スライド (scroll = 1.0): Float32 累積長と Double 理論値の差が 0.01 未満
        var normalRaw = SlideRawChart()
        normalRaw.times = [SlideRawChart.Time(beat: SlideBeat(0), bpm: 120)]
        normalRaw.notes = [
            SlideRawChart.Note(
                beat: SlideBeat(1), x: 80, w: 40, type: nil,
                segs: [
                    SlideRawChart.Seg(beat: SlideBeat(1), x: 20),
                    SlideRawChart.Seg(beat: SlideBeat(2), x: -20)
                ]
            )
        ]
        guard let normalChart = SlideChart(raw: normalRaw) else {
            XCTFail("Normal SlideChart initialization failed")
            return
        }
        let normalNote = normalChart.notes[0]
        XCTAssertEqual(normalNote.segCumLen32.count, normalNote.segP.count)
        for i in 0..<normalNote.segP.count {
            let expected = (normalNote.segP[i] - normalNote.pStart) * basePlaneScale
            XCTAssertEqual(Double(normalNote.segCumLen32[i]), expected, accuracy: 0.01)
        }

        // 2) 大 scroll 区間後の微小 seg: Float32 の ULP に量子化されて隣接要素が同一値に潰れること
        var gimmickRaw = SlideRawChart()
        gimmickRaw.times = [SlideRawChart.Time(beat: SlideBeat(0), bpm: 120)]
        gimmickRaw.effects = [
            SlideRawChart.Effect(beat: SlideBeat(0), scroll: 1_000_000.0, jump: nil),
            SlideRawChart.Effect(beat: SlideBeat(1), scroll: 1.0, jump: nil)
        ]
        gimmickRaw.notes = [
            SlideRawChart.Note(
                beat: SlideBeat(0), x: 100, w: 40, type: nil,
                segs: [
                    SlideRawChart.Seg(beat: SlideBeat(1), x: 20),
                    SlideRawChart.Seg(beat: SlideBeat(1, 1, 32), x: 60)
                ]
            )
        ]
        guard let gimmickChart = SlideChart(raw: gimmickRaw) else {
            XCTFail("Gimmick SlideChart initialization failed")
            return
        }
        let gimmickNote = gimmickChart.notes[0]
        XCTAssertGreaterThan(gimmickNote.segP[1], gimmickNote.segP[0], "Double P 空間では微小 seg が進んでいること")
        XCTAssertEqual(gimmickNote.segCumLen32[0], gimmickNote.segCumLen32[1], "大 scroll 後の微小 seg が Float32 ULP で同一値に量子化されること")
    }

    // MARK: - C-4: Beat / TimeMap / SlideBeat オーバーフロー・非有限値耐性テスト

    func testBeatOverflowAndSanitize() {
        // gcdInt(Int.min, ...) がトラップしないこと
        XCTAssertEqual(gcdInt(Int.min, 4), 4)
        XCTAssertEqual(gcdInt(0, 0), 1)

        // reduced が m * d を計算せずに約分できること
        let huge = Beat(10_000_000, 1 << 29, 1 << 30)
        let r = huge.reduced
        XCTAssertEqual(r.m, 10_000_000)
        XCTAssertEqual(r.n, 1)
        XCTAssertEqual(r.d, 2)

        // 巨大分母同士の加算がオーバーフローせず、32bit 安全圏に収まること
        let b1 = Beat(100, 1, 1 << 32)
        let b2 = Beat(50, 1, 3)
        let sum = b1 + b2
        XCTAssertLessThanOrEqual(sum.d, Beat.maxSafeDenominator)
        XCTAssertEqual(sum.value, b1.value + b2.value, accuracy: 1e-5)

        // Beat.nearest に NaN / Inf / 極端な値を渡してもトラップしないこと
        XCTAssertEqual(Beat.nearest(.nan, den: 16), .zero)
        XCTAssertEqual(Beat.nearest(.infinity, den: 16), .zero)
        XCTAssertTrue(Beat.nearest(1e30, den: 16).value.isFinite)

        // SlideBeat.lexLess が 64bit 乗算オーバーフローせず順序を保つこと
        let sbA = SlideBeat(1, 1_000_000_000, 3_000_000_001)
        let sbB = SlideBeat(1, 1_000_000_000, 3_000_000_000)
        XCTAssertTrue(SlideBeat.lexLess(sbA, sbB))
        XCTAssertFalse(SlideBeat.lexLess(sbB, sbA))
        let sbNeg = SlideBeat(1, -1_000_000_000, 3_000_000_000)
        XCTAssertTrue(SlideBeat.lexLess(sbNeg, sbA))

        // TimeMap に Inf / 1e308 BPM が入ってもゼロ除算・NaN にならないこと
        let tm = TimeMap([
            TimePoint(beat: .zero, bpm: .infinity),
            TimePoint(beat: Beat(4, 0, 1), bpm: 1e308)
        ])
        XCTAssertTrue(tm.sec(atBeat: 8).isFinite)
        XCTAssertTrue(tm.beat(atSec: 5).isFinite)
    }

    // MARK: - C-5: ChartDocument 保存失敗時の .failed / .localOnly 判定テスト

    func testChartDocumentWriteSerializedFailureStates() throws {
        let data = Data("{}".utf8)
        let base = DiskBaseline(digest: DiskBaseline.hash(data))
        let missingDir = FileManager.default.temporaryDirectory.appendingPathComponent("nonexistent_dir_\(UUID().uuidString)")
        let missingURL = missingDir.appendingPathComponent("chart.mc")

        // アプリ内控えも元ファイルも書けない場合は .failed を返すこと
        let bothFailed = ChartDocument.writeSerializedChart(data, name: "chart.mc", url: missingURL, baseline: base, localDir: missingDir)
        XCTAssertEqual(bothFailed.state, .failed)
        XCTAssertFalse(bothFailed.conflict)

        // アプリ内控えは書けて、元ファイルだけ書けない場合は .localOnly を返すこと
        let validLocalDir = FileManager.default.temporaryDirectory.appendingPathComponent("valid_local_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: validLocalDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: validLocalDir) }

        let localOnly = ChartDocument.writeSerializedChart(data, name: "chart.mc", url: missingURL, baseline: base, localDir: validLocalDir)
        XCTAssertEqual(localOnly.state, .localOnly)
        XCTAssertFalse(localOnly.conflict)
    }

    // MARK: - M-6: ZipReader EOCD コメント長整合チェック

    func testZipReaderIgnoresFakeEOCDSignatureInComment() throws {
        var writer = ZipWriter()
        let payload = Data("hello eocd".utf8)
        writer.add(name: "test.txt", data: payload)
        var archive = writer.finish()

        // EOCD の末尾 2 バイト (commentLen) を書き換え、コメント内に偽の EOCD シグネチャ (0x06054b50) を仕込む
        let fakeComment = Data([0x50, 0x4b, 0x05, 0x06, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF])
        let commentLenOffset = archive.count - 2
        archive[commentLenOffset] = UInt8(fakeComment.count & 0xFF)
        archive[commentLenOffset + 1] = UInt8((fakeComment.count >> 8) & 0xFF)
        archive.append(fakeComment)

        let reader = try ZipReader(data: archive)
        XCTAssertEqual(reader.entries.count, 1)
        XCTAssertEqual(try reader.extract(reader.entries[0]), payload)
    }
}
