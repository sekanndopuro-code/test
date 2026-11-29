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
}
