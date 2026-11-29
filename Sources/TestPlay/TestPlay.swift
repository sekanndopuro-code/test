// テストプレイ機能 (本家の Slide モードの仕様・見た目に合わせた版)
//
// このファイルに残っているもの:
//   ・音声 (自前の Ogg デコーダー + AVAudioEngine + 時計: GameAudio)
//   ・ゲーム設定 (GameSession: ポーズ画面で変える値)
//   ・SwiftUI の橋渡し (GameRepresentable / PauseOverlay / TestPlayLaunch / TestPlayScreen)
// 判定・スコア・時間計算は SlideCore.swift、画面の幾何は SlideLayout.swift、画像は SlideSkin.swift、
// プレイ画面そのもの (GameView) は SlideGameView.swift、エディタの譜面からの変換は MalodyChartBuilder.swift。

import SwiftUI
import UIKit
import AVFoundation

struct AudioLoadError: Error, LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

// MARK: - PCMソース
// 曲は、開くときに 1 回だけ SongPCM (AudioController.swift) へ展開して、再生はそれを SongPCMSource 経由で読む。
// FilePCMSource (AVAudioFile) は ogg 以外 (mp3 / wav / m4a 等) の展開に使う。
// 時間伸縮には RubberBandPCMSource を使う。

protocol PCMSource: AnyObject {
    var sampleRate: Double { get }
    func seek(to frame: Int64)
    /// 最大 frames フレームを左右の配列に書く。返り値は書いたフレーム数(0=終端)
    func read(into l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, frames: Int) -> Int
}

final class FilePCMSource: PCMSource {
    let sampleRate: Double
    private let file: AVAudioFile
    private let buf: AVAudioPCMBuffer
    
    init(url: URL) throws {
        let f = try AVAudioFile(forReading: url)
        guard let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 8192) else {
            throw AudioLoadError(text: "音源のバッファを作れません")
        }
        file = f
        buf = b
        sampleRate = f.processingFormat.sampleRate
    }
    
    func seek(to frame: Int64) {
        file.framePosition = max(0, min(frame, file.length))
    }
    
    func read(into l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, frames: Int) -> Int {
        let want = AVAudioFrameCount(min(frames, Int(buf.frameCapacity)))
        do { try file.read(into: buf, frameCount: want) } catch { return 0 }
        let n = Int(buf.frameLength)
        guard n > 0, let cd = buf.floatChannelData else { return 0 }
        let bytes = n * MemoryLayout<Float>.size
        memcpy(l, cd[0], bytes)
        memcpy(r, buf.format.channelCount > 1 ? cd[1] : cd[0], bytes)
        return n
    }
}

// MARK: - 音声システム(AVAudioEngine + 時計)
// 譜面時刻は「実際に再生されている音のサンプル位置」から作る。別のタイマーを持たないので、
// ポーズ・リトライを何度繰り返してもズレが蓄積しない(毎回、サンプル位置を基準に再計算される)。

final class GameAudio: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let source: PCMSource             // 展開済みの曲 (SongPCMSource)。メモリを読むだけなので、シークも最初の buffer 作りも一瞬
    private let format: AVAudioFormat
    private let sr: Double
    
    // デコード用(decodeQueue上でのみ触る)
    private let decodeQueue = DispatchQueue(label: "malody.decode", qos: .userInteractive)
    private let genLock = NSLock()
    private var _generation = 0
    private var generation: Int {                // どのスレッドからでも読める
        genLock.lock(); defer { genLock.unlock() }
        return _generation
    }
    @discardableResult
    private func bumpGeneration() -> Int {      // 古い世代のデコードを「無効」にする(待たない)
        genLock.lock(); defer { genLock.unlock() }
        _generation += 1
        return _generation
    }
    private var queued = 0
    private var eof = false
    private let chunk = 8192
    private let normalQueued = 10               // 再生中に先に積んでおく buffer の数 (ふつうの速度)
    private let stretchedQueued = 24            // 伸ばした音は作るのが重いので、再生中は多めに先に作っておく (約4.5秒ぶん)
    private let idleQueued = 4                  // 停止中 (先読み) に積んでおく数。再生ボタンを待たせないよう最小限にして、再生が始まってから runQueued まで増やす
    private var runQueued = 10                  // 再生中の目標 (速度に応じる。decodeQueue 上でだけ変える)
    private var targetQueued = 4                // 今の目標 (decodeQueue 上でだけ変える)
    private var rampDone = false                // 再生が始まってから、積んだ数が目標に届いたか (診断用。decodeQueue 上でだけ触る)
    // 診断: 再生中に「先に積んだ buffer の残り」がいちばん少なくなった値 (0 に近いほど、作成が間に合っていない)
    private let diagLock = NSLock()
    private var _minQueued = Int.max
    
    // 時計(メインスレッドでのみ触る)
    private var baseFrame: Int64 = 0         // 再生を始めたソース上のフレーム
    private var audioStartHost = 0.0         // そのフレームが鳴るはずのホスト時刻(秒)
    private var offsetTotal = 0.0            // 譜面時刻 = 曲の位置 + offsetTotal
    private var latency = 0.0                // 出力遅延(出力バッファ+機器)
    private var anchorHost = 0.0
    private var anchorPos = 0.0
    private var hasAnchor = false
    private(set) var running = false
    private var warmFrame: Int64 = -1        // warm() で先に積んでおいたソース上のフレーム (-1 = 用意なし)
    private var warmGroup: DispatchGroup?    // warm() の「シーク + 最初のバッファ投入」が終わるまでを待つための印 (メインスレッドでのみ触る)
    private(set) var lastBeginMs = 0.0       // 直近の begin() に掛かった時間 (診断用)
    private(set) var lastBeginWarm = false   // 直近の begin() が先読み済みだったか (診断用)
    
    // 再生速度 (エディタの 0.5倍未満の再生用)。遅いときは、伸ばした音を自前で作って (StretchedPCMSource) 流す。
    // 流れる音は常に「ふつうの速度の PCM」なので、player → mixer の直結のまま。速度 1.0 と同じ時計・同じ補正の仕組みで動く。
    // (以前の AVAudioUnitTimePitch は、内部の遅延を正しく知る方法がなく、0.5倍未満で曲と譜面が大きくズレた)
    private var stretched: PCMSource?                   // rate < 1.0 のときだけ持つ。decodeQueue 上でだけ触る (差し替えも decodeQueue.sync の中)
    private(set) var stretchEngine = ""                 // 今使っている時間伸縮の名前 (診断表示用。「Rubber Band R3」/「自前(窓1024)」)
    private(set) var stretchSize = 1024                 // 時間伸縮の窓の大きさ。1024 = 標準 / 512 = 立ち上がりがはっきり (低い音は少しぼやける)
    private(set) var rate = 1.0              // 再生速度 (0.1...1.0)
    private var activeSource: PCMSource { stretched ?? source }   // 今のデコード元 (decodeQueue 上でだけ使う)
    
    /// song: 展開済みの曲 (AudioController.swift の SongPCM)。エディタの再生もテストプレイも、同じものを共有する (読むだけ)。
    /// デコードはここでは行わない (SongPCM を作るときに 1 回だけ済んでいる)
    init(song: SongPCM) throws {
        let src = SongPCMSource(song)
        let rate = src.sampleRate
        guard let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false) else {
            throw AudioLoadError(text: "音声フォーマットを作れません")
        }
        source = src
        sr = rate
        format = f
        
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback)
        try? session.setPreferredIOBufferDuration(0.005)
        try session.setActive(true)
        
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: f)
        engine.prepare()
        try engine.start()
    }
    
    private func uptime() -> Double { ProcessInfo.processInfo.systemUptime }
    
    /// 譜面時刻 chartTime から再生を始める(最初でもポーズ復帰でもリトライでも同じ処理)。
    /// warm() で同じ位置を先に用意してあれば、シーク・デコード・停止を全部省いて、再生の予約だけで済む
    func begin(chartTime tc: Double, offsetTotal off: Double) {
        let t0 = uptime()
        resetQueueStats()
        let warmed = running ? -1 : warmFrame            // 鳴っている最中の呼び直しは、先読みを使わず作り直す
        if running { halt() }                            // 止まっているときは halt 済み (prepare も古いバッファを捨てる)
        let s = AVAudioSession.sharedInstance()
        try? s.setActive(true)
        if !engine.isRunning {                              // イヤホン抜き差し・割り込み後でも復帰できるように
            engine.prepare()
            try? engine.start()
        }
        latency = totalLatency()
        offsetTotal = off - latency * rate                  // 出力遅延ぶん、譜面時刻を音の「聞こえる位置」に合わせる (速度が遅いほど、曲の位置では短い)
        let m0 = tc - offsetTotal                           // 鳴らしたい曲内の位置(秒)
        let want: Int64 = m0 >= 0 ? Int64((m0 * sr).rounded()) : 0
        warmFrame = -1
        if warmed >= 0 && abs(warmed - want) <= Int64(0.02 * rate * sr) {
            // 先に積んだバッファをそのまま使う。実時間 20ms 以内のずれ (曲の位置では 20ms × 速度) は、下の audioStartHost の補正で時刻が正確に合う
            warmGroup?.wait()                               // 先読みの「最初のバッファ投入」が途中なら、ここで終わるのを待つ (残りの補充は待たない)
            baseFrame = warmed
            lastBeginWarm = true
        } else {
            baseFrame = want
            bumpGeneration()                                // 先読みなどの補充中のデコードを先に無効にして、prepare が待たされないようにする
            prepare(from: baseFrame)                        // シーク + 最初のバッファ投入
            lastBeginWarm = false
        }
        warmGroup = nil
        let startHost = uptime() + 0.05                     // この時刻に譜面時刻 tc になる
        // フレームの丸め誤差も含めて補正(サンプル位置と譜面時刻を厳密に対応づける)
        audioStartHost = startHost + (Double(baseFrame) / sr - m0) / rate
        player.play(at: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: audioStartHost)))
        hasAnchor = false
        running = true
        // 再生が始まったので、先に積む数を再生中の目標まで増やす (停止中は最小限だけ積んであった)
        let gRun = generation
        decodeQueue.async { [weak self] in
            guard let self = self, self.generation == gRun else { return }
            self.rampDone = false
            self.targetQueued = self.runQueued
            self.refill(gRun)
        }
        lastBeginMs = (uptime() - t0) * 1000
    }
    
    /// 停止中に、次の再生位置 (譜面時刻 tc) を先に用意しておく。シーク・デコードは別スレッドで行うので、メインを止めない。
    /// 位置が変わるたびに呼び直してよい (古い用意は捨てられる)
    func warm(chartTime tc: Double, offsetTotal off: Double) {
        guard !running, engine.isRunning else { return }
        let lat = totalLatency()
        let m0 = tc - (off - lat * rate)
        let want: Int64 = m0 >= 0 ? Int64((m0 * sr).rounded()) : 0
        if want == warmFrame { return }                  // すでに用意済み
        let g = bumpGeneration()                         // これまでのデコード・用意を無効にする (待たない)
        warmFrame = want
        let grp = DispatchGroup()
        grp.enter()
        warmGroup = grp
        decodeQueue.async { [weak self] in
            guard let self = self, self.generation == g else { grp.leave(); return }
            self.player.stop()                           // 古い用意のバッファを捨てる
            self.queued = 0
            self.eof = false
            self.targetQueued = min(self.idleQueued, self.runQueued)    // 停止中は最小限だけ積む (再生が始まってから増やす)
            self.activeSource.seek(to: want)
            for _ in 0..<2 { self.scheduleNext(g) }
            grp.leave()                                  // ここまでできれば再生を始められる
            self.refill(g)                               // 残りの補充は、再生ボタンを待たせない
        }
    }
    
    /// 出力遅延 (出力バッファ + 機器) の合計 (秒)
    private func totalLatency() -> Double {
        let s = AVAudioSession.sharedInstance()
        return s.outputLatency + s.ioBufferDuration
    }
    
    /// 伸ばした音のソースを作る (decodeQueue 上、または decodeQueue.sync の中で呼ぶ)。
    /// size は SETTING の「立ち上がりをはっきりさせる」 (512 = オン)。オン = Faster (R2・短い窓)、オフ = Finer (R3)
    private func makeStretcher(rate: Double, size: Int) -> PCMSource? {
        if let s = RubberBandPCMSource(base: source, rate: rate, sharp: size == 512) {
            stretchEngine = s.engineLabel
            return s
        }
        stretchEngine = ""
        return nil
    }
    
    /// 再生速度 (0.1...1.0。音程は変えない)。停止中に呼ぶ (再生中は何もしない)。
    /// 1.0 のときは曲をそのまま流す。1.0 未満のときは、その速度に伸ばした音を自前で作って流す (TimeStretch.swift)。
    /// 速度が変わると、先に積んだ音 (先読み) は使えないので捨てる
    func setRate(_ r: Double) {
        guard !running else { return }
        let nr = min(max(r, 0.1), 1.0)
        if nr == rate { return }
        let sz = stretchSize
        bumpGeneration()                        // 先読みなどの補充中のデコードを無効にして、終わるのを待つ (差し替え中に触らせない)
        decodeQueue.sync {
            player.stop()
            queued = 0
            eof = false
            stretched = nr < 1.0 ? makeStretcher(rate: nr, size: sz) : nil
            runQueued = nr < 1.0 ? stretchedQueued : normalQueued
            targetQueued = min(idleQueued, runQueued)
        }
        warmFrame = -1
        warmGroup = nil
        hasAnchor = false
        rate = nr
    }
    
    /// 時間伸縮の窓の大きさを変える (1024 = 標準 / 512 = 立ち上がりがはっきり)。停止中に呼ぶ (再生中は何もしない)。
    /// 伸ばした音を使っているときは、作り直す。先に積んだ音 (先読み) は使えないので捨てる
    func setStretchSize(_ size: Int) {
        guard !running else { return }
        let sz = size == 512 ? 512 : 1024
        if sz == stretchSize { return }
        stretchSize = sz
        guard rate < 1.0 else { return }
        let r = rate
        bumpGeneration()
        decodeQueue.sync {
            player.stop()
            queued = 0
            eof = false
            stretched = makeStretcher(rate: r, size: sz)
            runQueued = stretchedQueued
            targetQueued = min(idleQueued, runQueued)
        }
        warmFrame = -1
        warmGroup = nil
        hasAnchor = false
    }
    
    private func resetQueueStats() {
        diagLock.lock(); defer { diagLock.unlock() }
        _minQueued = Int.max
    }
    
    private func noteQueued(_ q: Int) {
        diagLock.lock(); defer { diagLock.unlock() }
        if q < _minQueued { _minQueued = q }
    }
    
    /// 診断用: 直近の再生で、先に積んだ buffer の残りが最小だった値と、その目標の数。
    /// 最小が 0〜1 に近いと、音の作成が再生に間に合っていない (音が途切れる)
    func queueStats() -> (min: Int, target: Int) {
        diagLock.lock(); defer { diagLock.unlock() }
        return (_minQueued == Int.max ? -1 : _minQueued, rate < 1.0 ? stretchedQueued : normalQueued)
    }
    
    func halt() {
        running = false
        warmFrame = -1
        warmGroup = nil
        hasAnchor = false
        bumpGeneration()        // 先に世代を進める → stop() で発火する完了ハンドラは何もせず終わる
        player.stop()           // デコードスレッドの終了は待たない
    }
    
    func shutdown() {
        halt()
        engine.stop()
    }
    
    /// 曲の音量 0...1 (エディタの SETTING から)
    func setVolume(_ v: Float) {
        player.volume = min(max(v, 0), 1)
    }
    
    /// 毎フレーム1回呼ぶ。エンジンが報告する実際の再生位置で時計を補正する
    func refreshAnchor() {
        guard running,
              let lr = player.lastRenderTime, lr.isHostTimeValid, lr.isSampleTimeValid,
              let pt = player.playerTime(forNodeTime: lr), pt.isSampleTimeValid, pt.sampleTime >= 0 else { return }
        let hostLR = AVAudioTime.seconds(forHostTime: lr.hostTime)
        // 流れている音は、速度 rate に伸ばした音。player の経過時間 × rate が、元の曲で進んだ長さ (速度 1.0 なら従来と同じ)
        let pos = Double(baseFrame) / sr + Double(pt.sampleTime) / pt.sampleRate * rate
        let planned = Double(baseFrame) / sr + (hostLR - audioStartHost) * rate
        if abs(pos - planned) < 0.05 * rate {               // 異常値は採用しない (0.05秒 = 実時間)
            anchorHost = hostLR
            anchorPos = pos
            hasAnchor = true
        }
    }
    
    /// ホスト時刻(systemUptime / UITouch.timestamp と同じ時間軸)に対応する譜面時刻
    func chartTime(atUptime h: Double) -> Double {
        let pos = hasAnchor ? anchorPos + (h - anchorHost) * rate : Double(baseFrame) / sr + (h - audioStartHost) * rate
        return pos + offsetTotal
    }
    
    /// chartTime(atUptime:) の逆。譜面時刻 t が「聞こえる(=画面で再生ラインに触れる)」ホスト時刻。
    /// エディタがキー音の予約時刻を決めるのに使う
    func uptime(atChartTime t: Double) -> Double {
        if hasAnchor { return anchorHost + (t - offsetTotal - anchorPos) / rate }
        return audioStartHost + (t - offsetTotal - Double(baseFrame) / sr) / rate
    }
    
    /// 出力遅延 (秒)。別エンジンのキー音は、曲と同時に聞こえるよう、予約時刻をこの分だけ早める
    var outputLatency: Double { latency }
    
    // MARK: ストリーミング
    
    private func prepare(from frame: Int64) {
        decodeQueue.sync {                      // 古い世代のデコードが終わるのをここで待つ(再開時のみ)
            let g = bumpGeneration()
            player.stop()                       // halt 直後に積まれてしまった古いバッファを確実に捨てる
            queued = 0
            eof = false
            targetQueued = min(idleQueued, runQueued)
            activeSource.seek(to: frame)
            for _ in 0..<2 { scheduleNext(g) }
            decodeQueue.async { [weak self] in self?.refill(g) }
        }
    }
    
    private func refill(_ g: Int) {
        while generation == g && !eof && queued < targetQueued { scheduleNext(g) }
        if generation == g && queued >= targetQueued && targetQueued >= runQueued { rampDone = true }
    }
    
    private func scheduleNext(_ g: Int) {
        guard generation == g else { return }          // 無効になった世代は、デコードもしない
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk)),
              let cd = buf.floatChannelData else { eof = true; return }
        let n = activeSource.read(into: cd[0], cd[1], frames: chunk)
        if n <= 0 { eof = true; return }
        buf.frameLength = AVAudioFrameCount(n)
        guard generation == g else { return }          // デコード中に無効になったら積まない
        queued += 1
        player.scheduleBuffer(buf, completionCallbackType: .dataConsumed) { [weak self] _ in
            self?.decodeQueue.async {
                guard let self = self, self.generation == g else { return }
                self.queued -= 1
                if !self.eof && self.rampDone { self.noteQueued(self.queued) }   // 積み増し中・曲の終わり近くは減って当然なので、記録しない
                self.refill(g)
            }
        }
    }
}

// MARK: - ゲーム設定(ポーズ画面で変える値。次回起動時も保存される)

final class GameSession: ObservableObject {
    @Published var paused = false
    /// スクロール速度 n (整数。速度係数 = exp(n × 0.05)。本家の「速度」設定の整数。既定 10 は本家の画面収録の実測から)
    @Published var speedN: Int {
        didSet { UserDefaults.standard.set(speedN, forKey: "slide.speedN") }
    }
    /// 判定レベル 0...4 (窓のずれ +20/+10/0/−8/−16 ms とスコア倍率 78/85/100/110/120 %。既定 2 = 標準)
    @Published var judgeLevel: Int {
        didSet { UserDefaults.standard.set(judgeLevel, forKey: "slide.judgeLevel") }
    }
    /// ヒット音 (頭を叩いたとき。エディタのノーツサウンドと同じ音)。既定はオン
    @Published var hitSound: Bool {
        didSet { UserDefaults.standard.set(hitSound, forKey: "slide.hitSound") }
    }
    @Published var offsetMs: Double {               // ±300ms。+で音に対してノーツが遅く、−で早くなる
        didSet { UserDefaults.standard.set(offsetMs, forKey: "slide.offset") }
    }
    weak var view: GameView?
    var quit: () -> Void = {}

    static let speedRange = 1...30

    init() {
        let ud = UserDefaults.standard
        let n = ud.object(forKey: "slide.speedN") == nil ? 10 : ud.integer(forKey: "slide.speedN")
        speedN = min(max(n, Self.speedRange.lowerBound), Self.speedRange.upperBound)
        let k = ud.object(forKey: "slide.judgeLevel") == nil ? 2 : ud.integer(forKey: "slide.judgeLevel")
        judgeLevel = min(max(k, 0), 4)
        hitSound = ud.object(forKey: "slide.hitSound") == nil ? true : ud.bool(forKey: "slide.hitSound")
        offsetMs = min(max(ud.double(forKey: "slide.offset"), -300), 300)
    }

    func pause() { view?.pause() }
    func resume() { view?.resume() }
    func retry() { view?.retry() }
    func quitGame() {
        paused = false
        quit()
    }
}

// MARK: - SwiftUI(メニューと画面の橋渡し)

struct GameRepresentable: UIViewRepresentable {
    let chart: MalodyChart
    let audio: GameAudio?
    let session: GameSession
    var startAt: Double = 0
    var background: UIImage? = nil
    var bgDim: Double = 0.7

    func makeUIView(context: Context) -> GameView {
        GameView(chart: chart, audio: audio, session: session, startAt: startAt,
                 background: background, bgDim: bgDim)
    }
    func updateUIView(_ uiView: GameView, context: Context) {}
}

struct PauseOverlay: View {
    @ObservedObject var session: GameSession

    private var offsetBinding: Binding<Double> {
        Binding(get: { session.offsetMs },
                set: { session.offsetMs = min(max($0.rounded(), -300), 300) })
    }

    private var speedBinding: Binding<Double> {
        Binding(get: { Double(session.speedN) },
                set: { session.speedN = min(max(Int($0.rounded()), GameSession.speedRange.lowerBound),
                                            GameSession.speedRange.upperBound) })
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.7).ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18) {
                    Text("PAUSE").font(.title.bold())

                    Toggle("ヒット音", isOn: $session.hitSound)
                        .toggleStyle(CheckboxToggleStyle())

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("スクロール速度")
                            Spacer()
                            Text(String(format: "%ld  (×%.2f)", session.speedN, exp(Double(session.speedN) * 0.05)))
                                .monospacedDigit()
                        }
                        Slider(value: speedBinding,
                               in: Double(GameSession.speedRange.lowerBound)...Double(GameSession.speedRange.upperBound),
                               step: 1)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("判定レベル")
                        Picker("判定レベル", selection: $session.judgeLevel) {
                            ForEach(0..<5, id: \.self) { Text("\($0)").tag($0) }
                        }
                        .pickerStyle(.segmented)
                        Text("0 = ゆるい (スコア ×0.78) 〜 2 = 標準 〜 4 = きびしい (スコア ×1.20)。コンティニュー / リトライから反映")
                            .font(.caption)
                            .foregroundColor(.gray)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("オフセット (ms)")
                            Spacer()
                            TextField("0", value: offsetBinding, format: .number)
                                .keyboardType(.numbersAndPunctuation)
                                .multilineTextAlignment(.trailing)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 80)
                        }
                        Slider(value: offsetBinding, in: -300...300, step: 1)
                        Text("＋で音に対してノーツが遅く、−で早くなります (±300)")
                            .font(.caption)
                            .foregroundColor(.gray)
                    }

                    HStack(spacing: 12) {
                        Button("終了") { session.quitGame() }
                            .buttonStyle(.bordered)
                            .tint(.red)
                        Button("コンティニュー") { session.resume() }
                            .buttonStyle(.borderedProminent)
                        Button("リトライ") { session.retry() }
                            .buttonStyle(.bordered)
                    }
                    .controlSize(.large)
                }
                .foregroundColor(.white)
                .padding(24)
                .frame(maxWidth: 460)
                .background(RoundedRectangle(cornerRadius: 20).fill(Color(white: 0.13)))
                .padding(20)
                .frame(maxWidth: .infinity)
            }
        }
    }
}

/// ラベル + チェックボックス (iPadOS ではスイッチが標準なので、四角いチェックにする)
private struct CheckboxToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square")
                    .font(.system(size: 24))
                    .foregroundColor(configuration.isOn ? .accentColor : .gray)
                configuration.label
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - エディタ連携 (ここから下がエディタ用の追加分)

/// テストプレイ開始時にエディタが作る「お膳立て」
struct TestPlayLaunch: Identifiable {
    let id = UUID()
    let chart: MalodyChart
    let audio: GameAudio?
    let startSec: Double          // 譜面時間(秒)。エディタの現在位置
    var background: UIImage? = nil    // エディタの背景画像 (プレイ画面にも敷く)
    var bgDim: Double = 0.7           // その上に重ねる黒の濃さ (エディタの SETTING と同じ値)
    var touchEffect: Bool = false     // エディタの「タッチエフェクト」のチェック (プレイ中に指の位置へ出す)
}

/// フルスクリーンで出すテストプレイ画面 (左上のポーズボタン → 終了 でエディタに戻る)
struct TestPlayScreen: View {
    let launch: TestPlayLaunch
    let onClose: () -> Void
    @StateObject private var session = GameSession()

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            GameRepresentable(chart: launch.chart, audio: launch.audio, session: session, startAt: launch.startSec,
                              background: launch.background, bgDim: launch.bgDim)
                .ignoresSafeArea()
            if session.paused {
                PauseOverlay(session: session)
            }
        }
        // fullScreenCover が出ている間、エディタ側のタッチエフェクトは外れる (EditorView の .background を参照)。
        // プレイ中の指の位置の表示は、エディタのチェックボックスと同じ ON/OFF に従う
        .background(WindowTouchOverlayInstaller(touchEffectEnabled: launch.touchEffect))
        .statusBarHidden(true)      // fullScreenCover は別の画面扱いなので、ここにも付ける
        .persistentSystemOverlays(.hidden)      // ホームバーも同じ (EditorView と同じ設定。RootView を参照)
        .defersSystemGestures(on: .bottom)
        .onAppear {
            session.paused = false
            session.quit = onClose
        }
    }
}
