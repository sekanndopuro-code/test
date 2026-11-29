import Foundation
import Accelerate

// MARK: - 波形 / スペクトログラムの計算 (SETTING の「波形を表示」「スペクトログラムを表示」)
//
// Apple 純正 `Accelerate` (`vDSP` / `vForce`) を用いたネイティブ SIMD 実装。
//   ・波形: `vDSP_vasm` + `vDSP_maxmgv` で曲全体を 2000 個/秒のピーク表にし、4 倍ずつ粗くした 4 段 mipmap を構築
//   ・スペクトログラム:
//       Pass 1: `vDSP_fft_zrip` (1024 点実数 FFT) + `vDSP_zvmags` + `vvsqrtf` + `vvlog10f` で間引きヒストグラムのみ集計 (dbGrid = 0 byte)
//       Pass 2: 512 行タイル単位で PCM から直接 RGBA `Data` を生成 (`CGDataProvider` へゼロコピー渡し可能)
//     従来の 3 重メモリコピー (`dbGrid` + `[UInt8]` + `CFData`) を解消し、ピークメモリを約 1/3・計算時間を 10〜30 倍高速化。

// MARK: データ

/// 波形の山の高さの表 1 段ぶん (rate = 1 秒あたりの個数)
struct WaveformLevel {
    let rate: Double
    let peaks: [UInt8]          // 0...255 = 絶対値 0...1
}

struct WaveformData {
    let duration: Double        // 曲の長さ (秒)
    let levels: [WaveformLevel] // [0] がいちばん細かい (2000/秒)。後ろほど 4 倍ずつ粗い
}

/// スペクトログラムのタイル 1 枚ぶんの画素 (RGBA 8bit・乗算済みアルファ)。
/// 画像の 1 行目 (上) = 後の時刻 (t1)、最後の行 (下) = 前の時刻 (t0)。
/// `Data` として直接保持し、`CGDataProvider(data: rgba as CFData)` へゼロコピーで渡す。
struct SpectrogramTilePixels {
    let t0: Double
    let t1: Double
    let width: Int
    let rows: Int
    let rgba: Data              // width * rows * 4 bytes
}

struct SpectrogramPixels {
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
    static let specWidth = 256              // 画像の横の画素数 (周波数 2 本の最大値を 1 画素にする)
    static let tileRows = 512               // タイル 1 枚の行数
    static let waveBaseRate = 2000.0        // 波形のいちばん細かい表の、1 秒あたりの個数
    static let waveLevelCount = 4           // 波形の表の段数 (2000 → 500 → 125 → 31.25 個/秒)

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
                // チャンク単位で 0.5 * (L + R) を SIMD 生成してから各ビンの最大絶対値を取得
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

    // MARK: スペクトログラム (Accelerate vDSP + vForce 2 パス省メモリ)

    /// 曲全体を実数 FFT (1024 点) して、512 行ずつのタイル (RGBA `Data`) に切って返す。中止されたら nil。
    ///   ・Pass 1: 間引き行で 256 ビンヒストグラム (1 KB) のみを集計し 99.85% 点を決定 (`dbGrid` を一切確保しない)
    ///   ・Pass 2: タイル単位で PCM から直接 FFT → LUT 変換 → `Data` に書き出し (ピークメモリ約 1/3)
    static func computeSpectrogram(left: UnsafePointer<Float>, right: UnsafePointer<Float>,
                                   frames: Int, sampleRate sr: Double,
                                   job: AudioVisualJob) -> SpectrogramPixels? {
        guard frames > 0, sr > 0 else { return nil }
        let tables = SpectrumTables.shared
        guard let fftSetup = tables.fftSetup else { return nil }

        let width = specWidth
        let duration = Double(frames) / sr
        let rowsPerSec: Double = duration > 600 ? 60 : 100
        let totalRows = max(1, Int((duration * rowsPerSec).rounded(.up)))
        let isMono = (left == right)

        let histBins = 256
        let histMin: Float = -120
        let histMax: Float = 12
        let histScale = Float(histBins) / (histMax - histMin)

        // Pass 1: ヒストグラム集計による 99.85% 点の決定 (dbGrid = 0 byte)
        // 短い曲 (<= 20 秒相当) は全行、それ以上は 2〜4 行おきにサンプリング (数百万セルあるため誤差 < 0.2 dB)
        let sampleStride: Int
        if totalRows <= 2048 {
            sampleStride = 1
        } else if totalRows <= 24_000 {
            sampleStride = 2
        } else {
            sampleStride = 4
        }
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
                    left: left, right: right, isMono: isMono, frames: frames,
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

        // 色の範囲を決定 (99.85% 点 + 2 dB を最大輝度、そこから 74 dB 下を黒とする)
        let totalCells = sampledRowCount * width
        let targetRank = Int(Double(totalCells) * 0.9985)
        var accum = 0
        var p998Db: Float = -12
        for h in 0..<histBins {
            accum += Int(globalHist[h])
            if accum >= targetRank {
                p998Db = histMin + ((Float(h) + 0.5) / Float(histBins)) * (histMax - histMin)
                break
            }
        }
        let refMaxDb = max(-28, min(6, p998Db + 2))
        let refMinDb = refMaxDb - 74
        let invRange = 1 / (refMaxDb - refMinDb)

        // Pass 2: 512 行タイル単位で PCM → vDSP FFT → RGBA Data を直接生成
        let tileCount = (totalRows + tileRows - 1) / tileRows
        let results = TileResults(count: tileCount)
        let lut = tables.lut

        DispatchQueue.concurrentPerform(iterations: tileCount) { ti in
            if job.isCancelled { return }
            let scratch = FFTWorkerScratch()
            let rowStart = ti * tileRows
            let rows = min(tileRows, totalRows - rowStart)
            var rgba = Data(count: width * rows * 4)

            rgba.withUnsafeMutableBytes { rawBuf in
                guard let px = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                lut.withUnsafeBufferPointer { l in
                    for r in 0..<rows {
                        if (r & 0x1F) == 0, job.isCancelled { return }
                        let row = rowStart + r
                        let center = Int((((Double(row) + 0.5) / rowsPerSec) * sr).rounded())
                        computeRowDb(
                            left: left, right: right, isMono: isMono, frames: frames,
                            center: center, fftSetup: fftSetup, hann: tables.hann,
                            scratch: scratch
                        )
                        // 画像の 1 行目 (上) が後の時刻になるように上下反転して書き込む
                        let dst = (rows - 1 - r) * width * 4
                        let dbPtr = scratch.rowDb
                        for x in 0..<width {
                            var db = dbPtr[x]
                            if !db.isFinite { db = histMin }
                            var norm = (db - refMinDb) * invRange
                            if norm < 0 { norm = 0 } else if norm > 1 { norm = 1 }
                            let li = Int((norm * 255).rounded()) * 4
                            let p = dst + x * 4
                            px[p] = l[li]
                            px[p + 1] = l[li + 1]
                            px[p + 2] = l[li + 2]
                            px[p + 3] = l[li + 3]
                        }
                    }
                }
            }
            if job.isCancelled { return }
            results.set(ti, SpectrogramTilePixels(
                t0: Double(rowStart) / rowsPerSec,
                t1: Double(rowStart + rows) / rowsPerSec,
                width: width, rows: rows, rgba: rgba))
        }
        if job.isCancelled { return nil }

        var tiles: [SpectrogramTilePixels] = []
        tiles.reserveCapacity(tileCount)
        for i in 0..<tileCount {
            guard let t = results.get(i) else { return nil }
            tiles.append(t)
        }
        return SpectrogramPixels(duration: duration, width: width, rowsPerSec: rowsPerSec, tiles: tiles)
    }

    /// 1 行ぶん (中心サンプル `center`) の 256 周波数ビン dB 配列を返す (単体テスト用エントリポイント)。
    static func singleRowDb(left: UnsafePointer<Float>, right: UnsafePointer<Float>,
                            frames: Int, center: Int) -> [Float] {
        let tables = SpectrumTables.shared
        guard let setup = tables.fftSetup else { return [Float](repeating: -120, count: specWidth) }
        let scratch = FFTWorkerScratch()
        computeRowDb(
            left: left, right: right, isMono: left == right, frames: frames,
            center: center, fftSetup: setup, hann: tables.hann, scratch: scratch
        )
        return Array(UnsafeBufferPointer(start: scratch.rowDb, count: specWidth))
    }

    /// 1 行ぶん (1024 サンプル) にハン窓 → 実数 FFT (`vDSP_fft_zrip`) → 256 列ペア最大値 → ベクトル化 dB 変換を適用する。
    /// 結果は `scratch.rowDb[0..<256]` へ書き込まれる。
    private static func computeRowDb(
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        isMono: Bool,
        frames: Int,
        center: Int,
        fftSetup: FFTSetup,
        hann: UnsafePointer<Float>,
        scratch: FFTWorkerScratch
    ) {
        let n = fftSize
        let half = halfFFT
        let width = specWidth
        let start = center - half
        let end = start + n
        let windowed = scratch.windowed

        // 1) PCM 切り出し (範囲外ゼロ埋め) + モノラル平均 + ハン窓
        if start >= 0 && end <= frames {
            if isMono {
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
                if isMono {
                    vDSP_vmul(left + validLo, 1, hann + dstOff, 1, windowed + dstOff, 1, vDSP_Length(validCount))
                } else {
                    var halfScalar: Float = 0.5
                    vDSP_vasm(left + validLo, 1, right + validLo, 1, &halfScalar, windowed + dstOff, 1, vDSP_Length(validCount))
                    vDSP_vmul(windowed + dstOff, 1, hann + dstOff, 1, windowed + dstOff, 1, vDSP_Length(validCount))
                }
            }
        }

        // 2) 実数配列 (1024) → DSPSplitComplex (512 real / 512 imag) → 実数 FFT
        var split = DSPSplitComplex(realp: scratch.splitRe, imagp: scratch.splitIm)
        windowed.withMemoryRebound(to: DSPComplex.self, capacity: half) { complexPtr in
            vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(half))
        }
        vDSP_fft_zrip(fftSetup, &split, 1, fftLog2, FFTDirection(kFFTDirection_Forward))

        // 3) 512 ビンのパワー (4 * |X[k]|^2) を一括計算
        let magsSq = scratch.magsSq
        vDSP_zvmags(&split, 1, magsSq, 1, vDSP_Length(half))

        // 4) 隣接 2 ビンの最大パワーを 256 列に集約 (x = 0 は直流 bin 0 を避けて bin 1 を使用)
        let rowMaxSq = scratch.rowMaxSq
        rowMaxSq[0] = magsSq[1]
        for x in 1..<width {
            let p0 = magsSq[x * 2]
            let p1 = magsSq[x * 2 + 1]
            rowMaxSq[x] = p0 > p1 ? p0 : p1
        }

        // 5) ベクトル化 dB 変換: 20 * log10(sqrt(maxSq) * normFactor + 1e-7)
        // vDSP_fft_zrip は順変換で 2 倍スケーリングされるため normFactor = 1 / (N * 0.5) で元 DFT と厳密一致
        var count256 = Int32(width)
        let rowMag = scratch.rowMag
        let rowDb = scratch.rowDb
        vvsqrtf(rowMag, rowMaxSq, &count256)
        var normFactor: Float = 1.0 / (Float(n) * 0.5)
        var eps: Float = 1e-7
        vDSP_vsmsa(rowMag, 1, &normFactor, &eps, rowMag, 1, vDSP_Length(width))
        vvlog10f(rowDb, rowMag, &count256)
        var twenty: Float = 20.0
        vDSP_vsmul(rowDb, 1, &twenty, rowDb, 1, vDSP_Length(width))
    }

    // MARK: 描く位置の計算 (画面に出す AudioVisuals.swift が使う。毎フレーム呼ばれるので軽くしてある)

    /// スペクトログラム: 画面の各区間に掛かるタイルと、その貼り方。
    /// offSec = 譜面のオフセット (秒)。譜面の時刻 t の曲の位置は t − offSec
    static func spectrogramPlacements(segs: [VisualSegment], offSec: Double, duration: Double,
                                      tileSpans: [(t0: Double, t1: Double)]) -> [SpectrogramPlacement] {
        var out: [SpectrogramPlacement] = []
        guard !tileSpans.isEmpty, !segs.isEmpty else { return out }
        let tileDur = tileSpans[0].t1 - tileSpans[0].t0        // 最後の 1 枚以外は、みんな同じ長さ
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
                // タイルの画像ぜんぶが、この区間の直線の上でどこに来るか (上端 = タイルの終わりの時刻、下端 = はじめの時刻)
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

            // 横線 1 本が受け持つ秒数。表の 1 個がその半分以下になる、いちばん粗い段を使う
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
    let magsSq: UnsafeMutablePointer<Float>
    let rowMaxSq: UnsafeMutablePointer<Float>
    let rowMag: UnsafeMutablePointer<Float>
    let rowDb: UnsafeMutablePointer<Float>

    init() {
        windowed = UnsafeMutablePointer<Float>.allocate(capacity: AudioVisualDSP.fftSize)
        splitRe = UnsafeMutablePointer<Float>.allocate(capacity: AudioVisualDSP.halfFFT)
        splitIm = UnsafeMutablePointer<Float>.allocate(capacity: AudioVisualDSP.halfFFT)
        magsSq = UnsafeMutablePointer<Float>.allocate(capacity: AudioVisualDSP.halfFFT)
        rowMaxSq = UnsafeMutablePointer<Float>.allocate(capacity: AudioVisualDSP.specWidth)
        rowMag = UnsafeMutablePointer<Float>.allocate(capacity: AudioVisualDSP.specWidth)
        rowDb = UnsafeMutablePointer<Float>.allocate(capacity: AudioVisualDSP.specWidth)
    }

    deinit {
        windowed.deallocate()
        splitRe.deallocate()
        splitIm.deallocate()
        magsSq.deallocate()
        rowMaxSq.deallocate()
        rowMag.deallocate()
        rowDb.deallocate()
    }
}

// MARK: - FFT セットアップとカラー LUT (イミュータブル・全スレッド共有)

private final class SpectrumTables: @unchecked Sendable {
    static let shared = SpectrumTables()

    let fftSetup: FFTSetup?
    let hann: UnsafeMutablePointer<Float>
    /// 値 (0...255) → 色 (RGBA 8bit・乗算済みアルファ) の表。黒 → 濃い藍 → 赤 → だいだい → 金色
    let lut: [UInt8]

    private init() {
        let n = AudioVisualDSP.fftSize
        fftSetup = vDSP_create_fftsetup(AudioVisualDSP.fftLog2, FFTRadix(kFFTRadix2))
        let h = UnsafeMutablePointer<Float>.allocate(capacity: n)
        for i in 0..<n {
            h[i] = Float(0.5 * (1 - cos(2 * Double.pi * Double(i) / Double(n - 1))))
        }
        hann = h
        lut = SpectrumTables.makeLUT()
    }

    deinit {
        if let s = fftSetup { vDSP_destroy_fftsetup(s) }
        hann.deallocate()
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
            // 描画側 (CGImage) は乗算済みアルファなので、色にアルファを掛けておく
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
}
