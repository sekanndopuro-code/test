import Foundation
import Accelerate

// MARK: - 波形 / スペクトログラムの計算 (SETTING の「波形を表示」「スペクトログラムを表示」)
//
// Apple 純正 `Accelerate` (`vDSP` / `vForce`) を用いたネイティブ SIMD 実装。
//   ・波形: `vDSP_vasm` + `vDSP_maxmgv` で曲全体を 2000 個/秒のピーク表にし、4 倍ずつ粗くした 4 段 mipmap を構築
//   ・スペクトログラム (3 モード × M/S チャンネル分離 × 揺らぎ抑制、共通 RG8Unorm 2ch 出力 → Metal シェーダーで即時調整):
//       1) 通常 (.standard): 1024 点 FFT (リニア 256px) + 揺らぎ抑制時 HPSS 時間中央値フィルタ
//       2) メロディ (.melody): マルチレゾリューション FFT (4096/2048 点) + 対数音階 (C1〜C7, 288px)
//          + HPSS 調波抽出 (R) + 調波アタック抽出 (G) + 局所自動ゲイン (AGC)
//       3) 2Dエッジ強調 (.edge2D): 512 点高レート FFT (Mel 256px, 160 rows/s) + 余韻除去 + 2D アタックエッジ抽出
//          + 揺らぎ抑制時 (時間平滑化 + 緩やかエンベロープ減衰で星屑ノイズを抑制)

// MARK: データ

/// スペクトログラムの表示モード
enum SpectrogramMode: String, CaseIterable, Equatable, Hashable, Sendable {
    case standard
    case melody
    case edge2D

    var title: String {
        switch self {
        case .standard: return "通常"
        case .melody:   return "メロディ"
        case .edge2D:   return "2Dエッジ強調"
        }
    }

    var shaderModeID: UInt32 {
        switch self {
        case .standard: return 0
        case .melody:   return 1
        case .edge2D:   return 2
        }
    }

    /// 旧バージョンの保存値 ("harmonic") を `.melody` へ移行して復元する
    static func fromStoredRawValue(_ raw: String) -> SpectrogramMode? {
        if raw == "harmonic" { return .melody }
        return SpectrogramMode(rawValue: raw)
    }
}

/// スペクトログラムのステレオチャンネル分離 (M/S)
enum SpectrogramChannel: String, CaseIterable, Equatable, Hashable, Sendable {
    case mid
    case center
    case side

    var title: String {
        switch self {
        case .mid:    return "標準 (Mid)"
        case .center: return "センター"
        case .side:   return "サイド"
        }
    }
}

/// スペクトログラムの計算条件 (キャッシュキーを兼ねる)
struct SpectrogramOptions: Equatable, Hashable, Sendable {
    var mode: SpectrogramMode = .standard
    var channel: SpectrogramChannel = .mid
    var suppressFlutter: Bool = false

    var displayLabel: String {
        var parts: [String] = []
        if mode != .standard { parts.append(mode.title) }
        if channel != .mid { parts.append(channel.title) }
        if suppressFlutter { parts.append("揺らぎ抑制") }
        return parts.isEmpty ? "スペクトログラム" : "スペクトログラム (" + parts.joined(separator: "・") + ")"
    }
}

/// 波形の山の高さの表 1 段ぶん (rate = 1 秒あたりの個数)
struct WaveformLevel {
    let rate: Double
    let peaks: [UInt8]          // 0...255 = 絶対値 0...1
}

struct WaveformData {
    let duration: Double        // 曲の長さ (秒)
    let levels: [WaveformLevel] // [0] がいちばん細かい (2000/秒)。後ろほど 4 倍ずつ粗い
}

/// スペクトログラムのタイル 1 枚ぶんの画素 (RG8Unorm: 2 bytes/px)。
/// R = ベース正規化強度 (0...255)、G = モード強調強度 (0...255)。
/// 画像の 1 行目 (上) = 後の時刻 (t1)、最後の行 (下) = 前の時刻 (t0)。
struct SpectrogramTilePixels {
    let t0: Double
    let t1: Double
    let width: Int
    let rows: Int
    let rg: Data                // width * rows * 2 bytes
}

struct SpectrogramPixels {
    let options: SpectrogramOptions
    var mode: SpectrogramMode { options.mode }
    let duration: Double
    let width: Int
    let rowsPerSec: Double
    let tiles: [SpectrogramTilePixels]
}

/// 計算の中止の目印 (EditorState 終了や設定 OFF 時に立てる)。背景スレッドから読むのでロックで守る
final class AudioVisualJob: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
    func cancel() {
        lock.lock()
        flag = true
        lock.unlock()
    }
}

/// 画面の 1 区間: 譜面の時刻 t0...t1 (秒) が、画面の高さ y0...y1 に一直線に並ぶ
struct VisualSegment {
    var t0: Double
    var t1: Double
    var y0: Double
    var y1: Double
}

/// スペクトログラムのタイル 1 枚を、画面のどこにどう貼るか
struct SpectrogramPlacement {
    let tileIndex: Int
    /// 見せる範囲 (画面の高さ)。この範囲の外は、タイルを貼っても切り取る
    let clipTop: Double
    let clipBottom: Double
    /// タイルの画像ぜんぶを貼る矩形の上端 / 下端 (rectTop < rectBottom)。clip より外へ伸びてよい
    let rectTop: Double
    let rectBottom: Double
    /// true: 時刻が下へ進む向き (FX 表示の逆走) なので、上下を反転して貼る
    let flipped: Bool
}

/// 波形の横線 1 本 (y = 画面の高さ / frac = 山の高さ 0...1)
struct WaveformLine {
    let y: Double
    let frac: Double
}

// MARK: 計算本体

enum AudioVisualDSP {
    static let fftSize = 1024
    static let fftLog2: vDSP_Length = 10
    static let halfFFT = 512                // 周波数の本数
    static let specWidth = 256              // 通常モードの横の画素数 (周波数 2 本の最大値を 1 画素にする)
    static let tileRows = 512               // タイル 1 枚の行数
    static let waveBaseRate = 2000.0        // 波形のいちばん細かい表の、1 秒あたりの個数
    static let waveLevelCount = 4           // 波形の表の段数 (2000 → 500 → 125 → 31.25 個/秒)

    // メロディモード定数 (C1〜C7, 72 半音 × 4px = 288px)
    static let melodyFFTSizeLow = 4096
    static let melodyFFTLog2Low: vDSP_Length = 12
    static let melodyFFTSizeHigh = 2048
    static let melodyFFTLog2High: vDSP_Length = 11
    static let melodyMidiMin = 24.0         // C1 (32.703 Hz)
    static let melodyMidiMax = 96.0         // C7 (2093.005 Hz)
    static let melodyBinsPerSemitone = 4
    static let melodyWidth = 288            // 72 * 4

    // 2Dエッジ強調モード定数 (512 点高レート Mel スケール 256px)
    static let edgeFFTSize = 512
    static let edgeFFTLog2: vDSP_Length = 9
    static let edgeHalfFFT = 256
    static let edgeWidth = 256
    static let edgeMinFreq = 35.0
    static let edgeMaxFreq = 16_000.0

    /// 全モード共通のカラー LUT (256 × RGBA8 乗算済みアルファ: 黒 → 濃い藍 → 赤 → だいだい → 金色)
    static var colorLUT: [UInt8] { SpectrumTables.shared.lut }

    /// 0...1 の値に 0 と 1 を固定したまま S 字コントラストカーブを適用する (GPU シェーダーと同一式)
    @inline(__always)
    static func applyContrast(_ v: Double, contrast: Double) -> Double {
        let x = min(max(v, 0.0), 1.0)
        if x <= 0.0 || x >= 1.0 { return x }
        let c = max(contrast, 0.1)
        if abs(c - 1.0) < 1e-4 { return x }
        if x < 0.5 {
            return 0.5 * pow(2.0 * x, c)
        } else {
            return 1.0 - 0.5 * pow(2.0 * (1.0 - x), c)
        }
    }

    /// メロディモードにおける周波数 (Hz) → 横方向列インデックス (0..<melodyWidth)
    static func melodyColumn(forFrequency freq: Double) -> Int? {
        guard freq > 0 else { return nil }
        let midi = 69.0 + 12.0 * log2(freq / 440.0)
        let col = Int(((midi - melodyMidiMin) * Double(melodyBinsPerSemitone)).rounded())
        guard col >= 0 && col < melodyWidth else { return nil }
        return col
    }

    // MARK: 波形 (Accelerate vDSP)

    /// 曲全体の「山の高さ」の表 (mipmap) を作る。左右は平均 (モノラル時は `left == right` で加算を省略)。
    /// `vDSP_vasm` + `vDSP_maxmgv` で SIMD 処理するため、3 分の曲でも数 ms〜十数 ms で完了する。
    static func computeWaveform(left: UnsafePointer<Float>, right: UnsafePointer<Float>,
                                frames: Int, sampleRate sr: Double,
                                job: AudioVisualJob? = nil) -> WaveformData {
        guard frames > 0, sr > 0 else {
            return WaveformData(duration: 0, levels: [WaveformLevel(rate: waveBaseRate, peaks: [0])])
        }
        let duration = Double(frames) / sr
        let baseRate = waveBaseRate
        let baseCount = max(1, Int((duration * baseRate).rounded(.up)))
        let isMono = (left == right)
        var base = [UInt8](repeating: 0, count: baseCount)

        base.withUnsafeMutableBufferPointer { out in
            if isMono {
                for i in 0..<baseCount {
                    if (i & 0x3FF) == 0, job?.isCancelled == true { return }
                    let s0 = Int((Double(i) * sr / baseRate).rounded(.down))
                    let s1 = min(frames, Int((Double(i + 1) * sr / baseRate).rounded(.up)))
                    let len = s1 - s0
                    guard len > 0 else { continue }
                    var maxAbs: Float = 0
                    vDSP_maxmgv(left + s0, 1, &maxAbs, vDSP_Length(len))
                    out[i] = UInt8((min(1, maxAbs) * 255).rounded())
                }
            } else {
                let chunkFrames = 65536
                let monoBuf = UnsafeMutablePointer<Float>.allocate(capacity: chunkFrames)
                defer { monoBuf.deallocate() }
                var halfScalar: Float = 0.5
                var chunkStart = -1
                var chunkEnd = -1

                for i in 0..<baseCount {
                    if (i & 0x3FF) == 0, job?.isCancelled == true { return }
                    let s0 = Int((Double(i) * sr / baseRate).rounded(.down))
                    let s1 = min(frames, Int((Double(i + 1) * sr / baseRate).rounded(.up)))
                    guard s1 > s0 else { continue }

                    var maxAbs: Float = 0
                    var cur = s0
                    while cur < s1 {
                        if cur < chunkStart || cur >= chunkEnd {
                            chunkStart = cur
                            chunkEnd = min(frames, cur + chunkFrames)
                            let cnt = chunkEnd - chunkStart
                            vDSP_vasm(left + chunkStart, 1, right + chunkStart, 1, &halfScalar, monoBuf, 1, vDSP_Length(cnt))
                        }
                        let segEnd = min(s1, chunkEnd)
                        let segLen = segEnd - cur
                        var segMax: Float = 0
                        vDSP_maxmgv(monoBuf + (cur - chunkStart), 1, &segMax, vDSP_Length(segLen))
                        if segMax > maxAbs { maxAbs = segMax }
                        cur = segEnd
                    }
                    out[i] = UInt8((min(1, maxAbs) * 255).rounded())
                }
            }
        }

        if job?.isCancelled == true { return WaveformData(duration: duration, levels: []) }
        var levels: [WaveformLevel] = [WaveformLevel(rate: baseRate, peaks: base)]
        var prev = base
        var prevRate = baseRate
        for _ in 1..<waveLevelCount {
            let nextLen = max(1, (prev.count + 3) / 4)
            var next = [UInt8](repeating: 0, count: nextLen)
            prev.withUnsafeBufferPointer { src in
                next.withUnsafeMutableBufferPointer { dst in
                    for i in 0..<nextLen {
                        let start = i * 4
                        let end = min(src.count, start + 4)
                        var m: UInt8 = 0
                        var j = start
                        while j < end {
                            let v = src[j]
                            if v > m { m = v }
                            j += 1
                        }
                        dst[i] = m
                    }
                }
            }
            prevRate /= 4
            levels.append(WaveformLevel(rate: prevRate, peaks: next))
            prev = next
        }
        return WaveformData(duration: duration, levels: levels)
    }

    // MARK: スペクトログラム (ディスパッチャ)

    /// 指定オプションで曲全体を解析し、512 行ずつのタイル (RG8Unorm `Data`) に切って返す。中止されたら nil。
    static func computeSpectrogram(left: UnsafePointer<Float>, right: UnsafePointer<Float>,
                                   frames: Int, sampleRate sr: Double,
                                   options: SpectrogramOptions,
                                   job: AudioVisualJob) -> SpectrogramPixels? {
        switch options.mode {
        case .standard:
            return computeStandardSpectrogram(left: left, right: right, frames: frames, sampleRate: sr, options: options, job: job)
        case .melody:
            return computeMelodySpectrogram(left: left, right: right, frames: frames, sampleRate: sr, options: options, job: job)
        case .edge2D:
            return computeEdge2DSpectrogram(left: left, right: right, frames: frames, sampleRate: sr, options: options, job: job)
        }
    }

    /// モードのみ指定する互換オーバーロード
    static func computeSpectrogram(left: UnsafePointer<Float>, right: UnsafePointer<Float>,
                                   frames: Int, sampleRate sr: Double,
                                   mode: SpectrogramMode = .standard,
                                   channel: SpectrogramChannel = .mid,
                                   suppressFlutter: Bool = false,
                                   job: AudioVisualJob) -> SpectrogramPixels? {
        computeSpectrogram(
            left: left, right: right, frames: frames, sampleRate: sr,
            options: SpectrogramOptions(mode: mode, channel: channel, suppressFlutter: suppressFlutter),
            job: job
        )
    }

    // MARK: モード 1: 通常スペクトログラム (1024 点実数 FFT / リニア 256px)

    private static func computeStandardSpectrogram(
        left: UnsafePointer<Float>, right: UnsafePointer<Float>,
        frames: Int, sampleRate sr: Double,
        options: SpectrogramOptions,
        job: AudioVisualJob
    ) -> SpectrogramPixels? {
        guard frames > 0, sr > 0 else { return nil }
        let tables = SpectrumTables.shared
        guard let fftSetup = tables.fftSetup else { return nil }

        let width = specWidth
        let duration = Double(frames) / sr
        let rowsPerSec: Double = duration > 600 ? 60 : 100
        let totalRows = max(1, Int((duration * rowsPerSec).rounded(.up)))
        let isMono = (left == right)
        let channel = options.channel
        let suppressFlutter = options.suppressFlutter

        let histBins = 256
        let histMin: Float = -120
        let histMax: Float = 12
        let histScale = Float(histBins) / (histMax - histMin)

        let sampleStride: Int = totalRows <= 2048 ? 1 : (totalRows <= 24_000 ? 2 : 4)
        let sampledRowCount = (totalRows + sampleStride - 1) / sampleStride

        var globalHist = [UInt32](repeating: 0, count: histBins)
        let histLock = NSLock()
        let rowsPerChunk = 64
        let chunkCount = (sampledRowCount + rowsPerChunk - 1) / rowsPerChunk

        DispatchQueue.concurrentPerform(iterations: chunkCount) { ci in
            if job.isCancelled { return }
            let scratch = FFTWorkerScratch()
            var hist = [UInt32](repeating: 0, count: histBins)
            let sStart = ci * rowsPerChunk
            let sEnd = min(sampledRowCount, sStart + rowsPerChunk)

            for sIdx in sStart..<sEnd {
                if (sIdx & 0x1F) == 0, job.isCancelled { return }
                let row = sIdx * sampleStride
                let center = Int((((Double(row) + 0.5) / rowsPerSec) * sr).rounded())
                computeRowDb(
                    left: left, right: right, isMono: isMono, channel: channel, frames: frames,
                    center: center, fftSetup: fftSetup, hann: tables.hann,
                    scratch: scratch
                )
                let dbPtr = scratch.rowDb
                for x in 0..<width {
                    var db = dbPtr[x]
                    if !db.isFinite { db = histMin }
                    var h = Int((db - histMin) * histScale)
                    if h < 0 { h = 0 } else if h > histBins - 1 { h = histBins - 1 }
                    hist[h] += 1
                }
            }
            histLock.lock()
            for h in 0..<histBins { globalHist[h] += hist[h] }
            histLock.unlock()
        }
        if job.isCancelled { return nil }

        let p998Db = histogramPercentile(globalHist, totalCount: sampledRowCount * width,
                                         percentile: 0.9985, minVal: histMin, maxVal: histMax, fallback: -12)
        let refMaxDb = max(-28, min(6, p998Db + 2))
        let refMinDb = refMaxDb - 74
        let invRange = 1 / (refMaxDb - refMinDb)

        let tileCount = (totalRows + tileRows - 1) / tileRows
        let results = TileResults(count: tileCount)
        let medHalf = suppressFlutter ? 2 : 0 // 5行中央値フィルタ (50ms窓)

        DispatchQueue.concurrentPerform(iterations: tileCount) { ti in
            if job.isCancelled { return }
            let scratch = FFTWorkerScratch()
            let rowStart = ti * tileRows
            let rows = min(tileRows, totalRows - rowStart)
            var rg = Data(count: width * rows * 2)

            if medHalf == 0 {
                rg.withUnsafeMutableBytes { rawBuf in
                    guard let px = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                    for r in 0..<rows {
                        if (r & 0x1F) == 0, job.isCancelled { return }
                        let row = rowStart + r
                        let center = Int((((Double(row) + 0.5) / rowsPerSec) * sr).rounded())
                        computeRowDb(
                            left: left, right: right, isMono: isMono, channel: channel, frames: frames,
                            center: center, fftSetup: fftSetup, hann: tables.hann,
                            scratch: scratch
                        )
                        let dst = (rows - 1 - r) * width * 2
                        let dbPtr = scratch.rowDb
                        for x in 0..<width {
                            var db = dbPtr[x]
                            if !db.isFinite { db = histMin }
                            var norm = (db - refMinDb) * invRange
                            if norm < 0 { norm = 0 } else if norm > 1 { norm = 1 }
                            let v = UInt8((norm * 255).rounded())
                            let p = dst + x * 2
                            px[p] = v
                            px[p + 1] = v
                        }
                    }
                }
            } else {
                // 揺らぎ抑制 ON: 前後パディング行込みで時間方向中央値フィルタ (HPSS調波寄り)
                let bufRows = rows + medHalf * 2
                var dbGrid = [Float](repeating: histMin, count: bufRows * width)
                for br in 0..<bufRows {
                    if (br & 0x1F) == 0, job.isCancelled { return }
                    let globalRow = min(max(rowStart + br - medHalf, 0), totalRows - 1)
                    let center = Int((((Double(globalRow) + 0.5) / rowsPerSec) * sr).rounded())
                    computeRowDb(
                        left: left, right: right, isMono: isMono, channel: channel, frames: frames,
                        center: center, fftSetup: fftSetup, hann: tables.hann,
                        scratch: scratch
                    )
                    let dstOff = br * width
                    let dbPtr = scratch.rowDb
                    for x in 0..<width {
                        let d = dbPtr[x]
                        dbGrid[dstOff + x] = d.isFinite ? d : histMin
                    }
                }
                if job.isCancelled { return }

                var winBuf = [Float](repeating: 0, count: medHalf * 2 + 1)
                rg.withUnsafeMutableBytes { rawBuf in
                    guard let px = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                    for r in 0..<rows {
                        if (r & 0xF) == 0, job.isCancelled { return }
                        let centerBr = r + medHalf
                        let dst = (rows - 1 - r) * width * 2
                        for x in 0..<width {
                            let med = medianVertical(dbGrid, width: width, centerRow: centerBr, col: x, halfWin: medHalf, scratch: &winBuf)
                            var norm = (med - refMinDb) * invRange
                            if norm < 0 { norm = 0 } else if norm > 1 { norm = 1 }
                            let v = UInt8((norm * 255).rounded())
                            let p = dst + x * 2
                            px[p] = v
                            px[p + 1] = v
                        }
                    }
                }
            }

            if job.isCancelled { return }
            results.set(ti, SpectrogramTilePixels(
                t0: Double(rowStart) / rowsPerSec,
                t1: Double(rowStart + rows) / rowsPerSec,
                width: width, rows: rows, rg: rg))
        }
        if job.isCancelled { return nil }

        guard let tiles = results.collect() else { return nil }
        return SpectrogramPixels(options: options, duration: duration, width: width, rowsPerSec: rowsPerSec, tiles: tiles)
    }

    // MARK: モード 2: メロディモード (マルチレゾ対数 FFT + HPSS 調波抽出 + 調波アタック + 局所 AGC)

    private static func computeMelodySpectrogram(
        left: UnsafePointer<Float>, right: UnsafePointer<Float>,
        frames: Int, sampleRate sr: Double,
        options: SpectrogramOptions,
        job: AudioVisualJob
    ) -> SpectrogramPixels? {
        guard frames > 0, sr > 0 else { return nil }
        let tables = SpectrumTables.shared
        guard let fftLow = tables.fftSetup4096, let fftHigh = tables.fftSetup2048 else { return nil }

        let width = melodyWidth
        let duration = Double(frames) / sr
        let rowsPerSec: Double = duration > 600 ? 60 : 100
        let totalRows = max(1, Int((duration * rowsPerSec).rounded(.up)))
        let isMono = (left == right)
        let channel = options.channel
        let suppressFlutter = options.suppressFlutter

        // 各対数ビン (C1〜C7, 288 bins) の FFT ビン位置と低域/高域クロスフェード重みを事前計算
        let nyquist = sr * 0.5
        let binScaleLow = Double(melodyFFTSizeLow) / sr
        let binScaleHigh = Double(melodyFFTSizeHigh) / sr
        var binPosLow = [Float](repeating: 0, count: width)
        var binPosHigh = [Float](repeating: 0, count: width)
        var highMix = [Float](repeating: 0, count: width)

        for b in 0..<width {
            let midi = melodyMidiMin + Double(b) / Double(melodyBinsPerSemitone)
            let freq = 440.0 * pow(2.0, (midi - 69.0) / 12.0)
            if freq < nyquist - 1.0 {
                binPosLow[b] = Float(freq * binScaleLow)
                binPosHigh[b] = Float(freq * binScaleHigh)
            } else {
                binPosLow[b] = -1
                binPosHigh[b] = -1
            }
            // MIDI 56 (G#3, ~208Hz) 〜 MIDI 64 (E4, ~330Hz) で 4096 点から 2048 点へ滑らかに移行
            let t = (midi - 56.0) / 8.0
            highMix[b] = Float(min(max(t, 0.0), 1.0))
        }

        // Pass 1: 曲全体の対数スペクトル基準レベル (globalRefMaxDb) をヒストグラム集計
        let histBins = 256
        let dbMin: Float = -120
        let dbMax: Float = 12
        let dbScale = Float(histBins) / (dbMax - dbMin)

        let sampleStride: Int = totalRows <= 1536 ? 1 : (totalRows <= 18_000 ? 2 : 4)
        let sampledRowCount = (totalRows + sampleStride - 1) / sampleStride

        var globalDbHist = [UInt32](repeating: 0, count: histBins)
        let histLock = NSLock()
        let rowsPerChunk = 48
        let chunkCount = (sampledRowCount + rowsPerChunk - 1) / rowsPerChunk

        DispatchQueue.concurrentPerform(iterations: chunkCount) { ci in
            if job.isCancelled { return }
            let scratch = MelodyWorkerScratch()
            var dbHist = [UInt32](repeating: 0, count: histBins)
            let sStart = ci * rowsPerChunk
            let sEnd = min(sampledRowCount, sStart + rowsPerChunk)

            for sIdx in sStart..<sEnd {
                if (sIdx & 0x0F) == 0, job.isCancelled { return }
                let row = sIdx * sampleStride
                let center = Int((((Double(row) + 0.5) / rowsPerSec) * sr).rounded())
                computeMelodyLogRow(
                    left: left, right: right, isMono: isMono, channel: channel, frames: frames, center: center,
                    fftLow: fftLow, hannLow: tables.hann4096,
                    fftHigh: fftHigh, hannHigh: tables.hann2048,
                    binPosLow: binPosLow, binPosHigh: binPosHigh, highMix: highMix,
                    scratch: scratch
                )
                for x in 0..<width {
                    var db = scratch.logDb[x]
                    if !db.isFinite { db = dbMin }
                    var hi = Int((db - dbMin) * dbScale)
                    if hi < 0 { hi = 0 } else if hi >= histBins { hi = histBins - 1 }
                    dbHist[hi] += 1
                }
            }
            histLock.lock()
            for h in 0..<histBins { globalDbHist[h] += dbHist[h] }
            histLock.unlock()
        }
        if job.isCancelled { return nil }

        let p998Db = histogramPercentile(globalDbHist, totalCount: sampledRowCount * width,
                                         percentile: 0.9985, minVal: dbMin, maxVal: dbMax, fallback: -12)
        let globalRefMaxDb = max(-28, min(6, p998Db + 1.5))

        // Pass 2: タイル単位で HPSS 調波抽出 (R) + 調波アタック差分 (G) + 局所 AGC を計算
        let tileCount = (totalRows + tileRows - 1) / tileRows
        let results = TileResults(count: tileCount)

        // 時間方向中央値フィルタの半幅: 通常 ±3行 (70ms)、揺らぎ抑制 ON で ±6行 (130ms)
        let timeHalf = suppressFlutter ? 6 : 3
        // 周波数方向中央値フィルタの半幅: ±6px (±1.5半音) で打楽器横線・広帯域の壁を推定
        let freqHalf = 6
        // 調波アタック差分計算用の事前パディング (過去3行)
        let onsetLookback = 3
        let padBefore = timeHalf + onsetLookback
        let padAfter = timeHalf

        DispatchQueue.concurrentPerform(iterations: tileCount) { ti in
            if job.isCancelled { return }
            let scratch = MelodyWorkerScratch()
            let rowStart = ti * tileRows
            let rows = min(tileRows, totalRows - rowStart)
            var rg = Data(count: width * rows * 2)

            let bufRows = rows + padBefore + padAfter
            var logGrid = [Float](repeating: dbMin, count: bufRows * width)

            for br in 0..<bufRows {
                if (br & 0x0F) == 0, job.isCancelled { return }
                let globalRow = min(max(rowStart + br - padBefore, 0), totalRows - 1)
                let center = Int((((Double(globalRow) + 0.5) / rowsPerSec) * sr).rounded())
                computeMelodyLogRow(
                    left: left, right: right, isMono: isMono, channel: channel, frames: frames, center: center,
                    fftLow: fftLow, hannLow: tables.hann4096,
                    fftHigh: fftHigh, hannHigh: tables.hann2048,
                    binPosLow: binPosLow, binPosHigh: binPosHigh, highMix: highMix,
                    scratch: scratch
                )
                let dstOff = br * width
                for x in 0..<width {
                    let d = scratch.logDb[x]
                    logGrid[dstOff + x] = d.isFinite ? d : dbMin
                }
            }
            if job.isCancelled { return }

            // HPSS 調波スペクトル harmGrid (rows + onsetLookback 行分) を構築
            let harmRows = rows + onsetLookback
            var harmGrid = [Float](repeating: dbMin, count: harmRows * width)
            var rowPeakDb = [Float](repeating: dbMin, count: harmRows)
            var tWin = [Float](repeating: 0, count: timeHalf * 2 + 1)
            var fWin = [Float](repeating: 0, count: freqHalf * 2 + 1)

            for hr in 0..<harmRows {
                if (hr & 0x1F) == 0, job.isCancelled { return }
                let br = hr + timeHalf
                let rowOff = br * width
                let hOff = hr * width
                var localPeak: Float = dbMin

                for x in 0..<width {
                    let hMed = medianVertical(logGrid, width: width, centerRow: br, col: x, halfWin: timeHalf, scratch: &tWin)
                    let pMed = medianHorizontal(logGrid, rowOffset: rowOff, width: width, col: x, halfWin: freqHalf, scratch: &fWin)

                    // HPSS ソフトマスク: 時間方向に安定した音程 (hMed > pMed) を残し、
                    // 打楽器の横線や広帯域の壁 (pMed >= hMed) を滑らかに減衰させる (倍音引き算なし)
                    let diff = hMed - pMed
                    let harmonicity = min(max((diff + 4.0) / 14.0, 0.0), 1.0)
                    // 元の音程ピーク (hMed) を基調に、非調波成分を最大 22dB 抑制
                    let harmDb = hMed - (1.0 - harmonicity) * 22.0
                    harmGrid[hOff + x] = harmDb
                    if harmDb > localPeak { localPeak = harmDb }
                }
                rowPeakDb[hr] = localPeak
            }
            if job.isCancelled { return }

            // 局所自動ゲイン (AGC): ±64行 (約 ±0.64秒) の移動最大値で静かなピアノ区間も視認性を確保
            let agcHalf = 64
            let agcFloor = globalRefMaxDb - 26.0
            let dynRange: Float = 54.0
            let invDynRange: Float = 1.0 / dynRange

            // 調波アタック (G): harmGrid の時間方向の立ち上がり差分 (打鍵・弓返しの瞬間)
            let onsetScale: Float = 1.0 / 16.0

            rg.withUnsafeMutableBytes { rawBuf in
                guard let px = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                for r in 0..<rows {
                    if (r & 0xF) == 0, job.isCancelled { return }
                    let hr = r + onsetLookback
                    // 移動窓内のピーク dB
                    let lo = max(0, hr - agcHalf)
                    let hi = min(harmRows - 1, hr + agcHalf)
                    var winMax: Float = agcFloor
                    var k = lo
                    while k <= hi {
                        if rowPeakDb[k] > winMax { winMax = rowPeakDb[k] }
                        k += 1
                    }
                    // 局所ピーク 65% + 全曲基準 35% でブレンドし、不自然なノイズ持ち上げを防ぐ
                    let effMaxDb = max(agcFloor, 0.65 * winMax + 0.35 * globalRefMaxDb)
                    let effMinDb = effMaxDb - dynRange

                    let curOff = hr * width
                    let prev2Off = (hr - 2) * width
                    let prev3Off = (hr - 3) * width
                    let dst = (rows - 1 - r) * width * 2

                    for x in 0..<width {
                        let curDb = harmGrid[curOff + x]
                        var nR = (curDb - effMinDb) * invDynRange
                        if nR < 0 { nR = 0 } else if nR > 1 { nR = 1 }

                        // 調波立ち上がり: 2〜3行前からの正の増加量 × 現在レベルのゲート
                        let prevRef = min(harmGrid[prev2Off + x], harmGrid[prev3Off + x])
                        let flux = max(0, curDb - prevRef)
                        let onsetNorm = min(1.0, flux * onsetScale) * min(1.0, nR * 2.2)
                        // G チャンネルは「音程の伸び (薄め) + 打鍵アタック (強調)」にすることで
                        // strength スライダーで音程線とアタック強調を自然にブレンド可能にする
                        var nG = 0.35 * nR + 0.85 * onsetNorm
                        if nG > 1 { nG = 1 }

                        let p = dst + x * 2
                        px[p]     = UInt8((nR * 255).rounded())
                        px[p + 1] = UInt8((nG * 255).rounded())
                    }
                }
            }

            if job.isCancelled { return }
            results.set(ti, SpectrogramTilePixels(
                t0: Double(rowStart) / rowsPerSec,
                t1: Double(rowStart + rows) / rowsPerSec,
                width: width, rows: rows, rg: rg))
        }
        if job.isCancelled { return nil }

        guard let tiles = results.collect() else { return nil }
        return SpectrogramPixels(options: options, duration: duration, width: width, rowsPerSec: rowsPerSec, tiles: tiles)
    }

    /// 1 行ぶんのマルチレゾリューション対数スペクトル (`logDb`) を計算
    private static func computeMelodyLogRow(
        left: UnsafePointer<Float>, right: UnsafePointer<Float>, isMono: Bool, channel: SpectrogramChannel,
        frames: Int, center: Int,
        fftLow: FFTSetup, hannLow: UnsafePointer<Float>,
        fftHigh: FFTSetup, hannHigh: UnsafePointer<Float>,
        binPosLow: [Float], binPosHigh: [Float], highMix: [Float],
        scratch: MelodyWorkerScratch
    ) {
        computeGenericFFTDb(
            left: left, right: right, isMono: isMono, channel: channel, frames: frames, center: center,
            fftSize: melodyFFTSizeLow, fftLog2: melodyFFTLog2Low,
            fftSetup: fftLow, hann: hannLow,
            windowed: scratch.winLow, splitRe: scratch.reLow, splitIm: scratch.imLow,
            auxMag: scratch.auxLow, outDb: scratch.dbLow
        )
        computeGenericFFTDb(
            left: left, right: right, isMono: isMono, channel: channel, frames: frames, center: center,
            fftSize: melodyFFTSizeHigh, fftLog2: melodyFFTLog2High,
            fftSetup: fftHigh, hann: hannHigh,
            windowed: scratch.winHigh, splitRe: scratch.reHigh, splitIm: scratch.imHigh,
            auxMag: scratch.auxHigh, outDb: scratch.dbHigh
        )

        let w = melodyWidth
        let halfLow = melodyFFTSizeLow / 2
        let halfHigh = melodyFFTSizeHigh / 2
        let logDb = scratch.logDb

        for b in 0..<w {
            let pL = binPosLow[b]
            let pH = binPosHigh[b]
            if pL < 1.0 || pH < 1.0 {
                logDb[b] = -120
                continue
            }
            let dL = sampleLinear(scratch.dbLow, count: halfLow, pos: pL)
            let dH = sampleLinear(scratch.dbHigh, count: halfHigh, pos: pH)
            let m = highMix[b]
            logDb[b] = dL + (dH - dL) * m
        }
    }

    // MARK: モード 3: 2Dエッジ強調モード (512 点高レート Mel FFT + 余韻除去 + 2D アタック抽出)

    private static func computeEdge2DSpectrogram(
        left: UnsafePointer<Float>, right: UnsafePointer<Float>,
        frames: Int, sampleRate sr: Double,
        options: SpectrogramOptions,
        job: AudioVisualJob
    ) -> SpectrogramPixels? {
        guard frames > 0, sr > 0 else { return nil }
        let tables = SpectrumTables.shared
        guard let fft512 = tables.fftSetup512 else { return nil }

        let width = edgeWidth
        let duration = Double(frames) / sr
        let rowsPerSec: Double = duration > 600 ? 100 : 160
        let totalRows = max(1, Int((duration * rowsPerSec).rounded(.up)))
        let isMono = (left == right)
        let channel = options.channel
        let suppressFlutter = options.suppressFlutter

        // 揺らぎ抑制 ON 時: エンベロープ減衰を緩めて LFO/デチューンの細かい波打ちによる星屑を抑制
        let envDecay: Float = suppressFlutter ? 0.50 : 1.60
        let fluxEnvWeight: Float = suppressFlutter ? 0.80 : 0.65
        let fluxStepWeight: Float = 1.0 - fluxEnvWeight
        let freqSharpWeight: Float = suppressFlutter ? 0.10 : 0.25

        // Mel スケール (35 Hz 〜 min(16000 Hz, sr/2)) → 512 点 FFT ビン対応表
        let fMin = edgeMinFreq
        let fMax = min(edgeMaxFreq, sr * 0.495)
        func hzToMel(_ f: Double) -> Double { 2595.0 * log10(1.0 + f / 700.0) }
        func melToHz(_ m: Double) -> Double { 700.0 * (pow(10.0, m / 2595.0) - 1.0) }
        let mMin = hzToMel(fMin)
        let mMax = hzToMel(max(fMin + 10.0, fMax))
        let binScale = Double(edgeFFTSize) / sr
        var melBinPos = [Float](repeating: 1, count: width)
        for x in 0..<width {
            let t = Double(x) / Double(width - 1)
            let hz = melToHz(mMin + (mMax - mMin) * t)
            melBinPos[x] = Float(max(1.0, hz * binScale))
        }

        // Pass 1: 短い連続ブロック単位でサンプリングし、ベース dB (R) と 2D エッジ強度 (G) の正規化レンジを決定
        let histBins = 256
        let dbMin: Float = -120
        let dbMax: Float = 12
        let dbScale = Float(histBins) / (dbMax - dbMin)

        let eMin: Float = 0
        let eMax: Float = 64
        let eScale = Float(histBins) / (eMax - eMin)

        let blockLen = 32
        let warmup = suppressFlutter ? 12 : 6
        let blockStride: Int = totalRows <= 2048 ? 1 : (totalRows <= 16_000 ? 3 : 6)
        let totalBlocks = (totalRows + blockLen - 1) / blockLen
        let sampledBlocks = (totalBlocks + blockStride - 1) / blockStride

        var globalDbHist = [UInt32](repeating: 0, count: histBins)
        var globalEdgeHist = [UInt32](repeating: 0, count: histBins)
        let histLock = NSLock()
        var sampledRowTotal = 0

        DispatchQueue.concurrentPerform(iterations: sampledBlocks) { bi in
            if job.isCancelled { return }
            let scratch = EdgeWorkerScratch()
            var dbHist = [UInt32](repeating: 0, count: histBins)
            var edgeHist = [UInt32](repeating: 0, count: histBins)

            let bIdx = bi * blockStride
            let rStart = bIdx * blockLen
            let rEnd = min(totalRows, rStart + blockLen)
            let count = rEnd - rStart
            guard count > 0 else { return }

            var env = [Float](repeating: -100, count: width)
            var prevDb = [Float](repeating: -100, count: width)
            var prev2Db = [Float](repeating: -100, count: width)
            var curOnset = [Float](repeating: 0, count: width)
            var prevOnset = [Float](repeating: 0, count: width)

            let firstRow = max(0, rStart - warmup)
            let lastRow = min(totalRows - 1, rEnd)
            var localRows = 0

            for row in firstRow...lastRow {
                if job.isCancelled { return }
                let center = Int((((Double(row) + 0.5) / rowsPerSec) * sr).rounded())
                computeEdgeMelRow(
                    left: left, right: right, isMono: isMono, channel: channel, frames: frames, center: center,
                    fftSetup: fft512, hann: tables.hann512, melBinPos: melBinPos, scratch: scratch
                )
                let dbPtr = scratch.melDb
                for x in 0..<width {
                    let rawDb = dbPtr[x]
                    // 揺らぎ抑制 ON 時は3点中央値で高周波のぶるぶる干渉を抑える
                    let db: Float = suppressFlutter ? median3(prev2Db[x], prevDb[x], rawDb) : rawDb
                    let fluxEnv = max(0, db - env[x])
                    let fluxStep = max(0, db - prevDb[x])
                    curOnset[x] = fluxEnvWeight * fluxEnv + fluxStepWeight * fluxStep
                    env[x] = max(db, env[x] - envDecay)
                    prev2Db[x] = prevDb[x]
                    prevDb[x] = rawDb
                }

                let evalRow = row - 1
                if evalRow >= rStart && evalRow < rEnd {
                    localRows += 1
                    for x in 0..<width {
                        var db = prevDb[x]
                        if !db.isFinite { db = dbMin }
                        var hi = Int((db - dbMin) * dbScale)
                        if hi < 0 { hi = 0 } else if hi >= histBins { hi = histBins - 1 }
                        dbHist[hi] += 1

                        let eVal = sharpenEdge2D(prevOnset: prevOnset, nextOnset: curOnset, x: x, width: width, freqSharpWeight: freqSharpWeight)
                        if eVal > 0.1 {
                            var ei = Int((eVal - eMin) * eScale)
                            if ei < 0 { ei = 0 } else if ei >= histBins { ei = histBins - 1 }
                            edgeHist[ei] += 1
                        }
                    }
                }
                swap(&prevOnset, &curOnset)
            }

            histLock.lock()
            sampledRowTotal += localRows
            for h in 0..<histBins {
                globalDbHist[h] += dbHist[h]
                globalEdgeHist[h] += edgeHist[h]
            }
            histLock.unlock()
        }
        if job.isCancelled { return nil }

        let p998Db = histogramPercentile(globalDbHist, totalCount: max(1, sampledRowTotal * width),
                                         percentile: 0.9985, minVal: dbMin, maxVal: dbMax, fallback: -12)
        let refMaxDb = max(-28, min(6, p998Db + 2))
        let refMinDb = refMaxDb - 72
        let invDbRange = 1.0 / (refMaxDb - refMinDb)

        let activeEdgeCount = globalEdgeHist.reduce(0) { $0 + Int($1) }
        let p995Edge = histogramPercentile(globalEdgeHist, totalCount: max(1, activeEdgeCount),
                                           percentile: 0.995, minVal: eMin, maxVal: eMax, fallback: 22)
        let refMaxEdge = max(8.0, min(60.0, p995Edge * 1.05))
        let invEdgeRange = 1.0 / refMaxEdge

        // Pass 2: タイル単位で余韻除去＋2D エッジ抽出 → RG8Unorm Data を生成
        let tileCount = (totalRows + tileRows - 1) / tileRows
        let results = TileResults(count: tileCount)
        let tileWarmup = suppressFlutter ? 16 : 8

        DispatchQueue.concurrentPerform(iterations: tileCount) { ti in
            if job.isCancelled { return }
            let scratch = EdgeWorkerScratch()
            let rowStart = ti * tileRows
            let rows = min(tileRows, totalRows - rowStart)
            var rg = Data(count: width * rows * 2)

            var env = [Float](repeating: -100, count: width)
            var prevDb = [Float](repeating: -100, count: width)
            var prev2Db = [Float](repeating: -100, count: width)
            var prevRowDb = [Float](repeating: -120, count: width)
            var curOnset = [Float](repeating: 0, count: width)
            var prevOnset = [Float](repeating: 0, count: width)

            let firstRow = max(0, rowStart - tileWarmup)
            let lastRow = rowStart + rows

            rg.withUnsafeMutableBytes { rawBuf in
                guard let px = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                for row in firstRow...lastRow {
                    if (row & 0x1F) == 0, job.isCancelled { return }
                    if row < totalRows {
                        let center = Int((((Double(row) + 0.5) / rowsPerSec) * sr).rounded())
                        computeEdgeMelRow(
                            left: left, right: right, isMono: isMono, channel: channel, frames: frames, center: center,
                            fftSetup: fft512, hann: tables.hann512, melBinPos: melBinPos, scratch: scratch
                        )
                        let dbPtr = scratch.melDb
                        for x in 0..<width {
                            let rawDb = dbPtr[x]
                            let db: Float = suppressFlutter ? median3(prev2Db[x], prevDb[x], rawDb) : rawDb
                            let fluxEnv = max(0, db - env[x])
                            let fluxStep = max(0, db - prevDb[x])
                            curOnset[x] = fluxEnvWeight * fluxEnv + fluxStepWeight * fluxStep
                            env[x] = max(db, env[x] - envDecay)
                            prevRowDb[x] = prevDb[x]
                            prev2Db[x] = prevDb[x]
                            prevDb[x] = rawDb
                        }
                    } else {
                        for x in 0..<width {
                            curOnset[x] = 0
                            prevRowDb[x] = prevDb[x]
                        }
                    }

                    let evalRow = row - 1
                    if evalRow >= rowStart && evalRow < rowStart + rows {
                        let localR = evalRow - rowStart
                        let dst = (rows - 1 - localR) * width * 2
                        for x in 0..<width {
                            var db = prevRowDb[x]
                            if !db.isFinite { db = dbMin }
                            var nR = (db - refMinDb) * invDbRange
                            if nR < 0 { nR = 0 } else if nR > 1 { nR = 1 }

                            let eVal = sharpenEdge2D(prevOnset: prevOnset, nextOnset: curOnset, x: x, width: width, freqSharpWeight: freqSharpWeight)
                            var nG = eVal * invEdgeRange
                            if nG < 0 { nG = 0 } else if nG > 1 { nG = 1 }

                            let p = dst + x * 2
                            px[p]     = UInt8((nR * 255).rounded())
                            px[p + 1] = UInt8((nG * 255).rounded())
                        }
                    }
                    swap(&prevOnset, &curOnset)
                }
            }
            if job.isCancelled { return }
            results.set(ti, SpectrogramTilePixels(
                t0: Double(rowStart) / rowsPerSec,
                t1: Double(rowStart + rows) / rowsPerSec,
                width: width, rows: rows, rg: rg))
        }
        if job.isCancelled { return nil }

        guard let tiles = results.collect() else { return nil }
        return SpectrogramPixels(options: options, duration: duration, width: width, rowsPerSec: rowsPerSec, tiles: tiles)
    }

    /// 1 行ぶんの 512 点 FFT → Mel 256 ビン dB 変換
    private static func computeEdgeMelRow(
        left: UnsafePointer<Float>, right: UnsafePointer<Float>, isMono: Bool, channel: SpectrogramChannel,
        frames: Int, center: Int,
        fftSetup: FFTSetup, hann: UnsafePointer<Float>, melBinPos: [Float],
        scratch: EdgeWorkerScratch
    ) {
        computeGenericFFTDb(
            left: left, right: right, isMono: isMono, channel: channel, frames: frames, center: center,
            fftSize: edgeFFTSize, fftLog2: edgeFFTLog2,
            fftSetup: fftSetup, hann: hann,
            windowed: scratch.windowed, splitRe: scratch.splitRe, splitIm: scratch.splitIm,
            auxMag: scratch.auxMag, outDb: scratch.fftDb
        )
        let melDb = scratch.melDb
        for x in 0..<edgeWidth {
            melDb[x] = sampleLinear(scratch.fftDb, count: edgeHalfFFT, pos: melBinPos[x])
        }
    }

    /// 時間方向の非最大抑制 (次フレームの方が急峻なら抑制) + 周波数方向の 2D シャープ化
    @inline(__always)
    private static func sharpenEdge2D(
        prevOnset: [Float], nextOnset: [Float], x: Int, width: Int, freqSharpWeight: Float
    ) -> Float {
        let c = prevOnset[x]
        if c <= 0 { return 0 }
        let tSuppress: Float = nextOnset[x] > c * 1.15 ? 0.35 : 1.0
        let l2 = x >= 2 ? prevOnset[x - 2] : 0
        let r2 = x + 2 < width ? prevOnset[x + 2] : 0
        let fSharp = c - freqSharpWeight * (l2 + r2) * 0.5
        return max(0, fSharp) * tSuppress
    }

    // MARK: メディアンフィルタヘルパー

    @inline(__always)
    private static func median3(_ a: Float, _ b: Float, _ c: Float) -> Float {
        if a <= b {
            if b <= c { return b }
            return a <= c ? c : a
        } else {
            if a <= c { return a }
            return b <= c ? c : b
        }
    }

    @inline(__always)
    private static func insertionSortMedian(_ buf: inout [Float], count: Int) -> Float {
        var i = 1
        while i < count {
            let key = buf[i]
            var j = i - 1
            while j >= 0 && buf[j] > key {
                buf[j + 1] = buf[j]
                j -= 1
            }
            buf[j + 1] = key
            i += 1
        }
        return buf[count >> 1]
    }

    @inline(__always)
    private static func medianVertical(
        _ grid: [Float], width: Int, centerRow: Int, col: Int, halfWin: Int, scratch: inout [Float]
    ) -> Float {
        let count = halfWin * 2 + 1
        var idx = 0
        var r = centerRow - halfWin
        let rEnd = centerRow + halfWin
        while r <= rEnd {
            scratch[idx] = grid[r * width + col]
            idx += 1
            r += 1
        }
        return insertionSortMedian(&scratch, count: count)
    }

    @inline(__always)
    private static func medianHorizontal(
        _ grid: [Float], rowOffset: Int, width: Int, col: Int, halfWin: Int, scratch: inout [Float]
    ) -> Float {
        let lo = max(0, col - halfWin)
        let hi = min(width - 1, col + halfWin)
        var idx = 0
        var c = lo
        while c <= hi {
            scratch[idx] = grid[rowOffset + c]
            idx += 1
            c += 1
        }
        return insertionSortMedian(&scratch, count: idx)
    }

    // MARK: 共通 FFT ヘルパー (M/S チャンネル分離対応)

    /// 指定チャンネル (Mid または Side) の窓掛けサンプルを `windowed` に書き込む
    private static func fillWindowedChannel(
        left: UnsafePointer<Float>, right: UnsafePointer<Float>, isMono: Bool, useSide: Bool,
        frames: Int, center: Int, fftSize n: Int,
        hann: UnsafePointer<Float>, windowed: UnsafeMutablePointer<Float>
    ) {
        let half = n / 2
        let start = center - half
        let end = start + n

        if useSide && isMono {
            memset(windowed, 0, n * MemoryLayout<Float>.size)
            return
        }

        if start >= 0 && end <= frames {
            if useSide {
                var halfScalar: Float = 0.5
                // vDSP_vsub(B, ..., A, ..., C) computes C = A - B → left - right
                vDSP_vsub(right + start, 1, left + start, 1, windowed, 1, vDSP_Length(n))
                vDSP_vsmul(windowed, 1, &halfScalar, windowed, 1, vDSP_Length(n))
                vDSP_vmul(windowed, 1, hann, 1, windowed, 1, vDSP_Length(n))
            } else if isMono {
                vDSP_vmul(left + start, 1, hann, 1, windowed, 1, vDSP_Length(n))
            } else {
                var halfScalar: Float = 0.5
                vDSP_vasm(left + start, 1, right + start, 1, &halfScalar, windowed, 1, vDSP_Length(n))
                vDSP_vmul(windowed, 1, hann, 1, windowed, 1, vDSP_Length(n))
            }
        } else {
            memset(windowed, 0, n * MemoryLayout<Float>.size)
            let validLo = max(0, start)
            let validHi = min(frames, end)
            let validCount = validHi - validLo
            if validCount > 0 {
                let dstOff = validLo - start
                if useSide {
                    var halfScalar: Float = 0.5
                    vDSP_vsub(right + validLo, 1, left + validLo, 1, windowed + dstOff, 1, vDSP_Length(validCount))
                    vDSP_vsmul(windowed + dstOff, 1, &halfScalar, windowed + dstOff, 1, vDSP_Length(validCount))
                    vDSP_vmul(windowed + dstOff, 1, hann + dstOff, 1, windowed + dstOff, 1, vDSP_Length(validCount))
                } else if isMono {
                    vDSP_vmul(left + validLo, 1, hann + dstOff, 1, windowed + dstOff, 1, vDSP_Length(validCount))
                } else {
                    var halfScalar: Float = 0.5
                    vDSP_vasm(left + validLo, 1, right + validLo, 1, &halfScalar, windowed + dstOff, 1, vDSP_Length(validCount))
                    vDSP_vmul(windowed + dstOff, 1, hann + dstOff, 1, windowed + dstOff, 1, vDSP_Length(validCount))
                }
            }
        }
    }

    /// 窓掛け済み実数配列 `windowed` を FFT し、線形振幅 `outMag[0..<n/2]` を計算する
    private static func computeFFTMagnitude(
        windowed: UnsafeMutablePointer<Float>,
        fftSize n: Int, fftLog2 log2n: vDSP_Length, fftSetup: FFTSetup,
        splitRe: UnsafeMutablePointer<Float>, splitIm: UnsafeMutablePointer<Float>,
        outMag: UnsafeMutablePointer<Float>
    ) {
        let half = n / 2
        var split = DSPSplitComplex(realp: splitRe, imagp: splitIm)
        windowed.withMemoryRebound(to: DSPComplex.self, capacity: half) { complexPtr in
            vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(half))
        }
        vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
        vDSP_zvmags(&split, 1, outMag, 1, vDSP_Length(half))
        outMag[0] = outMag[1]
        var countI32 = Int32(half)
        vvsqrtf(outMag, outMag, &countI32)
    }

    /// 任意サイズ (2 のべき乗) の実数 FFT を行い、チャンネル分離 (Mid / Center / Side) 済みの dB 配列を出力する
    private static func computeGenericFFTDb(
        left: UnsafePointer<Float>, right: UnsafePointer<Float>, isMono: Bool, channel: SpectrogramChannel,
        frames: Int, center: Int,
        fftSize n: Int, fftLog2 log2n: vDSP_Length,
        fftSetup: FFTSetup, hann: UnsafePointer<Float>,
        windowed: UnsafeMutablePointer<Float>,
        splitRe: UnsafeMutablePointer<Float>,
        splitIm: UnsafeMutablePointer<Float>,
        auxMag: UnsafeMutablePointer<Float>,
        outDb: UnsafeMutablePointer<Float>
    ) {
        let half = n / 2
        switch channel {
        case .mid:
            fillWindowedChannel(left: left, right: right, isMono: isMono, useSide: false,
                                frames: frames, center: center, fftSize: n, hann: hann, windowed: windowed)
            computeFFTMagnitude(windowed: windowed, fftSize: n, fftLog2: log2n, fftSetup: fftSetup,
                                splitRe: splitRe, splitIm: splitIm, outMag: outDb)
        case .side:
            fillWindowedChannel(left: left, right: right, isMono: isMono, useSide: true,
                                frames: frames, center: center, fftSize: n, hann: hann, windowed: windowed)
            computeFFTMagnitude(windowed: windowed, fftSize: n, fftLog2: log2n, fftSetup: fftSetup,
                                splitRe: splitRe, splitIm: splitIm, outMag: outDb)
        case .center:
            fillWindowedChannel(left: left, right: right, isMono: isMono, useSide: false,
                                frames: frames, center: center, fftSize: n, hann: hann, windowed: windowed)
            computeFFTMagnitude(windowed: windowed, fftSize: n, fftLog2: log2n, fftSetup: fftSetup,
                                splitRe: splitRe, splitIm: splitIm, outMag: outDb)
            if !isMono {
                fillWindowedChannel(left: left, right: right, isMono: false, useSide: true,
                                    frames: frames, center: center, fftSize: n, hann: hann, windowed: windowed)
                computeFFTMagnitude(windowed: windowed, fftSize: n, fftLog2: log2n, fftSetup: fftSetup,
                                    splitRe: splitRe, splitIm: splitIm, outMag: auxMag)
                // スペクトル領域で |M| - |S| を計算し、左右に広がるステレオ壁・リバーブを除去
                for k in 0..<half {
                    let diff = outDb[k] - auxMag[k]
                    outDb[k] = diff > 0 ? diff : 0
                }
            }
        }

        var countI32 = Int32(half)
        var normFactor: Float = 1.0 / (Float(n) * 0.5)
        var eps: Float = 1e-7
        vDSP_vsmsa(outDb, 1, &normFactor, &eps, outDb, 1, vDSP_Length(half))
        vvlog10f(outDb, outDb, &countI32)
        var twenty: Float = 20.0
        vDSP_vsmul(outDb, 1, &twenty, outDb, 1, vDSP_Length(half))
    }

    @inline(__always)
    private static func sampleLinear(_ buf: UnsafePointer<Float>, count: Int, pos: Float) -> Float {
        let i0 = Int(pos)
        if i0 < 0 { return buf[0] }
        if i0 >= count - 1 { return buf[count - 1] }
        let f = pos - Float(i0)
        return buf[i0] + (buf[i0 + 1] - buf[i0]) * f
    }

    private static func histogramPercentile(
        _ hist: [UInt32], totalCount: Int, percentile: Double,
        minVal: Float, maxVal: Float, fallback: Float
    ) -> Float {
        let targetRank = Int(Double(totalCount) * percentile)
        var accum = 0
        let bins = hist.count
        for h in 0..<bins {
            accum += Int(hist[h])
            if accum >= targetRank {
                return minVal + ((Float(h) + 0.5) / Float(bins)) * (maxVal - minVal)
            }
        }
        return fallback
    }

    /// 1 行ぶん (中心サンプル `center`) の 256 周波数ビン dB 配列を返す (単体テスト用エントリポイント)。
    static func singleRowDb(left: UnsafePointer<Float>, right: UnsafePointer<Float>,
                            frames: Int, center: Int,
                            channel: SpectrogramChannel = .mid) -> [Float] {
        let tables = SpectrumTables.shared
        guard let setup = tables.fftSetup else { return [Float](repeating: -120, count: specWidth) }
        let scratch = FFTWorkerScratch()
        computeRowDb(
            left: left, right: right, isMono: left == right, channel: channel, frames: frames,
            center: center, fftSetup: setup, hann: tables.hann, scratch: scratch
        )
        return Array(UnsafeBufferPointer(start: scratch.rowDb, count: specWidth))
    }

    /// 1 行ぶん (1024 サンプル) に M/S チャンネル分離 + ハン窓 → 実数 FFT → 256 列ペア最大値 → dB 変換を適用する。
    private static func computeRowDb(
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        isMono: Bool,
        channel: SpectrogramChannel,
        frames: Int,
        center: Int,
        fftSetup: FFTSetup,
        hann: UnsafePointer<Float>,
        scratch: FFTWorkerScratch
    ) {
        let n = fftSize
        let width = specWidth
        computeGenericFFTDb(
            left: left, right: right, isMono: isMono, channel: channel, frames: frames, center: center,
            fftSize: n, fftLog2: fftLog2, fftSetup: fftSetup, hann: hann,
            windowed: scratch.windowed, splitRe: scratch.splitRe, splitIm: scratch.splitIm,
            auxMag: scratch.auxMag, outDb: scratch.fftDb
        )
        let fftDb = scratch.fftDb
        let rowDb = scratch.rowDb
        rowDb[0] = fftDb[1]
        for x in 1..<width {
            let p0 = fftDb[x * 2]
            let p1 = fftDb[x * 2 + 1]
            rowDb[x] = p0 > p1 ? p0 : p1
        }
    }

    // MARK: 描く位置の計算 (画面に出す AudioVisuals.swift が使う。毎フレーム呼ばれるので軽くしてある)

    /// スペクトログラム: 画面の各区間に掛かるタイルと、その貼り方。
    /// offSec = 譜面のオフセット (秒)。譜面の時刻 t の曲の位置は t − offSec
    static func spectrogramPlacements(segs: [VisualSegment], offSec: Double, duration: Double,
                                      tileSpans: [(t0: Double, t1: Double)]) -> [SpectrogramPlacement] {
        var out: [SpectrogramPlacement] = []
        guard !tileSpans.isEmpty, !segs.isEmpty else { return out }
        let tileDur = tileSpans[0].t1 - tileSpans[0].t0
        guard tileDur > 1e-9 else { return out }
        for seg in segs {
            let s0 = seg.t0 - offSec
            let s1 = seg.t1 - offSec
            let ds = s1 - s0
            if !(ds > 1e-9) { continue }
            if s1 <= 0 || s0 >= duration { continue }
            let c0 = max(0, s0)
            let c1 = min(duration, s1)
            if !(c1 > c0) { continue }
            let dy = seg.y1 - seg.y0
            let first = max(0, Int((c0 / tileDur).rounded(.down)))
            let last = min(tileSpans.count - 1, Int(((c1 - 1e-7) / tileDur).rounded(.down)))
            if first > last { continue }
            for ti in first...last {
                let span = tileSpans[ti]
                let u0 = max(c0, span.t0)
                let u1 = min(c1, span.t1)
                if !(u1 > u0) { continue }
                let yU0 = seg.y0 + (u0 - s0) / ds * dy
                let yU1 = seg.y0 + (u1 - s0) / ds * dy
                let clipTop = min(yU0, yU1)
                let clipBottom = max(yU0, yU1)
                if !(clipBottom - clipTop > 0.1) { continue }
                let yTop = seg.y0 + (span.t1 - s0) / ds * dy
                let yBot = seg.y0 + (span.t0 - s0) / ds * dy
                if !yTop.isFinite || !yBot.isFinite { continue }
                if yTop < yBot {
                    out.append(SpectrogramPlacement(tileIndex: ti, clipTop: clipTop, clipBottom: clipBottom,
                                                    rectTop: yTop, rectBottom: yBot, flipped: false))
                } else if yTop > yBot {
                    out.append(SpectrogramPlacement(tileIndex: ti, clipTop: clipTop, clipBottom: clipBottom,
                                                    rectTop: yBot, rectBottom: yTop, flipped: true))
                }
            }
        }
        return out
    }

    /// 波形: 画面に引く横線 (1.5 ピクセルおき)。画面の拡大率にちょうどよい粗さの表を選んで、1 本ぶんの山を最大値で取る。
    /// height = レーンの高さ (これより下は引かない)
    static func waveformLines(segs: [VisualSegment], offSec: Double, wf: WaveformData, height H: Double,
                              rowStep: Double = 1.5) -> [WaveformLine] {
        var out: [WaveformLine] = []
        guard !wf.levels.isEmpty else { return out }
        for seg in segs {
            let s0 = seg.t0 - offSec
            let s1 = seg.t1 - offSec
            let ds = s1 - s0
            if !(ds > 1e-9) { continue }
            if s1 <= 0 || s0 >= wf.duration { continue }
            let dy = seg.y1 - seg.y0
            let absDy = abs(dy)
            if absDy < 0.5 { continue }

            let secPerStep = (ds / absDy) * rowStep
            var level = wf.levels[0]
            var l = wf.levels.count - 1
            while l >= 0 {
                let lv = wf.levels[l]
                if 1.0 / lv.rate <= secPerStep * 0.5 {
                    level = lv
                    break
                }
                l -= 1
            }
            let rate = level.rate
            let nPeaks = level.peaks.count
            let halfWin = secPerStep * 0.5

            let yMin = max(0, min(seg.y0, seg.y1))
            let yMax = min(H, max(seg.y0, seg.y1))
            var y = (yMin / rowStep).rounded(.up) * rowStep
            level.peaks.withUnsafeBufferPointer { peaks in
                while y <= yMax {
                    let sCenter = s0 + (y - seg.y0) / dy * ds
                    let sa = sCenter - halfWin
                    let sb = sCenter + halfWin
                    if sb > 0 && sa < wf.duration {
                        let i0 = max(0, Int((sa * rate).rounded(.down)))
                        let i1 = min(nPeaks - 1, Int((sb * rate).rounded(.down)))
                        if i1 >= i0 {
                            var maxPeak: UInt8 = 0
                            var idx = i0
                            while idx <= i1 {
                                if peaks[idx] > maxPeak { maxPeak = peaks[idx] }
                                idx += 1
                            }
                            if maxPeak > 1 {
                                out.append(WaveformLine(y: y, frac: Double(maxPeak) / 255.0))
                            }
                        }
                    }
                    y += rowStep
                }
            }
        }
        return out
    }
}

// MARK: - ワーカーごとの FFT 作業バッファ (各スレッドで 1 回だけ確保して使い回す)

private final class FFTWorkerScratch {
    let windowed: UnsafeMutablePointer<Float>
    let splitRe: UnsafeMutablePointer<Float>
    let splitIm: UnsafeMutablePointer<Float>
    let auxMag: UnsafeMutablePointer<Float>
    let fftDb: UnsafeMutablePointer<Float>
    let rowDb: UnsafeMutablePointer<Float>

    init() {
        windowed = UnsafeMutablePointer<Float>.allocate(capacity: AudioVisualDSP.fftSize)
        splitRe = UnsafeMutablePointer<Float>.allocate(capacity: AudioVisualDSP.halfFFT)
        splitIm = UnsafeMutablePointer<Float>.allocate(capacity: AudioVisualDSP.halfFFT)
        auxMag = UnsafeMutablePointer<Float>.allocate(capacity: AudioVisualDSP.halfFFT)
        fftDb = UnsafeMutablePointer<Float>.allocate(capacity: AudioVisualDSP.halfFFT)
        rowDb = UnsafeMutablePointer<Float>.allocate(capacity: AudioVisualDSP.specWidth)
    }

    deinit {
        windowed.deallocate()
        splitRe.deallocate()
        splitIm.deallocate()
        auxMag.deallocate()
        fftDb.deallocate()
        rowDb.deallocate()
    }
}

private final class MelodyWorkerScratch {
    let winLow: UnsafeMutablePointer<Float>
    let reLow: UnsafeMutablePointer<Float>
    let imLow: UnsafeMutablePointer<Float>
    let auxLow: UnsafeMutablePointer<Float>
    let dbLow: UnsafeMutablePointer<Float>

    let winHigh: UnsafeMutablePointer<Float>
    let reHigh: UnsafeMutablePointer<Float>
    let imHigh: UnsafeMutablePointer<Float>
    let auxHigh: UnsafeMutablePointer<Float>
    let dbHigh: UnsafeMutablePointer<Float>

    let logDb: UnsafeMutablePointer<Float>

    init() {
        let nL = AudioVisualDSP.melodyFFTSizeLow
        let hL = nL / 2
        winLow = .allocate(capacity: nL)
        reLow = .allocate(capacity: hL)
        imLow = .allocate(capacity: hL)
        auxLow = .allocate(capacity: hL)
        dbLow = .allocate(capacity: hL)

        let nH = AudioVisualDSP.melodyFFTSizeHigh
        let hH = nH / 2
        winHigh = .allocate(capacity: nH)
        reHigh = .allocate(capacity: hH)
        imHigh = .allocate(capacity: hH)
        auxHigh = .allocate(capacity: hH)
        dbHigh = .allocate(capacity: hH)

        logDb = .allocate(capacity: AudioVisualDSP.melodyWidth)
    }

    deinit {
        winLow.deallocate()
        reLow.deallocate()
        imLow.deallocate()
        auxLow.deallocate()
        dbLow.deallocate()
        winHigh.deallocate()
        reHigh.deallocate()
        imHigh.deallocate()
        auxHigh.deallocate()
        dbHigh.deallocate()
        logDb.deallocate()
    }
}

private final class EdgeWorkerScratch {
    let windowed: UnsafeMutablePointer<Float>
    let splitRe: UnsafeMutablePointer<Float>
    let splitIm: UnsafeMutablePointer<Float>
    let auxMag: UnsafeMutablePointer<Float>
    let fftDb: UnsafeMutablePointer<Float>
    let melDb: UnsafeMutablePointer<Float>

    init() {
        windowed = .allocate(capacity: AudioVisualDSP.edgeFFTSize)
        splitRe = .allocate(capacity: AudioVisualDSP.edgeHalfFFT)
        splitIm = .allocate(capacity: AudioVisualDSP.edgeHalfFFT)
        auxMag = .allocate(capacity: AudioVisualDSP.edgeHalfFFT)
        fftDb = .allocate(capacity: AudioVisualDSP.edgeHalfFFT)
        melDb = .allocate(capacity: AudioVisualDSP.edgeWidth)
    }

    deinit {
        windowed.deallocate()
        splitRe.deallocate()
        splitIm.deallocate()
        auxMag.deallocate()
        fftDb.deallocate()
        melDb.deallocate()
    }
}

// MARK: - FFT セットアップとカラー LUT (イミュータブル・全スレッド共有)

private final class SpectrumTables: @unchecked Sendable {
    static let shared = SpectrumTables()

    let fftSetup: FFTSetup?
    let fftSetup512: FFTSetup?
    let fftSetup2048: FFTSetup?
    let fftSetup4096: FFTSetup?

    let hann: UnsafeMutablePointer<Float>
    let hann512: UnsafeMutablePointer<Float>
    let hann2048: UnsafeMutablePointer<Float>
    let hann4096: UnsafeMutablePointer<Float>

    /// 値 (0...255) → 色 (RGBA 8bit・乗算済みアルファ) の表。黒 → 濃い藍 → 赤 → だいだい → 金色
    let lut: [UInt8]

    private init() {
        fftSetup     = vDSP_create_fftsetup(AudioVisualDSP.fftLog2, FFTRadix(kFFTRadix2))
        fftSetup512  = vDSP_create_fftsetup(AudioVisualDSP.edgeFFTLog2, FFTRadix(kFFTRadix2))
        fftSetup2048 = vDSP_create_fftsetup(AudioVisualDSP.melodyFFTLog2High, FFTRadix(kFFTRadix2))
        fftSetup4096 = vDSP_create_fftsetup(AudioVisualDSP.melodyFFTLog2Low, FFTRadix(kFFTRadix2))

        hann     = Self.makeHann(AudioVisualDSP.fftSize)
        hann512  = Self.makeHann(AudioVisualDSP.edgeFFTSize)
        hann2048 = Self.makeHann(AudioVisualDSP.melodyFFTSizeHigh)
        hann4096 = Self.makeHann(AudioVisualDSP.melodyFFTSizeLow)

        lut = SpectrumTables.makeLUT()
    }

    deinit {
        if let s = fftSetup     { vDSP_destroy_fftsetup(s) }
        if let s = fftSetup512  { vDSP_destroy_fftsetup(s) }
        if let s = fftSetup2048 { vDSP_destroy_fftsetup(s) }
        if let s = fftSetup4096 { vDSP_destroy_fftsetup(s) }
        hann.deallocate()
        hann512.deallocate()
        hann2048.deallocate()
        hann4096.deallocate()
    }

    private static func makeHann(_ n: Int) -> UnsafeMutablePointer<Float> {
        let h = UnsafeMutablePointer<Float>.allocate(capacity: n)
        for i in 0..<n {
            h[i] = Float(0.5 * (1 - cos(2 * Double.pi * Double(i) / Double(n - 1))))
        }
        return h
    }

    private static func makeLUT() -> [UInt8] {
        // [位置, R, G, B, A]
        let stops: [[Double]] = [
            [0.0, 0, 0, 0, 0],
            [0.08, 18, 0, 72, 165],
            [0.2, 58, 0, 128, 225],
            [0.36, 148, 8, 52, 245],
            [0.54, 210, 32, 0, 252],
            [0.72, 238, 114, 0, 255],
            [0.88, 252, 186, 48, 255],
            [1.0, 255, 242, 175, 255]
        ]
        var lut = [UInt8](repeating: 0, count: 256 * 4)
        for i in 0..<256 {
            let t = Double(i) / 255.0
            var s0 = stops[0]
            var s1 = stops[stops.count - 1]
            for k in 0..<(stops.count - 1) where t >= stops[k][0] && t <= stops[k + 1][0] {
                s0 = stops[k]
                s1 = stops[k + 1]
                break
            }
            let span = s1[0] - s0[0]
            let f = span > 1e-6 ? (t - s0[0]) / span : 0
            func ch(_ c: Int) -> Int { Int((s0[c] + (s1[c] - s0[c]) * f).rounded()) }
            let a = ch(4)
            // 乗算済みアルファ
            lut[i * 4] = UInt8((ch(1) * a + 127) / 255)
            lut[i * 4 + 1] = UInt8((ch(2) * a + 127) / 255)
            lut[i * 4 + 2] = UInt8((ch(3) * a + 127) / 255)
            lut[i * 4 + 3] = UInt8(a)
        }
        return lut
    }
}

/// タイルの計算結果の入れ物 (複数のスレッドが別々の番号に書き込む)
private final class TileResults: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [SpectrogramTilePixels?]

    init(count: Int) {
        items = [SpectrogramTilePixels?](repeating: nil, count: count)
    }

    func set(_ i: Int, _ v: SpectrogramTilePixels) {
        lock.lock()
        items[i] = v
        lock.unlock()
    }

    func get(_ i: Int) -> SpectrogramTilePixels? {
        lock.lock()
        defer { lock.unlock() }
        return items[i]
    }

    func collect() -> [SpectrogramTilePixels]? {
        lock.lock()
        defer { lock.unlock() }
        var out: [SpectrogramTilePixels] = []
        out.reserveCapacity(items.count)
        for item in items {
            guard let t = item else { return nil }
            out.append(t)
        }
        return out
    }
}
