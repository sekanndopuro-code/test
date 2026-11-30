import Foundation
import AVFoundation
import QuartzCore
import os

/// アプリ全体で唯一の `AVAudioEngine` を管理する共有ホスト。
///
/// グラフ構成:
///   - `musicPlayer` -> `musicMixer` (musicVolume) -> `engine.mainMixerNode`
///   - `keySoundNodes[0..<16]` (44.1kHz stereo) -> `keySoundMixer` (noteVolume) -> `engine.mainMixerNode`
///
/// すべてのエンジン / プレイヤーノード操作を専用シリアルキュー (`audioQueue`) へ集約することで:
/// 1. 曲再生とキー音が同一ハードウェアオーディオクロック・同一出力遅延を共有 (手動遅延減算が不要)
/// 2. メインスレッドからの `player.stop()` 待機や `decodeQueue.sync` ブロックを完全根絶
/// 3. ルート変更・設定変更・割り込み・メディアサービスリセットを 1 箇所で安全復旧
final class AudioEngineHost: @unchecked Sendable {
    static let shared = AudioEngineHost()

    /// 同時に鳴らせるキー音のボイス数 (ラウンドロビン)
    static let keySoundVoices = 16
    static let keySoundSampleRate: Double = 44100

    /// すべての AVAudioEngine / AVAudioPlayerNode 操作を実行する専用シリアルキュー
    let audioQueue = DispatchQueue(label: "malody.audio.host", qos: .userInteractive)

    // MARK: - audioQueue 専用状態
    private let engine = AVAudioEngine()
    private let musicMixer = AVAudioMixerNode()
    private let keySoundMixer = AVAudioMixerNode()
    private let musicPlayerNode = AVAudioPlayerNode()
    private var keySoundNodes: [AVAudioPlayerNode] = []
    private var keySoundPendingUntil: [Double] = []
    private var keySoundCursor = 0

    private var configured = false
    private var needsRebuild = false
    private var keySoundFormat: AVAudioFormat?
    private var musicFormat: AVAudioFormat?
    private var activeMusicToken: UUID?
    /// `musicPlayerNode.stop()` やグラフ再構築が走るたびに増加するエポック (audioQueue 専用)。
    /// `GameAudio` が先読み済みバッファの有効性を厳密検証するために使用する。
    private(set) var musicEpoch: Int = 0

    private var musicVolumeValue: Float = 1.0
    private var keySoundVolumeValue: Float = 0.8

    // MARK: - スレッド間共有の診断・コールバック
    private let errorLock = OSAllocatedUnfairLock<String>(initialState: "")
    private let callbackLock = NSLock()
    private var _onInterruptionBegan: (() -> Void)? = nil
    private var _onRouteOrConfigChanged: (() -> Void)? = nil
    private var observers: [NSObjectProtocol] = []

    /// 最後にエンジン起動へ失敗した理由 (空なら正常)
    var lastError: String {
        errorLock.withLock { $0 }
    }

    /// オーディオ割り込み開始時にメインスレッドで呼ばれるフック (エディタ再生の一時停止などに使用)
    var onInterruptionBegan: (() -> Void)? {
        get { callbackLock.lock(); defer { callbackLock.unlock() }; return _onInterruptionBegan }
        set { callbackLock.lock(); _onInterruptionBegan = newValue; callbackLock.unlock() }
    }

    /// イヤホン抜き差し等の実ハードウェア経路変更・AVAudioEngine 設定変更時にメインスレッドで呼ばれるフック
    var onRouteOrConfigChanged: (() -> Void)? {
        get { callbackLock.lock(); defer { callbackLock.unlock() }; return _onRouteOrConfigChanged }
        set { callbackLock.lock(); _onRouteOrConfigChanged = newValue; callbackLock.unlock() }
    }

    private init() {
        installObservers()
    }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers.removeAll()
    }

    // MARK: - 公開ヘルパ (任意スレッドから安全に呼べる)

    /// エンジンを事前に起動しておく (最初の 1 発の遅延を防ぐ)
    func prepareAsync() {
        audioQueue.async { [weak self] in
            _ = self?.ensureRunningOnQueue()
        }
    }

    func setMusicVolume(_ v: Float) {
        let clamped = min(max(v, 0), 1)
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            self.musicVolumeValue = clamped
            if self.configured {
                self.musicMixer.outputVolume = clamped
            }
        }
    }

    func setKeySoundVolume(_ v: Float) {
        let clamped = min(max(v, 0), 1)
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            self.keySoundVolumeValue = clamped
            if self.configured {
                self.keySoundMixer.outputVolume = clamped
            }
        }
    }

    // MARK: - audioQueue 専用 API (GameAudio / KeySound から audioQueue 上で呼ぶ)

    /// 音楽プレイヤーノード (必ず audioQueue 上から参照すること)
    var musicPlayer: AVAudioPlayerNode { musicPlayerNode }

    /// 現在の音楽セッションの所有権を取得し、必要なら `musicPlayer` のフォーマットを切り替える
    @discardableResult
    func claimMusicOnQueue(token: UUID, format: AVAudioFormat) -> Bool {
        guard ensureConfiguredOnQueue() else { return false }
        if activeMusicToken != token {
            musicPlayerNode.stop()
            musicEpoch &+= 1
            activeMusicToken = token
        }
        configureMusicFormatOnQueue(format)
        return ensureRunningOnQueue()
    }

    /// 音楽セッションの所有権を解放する (エンジン自体は止めず、キー音・他セッションの即時復帰を保つ)
    func releaseMusicOnQueue(token: UUID) {
        guard activeMusicToken == token else { return }
        musicPlayerNode.stop()
        musicEpoch &+= 1
        activeMusicToken = nil
    }

    func isMusicOwnerOnQueue(_ token: UUID) -> Bool {
        activeMusicToken == token
    }

    func isEngineRunningOnQueue() -> Bool {
        engine.isRunning
    }

    /// キー音を即時再生 (または同一ボイス差し替え) する
    func playKeySoundNowOnQueue(buffer: AVAudioPCMBuffer, reuseVoice: Int?) -> Int? {
        guard ensureRunningOnQueue(), !keySoundNodes.isEmpty else { return nil }
        let idx: Int
        if let v = reuseVoice, v >= 0, v < keySoundNodes.count {
            idx = v
        } else {
            idx = keySoundCursor
            keySoundCursor = (keySoundCursor + 1) % keySoundNodes.count
        }
        let node = keySoundNodes[idx]
        if !node.isPlaying { node.play() }
        node.scheduleBuffer(buffer, at: nil, options: .interrupts, completionHandler: nil)
        return idx
    }

    /// キー音を指定ホスト時刻 (同一エンジンのレンダリング時刻) に先行予約する
    func scheduleKeySoundOnQueue(buffer: AVAudioPCMBuffer, atHostTime hostTimeSec: Double, bufferDuration: Double) {
        guard ensureRunningOnQueue(), !keySoundNodes.isEmpty else { return }
        let idx = keySoundCursor
        let node = keySoundNodes[idx]
        keySoundCursor = (keySoundCursor + 1) % keySoundNodes.count
        if !node.isPlaying { node.play() }
        if hostTimeSec > CACurrentMediaTime() + 0.002 {
            let when = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: hostTimeSec))
            node.scheduleBuffer(buffer, at: when, options: [], completionHandler: nil)
            keySoundPendingUntil[idx] = max(keySoundPendingUntil[idx], hostTimeSec + bufferDuration + 0.01)
        } else {
            node.scheduleBuffer(buffer, at: nil, options: .interrupts, completionHandler: nil)
        }
    }

    /// 未発音の先行予約を持つキー音ボイスのみ停止する
    func cancelScheduledKeySoundsOnQueue() {
        guard configured else { return }
        let now = CACurrentMediaTime()
        let running = engine.isRunning
        for i in keySoundNodes.indices where keySoundPendingUntil[i] > now {
            if running { keySoundNodes[i].stop() }
            keySoundPendingUntil[i] = 0
        }
    }

    // MARK: - エンジン構築・復旧 (audioQueue 専用)

    @discardableResult
    func ensureConfiguredOnQueue() -> Bool {
        if configured { return true }
        AudioSessionSetup.activate()
        guard let ksFmt = AVAudioFormat(standardFormatWithSampleRate: Self.keySoundSampleRate, channels: 2) else {
            errorLock.withLock { $0 = "キー音フォーマットを作成できませんでした" }
            return false
        }
        keySoundFormat = ksFmt
        musicFormat = ksFmt

        engine.attach(musicMixer)
        engine.attach(keySoundMixer)
        engine.attach(musicPlayerNode)

        engine.connect(musicMixer, to: engine.mainMixerNode, format: nil)
        engine.connect(keySoundMixer, to: engine.mainMixerNode, format: nil)
        engine.connect(musicPlayerNode, to: musicMixer, format: ksFmt)

        keySoundNodes.removeAll(keepingCapacity: true)
        keySoundNodes.reserveCapacity(Self.keySoundVoices)
        for _ in 0..<Self.keySoundVoices {
            let node = AVAudioPlayerNode()
            engine.attach(node)
            engine.connect(node, to: keySoundMixer, format: ksFmt)
            keySoundNodes.append(node)
        }
        keySoundPendingUntil = Array(repeating: 0, count: keySoundNodes.count)

        engine.mainMixerNode.outputVolume = 1.0
        musicMixer.outputVolume = musicVolumeValue
        keySoundMixer.outputVolume = keySoundVolumeValue
        configured = true
        return true
    }

    private func configureMusicFormatOnQueue(_ newFormat: AVAudioFormat) {
        if let cur = musicFormat,
           cur.sampleRate == newFormat.sampleRate,
           cur.channelCount == newFormat.channelCount,
           cur.commonFormat == newFormat.commonFormat,
           cur.isInterleaved == newFormat.isInterleaved {
            return
        }
        let wasRunning = engine.isRunning
        if wasRunning {
            engine.stop()
        }
        musicPlayerNode.stop()
        musicEpoch &+= 1
        engine.disconnectNodeOutput(musicPlayerNode)
        engine.connect(musicPlayerNode, to: musicMixer, format: newFormat)
        musicFormat = newFormat
    }

    private func rebuildGraphOnQueue(fullReset: Bool = false) {
        engine.stop()
        musicPlayerNode.stop()
        musicEpoch &+= 1
        for i in keySoundNodes.indices {
            keySoundNodes[i].stop()
            keySoundPendingUntil[i] = 0
        }
        if fullReset {
            engine.reset()
        }
        engine.disconnectNodeOutput(musicPlayerNode)
        for node in keySoundNodes {
            engine.disconnectNodeOutput(node)
        }
        engine.disconnectNodeOutput(musicMixer)
        engine.disconnectNodeOutput(keySoundMixer)
        engine.disconnectNodeOutput(engine.mainMixerNode)

        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
        engine.connect(musicMixer, to: engine.mainMixerNode, format: nil)
        engine.connect(keySoundMixer, to: engine.mainMixerNode, format: nil)
        if let mf = musicFormat {
            engine.connect(musicPlayerNode, to: musicMixer, format: mf)
        }
        if let kf = keySoundFormat {
            for node in keySoundNodes {
                engine.connect(node, to: keySoundMixer, format: kf)
            }
        }
        engine.mainMixerNode.outputVolume = 1.0
        musicMixer.outputVolume = musicVolumeValue
        keySoundMixer.outputVolume = keySoundVolumeValue
    }

    @discardableResult
    func ensureRunningOnQueue() -> Bool {
        guard ensureConfiguredOnQueue() else { return false }
        if needsRebuild || !engine.isRunning {
            AudioSessionSetup.activate()
            if needsRebuild {
                rebuildGraphOnQueue()
            }
            engine.prepare()
            do {
                try engine.start()
            } catch {
                // 1 回だけグラフを完全リセットして再挑戦
                rebuildGraphOnQueue(fullReset: true)
                engine.prepare()
                do {
                    try engine.start()
                } catch {
                    errorLock.withLock { $0 = "\(error)" }
                    return false
                }
            }
            needsRebuild = false
            errorLock.withLock { $0 = "" }
        }
        for node in keySoundNodes where !node.isPlaying {
            node.play()
        }
        return true
    }

    // MARK: - ルート変更・割り込み・メディアリセット監視 (1 箇所に一元化)

    /// 自分の `AudioSessionSetup.activate()` で起きる非ハードウェア通知 (`.categoryChange` 等) を除外し、
    /// イヤホン抜き差し等の実際の出力先変更かどうかを判定する。
    static func shouldRebuildForRouteChange(reasonRaw: UInt?) -> Bool {
        guard let raw = reasonRaw, let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else {
            return true
        }
        switch reason {
        case .categoryChange, .routeConfigurationChange, .override:
            return false
        default:
            return true
        }
    }

    private func notifyRouteOrConfigChanged() {
        if let cb = onRouteOrConfigChanged {
            DispatchQueue.main.async { cb() }
        }
    }

    private func installObservers() {
        let nc = NotificationCenter.default

        observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let self = self else { return }
            self.audioQueue.async { [weak self] in
                guard let self = self else { return }
                self.needsRebuild = true
                self.musicEpoch &+= 1
            }
            self.notifyRouteOrConfigChanged()
        })

        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] note in
            guard let self = self else { return }
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard Self.shouldRebuildForRouteChange(reasonRaw: raw) else { return }
            self.audioQueue.async { [weak self] in
                guard let self = self else { return }
                self.needsRebuild = true
                self.musicEpoch &+= 1
            }
            self.notifyRouteOrConfigChanged()
        })

        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self = self else { return }
            self.audioQueue.async { [weak self] in
                guard let self = self else { return }
                self.needsRebuild = true
                if self.configured {
                    self.rebuildGraphOnQueue(fullReset: true)
                }
            }
            self.notifyRouteOrConfigChanged()
        })

        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
            guard let self = self else { return }
            let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if rawType == AVAudioSession.InterruptionType.began.rawValue {
                if let cb = self.onInterruptionBegan {
                    DispatchQueue.main.async { cb() }
                }
            } else if rawType == AVAudioSession.InterruptionType.ended.rawValue {
                self.audioQueue.async { [weak self] in
                    guard let self = self else { return }
                    self.needsRebuild = true
                    self.musicEpoch &+= 1
                }
            }
        })
    }
}
