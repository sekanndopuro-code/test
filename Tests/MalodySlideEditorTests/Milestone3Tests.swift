import XCTest
import AVFoundation
@testable import MalodySlideEditor

final class Milestone3Tests: XCTestCase {

    // MARK: - 1. GameAudioClock (同期精度 & outputLatency 不変性)

    func testGameAudioClockRoundTripAndLatencyInvariance() {
        var clockWired = GameAudioClock(
            sampleRate: 48_000,
            baseFrame: 96_000,          // 2.000s
            audioStartHost: 100.0,
            rawOffset: 0.150,           // +150ms
            outputLatency: 0.005,       // 有線 5ms
            rate: 1.0
        )
        var clockBT = clockWired
        clockBT.outputLatency = 0.250   // Bluetooth 250ms

        // 同一エンジン予約時刻 renderHost は outputLatency の値に一切依存しないこと
        for chartT in [2.15, 5.0, 12.345] {
            let rWired = clockWired.renderHost(atChartTime: chartT)
            let rBT = clockBT.renderHost(atChartTime: chartT)
            XCTAssertEqual(rWired, rBT, accuracy: 1e-12, "同一エンジン予約時刻は outputLatency に不変であること")

            // renderChartTime <-> renderHost が正確に逆関数であること
            XCTAssertEqual(clockWired.renderChartTime(atRenderHost: rWired), chartT, accuracy: 1e-12)
            XCTAssertEqual(clockBT.renderChartTime(atRenderHost: rBT), chartT, accuracy: 1e-12)

            // 聞こえる時刻 uptime = renderHost + outputLatency であり chartTime(atUptime:) で元に戻ること
            let uWired = clockWired.uptime(atChartTime: chartT)
            let uBT = clockBT.uptime(atChartTime: chartT)
            XCTAssertEqual(uBT - uWired, 0.245, accuracy: 1e-12)
            XCTAssertEqual(clockWired.chartTime(atUptime: uWired), chartT, accuracy: 1e-12)
            XCTAssertEqual(clockBT.chartTime(atUptime: uBT), chartT, accuracy: 1e-12)
        }

        // 0.25x スロー再生＋アンカー適用
        var slow = GameAudioClock(
            sampleRate: 44_100,
            baseFrame: 44_100,          // 1.0s
            audioStartHost: 50.0,
            rawOffset: -0.040,
            outputLatency: 0.020,
            rate: 0.25
        )
        // 4 秒経過 = 実音 1.0 秒進行 = 44100 * 4 サンプル (player 側) → 元の曲は +1.0s = 2.0s
        let accepted = slow.applyAnchor(hostLR: 54.005, sampleTime: 44_100 * 4, nodeSampleRate: 44_100)
        XCTAssertTrue(accepted)
        XCTAssertTrue(slow.hasAnchor)
        XCTAssertEqual(slow.anchorPos, 2.0, accuracy: 1e-9)
        let targetChartT = 2.0 - 0.040 // 1.960s
        XCTAssertEqual(slow.renderHost(atChartTime: targetChartT), 54.005, accuracy: 1e-9)

        // 50ms を超える異常アンカーは棄却されること
        let rejected = slow.applyAnchor(hostLR: 54.5, sampleTime: 44_100 * 4, nodeSampleRate: 44_100)
        XCTAssertFalse(rejected)
    }

    // MARK: - 2. AudioBufferPool

    func testAudioBufferPoolReuseAndReconfigure() throws {
        let fmt44 = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: false))
        let fmt48 = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))
        let pool = AudioBufferPool(format: fmt44, frameCapacity: 8192, count: 4)
        XCTAssertEqual(pool.availableCount, 4)

        let b1 = try XCTUnwrap(pool.checkout())
        let b2 = try XCTUnwrap(pool.checkout())
        XCTAssertEqual(pool.availableCount, 2)
        b1.frameLength = 4096
        pool.release(b1)
        XCTAssertEqual(pool.availableCount, 3)

        // 再貸出時は同一バッファインスタンスが frameLength == 0 にリセットされて返ること
        let b3 = try XCTUnwrap(pool.checkout())
        XCTAssertTrue(b3 === b1)
        XCTAssertEqual(b3.frameLength, 0)
        pool.release(b2)
        pool.release(b3)
        XCTAssertEqual(pool.availableCount, 4)

        // フォーマット切替で全件再確保され、旧フォーマットの返却は安全に無視されること
        let oldBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: fmt44, frameCapacity: 8192))
        pool.reconfigure(format: fmt48)
        XCTAssertEqual(pool.availableCount, 4)
        let b48 = try XCTUnwrap(pool.checkout())
        XCTAssertEqual(b48.format.sampleRate, 48_000)
        pool.release(oldBuf) // フォーマット不一致 → プールへ入らない
        XCTAssertEqual(pool.availableCount, 3)
        pool.release(b48)
        XCTAssertEqual(pool.availableCount, 4)
    }

    // MARK: - 3. AudioVisualDSP vDSP 波形

    func testVDSPWaveformMonoStereoAndMipmapAccuracy() {
        let sr = 44_100.0
        let frames = 44_100 // 1.0 秒
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)

        // 前半 0.5 秒: 振幅 0.8 (L=0.8, R=0.4 → 平均 0.6)、後半 0.5 秒: 無音
        for i in 0..<(frames / 2) {
            let phase = Float(2.0 * Double.pi * 440.0 * Double(i) / sr)
            left[i] = 0.8 * sin(phase)
            right[i] = 0.4 * sin(phase)
        }

        let wfStereo = left.withUnsafeBufferPointer { lp in
            right.withUnsafeBufferPointer { rp in
                AudioVisualDSP.computeWaveform(left: lp.baseAddress!, right: rp.baseAddress!, frames: frames, sampleRate: sr)
            }
        }
        XCTAssertEqual(wfStereo.levels.count, 4)
        XCTAssertEqual(wfStereo.duration, 1.0, accuracy: 1e-6)
        // L=0.8, R=0.4 の平均ピーク 0.6 → 0.6 * 255 = 153 付近
        let activePeak = wfStereo.levels[0].peaks[100..<900].max() ?? 0
        XCTAssertEqual(Int(activePeak), 153, accuracy: 3)
        // 後半無音区間は 0
        let silentPeak = wfStereo.levels[0].peaks[1100..<1900].max() ?? 255
        XCTAssertEqual(silentPeak, 0)
        // 粗い mipmap 段の最大値も保存されること
        XCTAssertEqual(wfStereo.levels[3].peaks.max(), wfStereo.levels[0].peaks.max())

        // モノラル (left == right) は振幅 0.8 → 0.8 * 255 = 204 付近
        let wfMono = left.withUnsafeBufferPointer { lp in
            AudioVisualDSP.computeWaveform(left: lp.baseAddress!, right: lp.baseAddress!, frames: frames, sampleRate: sr)
        }
        let monoPeak = wfMono.levels[0].peaks[100..<900].max() ?? 0
        XCTAssertEqual(Int(monoPeak), 204, accuracy: 3)
    }

    // MARK: - 4. AudioVisualDSP vDSP スペクトログラム精度・2パス・キャンセル

    func testVDSPSpectrogramToneBinScalingAndCancellation() throws {
        let sr = 44_100.0
        let frames = 44_100 // 1.0 秒 (100 行)
        let targetBin = 100 // 100 / 1024 * 44100 ≒ 4306.64 Hz → pixel x = 100 / 2 = 50
        let freq = Double(targetBin) * sr / Double(AudioVisualDSP.fftSize)
        var mono = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            mono[i] = Float(sin(2.0 * Double.pi * freq * Double(i) / sr))
        }

        // 1) singleRowDb: 理論ピーク列 x == 50、フルスケール正弦波 (振幅 1.0) の dB が 0 dB (±0.5 dB) であること
        //    (vDSP_fft_zrip の 2 倍スケーリング補正が正しいことの厳密検証)
        let rowDb = mono.withUnsafeBufferPointer { p in
            AudioVisualDSP.singleRowDb(left: p.baseAddress!, right: p.baseAddress!, frames: frames, center: frames / 2)
        }
        XCTAssertEqual(rowDb.count, AudioVisualDSP.specWidth)
        let maxPair = try XCTUnwrap(rowDb.enumerated().max(by: { $0.element < $1.element }))
        XCTAssertEqual(maxPair.offset, targetBin / 2, "ピーク周波数列が理論ビン (x=50) と一致すること")
        XCTAssertEqual(Double(maxPair.element), 0.0, accuracy: 0.5, "フルスケール正弦波の dB スケールが 0 dB 付近であること")

        // 2) 2 パス computeSpectrogram: タイル生成・RG8Unorm サイズ・ピーク列の強度確認
        let job = AudioVisualJob()
        let spec = mono.withUnsafeBufferPointer { p in
            AudioVisualDSP.computeSpectrogram(left: p.baseAddress!, right: p.baseAddress!, frames: frames, sampleRate: sr, job: job)
        }
        let px = try XCTUnwrap(spec)
        XCTAssertEqual(px.mode, .standard)
        XCTAssertEqual(px.width, AudioVisualDSP.specWidth)
        XCTAssertEqual(px.tiles.count, 1)
        let tile = px.tiles[0]
        XCTAssertEqual(tile.rg.count, tile.width * tile.rows * 2)
        XCTAssertEqual(tile.t0, 0.0, accuracy: 1e-9)
        XCTAssertEqual(tile.t1, Double(tile.rows) / px.rowsPerSec, accuracy: 1e-9)

        // 中央行のピクセル x=50 の強度が高輝度、離れた列 x=200 は低輝度であること
        let midRow = tile.rows / 2
        let peakVal = tile.rg[(midRow * tile.width + (targetBin / 2)) * 2]
        let floorVal = tile.rg[(midRow * tile.width + 200) * 2]
        XCTAssertGreaterThan(peakVal, 200)
        XCTAssertLessThan(floorVal, 50)

        // 3) キャンセル済みジョブは即 nil を返すこと
        let cancelled = AudioVisualJob()
        cancelled.cancel()
        let nilSpec = mono.withUnsafeBufferPointer { p in
            AudioVisualDSP.computeSpectrogram(left: p.baseAddress!, right: p.baseAddress!, frames: frames, sampleRate: sr, job: cancelled)
        }
        XCTAssertNil(nilSpec)
    }


    // MARK: - 4b. メロディモード & M/S チャンネル分離 & 揺らぎ抑制 & 新規設定永続化

    func testMelodyModeHighlightsPitchAndOnsetWithoutOverCancellation() throws {
        let sr = 44_100.0
        let frames = 44_100 // 1.0 秒
        var mono = [Float](repeating: 0, count: frames)
        // 0.0〜0.25秒: 無音、0.25〜0.95秒: A4 (440Hz) + A5 (880Hz) オクターブ和音
        let onsetSample = Int(0.25 * sr)
        let endSample = Int(0.95 * sr)
        for i in onsetSample..<endSample {
            let t = Double(i) / sr
            mono[i] = Float(
                0.50 * sin(2.0 * Double.pi * 440.0 * t)
                + 0.45 * sin(2.0 * Double.pi * 880.0 * t)
            )
        }
        let job = AudioVisualJob()
        let px = try XCTUnwrap(mono.withUnsafeBufferPointer { p in
            AudioVisualDSP.computeSpectrogram(
                left: p.baseAddress!, right: p.baseAddress!,
                frames: frames, sampleRate: sr, mode: .melody, job: job
            )
        })
        XCTAssertEqual(px.mode, .melody)
        XCTAssertEqual(px.width, AudioVisualDSP.melodyWidth)
        let tile = try XCTUnwrap(px.tiles.first)
        XCTAssertEqual(tile.rg.count, tile.width * tile.rows * 2)

        let colA4 = try XCTUnwrap(AudioVisualDSP.melodyColumn(forFrequency: 440.0))
        let colA5 = try XCTUnwrap(AudioVisualDSP.melodyColumn(forFrequency: 880.0))
        let colSilent = try XCTUnwrap(AudioVisualDSP.melodyColumn(forFrequency: 622.25)) // D#5 (鳴っていない音)

        func maxNearChannel(_ col: Int, atSec sec: Double, ch: Int) -> UInt8 {
            let r = min(max(Int((sec * px.rowsPerSec).rounded()), 0), tile.rows - 1)
            let imgRow = tile.rows - 1 - r
            var m: UInt8 = 0
            for dx in -2...2 {
                let x = min(max(col + dx, 0), tile.width - 1)
                let v = tile.rg[(imgRow * tile.width + x) * 2 + ch]
                if v > m { m = v }
            }
            return m
        }

        // 持続区間 (0.60秒): 倍音引き算で消されず A4 も A5 も R チャンネルでしっかり残ること
        let rA4 = maxNearChannel(colA4, atSec: 0.60, ch: 0)
        let rA5 = maxNearChannel(colA5, atSec: 0.60, ch: 0)
        let rSilent = maxNearChannel(colSilent, atSec: 0.60, ch: 0)
        XCTAssertGreaterThan(rA4, 150, "A4 の音程線が強く表示されること")
        XCTAssertGreaterThan(rA5, 140, "オクターブ上の A5 も倍音引き算で消されずに残ること")
        XCTAssertLessThan(rSilent, 60, "鳴っていない音程は低く抑えられること")

        // 調波アタック (G チャンネル): 発音直後 (0.25〜0.34秒) のピークが持続区間 (0.65秒) より強いこと
        var attackG: UInt8 = 0
        for ms in stride(from: 250, through: 340, by: 10) {
            attackG = max(attackG, maxNearChannel(colA4, atSec: Double(ms) / 1000.0, ch: 1))
        }
        let sustainG = maxNearChannel(colA4, atSec: 0.65, ch: 1)
        XCTAssertGreaterThan(attackG, sustainG + 30, "打鍵アタック瞬間が持続区間より明るく強調されること")
    }

    func testSpectrogramChannelMSSeparation() throws {
        let sr = 44_100.0
        let frames = 4096
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        // センター音 (L == R): 440Hz, サイド音 (L == -R): 1800Hz
        for i in 0..<frames {
            let t = Double(i) / sr
            let c = Float(0.45 * sin(2.0 * Double.pi * 440.0 * t))
            let s = Float(0.45 * sin(2.0 * Double.pi * 1800.0 * t))
            left[i] = c + s
            right[i] = c - s
        }
        let centerIdx = frames / 2
        let binC = Int((440.0 / (sr / Double(AudioVisualDSP.fftSize)) / 2.0).rounded())
        let binS = Int((1800.0 / (sr / Double(AudioVisualDSP.fftSize)) / 2.0).rounded())

        func peakNear(_ row: [Float], _ bin: Int) -> Float {
            var m: Float = -120
            for d in -2...2 {
                let idx = min(max(bin + d, 0), row.count - 1)
                if row[idx] > m { m = row[idx] }
            }
            return m
        }

        let centerRow = left.withUnsafeBufferPointer { lp in
            right.withUnsafeBufferPointer { rp in
                AudioVisualDSP.singleRowDb(left: lp.baseAddress!, right: rp.baseAddress!, frames: frames, center: centerIdx, channel: .center)
            }
        }
        let sideRow = left.withUnsafeBufferPointer { lp in
            right.withUnsafeBufferPointer { rp in
                AudioVisualDSP.singleRowDb(left: lp.baseAddress!, right: rp.baseAddress!, frames: frames, center: centerIdx, channel: .side)
            }
        }

        XCTAssertGreaterThan(peakNear(centerRow, binC) - peakNear(centerRow, binS), 20.0,
                             "センター抽出ではセンター音 (440Hz) が残りサイド音 (1800Hz) が大きく減衰すること")
        XCTAssertGreaterThan(peakNear(sideRow, binS) - peakNear(sideRow, binC), 20.0,
                             "サイド抽出ではサイド音 (1800Hz) が残りセンター音 (440Hz) が大きく減衰すること")
    }

    func testEdge2DModeHighlightsAttackAndSuppressesSustain() throws {
        let sr = 44_100.0
        let frames = 44_100 // 1.0 秒
        var mono = [Float](repeating: 0, count: frames)
        // 0.0〜0.25秒: 無音、0.25〜0.90秒: 一定振幅の複数帯域和音 (急峻な立ち上がり→定常持続)
        let onsetSample = Int(0.25 * sr)
        let endSample = Int(0.90 * sr)
        for i in onsetSample..<endSample {
            let t = Double(i) / sr
            mono[i] = Float(
                0.35 * sin(2.0 * Double.pi * 110.0 * t)
                + 0.35 * sin(2.0 * Double.pi * 440.0 * t)
                + 0.30 * sin(2.0 * Double.pi * 3200.0 * t)
            )
        }
        let job = AudioVisualJob()
        let px = try XCTUnwrap(mono.withUnsafeBufferPointer { p in
            AudioVisualDSP.computeSpectrogram(
                left: p.baseAddress!, right: p.baseAddress!,
                frames: frames, sampleRate: sr, mode: .edge2D, job: job
            )
        })
        XCTAssertEqual(px.mode, .edge2D)
        XCTAssertEqual(px.width, AudioVisualDSP.edgeWidth)
        let tile = try XCTUnwrap(px.tiles.first)

        // 時刻 t (秒) に対応するタイル内行番号 (上が新しい時刻 = rows - 1 - r)
        func rowMaxG(atSec sec: Double) -> UInt8 {
            let r = min(max(Int((sec * px.rowsPerSec).rounded()), 0), tile.rows - 1)
            let imgRow = tile.rows - 1 - r
            var m: UInt8 = 0
            for x in 0..<tile.width {
                let g = tile.rg[(imgRow * tile.width + x) * 2 + 1]
                if g > m { m = g }
            }
            return m
        }

        // アタック付近 (0.24〜0.28秒) の最大エッジ強度
        var attackPeak: UInt8 = 0
        for ms in 240...280 {
            attackPeak = max(attackPeak, rowMaxG(atSec: Double(ms) / 1000.0))
        }
        // 持続区間 (0.55〜0.70秒) の最大エッジ強度
        var sustainPeak: UInt8 = 0
        for ms in stride(from: 550, through: 700, by: 10) {
            sustainPeak = max(sustainPeak, rowMaxG(atSec: Double(ms) / 1000.0))
        }

        XCTAssertGreaterThan(attackPeak, 140, "発音瞬間の立ち上がりが強く検出されること")
        XCTAssertLessThan(sustainPeak, 40, "一定持続音の余韻区間は抑えられること")
    }

    func testEdge2DSuppressFlutterReducesTremoloSparkles() throws {
        let sr = 44_100.0
        let frames = 44_100 // 1.0 秒
        var mono = [Float](repeating: 0, count: frames)
        // 0.20秒から高速トレモロ (22Hz で振幅が大きく揺らぐ音) を鳴らす
        let onsetSample = Int(0.20 * sr)
        for i in onsetSample..<frames {
            let t = Double(i) / sr
            let lfo = 0.55 + 0.45 * sin(2.0 * Double.pi * 22.0 * t)
            let carrier = 0.4 * sin(2.0 * Double.pi * 600.0 * t) + 0.4 * sin(2.0 * Double.pi * 1800.0 * t)
            mono[i] = Float(lfo * carrier)
        }
        let job = AudioVisualJob()
        let rawPx = try XCTUnwrap(mono.withUnsafeBufferPointer { p in
            AudioVisualDSP.computeSpectrogram(
                left: p.baseAddress!, right: p.baseAddress!,
                frames: frames, sampleRate: sr,
                mode: .edge2D, channel: .mid, suppressFlutter: false, job: job
            )
        })
        let supPx = try XCTUnwrap(mono.withUnsafeBufferPointer { p in
            AudioVisualDSP.computeSpectrogram(
                left: p.baseAddress!, right: p.baseAddress!,
                frames: frames, sampleRate: sr,
                mode: .edge2D, channel: .mid, suppressFlutter: true, job: job
            )
        })
        let rawTile = try XCTUnwrap(rawPx.tiles.first)
        let supTile = try XCTUnwrap(supPx.tiles.first)

        func meanEdgeG(_ px: SpectrogramPixels, _ tile: SpectrogramTilePixels, t0: Double, t1: Double) -> Double {
            let r0 = max(0, Int((t0 * px.rowsPerSec).rounded()))
            let r1 = min(tile.rows - 1, Int((t1 * px.rowsPerSec).rounded()))
            var sum = 0.0
            var cnt = 0
            for r in r0...r1 {
                let imgRow = tile.rows - 1 - r
                for x in 0..<tile.width {
                    sum += Double(tile.rg[(imgRow * tile.width + x) * 2 + 1])
                    cnt += 1
                }
            }
            return cnt > 0 ? sum / Double(cnt) : 0
        }

        let rawFlutter = meanEdgeG(rawPx, rawTile, t0: 0.45, t1: 0.85)
        let supFlutter = meanEdgeG(supPx, supTile, t0: 0.45, t1: 0.85)
        XCTAssertLessThan(supFlutter, rawFlutter * 0.75, "揺らぎ抑制 ON でトレモロによる星屑エッジが有意に減ること")
    }

    func testAudioVisualSettingsPersistenceAndClamping() throws {
        let suiteName = "test.audiovisual.settings.\(UUID().uuidString)"
        let ud = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { ud.removePersistentDomain(forName: suiteName) }

        do {
            let s = EditorSettings(defaults: ud)
            s.waveformOpacity = 0.75
            s.waveformContrast = 1.8
            s.spectrogramMode = .melody
            s.spectrogramChannel = .center
            s.spectrogramSuppressFlutter = true
            s.spectrogramOpacity = 0.65
            s.spectrogramContrast = 2.2
            s.melodyStrength = 0.9
            s.melodyThreshold = 0.3
            s.edgeStrength = 0.7
            s.edgeThreshold = 0.4
            s.flushPendingSaves()
        }

        let reloaded = EditorSettings(defaults: ud)
        XCTAssertEqual(reloaded.waveformOpacity, 0.75, accuracy: 1e-6)
        XCTAssertEqual(reloaded.waveformContrast, 1.8, accuracy: 1e-6)
        XCTAssertEqual(reloaded.spectrogramMode, .melody)
        XCTAssertEqual(reloaded.spectrogramChannel, .center)
        XCTAssertTrue(reloaded.spectrogramSuppressFlutter)
        XCTAssertEqual(reloaded.spectrogramOpacity, 0.65, accuracy: 1e-6)
        XCTAssertEqual(reloaded.spectrogramContrast, 2.2, accuracy: 1e-6)
        XCTAssertEqual(reloaded.melodyStrength, 0.9, accuracy: 1e-6)
        XCTAssertEqual(reloaded.melodyThreshold, 0.3, accuracy: 1e-6)
        XCTAssertEqual(reloaded.edgeStrength, 0.7, accuracy: 1e-6)
        XCTAssertEqual(reloaded.edgeThreshold, 0.4, accuracy: 1e-6)

        // 旧バージョンの "harmonic" 保存値が .melody に自動移行されること
        let legacySuite = "test.audiovisual.legacy.\(UUID().uuidString)"
        let legacyUD = try XCTUnwrap(UserDefaults(suiteName: legacySuite))
        defer { legacyUD.removePersistentDomain(forName: legacySuite) }
        legacyUD.set("harmonic", forKey: "editor.spectrogramMode")
        legacyUD.set(0.85, forKey: "editor.harmonicStrength")
        legacyUD.set(0.25, forKey: "editor.harmonicThreshold")
        let migrated = EditorSettings(defaults: legacyUD)
        XCTAssertEqual(migrated.spectrogramMode, .melody)
        XCTAssertEqual(migrated.melodyStrength, 0.85, accuracy: 1e-6)
        XCTAssertEqual(migrated.melodyThreshold, 0.25, accuracy: 1e-6)
    }

    // MARK: - 5. AudioVisualCache OFF / メモリ警告での即時解放

    func testAudioVisualCacheComputesAndEvictsOnOffAndMemoryWarning() throws {
        let wavURL = try XCTUnwrap(KeySound.resourceURL(for: .sampleNormal))
        let song = try SongPCM.decode(url: wavURL)
        let cache = AudioVisualCache(song: song)

        let wfReady = expectation(description: "waveform ready")
        let spReady = expectation(description: "spectrogram ready")
        var wfDone = false
        var spDone = false
        cache.onReady = {
            if !wfDone && cache.waveform != nil {
                wfDone = true
                wfReady.fulfill()
            }
            if !spDone && cache.spectrogram != nil {
                spDone = true
                spReady.fulfill()
            }
        }
        cache.ensureWaveform(true)
        cache.ensureSpectrogram(true)
        wait(for: [wfReady, spReady], timeout: 5.0)
        XCTAssertNotNil(cache.waveform)
        XCTAssertNotNil(cache.spectrogram)

        // 個別 OFF で対応側だけが即時解放されること
        cache.ensureSpectrogram(false)
        XCTAssertNil(cache.spectrogram)
        XCTAssertNotNil(cache.waveform)

        // evictAll (メモリ警告時) で残りも解放されること
        cache.evictAll()
        XCTAssertNil(cache.waveform)
        XCTAssertNil(cache.spectrogram)
    }

    // MARK: - 6. SongPCM デコード・モノラル省メモリ・SongPCMSource

    func testSongPCMDecodeMonoAndPCMSourceSeekRead() throws {
        let url = try XCTUnwrap(KeySound.resourceURL(for: .hit))
        let song = try SongPCM.decode(url: url)
        XCTAssertGreaterThan(song.frames, 100)
        XCTAssertEqual(song.sampleRate, 44_100, accuracy: 1.0)
        // バンドルの hit.wav はモノラルなので左右が同一ポインタを共有していること
        if song.isMono {
            XCTAssertEqual(song.left, song.right)
        }

        let src = SongPCMSource(song)
        src.seek(to: 10)
        var outL = [Float](repeating: 0, count: 64)
        var outR = [Float](repeating: 0, count: 64)
        let got = outL.withUnsafeMutableBufferPointer { l in
            outR.withUnsafeMutableBufferPointer { r in
                src.read(into: l.baseAddress!, r.baseAddress!, frames: 64)
            }
        }
        XCTAssertEqual(got, min(64, song.frames - 10))
        for i in 0..<got {
            XCTAssertEqual(outL[i], song.left[10 + i], accuracy: 1e-7)
            XCTAssertEqual(outR[i], song.right[10 + i], accuracy: 1e-7)
        }
    }

    // MARK: - 7. AudioEngineHost / KeySound 単一エンジン統合

    func testKeySoundSharesUnifiedAudioEngineHost() {
        XCTAssertTrue(KeySound.shared.host === AudioEngineHost.shared)
        KeySound.shared.select(.sampleNormal)
        KeySound.shared.volume = 0.65
        XCTAssertEqual(KeySound.shared.volume, 0.65, accuracy: 1e-6)
        KeySound.shared.volume = 1.5
        XCTAssertEqual(KeySound.shared.volume, 1.0, accuracy: 1e-6)
        KeySound.shared.volume = -0.3
        XCTAssertEqual(KeySound.shared.volume, 0.0, accuracy: 1e-6)
        KeySound.shared.volume = 0.8
        KeySound.shared.cancelScheduled()
    }
}
