import Foundation
import AVFoundation
import QuartzCore
import Darwin
import os

/// 音声 (`AVAudioTime`)・映像・タッチ判定で共通利用する単調時計ユーティリティ (`mach_absolute_time` 基準)。
enum MonotonicClock {
    @inline(__always)
    static func now() -> Double {
        AVAudioTime.seconds(forHostTime: mach_absolute_time())
    }
}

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

    /// 同時に鳴らせるキー音のボイス数 (空きボイス優先割り当て)
    static let keySoundVoices = 24
    static let keySoundSampleRate: Double = 44100

    /// すべての AVAudioEngine / AVAudioPlayerNode 操作を実行する専用シリアルキュー
    let audioQueue = DispatchQueue(label: "malody.audio.host", qos: .userInteractive)

    // MARK: - audioQueue 専用状態
    private var engine = AVAudioEngine()
    private var musicMixer = AVAudioMixerNode()
    private var keySoundMixer = AVAudioMixerNode()
    private var musicPlayerNode = AVAudioPlayerNode()
    private var keySoundNodes: [AVAudioPlayerNode] = []
    private var keySoundStartHost: [Double] = []
    private var keySoundPendingUntil: [Double] = []
    private var keySoundTokens: [UInt64] = []
    private var keySoundCursor = 0

    private var configured = false
    private var needsRebuild = false
    private var keySoundFormat: AVAudioFormat?
    private var musicFormat: AVAudioFormat?
    private var activeMusicToken: UUID?
    /// `musicPlayerNode.stop()` やグラフ再構築が走るたびに増加するエポック (audioQueue 専用)。
    /// `GameAudio` が先読み済みバッファの有効性を厳密検証するために使用する。
    private(set) var musicEpoch: Int = 0
    /// 最後にグラフ構築・フォーマット切替・エンジン起動を行った時刻 (自己発火の ConfigChange 抑止用)
    private var lastEngineMutationHostTime: Double = 0
    /// 最後に `engine.start()` を実行した時刻 (経路切替直後の安全リード時間算出用)
    private var lastEngineStartHostTime: Double = 0
    /// 現在の出力ポート構成シグネチャ (`portType:uid,...`)。実際の出力先変化の判定に使用する
    private var lastOutputRouteSignature: String = ""

    private var musicVolumeValue: Float = 1.0
    private var keySoundVolumeValue: Float = 0.8

    // MARK: - スレッド間共有の診断・コールバック
    private let errorLock = OSAllocatedUnfairLock<String>(initialState: "")
    private let callbackLock = NSLock()
    private var _onInterruptionBegan: (() -> Void)? = nil
    private var _onRouteOrConfigChanged: (() -> Void)? = nil
    private var observers: [NSObjectProtocol] = []
    private var configChangeObserver: NSObjectProtocol?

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
        if let o = configChangeObserver { NotificationCenter.default.removeObserver(o) }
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

    /// 直近 `seconds` 以内に `engine.start()` した直後かどうか (audioQueue 専用)
    func wasEngineJustStartedOnQueue(within seconds: Double) -> Bool {
        (MonotonicClock.now() - lastEngineStartHostTime) < seconds
    }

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

    /// 発音終了済みの空きボイスを優先して選ぶ (全ボイス使用中のみ最も早く終わるボイスを再利用)
    private func pickKeySoundVoiceOnQueue(now: Double) -> Int {
        let count = keySoundNodes.count
        for offset in 0..<count {
            let idx = (keySoundCursor + offset) % count
            if keySoundPendingUntil[idx] <= now {
                keySoundCursor = (idx + 1) % count
                return idx
            }
        }
        var bestIdx = keySoundCursor
        var bestUntil = keySoundPendingUntil[bestIdx]
        for i in 0..<count where keySoundPendingUntil[i] < bestUntil {
            bestUntil = keySoundPendingUntil[i]
            bestIdx = i
        }
        keySoundCursor = (bestIdx + 1) % count
        return bestIdx
    }

    /// キー音を即時再生 (または同一ボイス差し替え) する
    func playKeySoundNowOnQueue(buffer: AVAudioPCMBuffer, reuseVoice: Int?) -> Int? {
        guard ensureRunningOnQueue(), !keySoundNodes.isEmpty else { return nil }
        let now = MonotonicClock.now()
        let idx: Int
        if let v = reuseVoice, v >= 0, v < keySoundNodes.count {
            idx = v
        } else {
            idx = pickKeySoundVoiceOnQueue(now: now)
            if keySoundPendingUntil[idx] > now {
                keySoundNodes[idx].stop()
            }
        }
        let node = keySoundNodes[idx]
        if !node.isPlaying { node.play() }
        node.scheduleBuffer(buffer, at: nil, options: .interrupts, completionHandler: nil)
        let dur = Double(buffer.frameLength) / max(1.0, buffer.format.sampleRate)
        keySoundStartHost[idx] = now
        keySoundPendingUntil[idx] = now + dur + 0.02
        keySoundTokens[idx] = 0
        return idx
    }

    /// キー音を指定ホスト時刻 (同一エンジンのレンダリング時刻) に先行予約する。
    /// `musicPlayerNode` とまったく同じ `stop() -> scheduleBuffer(at: nil) -> play(at: hostTime)` 経路を使うことで、
    /// 44.1kHz/48kHz 変換やイヤホン抜き差し後でも `AVAudioPlayerNode.scheduleBuffer(at: hostTime)` 特有のズレ・無音を根絶する。
    func scheduleKeySoundOnQueue(buffer: AVAudioPCMBuffer, atHostTime hostTimeSec: Double, bufferDuration: Double, token: UInt64 = 0) {
        guard ensureRunningOnQueue(), !keySoundNodes.isEmpty else { return }
        let now = MonotonicClock.now()
        let idx = pickKeySoundVoiceOnQueue(now: now)
        let node = keySoundNodes[idx]
        node.stop()
        node.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
        if hostTimeSec > now + 0.002 {
            let when = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: hostTimeSec))
            node.play(at: when)
            keySoundStartHost[idx] = hostTimeSec
            keySoundPendingUntil[idx] = hostTimeSec + bufferDuration + 0.02
        } else {
            node.play()
            keySoundStartHost[idx] = now
            keySoundPendingUntil[idx] = now + bufferDuration + 0.02
        }
        keySoundTokens[idx] = token
    }

    /// 先行予約済みのキー音ボイスを停止する。
    /// `futureOnly == true` のときはまだ発音開始前の予約だけを止め、すでに鳴り始めた音の余韻は切らない。
    func cancelScheduledKeySoundsOnQueue(futureOnly: Bool = false) {
        guard configured else { return }
        let now = MonotonicClock.now()
        let running = engine.isRunning
        for i in keySoundNodes.indices {
            let shouldCancel = futureOnly ? (keySoundStartHost[i] > now) : (keySoundPendingUntil[i] > now)
            guard shouldCancel else { continue }
            if running { keySoundNodes[i].stop() }
            keySoundStartHost[i] = 0
            keySoundPendingUntil[i] = 0
            keySoundTokens[i] = 0
        }
    }

    /// 指定トークンの先行予約キー音だけを停止する (他の予約や発音済みの音には触れない)。
    func cancelScheduledKeySoundOnQueue(token: UInt64, futureOnly: Bool = true) {
        guard configured, token != 0 else { return }
        let now = MonotonicClock.now()
        let running = engine.isRunning
        for i in keySoundNodes.indices where keySoundTokens[i] == token {
            let shouldCancel = futureOnly ? (keySoundStartHost[i] > now) : (keySoundPendingUntil[i] > now)
            if shouldCancel {
                if running { keySoundNodes[i].stop() }
                keySoundStartHost[i] = 0
                keySoundPendingUntil[i] = 0
            }
            keySoundTokens[i] = 0
        }
    }

    // MARK: - エンジン構築・復旧 (audioQueue 専用)

    @discardableResult
    func ensureConfiguredOnQueue() -> Bool {
        if configured { return true }
        lastEngineMutationHostTime = MonotonicClock.now()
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
        keySoundStartHost = Array(repeating: 0, count: keySoundNodes.count)
        keySoundPendingUntil = Array(repeating: 0, count: keySoundNodes.count)
        keySoundTokens = Array(repeating: 0, count: keySoundNodes.count)

        engine.mainMixerNode.outputVolume = 1.0
        musicMixer.outputVolume = musicVolumeValue
        keySoundMixer.outputVolume = keySoundVolumeValue
        lastOutputRouteSignature = Self.currentOutputRouteSignature()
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
        lastEngineMutationHostTime = MonotonicClock.now()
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
        lastEngineMutationHostTime = MonotonicClock.now()
        engine.stop()
        musicPlayerNode.stop()
        musicEpoch &+= 1
        for i in keySoundNodes.indices {
            keySoundNodes[i].stop()
            keySoundStartHost[i] = 0
            keySoundPendingUntil[i] = 0
            keySoundTokens[i] = 0
        }
        if fullReset {
            engine.reset()
        }
        let out = engine.outputNode.outputFormat(forBus: 0)
        let outFmt = (out.sampleRate > 0 && out.channelCount > 0) ? out : nil
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: outFmt)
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
        lastOutputRouteSignature = Self.currentOutputRouteSignature()
    }

    @discardableResult
    func ensureRunningOnQueue() -> Bool {
        guard ensureConfiguredOnQueue() else { return false }
        if needsRebuild || !engine.isRunning {
            lastEngineMutationHostTime = MonotonicClock.now()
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
            lastEngineStartHostTime = MonotonicClock.now()
            lastEngineMutationHostTime = lastEngineStartHostTime
            lastOutputRouteSignature = Self.currentOutputRouteSignature()
            needsRebuild = false
            errorLock.withLock { $0 = "" }
        }
        return true
    }

    // MARK: - ルート変更・割り込み・メディアリセット監視 (1 箇所に一元化)

    /// 現在の出力ポート構成シグネチャ (`portType:uid,...`)。
    static func currentOutputRouteSignature() -> String {
        AVAudioSession.sharedInstance().currentRoute.outputs
            .map { "\($0.portType.rawValue):\($0.uid)" }
            .joined(separator: ",")
    }

    /// 自分の `AudioSessionSetup.activate()` で起きる非ハードウェア通知 (`.categoryChange` 等) を除外し、
    /// イヤホン抜き差しやコントロールセンターでの出力先切替など実際の出力先変更かどうかを判定する。
    static func shouldRebuildForRouteChange(reasonRaw: UInt?, routeChanged: Bool = false) -> Bool {
        if routeChanged { return true }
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

    /// 実ハードウェア経路変更・AVAudioEngine 設定変更・割り込み復帰時にメインスレッドで配信される通知
    /// (EditorState だけでなく TestPlay の GameView など複数リスナーへ確実に届けるために使用する)
    static let routeOrConfigChangedNotification = Notification.Name("MalodyAudioEngineHostRouteOrConfigChanged")

    private func notifyRouteOrConfigChanged() {
        let cb = onRouteOrConfigChanged
        DispatchQueue.main.async {
            cb?()
            NotificationCenter.default.post(name: Self.routeOrConfigChangedNotification, object: self)
        }
    }

    private func installEngineConfigObserver() {
        let nc = NotificationCenter.default
        if let old = configChangeObserver {
            nc.removeObserver(old)
            configChangeObserver = nil
        }
        configChangeObserver = nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let self = self else { return }
            self.audioQueue.async { [weak self] in
                guard let self = self else { return }
                let now = MonotonicClock.now()
                let newSig = Self.currentOutputRouteSignature()
                let routeChanged = !self.lastOutputRouteSignature.isEmpty && newSig != self.lastOutputRouteSignature
                // 自分の rebuild / configure / activate 直後でエンジン稼働中かつ出力先不変なら無視 (再構築ループ防止)
                if self.engine.isRunning && !routeChanged && (now - self.lastEngineMutationHostTime) < 0.5 {
                    return
                }
                self.lastOutputRouteSignature = newSig
                self.needsRebuild = true
                self.musicEpoch &+= 1
                self.cancelScheduledKeySoundsOnQueue()
                self.notifyRouteOrConfigChanged()
            }
        }
    }

    /// mediaserverd リセット時は既存の AVAudioEngine / ノード / AVAudioSession が無効化されるため、
    /// セッション再有効化とエンジン・全ノードの新規再生成を行う (audioQueue 専用)
    private func recreateEngineAfterMediaServicesResetOnQueue() {
        lastEngineMutationHostTime = MonotonicClock.now()
        engine.stop()
        musicEpoch &+= 1
        configured = false
        needsRebuild = false
        activeMusicToken = nil
        keySoundNodes.removeAll()
        keySoundStartHost.removeAll()
        keySoundPendingUntil.removeAll()
        keySoundTokens.removeAll()

        engine = AVAudioEngine()
        musicMixer = AVAudioMixerNode()
        keySoundMixer = AVAudioMixerNode()
        musicPlayerNode = AVAudioPlayerNode()
        installEngineConfigObserver()
        AudioSessionSetup.activate()
        _ = ensureConfiguredOnQueue()
    }

    private func installObservers() {
        let nc = NotificationCenter.default
        installEngineConfigObserver()

        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] note in
            guard let self = self else { return }
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            self.audioQueue.async { [weak self] in
                guard let self = self else { return }
                let newSig = Self.currentOutputRouteSignature()
                let routeChanged = !self.lastOutputRouteSignature.isEmpty && newSig != self.lastOutputRouteSignature
                guard Self.shouldRebuildForRouteChange(reasonRaw: raw, routeChanged: routeChanged) else { return }
                self.lastOutputRouteSignature = newSig
                self.needsRebuild = true
                self.musicEpoch &+= 1
                self.cancelScheduledKeySoundsOnQueue()
                self.notifyRouteOrConfigChanged()
            }
        })

        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self = self else { return }
            self.audioQueue.async { [weak self] in
                guard let self = self else { return }
                self.recreateEngineAfterMediaServicesResetOnQueue()
                self.notifyRouteOrConfigChanged()
            }
        })

        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
            guard let self = self else { return }
            let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if rawType == AVAudioSession.InterruptionType.began.rawValue {
                self.audioQueue.async { [weak self] in
                    guard let self = self else { return }
                    self.musicEpoch &+= 1
                    self.cancelScheduledKeySoundsOnQueue()
                }
                if let cb = self.onInterruptionBegan {
                    DispatchQueue.main.async { cb() }
                }
            } else if rawType == AVAudioSession.InterruptionType.ended.rawValue {
                self.audioQueue.async { [weak self] in
                    guard let self = self else { return }
                    self.needsRebuild = true
                    self.musicEpoch &+= 1
                    self.cancelScheduledKeySoundsOnQueue()
                    self.notifyRouteOrConfigChanged()
                }
            }
        })
    }
}
