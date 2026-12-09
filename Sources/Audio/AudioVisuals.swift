import SwiftUI
import UIKit
import CoreGraphics
import Metal

// MARK: - 波形 / スペクトログラムをレーンに重ねて見せる (SETTING の「波形を表示」「スペクトログラムを表示」)
//
// 計算 (vDSP FFT・波形の表・描く位置) は AudioVisualDSP.swift。このファイルは、
//   1) AudioVisualCache: オンにしたときに背景スレッドで計算してオプション別にキャッシュ (LRU 上限 3) し、オフ／メモリ警告時に即座に解放する入れ物
//   2) LaneRenderer.visualSegments: Metal 描画用の可視区間分割ヘルパー
// を受け持つ。

// MARK: - 計算結果の入れ物

/// スペクトログラムのタイル 1 枚 (RG8Unorm)。
/// Metal 描画時は `rg` から直接 `.rg8Unorm` `MTLTexture` へ 1 回だけ遅延アップロードし、`CGImage` 変換を省く。
final class SpectrogramTile {
    let t0: Double
    let t1: Double
    let width: Int
    let rows: Int
    private var rg: Data?
    private var cachedTexture: MTLTexture?

    init(pixels: SpectrogramTilePixels) {
        self.t0 = pixels.t0
        self.t1 = pixels.t1
        self.width = pixels.width
        self.rows = pixels.rows
        self.rg = pixels.rg
    }

    /// Metal テクスチャ (`.rg8Unorm`) を遅延生成して返す (アップロード後は CPU 側の rg を解放して省メモリ化)
    func metalTexture(using context: MetalContext) -> MTLTexture? {
        if let tex = cachedTexture { return tex }
        guard let data = rg,
              let tex = context.makeRGTexture(rgData: data, width: width, height: rows) else {
            return nil
        }
        cachedTexture = tex
        rg = nil
        return tex
    }
}

struct SpectrogramData {
    let options: SpectrogramOptions
    var mode: SpectrogramMode { options.mode }
    let duration: Double
    let tiles: [SpectrogramTile]
    let tileSpans: [(t0: Double, t1: Double)]
}

/// 曲 (SongPCM) から作った波形・スペクトログラム。EditorState が 1 つ持つ。
/// メインスレッドから使う。計算は背景スレッド、結果の受け取りはメインスレッド。
/// オプション (モード × M/S × 揺らぎ抑制) 別に RG8Unorm タイルを直近 3 パターンまでキャッシュし、OFF やメモリ警告時に即解放する。
final class AudioVisualCache {
    static let maxCachedSpectrograms = 3
    /// 波形・スペクトログラム計算を直列化し、切替連打や曲切替時の多重メモリ確保 (OOM) を防ぐ専用キュー
    private static let computeQueue = DispatchQueue(label: "malody.audio.visuals.compute", qos: .utility)

    private let song: SongPCM?
    private var waveformJob: AudioVisualJob?
    private var spectrogramJob: AudioVisualJob?
    private var spectrogramJobOptions: SpectrogramOptions?

    private(set) var waveform: WaveformData?
    private var spectrograms: [SpectrogramOptions: SpectrogramData] = [:]
    private var spectrogramAccessOrder: [SpectrogramOptions] = []
    private(set) var activeSpectrogramOptions = SpectrogramOptions()

    /// 現在アクティブな設定のキャッシュ済みスペクトログラム
    var spectrogram: SpectrogramData? { spectrograms[activeSpectrogramOptions] }
    var cachedSpectrogramCount: Int { spectrograms.count }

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

    /// 指定オプションのキャッシュ済みスペクトログラムを返す
    func spectrogram(for options: SpectrogramOptions) -> SpectrogramData? {
        spectrograms[options]
    }

    /// 互換ヘルパー: モードのみで参照 (channel = .mid, suppressFlutter = false)
    func spectrogram(for mode: SpectrogramMode) -> SpectrogramData? {
        spectrograms[SpectrogramOptions(mode: mode)]
    }

    private func touchAccessOrder(_ options: SpectrogramOptions) {
        if let idx = spectrogramAccessOrder.firstIndex(of: options) {
            spectrogramAccessOrder.remove(at: idx)
        }
        spectrogramAccessOrder.append(options)
        let maxCache = (song?.duration ?? 0) > 600 ? 1 : Self.maxCachedSpectrograms
        while spectrograms.count > maxCache, let oldest = spectrogramAccessOrder.first {
            spectrogramAccessOrder.removeFirst()
            if oldest != activeSpectrogramOptions {
                spectrograms.removeValue(forKey: oldest)
            } else {
                spectrogramAccessOrder.append(oldest)
                break
            }
        }
    }

    /// メモリ警告時などにキャッシュをすべて解放する
    func evictAll() {
        let hadAny = (waveform != nil || !spectrograms.isEmpty)
        waveformJob?.cancel()
        waveformJob = nil
        waveformRequested = false
        waveform = nil

        spectrogramJob?.cancel()
        spectrogramJob = nil
        spectrogramJobOptions = nil
        noticeWork?.cancel()
        noticeWork = nil
        spectrogramRequested = false
        spectrograms.removeAll()
        spectrogramAccessOrder.removeAll()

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
        Self.computeQueue.async { [weak self] in
            if job.isCancelled { return }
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

    /// スペクトログラム表示の ON/OFF およびオプションに応じて計算・切替または即時解放する
    func ensureSpectrogram(_ need: Bool, options: SpectrogramOptions) {
        activeSpectrogramOptions = options
        if !need {
            let had = !spectrograms.isEmpty
            spectrogramJob?.cancel()
            spectrogramJob = nil
            spectrogramJobOptions = nil
            noticeWork?.cancel()
            noticeWork = nil
            spectrogramRequested = false
            spectrograms.removeAll()
            spectrogramAccessOrder.removeAll()
            if had { onReady?() }
            return
        }

        // すでにキャッシュ済みなら再計算せず即座に反映
        if spectrograms[options] != nil {
            touchAccessOrder(options)
            if spectrogramJobOptions != options {
                spectrogramJob?.cancel()
                spectrogramJob = nil
                spectrogramJobOptions = nil
                noticeWork?.cancel()
                noticeWork = nil
                spectrogramRequested = false
            }
            onReady?()
            return
        }

        // 別条件の計算が走っていればキャンセルして新条件へ切り替え
        if spectrogramRequested && spectrogramJobOptions == options { return }
        spectrogramJob?.cancel()
        spectrogramJob = nil
        noticeWork?.cancel()
        noticeWork = nil

        guard let song = song, song.frames > 0 else { return }
        spectrogramRequested = true
        spectrogramJobOptions = options
        noticeShown = false
        let job = AudioVisualJob()
        spectrogramJob = job

        // すぐ終わるときは何も出さず、少し掛かるときだけ「計算中」を出す
        let label = options.displayLabel
        let notice = DispatchWorkItem { [weak self] in
            guard let self = self, self.spectrogramRequested, self.spectrogramJob === job else { return }
            self.noticeShown = true
            self.onStatus?("\(label)を計算中...")
        }
        noticeWork = notice
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: notice)

        Self.computeQueue.async { [weak self] in
            if job.isCancelled { return }
            let px = AudioVisualDSP.computeSpectrogram(left: song.left, right: song.right,
                                                       frames: song.frames, sampleRate: song.sampleRate,
                                                       options: options, job: job)
            DispatchQueue.main.async {
                guard let self = self, !job.isCancelled, self.spectrogramJob === job else { return }
                self.noticeWork?.cancel()
                self.noticeWork = nil
                self.spectrogramRequested = false
                self.spectrogramJob = nil
                self.spectrogramJobOptions = nil
                guard let px = px, !px.tiles.isEmpty else { return }
                var tiles: [SpectrogramTile] = []
                var spans: [(t0: Double, t1: Double)] = []
                tiles.reserveCapacity(px.tiles.count)
                spans.reserveCapacity(px.tiles.count)
                for t in px.tiles {
                    tiles.append(SpectrogramTile(pixels: t))
                    spans.append((t0: t.t0, t1: t.t1))
                }
                self.spectrograms[options] = SpectrogramData(options: options, duration: px.duration, tiles: tiles, tileSpans: spans)
                self.touchAccessOrder(options)
                if self.noticeShown { self.onStatus?("\(label)の準備ができました") }
                self.onReady?()
            }
        }
    }

    /// 互換オーバーロード: モードのみで指定
    func ensureSpectrogram(_ need: Bool, mode: SpectrogramMode = .standard) {
        ensureSpectrogram(need, options: SpectrogramOptions(mode: mode))
    }
}

/// タイルの画素 (RGBA `Data`・乗算済みアルファ) からゼロコピーで CGImage を作る (Canvas フォールバック用)
// MARK: - レーン可視区間計算 (Metal 描画用)

extension LaneRenderer {
    /// 画面に見えている範囲を、「時刻 → 高さ」が一直線の区間に分ける
    static func visualSegments(_ g: LaneGeo, _ state: EditorState) -> [VisualSegment] {
        if g.bpmDetectMode {
            let tLo = g.beatOf(g.H)
            let tHi = g.beatOf(0)
            guard tHi > tLo else { return [] }
            return [VisualSegment(t0: tLo, t1: tHi, y0: Double(g.H), y1: 0)]
        }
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

        let ranges = fxRanges(g, f, minSec: state.minSec, totalSec: state.totalSec, margin: 4)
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
