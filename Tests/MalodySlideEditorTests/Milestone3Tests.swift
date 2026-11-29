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

        // 2) 2 パス computeSpectrogram: タイル生成・RGBA サイズ・ピーク列の輝度確認
        let job = AudioVisualJob()
        let spec = mono.withUnsafeBufferPointer { p in
            AudioVisualDSP.computeSpectrogram(left: p.baseAddress!, right: p.baseAddress!, frames: frames, sampleRate: sr, job: job)
        }
        let px = try XCTUnwrap(spec)
        XCTAssertEqual(px.width, AudioVisualDSP.specWidth)
        XCTAssertEqual(px.tiles.count, 1)
        let tile = px.tiles[0]
        XCTAssertEqual(tile.rgba.count, tile.width * tile.rows * 4)
        XCTAssertEqual(tile.t0, 0.0, accuracy: 1e-9)
        XCTAssertEqual(tile.t1, Double(tile.rows) / px.rowsPerSec, accuracy: 1e-9)

        // 中央行のピクセル x=50 のアルファが高輝度、離れた列 x=200 は低輝度であること
        let midRow = tile.rows / 2
        let peakAlpha = tile.rgba[(midRow * tile.width + (targetBin / 2)) * 4 + 3]
        let floorAlpha = tile.rgba[(midRow * tile.width + 200) * 4 + 3]
        XCTAssertGreaterThan(peakAlpha, 200)
        XCTAssertLessThan(floorAlpha, 50)

        // 3) キャンセル済みジョブは即 nil を返すこと
        let cancelled = AudioVisualJob()
        cancelled.cancel()
        let nilSpec = mono.withUnsafeBufferPointer { p in
            AudioVisualDSP.computeSpectrogram(left: p.baseAddress!, right: p.baseAddress!, frames: frames, sampleRate: sr, job: cancelled)
        }
        XCTAssertNil(nilSpec)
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
