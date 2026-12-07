import Foundation
import AVFoundation
import QuartzCore
import os

// MARK: - 音声時計 (純粋値型・単体テスト可能)

/// 曲のサンプル位置・再生速度・オフセット・出力遅延から、
/// 1) 画面／判定用の「聞こえる譜面時刻」(`chartTime(atUptime:)`)
/// 2) 同一エンジン上のキー音予約用「レンダリング時刻」(`renderHost(atChartTime:)`)
/// を算出する純粋値型。
///
/// 同一 `AVAudioEngine` (`AudioEngineHost`) 上では音楽とキー音が同じ出力遅延 (`outputLatency`) を通るため、
/// `renderHost(atChartTime:)` および `renderChartTime(atRenderHost:)` は `outputLatency` に一切依存しない。
struct GameAudioClock: Sendable {
    var sampleRate: Double = 44100
    var baseFrame: Int64 = 0
    var audioStartHost: Double = 0
    /// 譜面の純オフセット (秒: `Double(chart.offsetMs) / 1000.0` 等。出力遅延は含まない)
    var rawOffset: Double = 0
    /// 出力遅延 (秒: `outputLatency + ioBufferDuration`)
    var outputLatency: Double = 0
    var rate: Double = 1.0

    var anchorHost: Double = 0
    var anchorPos: Double = 0
    var hasAnchor: Bool = false

    /// 聞こえる時刻に対応するオフセット (`rawOffset - outputLatency * rate`)
    var audibleOffset: Double {
        rawOffset - outputLatency * rate
    }

    /// レンダリング時刻 `h` においてオーディオノードが出力している曲内位置 (秒)
    func songPos(atRenderHost h: Double) -> Double {
        if hasAnchor {
            return anchorPos + (h - anchorHost) * rate
        }
        return Double(baseFrame) / sampleRate + (h - audioStartHost) * rate
    }

    /// ホスト時刻 `h` (`systemUptime` / `UITouch.timestamp` 基準) にスピーカーから聞こえる譜面時刻 (秒)
    func chartTime(atUptime h: Double) -> Double {
        songPos(atRenderHost: h) + audibleOffset
    }

    /// レンダリング時刻 `h` に同一エンジンへ流し込むべき譜面時刻 (秒)。キー音の先読み地平線計算に使用
    func renderChartTime(atRenderHost h: Double) -> Double {
        songPos(atRenderHost: h) + rawOffset
    }

    /// 譜面時刻 `t` のノーツを音楽と完全に同一サンプルで鳴らすための、同一エンジン予約ホスト時刻 (秒)。
    /// `outputLatency` に対して完全に不変。
    func renderHost(atChartTime t: Double) -> Double {
        let songSec = t - rawOffset
        if hasAnchor {
            return anchorHost + (songSec - anchorPos) / rate
        }
        return audioStartHost + (songSec - Double(baseFrame) / sampleRate) / rate
    }

    /// 譜面時刻 `t` がスピーカーから「聞こえる」ホスト時刻 (秒)
    func uptime(atChartTime t: Double) -> Double {
        renderHost(atChartTime: t) + outputLatency
    }

    /// `AVAudioPlayerNode.lastRenderTime` / `playerTime` から実再生位置アンカーを取り込む (異常値 50ms 超は棄却)
    @discardableResult
    mutating func applyAnchor(hostLR: Double, sampleTime: Int64, nodeSampleRate: Double) -> Bool {
        guard sampleTime >= 0, nodeSampleRate > 0 else { return false }
        let pos = Double(baseFrame) / sampleRate + Double(sampleTime) / nodeSampleRate * rate
        let planned = Double(baseFrame) / sampleRate + (hostLR - audioStartHost) * rate
        guard abs(pos - planned) < 0.05 * rate else { return false }
        anchorHost = hostLR
        anchorPos = pos
        hasAnchor = true
        return true
    }

    /// `musicPlayerNode` の実再生位置 `(hostLR, sampleTime)` から推定される実開始時刻のズレ (秒: 実際 − 予定)。
    /// 正の値なら、イヤホン切替・Bluetooth 起動待ち等で `musicPlayerNode` が予定より遅れて鳴り始めたことを示す。
    func measuredStartShift(hostLR: Double, sampleTime: Int64, nodeSampleRate: Double) -> Double? {
        guard sampleTime > 0, nodeSampleRate > 0 else { return nil }
        let actualElapsedHost = Double(sampleTime) / nodeSampleRate
        let expectedElapsedHost = hostLR - audioStartHost
        return expectedElapsedHost - actualElapsedHost
    }

    /// 2 回連続のレンダリングコールバックで一致確認されたハードウェア起動遅延 (`shiftSec`) を反映し、
    /// `audioStartHost` を実開始時刻へ補正した上でアンカーを確定する。
    @discardableResult
    mutating func rebaseAndApplyAnchor(shiftSec: Double, hostLR: Double, sampleTime: Int64, nodeSampleRate: Double) -> Bool {
        guard shiftSec.isFinite, abs(shiftSec) < 5.0 else { return false }
        audioStartHost += shiftSec
        hasAnchor = false
        return applyAnchor(hostLR: hostLR, sampleTime: sampleTime, nodeSampleRate: nodeSampleRate)
    }
}

// MARK: - 音声再生セッション (AudioEngineHost.shared 上の非ブロッキング制御)

/// 展開済み `SongPCM` を `AudioEngineHost.shared` の単一 `AVAudioEngine` 上で再生するコントローラ。
/// - CPU 負荷の高い `PCMSource` / `RubberBandPCMSource` のシーク・時間伸縮は専用の `decodeQueue` に完全分離。
/// - 共有 `host.audioQueue` はマイクロ秒級の `AVAudioPlayerNode` 制御のみ実行するため、
///   スロー再生の 24 チャンク先読み中であってもキー音予約 (`KeySound.play`) やアンカー更新が一切詰まらない。
/// - `warm()` は共有 `musicPlayer` を触らずメモリ上に先読みバッファを保持するため、
///   テストプレイとの所有権競合や世代ズレによるバッファ漏れ・無音ズレが構造的に起きない。
/// - チャンク再生は `AudioBufferPool` を使い回し、ストリーミング中のヒープ確保をゼロ化。
final class GameAudio: @unchecked Sendable {
    private let host: AudioEngineHost
    private let token = UUID()
    private let source: PCMSource
    private let format: AVAudioFormat
    private let sr: Double

    /// `PCMSource` / `RubberBandPCMSource` / `AudioBufferPool` 専用の直列デコードキュー。
    /// 共有 `host.audioQueue` から完全に切り離すことで、スロー再生の伸縮処理がキー音予約を塞ぐのを根絶する。
    private let decodeQueue = DispatchQueue(label: "malody.audio.decode", qos: .userInitiated)

    // decodeQueue 専用状態
    private let pool: AudioBufferPool
    private var inFlight = 0
    private var eof = false
    private let chunk = 8192
    private let normalQueued = 10
    private let stretchedQueued = 24
    private let idleQueued = 4
    private var runQueued = 10
    private var targetQueued = 4
    private var rampDone = false
    private var stretched: PCMSource?
    private var activeSource: PCMSource { stretched ?? source }

    /// 停止中に `decodeQueue` で事前生成した先読みバッファ (共有 `musicPlayer` にはまだ積まない)
    private var warmedBuffers: [AVAudioPCMBuffer] = []
    private var warmedFrame: Int64 = -1
    private var warmedRate: Double = 1.0
    private var warmedStretchSize: Int = 1024
    private var warmedEOF = false

    // host.audioQueue 専用状態
    /// 起動直後の実開始ズレ (50ms 超) を 2 回連続のレンダリングコールバックで裏取りするための一時状態
    private var pendingShiftGen: Int = -1
    private var pendingShiftSampleTime: Int64 = -1
    private var pendingShiftSec: Double = 0
    /// `begin()` で音楽所有権を獲得した時点の `AudioEngineHost.musicEpoch` (audioQueue 専用)
    private var expectedMusicEpoch: Int = -1

    // スレッド間共有の軽量原子状態 (OSAllocatedUnfairLock)
    private struct SharedState: Sendable {
        var generation: Int = 0
        var running: Bool = false
        var rate: Double = 1.0
        var stretchSize: Int = 1024
        var stretchEngine: String = ""
        var minQueued: Int = Int.max
        var lastBeginMs: Double = 0
        var lastBeginWarm: Bool = false
        var anchorProbeInFlight: Bool = false
        /// `begin()` の仮置き時計を `audioQueue` 上の実際の開始時刻で確定し終えたか。
        /// false の間にキー音を先行予約すると、コールド低速再生の下ごしらえ遅延分だけキー音が早く鳴ってしまう。
        var clockCommitted: Bool = false
        /// `clockCommitted == false` の間 (コールドデコード中) に表示位置が仮時計で先走りしないよう保持する開始譜面時刻
        var pendingChartTime: Double = 0
        /// ハードウェア実開始時刻へ時計を再基準化した回数 (エディタ側が先行予約済みキー音を即座に取り直すために参照)
        var clockRevision: Int = 0
        var clock: GameAudioClock = GameAudioClock()
    }

    private let stateLock: OSAllocatedUnfairLock<SharedState>
    private let metricsCallbackLock = NSLock()
    private var _onBeginMetrics: ((Double, Bool, String) -> Void)? = nil

    /// 再生開始の下ごしらえ計測が完了したときにメインスレッドへ通知する診断コールバック
    var onBeginMetrics: ((Double, Bool, String) -> Void)? {
        get { metricsCallbackLock.lock(); defer { metricsCallbackLock.unlock() }; return _onBeginMetrics }
        set { metricsCallbackLock.lock(); _onBeginMetrics = newValue; metricsCallbackLock.unlock() }
    }

    var running: Bool { stateLock.withLock { $0.running } }
    var rate: Double { stateLock.withLock { $0.rate } }
    var stretchSize: Int { stateLock.withLock { $0.stretchSize } }
    var stretchEngine: String { stateLock.withLock { $0.stretchEngine } }
    var lastBeginMs: Double { stateLock.withLock { $0.lastBeginMs } }
    var lastBeginWarm: Bool { stateLock.withLock { $0.lastBeginWarm } }
    var outputLatency: Double { stateLock.withLock { $0.clock.outputLatency } }
    /// 時計が実際の開始時刻で確定済みか (false の間はキー音の先行予約を控える)
    var isClockCommitted: Bool { stateLock.withLock { $0.clockCommitted } }
    /// ハードウェア実開始時刻へ時計が再基準化されたリビジョン番号
    var clockRevision: Int { stateLock.withLock { $0.clockRevision } }

    /// song: 展開済みの曲 (`SongPCM`)。エディタ再生もテストプレイも同じ `SongPCM` と `AudioEngineHost.shared` を共有する。
    init(song: SongPCM, host: AudioEngineHost = .shared) throws {
        let src = SongPCMSource(song)
        let sampleRate = src.sampleRate
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false) else {
            throw AudioLoadError(text: "音声フォーマットを作れません")
        }
        self.host = host
        self.source = src
        self.sr = sampleRate
        self.format = fmt
        self.pool = AudioBufferPool(format: fmt, frameCapacity: AVAudioFrameCount(chunk), count: stretchedQueued + idleQueued + 6)

        var initial = SharedState()
        initial.clock.sampleRate = sampleRate
        self.stateLock = OSAllocatedUnfairLock(initialState: initial)

        host.prepareAsync()
    }

    private static func uptime() -> Double { MonotonicClock.now() }

    private static func currentOutputLatency() -> Double {
        let s = AVAudioSession.sharedInstance()
        return s.outputLatency + s.ioBufferDuration
    }

    // MARK: - 再生制御 (すべてメインスレッド非ブロッキング)

    /// 譜面時刻 `tc` から再生を始める (初回・ポーズ復帰・リトライ共通)。
    /// メインスレッドをブロックせず、`decodeQueue` で先頭バッファを用意したうえで
    /// `host.audioQueue` 上で確実に `player.stop() -> scheduleBuffer -> play(at:)` を行う。
    func begin(chartTime tc: Double, offsetTotal off: Double) {
        let t0 = Self.uptime()
        let lat = Self.currentOutputLatency()

        let (gen, desiredRate, desiredStretch, initialStartHost, allowWarmReuse): (Int, Double, Int, Double, Bool) = stateLock.withLock { st in
            let wasRunning = st.running
            st.generation &+= 1
            let g = st.generation
            st.minQueued = Int.max
            st.running = true
            let r = st.rate
            let sz = st.stretchSize

            let audibleOff = off - lat * r
            let m0 = tc - audibleOff
            let want: Int64 = m0 >= 0 ? Int64((m0 * sr).rounded()) : 0
            let startHost = t0 + 0.05
            let audioStart = startHost + (Double(want) / sr - m0) / r

            st.clock.sampleRate = sr
            st.clock.rawOffset = off
            st.clock.outputLatency = lat
            st.clock.rate = r
            st.clock.baseFrame = want
            st.clock.audioStartHost = audioStart
            st.clock.hasAnchor = false
            st.anchorProbeInFlight = false
            st.clockCommitted = false
            st.pendingChartTime = tc
            return (g, r, sz, startHost, !wasRunning)
        }

        decodeQueue.async { [weak self] in
            guard let self = self, self.currentGeneration() == gen else { return }
            self.syncStretcherOnDecodeQueue(rate: desiredRate, size: desiredStretch)

            let freshLat = Self.currentOutputLatency()
            let audibleOff = off - freshLat * desiredRate
            let m0 = tc - audibleOff
            let wantFrame: Int64 = m0 >= 0 ? Int64((m0 * self.sr).rounded()) : 0
            let tol = Int64(0.02 * desiredRate * self.sr)
            let minInitial = desiredRate < 1.0 ? min(self.idleQueued, self.runQueued) : 2

            let canReuseWarm = allowWarmReuse &&
                self.warmedFrame >= 0 &&
                self.warmedRate == desiredRate &&
                self.warmedStretchSize == desiredStretch &&
                abs(self.warmedFrame - wantFrame) <= tol &&
                (self.warmedBuffers.count >= minInitial || (self.warmedEOF && !self.warmedBuffers.isEmpty))

            let initialBuffers: [AVAudioPCMBuffer]
            let actualBaseFrame: Int64
            let initialEOF: Bool

            if canReuseWarm {
                initialBuffers = self.warmedBuffers
                actualBaseFrame = self.warmedFrame
                initialEOF = self.warmedEOF
                self.warmedBuffers.removeAll(keepingCapacity: true)
                self.warmedFrame = -1
                self.warmedEOF = false
            } else {
                self.clearWarmOnDecodeQueue()
                self.activeSource.seek(to: wantFrame)
                var decoded: [AVAudioPCMBuffer] = []
                decoded.reserveCapacity(minInitial)
                var hitEOF = false
                for _ in 0..<minInitial {
                    guard self.currentGeneration() == gen else {
                        for b in decoded { self.pool.release(b) }
                        return
                    }
                    if let buf = self.decodeOneBufferOnDecodeQueue() {
                        decoded.append(buf)
                    } else {
                        hitEOF = true
                        break
                    }
                }
                initialBuffers = decoded
                actualBaseFrame = wantFrame
                initialEOF = hitEOF
            }

            guard self.currentGeneration() == gen else {
                for b in initialBuffers { self.pool.release(b) }
                return
            }

            self.inFlight = initialBuffers.count
            self.eof = initialEOF
            self.rampDone = false
            self.targetQueued = self.runQueued

            // 共有 audioQueue には軽量なプレイヤー起動だけを渡す (Rubber Band の残余先読みは裏で継続)
            self.host.audioQueue.async { [weak self] in
                guard let self = self else { return }
                guard self.currentGeneration() == gen else {
                    self.releaseBuffersOnDecodeQueue(initialBuffers)
                    return
                }
                guard self.host.claimMusicOnQueue(token: self.token, format: self.format) else {
                    self.stateLock.withLock { st in
                        if st.generation == gen {
                            st.running = false
                            st.clockCommitted = false
                            st.generation &+= 1
                        }
                    }
                    self.releaseBuffersOnDecodeQueue(initialBuffers)
                    let reason = self.host.lastError
                    if let cb = self.onBeginMetrics {
                        DispatchQueue.main.async { cb(-1, false, reason.isEmpty ? "不明" : reason) }
                    }
                    return
                }

                let player = self.host.musicPlayer
                // 先読み再利用時も含めて毎回確実に stop() してから新規投入することで、
                // テストプレイ復帰後などの古い playerTime / 残余バッファ / 世代ズレを根絶する。
                player.stop()
                self.expectedMusicEpoch = self.host.musicEpoch

                let latestLat = Self.currentOutputLatency()
                let latestM0 = tc - (off - latestLat * desiredRate)
                for buf in initialBuffers {
                    player.scheduleBuffer(buf, completionCallbackType: .dataConsumed) { [weak self] _ in
                        self?.handleBufferConsumed(buf, gen: gen)
                    }
                }

                // 50ms 先行予約に間に合っていればそのまま、コールド低速再生等で超過したら実時刻 + 安全リードへ補正。
                // CoreAudio の初回レンダリング到達余裕として通常 35ms / エンジン起動直後 60ms を確保する。
                let now = Self.uptime()
                let minLead = self.host.wasEngineJustStartedOnQueue(within: 0.15) ? 0.060 : 0.035
                let effectiveStartHost = (now < initialStartHost - 0.005) ? initialStartHost : (now + minLead)
                var effectiveAudioStart = effectiveStartHost + (Double(actualBaseFrame) / self.sr - latestM0) / desiredRate
                let minAudioStart = now + minLead
                if effectiveAudioStart < minAudioStart {
                    effectiveAudioStart = minAudioStart
                }

                self.pendingShiftGen = -1
                let elapsedMs = (now - t0) * 1000.0
                let (committed, engineLabel) = self.stateLock.withLock { st -> (Bool, String) in
                    guard st.generation == gen, st.running else { return (false, st.stretchEngine) }
                    st.clock.outputLatency = latestLat
                    st.clock.baseFrame = actualBaseFrame
                    st.clock.audioStartHost = effectiveAudioStart
                    st.clock.hasAnchor = false
                    st.lastBeginMs = elapsedMs
                    st.lastBeginWarm = canReuseWarm
                    st.clockCommitted = true
                    return (true, st.stretchEngine)
                }
                guard committed else {
                    player.stop()
                    return
                }

                player.play(at: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: effectiveAudioStart)))

                if let cb = self.onBeginMetrics {
                    DispatchQueue.main.async {
                        cb(elapsedMs, canReuseWarm, engineLabel)
                    }
                }
            }

            // 残りのバッファは decodeQueue 上で非同期に生成し、1 枚ずつ軽量に audioQueue へ渡す
            self.produceMoreOnDecodeQueue(gen)
        }
    }

    /// 停止中に、次の再生位置 (`tc`) を `decodeQueue` 上でメモリ内へ先読みしておく。
    /// 共有 `host.musicPlayer` には一切触れないため、テストプレイとの競合やキー音遅延を起こさない。
    func warm(chartTime tc: Double, offsetTotal off: Double) {
        let (isRunning, desiredRate, desiredStretch, gen) = stateLock.withLock { st -> (Bool, Double, Int, Int) in
            if st.running { return (true, st.rate, st.stretchSize, st.generation) }
            st.generation &+= 1
            return (false, st.rate, st.stretchSize, st.generation)
        }
        guard !isRunning else { return }

        decodeQueue.async { [weak self] in
            guard let self = self, self.currentGeneration() == gen else { return }
            self.syncStretcherOnDecodeQueue(rate: desiredRate, size: desiredStretch)

            let lat = Self.currentOutputLatency()
            let m0 = tc - (off - lat * desiredRate)
            let want: Int64 = m0 >= 0 ? Int64((m0 * self.sr).rounded()) : 0
            let targetCount = min(self.idleQueued, self.runQueued)

            if self.warmedFrame == want &&
                self.warmedRate == desiredRate &&
                self.warmedStretchSize == desiredStretch &&
                (self.warmedBuffers.count >= targetCount || (self.warmedEOF && !self.warmedBuffers.isEmpty)) {
                return
            }

            self.clearWarmOnDecodeQueue()
            self.activeSource.seek(to: want)

            var decoded: [AVAudioPCMBuffer] = []
            decoded.reserveCapacity(targetCount)
            var hitEOF = false
            for _ in 0..<targetCount {
                guard self.currentGeneration() == gen else {
                    for b in decoded { self.pool.release(b) }
                    return
                }
                if let buf = self.decodeOneBufferOnDecodeQueue() {
                    decoded.append(buf)
                } else {
                    hitEOF = true
                    break
                }
            }
            guard self.currentGeneration() == gen else {
                for b in decoded { self.pool.release(b) }
                return
            }

            self.warmedBuffers = decoded
            self.warmedFrame = want
            self.warmedRate = desiredRate
            self.warmedStretchSize = desiredStretch
            self.warmedEOF = hitEOF
        }
    }

    /// 再生速度 (0.1...1.0)。停止中に呼ぶ (非ブロッキング)。
    func setRate(_ r: Double) {
        let nr = min(max(r, 0.1), 1.0)
        let (changed, sz, gen) = stateLock.withLock { st -> (Bool, Int, Int) in
            guard !st.running, nr != st.rate else { return (false, st.stretchSize, st.generation) }
            st.rate = nr
            st.clock.rate = nr
            st.clock.hasAnchor = false
            st.generation &+= 1
            return (true, st.stretchSize, st.generation)
        }
        guard changed else { return }

        decodeQueue.async { [weak self] in
            guard let self = self, self.currentGeneration() == gen else { return }
            self.clearWarmOnDecodeQueue()
            self.inFlight = 0
            self.eof = false
            self.rebuildStretcherOnDecodeQueue(rate: nr, size: sz)
        }
    }

    /// 時間伸縮の窓の大きさ (1024 = 標準 / 512 = 立ち上がり重視)。停止中に呼ぶ (非ブロッキング)。
    func setStretchSize(_ size: Int) {
        let sz = size == 512 ? 512 : 1024
        let (needsRebuild, r, gen) = stateLock.withLock { st -> (Bool, Double, Int) in
            guard !st.running, sz != st.stretchSize else { return (false, st.rate, st.generation) }
            st.stretchSize = sz
            guard st.rate < 1.0 else { return (false, st.rate, st.generation) }
            st.clock.hasAnchor = false
            st.generation &+= 1
            return (true, st.rate, st.generation)
        }
        guard needsRebuild else { return }

        decodeQueue.async { [weak self] in
            guard let self = self, self.currentGeneration() == gen else { return }
            self.clearWarmOnDecodeQueue()
            self.inFlight = 0
            self.eof = false
            self.rebuildStretcherOnDecodeQueue(rate: r, size: sz)
        }
    }

    /// 再生を即座に止める (メインスレッドは一切ブロックせず、audioQueue へ停止を委譲)。
    func halt() {
        let gen = stateLock.withLock { st -> Int in
            st.running = false
            st.clockCommitted = false
            st.clock.hasAnchor = false
            st.anchorProbeInFlight = false
            st.generation &+= 1
            return st.generation
        }
        // self が直後に解放されても (EditorState.deinit 等)、共有エンジンへの停止指示は必ず実行する
        let host = self.host
        let token = self.token
        host.audioQueue.async { [weak self] in
            if host.isMusicOwnerOnQueue(token) {
                host.musicPlayer.stop()
            }
            self?.pendingShiftGen = -1
        }
        decodeQueue.async { [weak self] in
            guard let self = self else { return }
            self.clearWarmOnDecodeQueue()
            if self.currentGeneration() == gen {
                self.inFlight = 0
                self.eof = false
            }
        }
    }

    /// セッションを終了して共有エンジンの音楽スロットを解放する (共有エンジン自体は止めない)。
    func shutdown() {
        halt()
        // halt() と同じく、所有権の解放は self の生死に依存させない
        let host = self.host
        let token = self.token
        host.audioQueue.async {
            host.releaseMusicOnQueue(token: token)
        }
        decodeQueue.async { [weak self] in
            guard let self = self else { return }
            self.clearWarmOnDecodeQueue()
            self.stretched = nil
        }
    }

    /// 曲の音量 0...1
    func setVolume(_ v: Float) {
        host.setMusicVolume(v)
    }

    // MARK: - 時計読み取り & アンカー更新

    /// 毎フレーム 1 回呼ぶ。audioQueue 上で安全に `lastRenderTime` を読んでアンカーを更新する。
    /// - 初回アンカー確定時に予定開始時刻から 5ms 以上ズレていれば `clockRevision` を進めてキー音予約を取り直す。
    /// - イヤホン抜き差しや Bluetooth 起動待ちで `musicPlayerNode` の実開始が 50ms 以上ズレた場合も、
    ///   2 回連続のレンダリングコールバックで一致確認して `audioStartHost` を再基準化し、`clockRevision` を進める。
    func refreshAnchor() {
        let (shouldProbe, gen) = stateLock.withLock { st -> (Bool, Int) in
            guard st.running, st.clockCommitted, !st.anchorProbeInFlight else { return (false, st.generation) }
            st.anchorProbeInFlight = true
            return (true, st.generation)
        }
        guard shouldProbe else { return }

        host.audioQueue.async { [weak self] in
            guard let self = self else { return }
            defer {
                self.stateLock.withLock { st in
                    if st.generation == gen { st.anchorProbeInFlight = false }
                }
            }
            guard self.currentGeneration() == gen,
                  self.host.isMusicOwnerOnQueue(self.token),
                  self.host.musicEpoch == self.expectedMusicEpoch,
                  self.host.isEngineRunningOnQueue() else { return }
            let player = self.host.musicPlayer
            guard let lr = player.lastRenderTime, lr.isHostTimeValid, lr.isSampleTimeValid,
                  let pt = player.playerTime(forNodeTime: lr), pt.isSampleTimeValid, pt.sampleTime > 0 else { return }
            let hostLR = AVAudioTime.seconds(forHostTime: lr.hostTime)
            let (applied, measuredShift, validHost) = self.stateLock.withLock { st -> (Bool, Double?, Bool) in
                guard st.generation == gen, st.running else { return (true, nil, false) }
                let wasAnchored = st.clock.hasAnchor
                let refChartT = Double(st.clock.baseFrame) / st.clock.sampleRate + st.clock.rawOffset
                let prevRenderStart = st.clock.renderHost(atChartTime: refChartT)
                if st.clock.applyAnchor(hostLR: hostLR, sampleTime: pt.sampleTime, nodeSampleRate: pt.sampleRate) {
                    if !wasAnchored {
                        let newRenderStart = st.clock.renderHost(atChartTime: refChartT)
                        if abs(newRenderStart - prevRenderStart) > 0.005 {
                            st.clockRevision &+= 1
                        }
                    }
                    return (true, nil, true)
                }
                let okHost = hostLR >= st.clock.audioStartHost - 0.05
                let shift = okHost ? st.clock.measuredStartShift(hostLR: hostLR, sampleTime: pt.sampleTime, nodeSampleRate: pt.sampleRate) : nil
                return (false, shift, okHost)
            }
            if applied {
                self.pendingShiftGen = -1
                return
            }
            guard validHost, let shift = measuredShift, abs(shift) < 5.0 else {
                self.pendingShiftGen = -1
                return
            }
            if self.pendingShiftGen == gen,
               pt.sampleTime > self.pendingShiftSampleTime,
               abs(shift - self.pendingShiftSec) < 0.015 {
                self.pendingShiftGen = -1
                self.stateLock.withLock { st in
                    guard st.generation == gen, st.running else { return }
                    if st.clock.rebaseAndApplyAnchor(shiftSec: shift, hostLR: hostLR, sampleTime: pt.sampleTime, nodeSampleRate: pt.sampleRate) {
                        st.clockRevision &+= 1
                    }
                }
            } else {
                self.pendingShiftGen = gen
                self.pendingShiftSampleTime = pt.sampleTime
                self.pendingShiftSec = shift
            }
        }
    }

    /// ホスト時刻 (`systemUptime` / `UITouch.timestamp` 基準) に対応する「聞こえる譜面時刻」(秒)
    func chartTime(atUptime h: Double) -> Double {
        stateLock.withLock { st in
            if st.running && !st.clockCommitted {
                return st.pendingChartTime
            }
            let t = st.clock.chartTime(atUptime: h)
            return st.running ? max(st.pendingChartTime, t) : t
        }
    }

    /// レンダリング時刻 `h` に対応する譜面時刻 (秒)。同一エンジン上のキー音先読み地平線に使用
    func renderChartTime(atRenderHost h: Double) -> Double {
        stateLock.withLock { $0.clock.renderChartTime(atRenderHost: h) }
    }

    /// 譜面時刻 `t` を音楽と同一サンプルで鳴らすための同一エンジン予約ホスト時刻 (秒)
    func renderHost(atChartTime t: Double) -> Double {
        stateLock.withLock { $0.clock.renderHost(atChartTime: t) }
    }

    /// 譜面時刻 `t` がスピーカーから聞こえるホスト時刻 (秒)
    func uptime(atChartTime t: Double) -> Double {
        stateLock.withLock { $0.clock.uptime(atChartTime: t) }
    }

    /// 診断用: 直近再生中のバッファ残り最小値と目標値
    func queueStats() -> (min: Int, target: Int) {
        stateLock.withLock { st in
            (st.minQueued == Int.max ? -1 : st.minQueued, st.rate < 1.0 ? stretchedQueued : normalQueued)
        }
    }

    // MARK: - ストリーミング (decodeQueue 専用)

    private func currentGeneration() -> Int {
        stateLock.withLock { $0.generation }
    }

    private func clearWarmOnDecodeQueue() {
        for b in warmedBuffers {
            pool.release(b)
        }
        warmedBuffers.removeAll(keepingCapacity: true)
        warmedFrame = -1
        warmedEOF = false
    }

    private func releaseBuffersOnDecodeQueue(_ bufs: [AVAudioPCMBuffer]) {
        guard !bufs.isEmpty else { return }
        decodeQueue.async { [weak self] in
            guard let self = self else { return }
            for b in bufs { self.pool.release(b) }
        }
    }

    private func syncStretcherOnDecodeQueue(rate: Double, size: Int) {
        let needStretched = rate < 1.0
        if needStretched {
            if let rb = stretched as? RubberBandPCMSource,
               abs(rb.rate - rate) < 1e-9,
               (size == 512) == (rb.engineLabel == "Rubber Band R2") {
                return
            }
            rebuildStretcherOnDecodeQueue(rate: rate, size: size)
        } else if stretched != nil {
            rebuildStretcherOnDecodeQueue(rate: 1.0, size: size)
        }
    }

    private func rebuildStretcherOnDecodeQueue(rate: Double, size: Int) {
        if rate < 1.0 {
            if let s = RubberBandPCMSource(base: source, rate: rate, sharp: size == 512) {
                stretched = s
                stateLock.withLock { $0.stretchEngine = s.engineLabel }
            } else {
                stretched = nil
                stateLock.withLock { $0.stretchEngine = "" }
            }
            runQueued = stretchedQueued
        } else {
            stretched = nil
            stateLock.withLock { $0.stretchEngine = "" }
            runQueued = normalQueued
        }
        targetQueued = min(idleQueued, runQueued)
    }

    private func decodeOneBufferOnDecodeQueue() -> AVAudioPCMBuffer? {
        guard let buf = pool.checkout(),
              let cd = buf.floatChannelData else {
            return nil
        }
        let n = activeSource.read(into: cd[0], cd[1], frames: chunk)
        if n <= 0 {
            pool.release(buf)
            return nil
        }
        buf.frameLength = AVAudioFrameCount(n)
        return buf
    }

    private func produceMoreOnDecodeQueue(_ g: Int) {
        while currentGeneration() == g && !eof && inFlight < targetQueued {
            guard let buf = decodeOneBufferOnDecodeQueue() else {
                eof = true
                break
            }
            guard currentGeneration() == g else {
                pool.release(buf)
                return
            }
            inFlight += 1
            host.audioQueue.async { [weak self] in
                guard let self = self else { return }
                guard self.currentGeneration() == g else {
                    self.releaseUnusedBuffer(buf, gen: g)
                    return
                }
                guard self.host.isMusicOwnerOnQueue(self.token),
                      self.host.musicEpoch == self.expectedMusicEpoch,
                      self.host.isEngineRunningOnQueue() else {
                    // 別セッション移行・経路変更・再構築・割り込み停止時は停止中ノードへ積まず即終了する
                    self.stateLock.withLock { st in
                        if st.generation == g {
                            st.running = false
                            st.clockCommitted = false
                            st.generation &+= 1
                        }
                    }
                    self.releaseUnusedBuffer(buf, gen: g)
                    return
                }
                self.host.musicPlayer.scheduleBuffer(buf, completionCallbackType: .dataConsumed) { [weak self] _ in
                    self?.handleBufferConsumed(buf, gen: g)
                }
            }
        }
        if currentGeneration() == g && inFlight >= targetQueued && targetQueued >= runQueued {
            rampDone = true
        }
    }

    private func handleBufferConsumed(_ buf: AVAudioPCMBuffer, gen g: Int) {
        decodeQueue.async { [weak self] in
            guard let self = self else { return }
            self.pool.release(buf)
            guard self.currentGeneration() == g else { return }
            self.inFlight = max(0, self.inFlight - 1)
            if !self.eof && self.rampDone {
                let q = self.inFlight
                self.stateLock.withLock { st in
                    if q < st.minQueued { st.minQueued = q }
                }
            }
            self.produceMoreOnDecodeQueue(g)
        }
    }

    private func releaseUnusedBuffer(_ buf: AVAudioPCMBuffer, gen g: Int) {
        decodeQueue.async { [weak self] in
            guard let self = self else { return }
            self.pool.release(buf)
            guard self.currentGeneration() == g else { return }
            self.inFlight = max(0, self.inFlight - 1)
        }
    }
}
