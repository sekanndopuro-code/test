import SwiftUI
import UIKit
import CoreGraphics
import Metal

// MARK: - 波形 / スペクトログラムをレーンに重ねて見せる (SETTING の「波形を表示」「スペクトログラムを表示」)
//
// 計算 (vDSP FFT・波形の表・描く位置) は AudioVisualDSP.swift。このファイルは、
//   1) AudioVisualCache: オンにしたときに背景スレッドで計算して保持し、オフ／メモリ警告時に即座に解放する入れ物
//   2) LaneRenderer.drawAudioVisuals: できあがった表・タイルをレーンの背景として貼る / 引く
// を受け持つ。

// MARK: - 計算結果の入れ物

/// スペクトログラムのタイル 1 枚。
/// Metal 描画時は `rgba` から直接 `MTLTexture` へ 1 回だけ遅延アップロードし、`CGImage` 変換を省く。
final class SpectrogramTile {
    let t0: Double
    let t1: Double
    let width: Int
    let rows: Int
    private var rgba: Data?
    private var cachedTexture: MTLTexture?
    private var cachedImage: Image?

    init(pixels: SpectrogramTilePixels) {
        self.t0 = pixels.t0
        self.t1 = pixels.t1
        self.width = pixels.width
        self.rows = pixels.rows
        self.rgba = pixels.rgba
    }

    /// Metal テクスチャを遅延生成して返す (アップロード後は CPU 側の rgba を解放して省メモリ化)
    func metalTexture(using context: MetalContext) -> MTLTexture? {
        if let tex = cachedTexture { return tex }
        guard let data = rgba,
              let tex = context.makePremulTexture(rgbaData: data, width: width, height: rows) else {
            return nil
        }
        cachedTexture = tex
        rgba = nil
        return tex
    }

    /// SwiftUI Canvas フォールバック用の遅延 Image
    var fallbackImage: Image? {
        if let img = cachedImage { return img }
        guard let data = rgba, let cg = makeSpectrogramImage(rgba: data, width: width, rows: rows) else {
            return nil
        }
        let img = Image(decorative: cg, scale: 1.0)
        cachedImage = img
        return img
    }
}

struct SpectrogramData {
    let duration: Double
    let tiles: [SpectrogramTile]
    let tileSpans: [(t0: Double, t1: Double)]
}

/// 曲 (SongPCM) から作った波形・スペクトログラム。EditorState が 1 つ持つ。
/// メインスレッドから使う。計算は背景スレッド、結果の受け取りはメインスレッド。
/// OFF にした瞬間やメモリ警告時にはキャッシュを即解放し、再 ON 時に vDSP で高速再生成する。
final class AudioVisualCache {
    private let song: SongPCM?
    private var waveformJob: AudioVisualJob?
    private var spectrogramJob: AudioVisualJob?

    private(set) var waveform: WaveformData?
    private(set) var spectrogram: SpectrogramData?
    private var waveformRequested = false
    private var spectrogramRequested = false

    /// 計算完了・解放などで画面を描き直してほしいときにメインスレッドで呼ばれる
    var onReady: (() -> Void)?
    /// 画面に出す短い知らせ (「計算中...」など)。メインスレッドで呼ばれる
    var onStatus: ((String) -> Void)?

    private var noticeWork: DispatchWorkItem?
    private var noticeShown = false
    private var memoryObserver: NSObjectProtocol?

    init(song: SongPCM?) {
        self.song = song
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.evictAll()
        }
    }

    deinit {
        waveformJob?.cancel()
        spectrogramJob?.cancel()
        noticeWork?.cancel()
        if let obs = memoryObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    /// メモリ警告時などにキャッシュをすべて解放する
    func evictAll() {
        let hadAny = (waveform != nil || spectrogram != nil)
        waveformJob?.cancel()
        waveformJob = nil
        waveformRequested = false
        waveform = nil

        spectrogramJob?.cancel()
        spectrogramJob = nil
        noticeWork?.cancel()
        noticeWork = nil
        spectrogramRequested = false
        spectrogram = nil

        if hadAny { onReady?() }
    }

    /// 波形表示の ON/OFF に応じて計算または即時解放する
    func ensureWaveform(_ need: Bool) {
        if !need {
            let had = (waveform != nil)
            waveformJob?.cancel()
            waveformJob = nil
            waveformRequested = false
            waveform = nil
            if had { onReady?() }
            return
        }
        guard let song = song, song.frames > 0, waveform == nil, !waveformRequested else { return }
        waveformRequested = true
        let job = AudioVisualJob()
        waveformJob = job
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let wf = AudioVisualDSP.computeWaveform(left: song.left, right: song.right,
                                                    frames: song.frames, sampleRate: song.sampleRate,
                                                    job: job)
            DispatchQueue.main.async {
                guard let self = self, !job.isCancelled, self.waveformJob === job else { return }
                self.waveformRequested = false
                self.waveformJob = nil
                self.waveform = wf
                self.onReady?()
            }
        }
    }

    /// スペクトログラム表示の ON/OFF に応じて計算または即時解放する
    func ensureSpectrogram(_ need: Bool) {
        if !need {
            let had = (spectrogram != nil)
            spectrogramJob?.cancel()
            spectrogramJob = nil
            noticeWork?.cancel()
            noticeWork = nil
            spectrogramRequested = false
            spectrogram = nil
            if had { onReady?() }
            return
        }
        guard let song = song, song.frames > 0, spectrogram == nil, !spectrogramRequested else { return }
        spectrogramRequested = true
        noticeShown = false
        let job = AudioVisualJob()
        spectrogramJob = job

        // すぐ終わるときは何も出さず、少し掛かるときだけ「計算中」を出す
        let notice = DispatchWorkItem { [weak self] in
            guard let self = self, self.spectrogramRequested, self.spectrogramJob === job else { return }
            self.noticeShown = true
            self.onStatus?("スペクトログラムを計算中...")
        }
        noticeWork?.cancel()
        noticeWork = notice
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: notice)

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let px = AudioVisualDSP.computeSpectrogram(left: song.left, right: song.right,
                                                       frames: song.frames, sampleRate: song.sampleRate, job: job)
            DispatchQueue.main.async {
                guard let self = self, !job.isCancelled, self.spectrogramJob === job else { return }
                self.noticeWork?.cancel()
                self.noticeWork = nil
                self.spectrogramRequested = false
                self.spectrogramJob = nil
                guard let px = px, !px.tiles.isEmpty else { return }
                var tiles: [SpectrogramTile] = []
                var spans: [(t0: Double, t1: Double)] = []
                tiles.reserveCapacity(px.tiles.count)
                spans.reserveCapacity(px.tiles.count)
                for t in px.tiles {
                    tiles.append(SpectrogramTile(pixels: t))
                    spans.append((t0: t.t0, t1: t.t1))
                }
                self.spectrogram = SpectrogramData(duration: px.duration, tiles: tiles, tileSpans: spans)
                if self.noticeShown { self.onStatus?("スペクトログラムの準備ができました") }
                self.onReady?()
            }
        }
    }
}

/// タイルの画素 (RGBA `Data`・乗算済みアルファ) からゼロコピーで CGImage を作る (Canvas フォールバック用)
private func makeSpectrogramImage(rgba: Data, width: Int, rows: Int) -> CGImage? {
    guard let provider = CGDataProvider(data: rgba as CFData) else { return nil }
    let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
    return CGImage(width: width, height: rows,
                   bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info,
                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
}

// MARK: - レーンへの描画

extension LaneRenderer {
    /// 波形・スペクトログラムをレーンの背景として描く (拍の線・ノーツより下)。
    /// どちらもオフ / まだ計算中なら、何もしない (すぐ戻る)。
    static func drawAudioVisuals(_ c: inout GraphicsContext, _ g: LaneGeo, _ state: EditorState) {
        let spec = state.showSpectrogram ? state.audioVisuals.spectrogram : nil
        let wave = state.showWaveform ? state.audioVisuals.waveform : nil
        if spec == nil && wave == nil { return }
        let segs = visualSegments(g, state)
        if segs.isEmpty { return }
        let offSec = Double(state.chart.offsetMs) / 1000.0

        var lane = c
        lane.clip(to: Path(CGRect(x: g.trackL, y: 0, width: g.trackW, height: g.H)))
        if let spec = spec { drawSpectrogramTiles(&lane, g, spec, segs, offSec) }
        if let wave = wave { drawWaveformLines(&lane, g, wave, segs, offSec) }
    }

    /// スペクトログラム: 画面に掛かるタイルを貼る (Canvas フォールバック)
    private static func drawSpectrogramTiles(_ c: inout GraphicsContext, _ g: LaneGeo, _ spec: SpectrogramData,
                                             _ segs: [VisualSegment], _ offSec: Double) {
        let placements = AudioVisualDSP.spectrogramPlacements(segs: segs, offSec: offSec, duration: spec.duration,
                                                              tileSpans: spec.tileSpans)
        if placements.isEmpty { return }
        var base = c
        base.opacity = 0.9
        let x = g.trackL
        let w = g.trackW
        for p in placements {
            guard let img = spec.tiles[p.tileIndex].fallbackImage else { continue }
            var t = base
            t.clip(to: Path(CGRect(x: x, y: CGFloat(p.clipTop), width: w, height: CGFloat(p.clipBottom - p.clipTop))))
            let rect = CGRect(x: x, y: CGFloat(p.rectTop), width: w, height: CGFloat(p.rectBottom - p.rectTop))
            if p.flipped {
                t.translateBy(x: 0, y: CGFloat(p.rectTop + p.rectBottom))
                t.scaleBy(x: 1, y: -1)
            }
            t.draw(img, in: rect)
        }
    }

    /// 波形: 中心線 (x = 127.5) を軸に、左右対称の横線を 1.5 ピクセルおきに引く (1 つの Path にして 1 回で stroke)
    private static func drawWaveformLines(_ c: inout GraphicsContext, _ g: LaneGeo, _ wf: WaveformData,
                                          _ segs: [VisualSegment], _ offSec: Double) {
        let lines = AudioVisualDSP.waveformLines(segs: segs, offSec: offSec, wf: wf, height: Double(g.H))
        if lines.isEmpty { return }
        let cx = g.px(127.5)
        let maxHalfW = g.trackW * 0.48
        var path = Path()
        for l in lines {
            let hw = CGFloat(l.frac) * maxHalfW
            let y = CGFloat(l.y)
            path.move(to: CGPoint(x: cx - hw, y: y))
            path.addLine(to: CGPoint(x: cx + hw, y: y))
        }
        c.stroke(path, with: .color(Color(red: 72.0 / 255.0, green: 170.0 / 255.0, blue: 214.0 / 255.0).opacity(0.36)),
                 lineWidth: 1)
    }

    /// 画面に見えている範囲を、「時刻 → 高さ」が一直線の区間に分ける
    static func visualSegments(_ g: LaneGeo, _ state: EditorState) -> [VisualSegment] {
        let H = Double(g.H)
        guard let f = g.fx else {
            let bLo = g.beatOf(g.H)
            let bHi = g.beatOf(0)
            guard bHi > bLo else { return [] }
            var bounds: [Double] = [bLo]
            for pt in state.chart.times {
                let b = pt.beat.value
                if b > bLo + 1e-9 && b < bHi - 1e-9 { bounds.append(b) }
            }
            bounds.append(bHi)
            bounds.sort()
            var segs: [VisualSegment] = []
            segs.reserveCapacity(bounds.count)
            for i in 0..<(bounds.count - 1) {
                let ba = bounds[i]
                let bb = bounds[i + 1]
                if !(bb > ba) { continue }
                segs.append(VisualSegment(t0: state.timeMap.sec(atBeat: ba), t1: state.timeMap.sec(atBeat: bb),
                                          y0: Double(g.py(ba)), y1: Double(g.py(bb))))
            }
            return segs
        }

        let ranges = fxRanges(g, f, totalSec: state.totalSec, margin: 4)
        if ranges.isEmpty { return [] }
        let pps = g.fxPxPerSec(f)
        let playY = Double(g.playY)
        func yOfP(_ p: Double) -> Double { playY - (p - f.pNow) * pps }

        var segs: [VisualSegment] = []
        for r in ranges {
            let tLo = f.time.sec(atBeat: r.lo)
            let tHi = f.time.sec(atBeat: r.hi)
            if !(tHi > tLo) { continue }
            var splitT: [Double] = [tLo]
            for pt in state.chart.times {
                let t = f.time.sec(atBeat: pt.beat.value)
                if t > tLo + 1e-7 && t < tHi - 1e-7 { splitT.append(t) }
            }
            for t in f.map.starts where t > tLo + 1e-7 && t < tHi - 1e-7 {
                splitT.append(t)
            }
            splitT.append(tHi)
            splitT.sort()
            for i in 0..<(splitT.count - 1) {
                let ta = splitT[i]
                let tb = splitT[i + 1]
                if !(tb - ta > 1e-7) { continue }
                if abs(f.map.scroll(at: 0.5 * (ta + tb))) < 1e-6 { continue }
                let ya = yOfP(f.map.p(ta + 1e-7))
                let yb = yOfP(f.map.p(tb - 1e-7))
                if max(ya, yb) < 0 || min(ya, yb) > H { continue }
                segs.append(VisualSegment(t0: ta, t1: tb, y0: ya, y1: yb))
            }
        }
        return segs
    }
}
