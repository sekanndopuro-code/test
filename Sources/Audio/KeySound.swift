import Foundation
import AVFoundation
import QuartzCore
import os

/// ノーツサウンドの種類 (SETTING の「ノーツサウンドの種類」)。
/// rawValue は元の音声ファイル名で、SETTING のボタンの名前と、保存 (UserDefaults) の値、
/// およびバンドル内 Resources/Sounds/<rawValue>.wav の参照にそのまま使う。
enum NoteSoundKind: String, CaseIterable {
    case hit = "hit"
    case hit1 = "hit-1"
    case hit2 = "hit-2"
    case sampleNormal = "sample-normal"

    /// 初めて起動したとき (保存された選択がないとき) の音
    static let defaultKind: NoteSoundKind = .sampleNormal

    /// SETTING のボタンに出す名前
    var title: String { rawValue }
}

/// ノーツ音(キー音)。
/// 独立した `AVAudioEngine` は持たず、`AudioEngineHost.shared` の単一エンジン (`keySoundMixer` + 16 ボイス) を使う。
/// 曲再生 (`GameAudio`) と同一のハードウェアクロック・同一出力遅延を共有するため、
/// エディタ再生中の先行予約 (`play(atTime:count:)`) が Bluetooth 等でも曲とズレない。
///
/// - select(_:) : 鳴らす種類を切り替える (SETTING の「ノーツサウンドの種類」)
/// - playNow() : すぐ鳴らす (テストプレイの打鍵・SETTINGの試聴)
/// - play(atTime:count:) : 同一エンジンのレンダリング時刻 (`CACurrentMediaTime` と同じ時間軸) に鳴らす
/// - cancelScheduled(): 予約済みの音を全部捨てる (ポーズ・シーク時)
final class KeySound: @unchecked Sendable {
    static let shared = KeySound()

    /// ほどいた波形 (左右)。モノラルの音は、左右が同じ配列を指す
    private struct DecodedWave {
        let left: [Float]
        let right: [Float]
    }

    let host: AudioEngineHost

    // audioQueue 専用状態
    private var format: AVAudioFormat?
    private var buffers: [AVAudioPCMBuffer] = []    // buffers[n - 1] = ノーツが n 個同時のときの音 (n = 1...maxChord)
    private var waves: [NoteSoundKind: DecodedWave] = [:]
    private var kind: NoteSoundKind = .defaultKind
    private var bufferDur = 0.1

    // playNow() の「ほぼ同時」の判定 (テストプレイで、複数の指・複数のノーツをほぼ同時に捌いたとき)
    private var chordStart = -1.0
    private var chordCount = 0
    private var chordVoice: Int? = nil

    private let volumeLock = OSAllocatedUnfairLock<Float>(initialState: 0.8)
    private let loadErrorLock = OSAllocatedUnfairLock<String>(initialState: "")
    private let tokenLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    /// 最後に発生したエラー (空なら正常)
    var lastError: String {
        let local = loadErrorLock.withLock { $0 }
        return local.isEmpty ? host.lastError : local
    }

    /// 0...1 (SETTING の「ノーツサウンド」)
    var volume: Float {
        get { volumeLock.withLock { $0 } }
        set {
            let clamped = min(max(newValue, 0), 1)
            volumeLock.withLock { $0 = clamped }
            host.setKeySoundVolume(clamped)
        }
    }

    // MARK: 同時ノーツで音が大きくなる決まり

    /// 大きくなるのはここまで (これ以上の同時数は、この個数と同じ大きさ)
    static let maxChord = 6
    /// n 個同時のときの大きさ = n の chordExponent 乗 (振幅の倍率)
    private static let chordExponent: Float = 0.75
    /// 大きくした波形の、ここまでは手を加えない (0...1)。これより上の山を、1.0 に近づけながらなめらかに丸める
    private static let limiterKnee: Float = 0.6
    /// playNow() で、最初の音から何秒以内に来た音を「同時」とみなすか
    private static let chordWindow = 0.02

    /// ノーツが n 個同時のときの、元の音に掛ける倍率 (n = 1 は 1.0)
    static func chordGain(_ n: Int) -> Float {
        let k = min(max(n, 1), maxChord)
        return pow(Float(k), chordExponent)
    }

    init(host: AudioEngineHost = .shared) {
        self.host = host
        host.setKeySoundVolume(0.8)
    }

    // MARK: - 準備

    /// 共有エンジンを起動し、キー音バッファを用意しておく (非ブロッキング)
    func prepare() {
        host.audioQueue.async { [weak self] in
            guard let self = self else { return }
            _ = self.ensureBuffersOnQueue()
            _ = self.host.ensureRunningOnQueue()
        }
    }

    /// 鳴らす種類を切り替える。エンジンを止めずに波形だけ差し替える
    func select(_ newKind: NoteSoundKind) {
        host.audioQueue.async { [weak self] in
            guard let self = self else { return }
            if newKind == self.kind && !self.buffers.isEmpty { return }
            self.kind = newKind
            _ = self.loadBuffersOnQueue()
        }
    }

    // MARK: - 鳴らす

    /// すぐ鳴らす。ほぼ同時 (chordWindow 以内) に続けて呼ばれたら、同じボイスで個数ぶん大きい音に差し替える
    func playNow() {
        guard volume > 0.001 else { return }
        let now = CACurrentMediaTime()
        host.audioQueue.async { [weak self] in
            guard let self = self, self.ensureBuffersOnQueue(), !self.buffers.isEmpty else { return }
            let reuseVoice: Int?
            if self.chordCount > 0, now - self.chordStart < KeySound.chordWindow, let v = self.chordVoice {
                if self.chordCount >= KeySound.maxChord { return }
                self.chordCount += 1
                reuseVoice = v
            } else {
                self.chordStart = now
                self.chordCount = 1
                reuseVoice = nil
            }
            let idx = min(self.chordCount, self.buffers.count) - 1
            self.chordVoice = self.host.playKeySoundNowOnQueue(buffer: self.buffers[idx], reuseVoice: reuseVoice)
        }
    }

    /// time: 同一 `AudioEngineHost` 上のレンダリング時刻 (`CACurrentMediaTime` と同じ時間軸・秒)。
    /// すでに過ぎていたらすぐ鳴らす。
    /// count: その時刻に同時に来るノーツの数 (多いほど大きい音で鳴る)
    /// 返り値は予約トークン (音量 0 で予約しなかった場合は 0)。`cancelScheduled(token:)` で個別キャンセルに使える。
    @discardableResult
    func play(atTime time: Double, count: Int = 1) -> UInt64 {
        guard volume > 0.001 else { return 0 }
        let token = tokenLock.withLock { v -> UInt64 in
            v &+= 1
            if v == 0 { v = 1 }
            return v
        }
        host.audioQueue.async { [weak self] in
            guard let self = self, self.ensureBuffersOnQueue(), !self.buffers.isEmpty else { return }
            let buf = self.buffers[min(max(count, 1), self.buffers.count) - 1]
            self.host.scheduleKeySoundOnQueue(buffer: buf, atHostTime: time, bufferDuration: self.bufferDur, token: token)
        }
        return token
    }

    /// 予約済み (まだ鳴っていない) の音を捨てる (非ブロッキング)
    func cancelScheduled(futureOnly: Bool = false) {
        host.audioQueue.async { [weak self] in
            self?.host.cancelScheduledKeySoundsOnQueue(futureOnly: futureOnly)
        }
    }

    /// 指定トークンの未発音予約だけを捨てる (他の予約や発音開始済みの音は切らない)
    func cancelScheduled(token: UInt64, futureOnly: Bool = true) {
        guard token != 0 else { return }
        host.audioQueue.async { [weak self] in
            self?.host.cancelScheduledKeySoundOnQueue(token: token, futureOnly: futureOnly)
        }
    }

    // MARK: - バッファ生成 (audioQueue 専用)

    @discardableResult
    private func ensureBuffersOnQueue() -> Bool {
        if format == nil {
            format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 2)
        }
        if !buffers.isEmpty { return true }
        return loadBuffersOnQueue()
    }

    @discardableResult
    private func loadBuffersOnQueue() -> Bool {
        if format == nil {
            format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 2)
        }
        guard let fmt = format, let wave = decodedWaveOnQueue(kind) else {
            loadErrorLock.withLock { $0 = "ノーツサウンドの波形を読めませんでした (\(kind.rawValue))" }
            return false
        }
        var made: [AVAudioPCMBuffer] = []
        made.reserveCapacity(Self.maxChord)
        for n in 1...Self.maxChord {
            guard let b = Self.makeBuffer(wave: wave, chord: n, format: fmt) else {
                loadErrorLock.withLock { $0 = "ノーツサウンドの波形を作れませんでした (\(kind.rawValue))" }
                return false
            }
            made.append(b)
        }
        buffers = made
        bufferDur = Double(made[0].frameLength) / fmt.sampleRate
        loadErrorLock.withLock { $0 = "" }
        return true
    }

    // MARK: - 音の用意

    static let sampleRate: Double = AudioEngineHost.keySoundSampleRate

    /// バンドル内 Resources/Sounds/<kind>.wav の URL
    static func resourceURL(for kind: NoteSoundKind, in bundle: Bundle = Bundle(for: KeySound.self)) -> URL? {
        bundle.url(forResource: kind.rawValue, withExtension: "wav", subdirectory: "Sounds")
    }

    /// バンドルの WAV を AVAudioFile で Float32 左右波形に読み込む (単体テストからも利用)
    static func loadWave(
        for kind: NoteSoundKind,
        in bundle: Bundle = Bundle(for: KeySound.self)
    ) -> (left: [Float], right: [Float], sampleRate: Double, channels: Int)? {
        guard let url = resourceURL(for: kind, in: bundle),
              let file = try? AVAudioFile(forReading: url)
        else { return nil }
        let totalFrames = Int(file.length)
        let fmt = file.processingFormat
        let chCount = Int(fmt.channelCount)
        guard totalFrames > 0, chCount == 1 || chCount == 2,
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(totalFrames))
        else { return nil }
        do {
            try file.read(into: buf)
        } catch {
            return nil
        }
        let frames = Int(buf.frameLength)
        guard frames > 0, let data = buf.floatChannelData else { return nil }
        let left = Array(UnsafeBufferPointer(start: data[0], count: frames))
        let right = (chCount == 2) ? Array(UnsafeBufferPointer(start: data[1], count: frames)) : left
        return (left, right, fmt.sampleRate, chCount)
    }

    /// バンドルの WAV 波形を読み込む。一度読んだものはキャッシュして使い回す
    private func decodedWaveOnQueue(_ k: NoteSoundKind) -> DecodedWave? {
        if let w = waves[k] { return w }
        guard let loaded = KeySound.loadWave(for: k) else { return nil }
        let w = DecodedWave(left: loaded.left, right: loaded.right)
        waves[k] = w
        return w
    }

    /// 波形に chordGain(n) を掛けたバッファを作る (n = 1 は元の音のまま)
    private static func makeBuffer(wave: DecodedWave, chord n: Int, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frames = wave.left.count
        guard frames > 0, wave.right.count == frames, format.channelCount == 2,
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let ch = buf.floatChannelData else { return nil }
        buf.frameLength = AVAudioFrameCount(frames)
        let gain = chordGain(n)
        let l = ch[0]
        let r = ch[1]
        for i in 0..<frames {
            l[i] = scaled(wave.left[i], gain)
            r[i] = scaled(wave.right[i], gain)
        }
        return buf
    }

    /// 倍率を掛ける。大きくするとき (gain > 1) だけ、1.0 を越えそうな山を丸める
    private static func scaled(_ x: Float, _ gain: Float) -> Float {
        if gain <= 1 { return x * gain }
        return softLimit(x * gain)
    }

    /// limiterKnee までは何もしない。それより上は、1.0 に近づけながら (越えずに) なめらかに丸める
    private static func softLimit(_ x: Float) -> Float {
        let a = abs(x)
        let k = limiterKnee
        if a <= k { return x }
        let y = k + (1 - k) * tanh((a - k) / (1 - k))
        return x < 0 ? -y : y
    }
}
