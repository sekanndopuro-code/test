import Foundation
import CoreGraphics
import Observation

/// SETTING で変更・永続化されるエディタ設定を管理するストア。
/// - `UserDefaults` を注入可能 (`init(defaults:)`) にして単体テストを隔離可能にする。
/// - スライダーで連続変化する設定は 0.25 秒デバウンス書き込みし、バックグラウンド移行や終了時に `flushPendingSaves()` で即時確定する。
@Observable
final class EditorSettings {
    static let holdRange = 1.0...5.0
    static let smallTextScaleRange = 1.0...3.0
    static let noteHeightScaleRange = 1.0...2.4
    static let menuScaleRange = 1.0...2.0
    static let advPanelWidthRange = 160.0...520.0
    static let visualOpacityRange = 0.05...1.0
    static let visualContrastRange = 0.4...3.0
    static let visualStrengthRange = 0.0...1.0
    static let visualThresholdRange = 0.0...0.85

    // MARK: 初期値定数 (変更済みインジケーターの基準)
    static let defaultMusicVolume: Double = 1.0
    static let defaultNoteVolume: Double = 0.8
    static let defaultNoteSound: NoteSoundKind = .defaultKind
    static let defaultBgDim: Double = 0.7
    static let defaultHoldDeselectSec: Double = 2.0
    static let defaultTouchEffect: Bool = false
    static let defaultShowWaveform: Bool = false
    static let defaultWaveformOpacity: Double = 0.36
    static let defaultWaveformContrast: Double = 1.0
    static let defaultShowSpectrogram: Bool = false
    static let defaultSpectrogramMode: SpectrogramMode = .standard
    static let defaultSpectrogramChannel: SpectrogramChannel = .mid
    static let defaultSpectrogramSuppressFlutter: Bool = false
    static let defaultSpectrogramOpacity: Double = 0.90
    static let defaultSpectrogramContrast: Double = 1.0
    static let defaultMelodyStrength: Double = 0.70
    static let defaultMelodyThreshold: Double = 0.15
    static let defaultEdgeStrength: Double = 0.85
    static let defaultEdgeThreshold: Double = 0.22
    static let defaultSmallTextScale: Double = 1.5
    static let defaultNoteHeightScale: Double = 1.0
    static let defaultMenuScale: Double = 1.0
    static let defaultAdvPanelWidth: Double = 196
    static let defaultClipNotesToTrack: Bool = false
    static let defaultSharpStretch: Bool = false
    static let defaultAllowUnorderedSeg: Bool = false
    static let defaultGridCenterAlign: Bool = true
    static let defaultAllowNoteOverflow: Bool = false
    static let defaultAllowSegVerticalMove: Bool = false
    static let defaultAddSegPromoteHead: Bool = false
    static let defaultSnapViewToLFB: Bool = true
    static let defaultClampToSongLength: Bool = true
    static let defaultTwoFingerUndoRedo: Bool = false
    static let defaultResnapExistingNotes: Bool = false
    static let defaultCopyKeepsRangeOffset: Bool = false

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var isLoading = true
    @ObservationIgnored private var pendingValues: [String: Any] = [:]
    @ObservationIgnored private var flushWork: DispatchWorkItem?
    @ObservationIgnored private static let debounceInterval: TimeInterval = 0.25

    // 変更時の外部連携フック (EditorState が接続)
    @ObservationIgnored var onVolumesChanged: (() -> Void)?
    @ObservationIgnored var onNoteSoundChanged: ((NoteSoundKind) -> Void)?
    @ObservationIgnored var onShowWaveformChanged: ((Bool) -> Void)?
    @ObservationIgnored var onShowSpectrogramChanged: ((Bool) -> Void)?
    @ObservationIgnored var onSpectrogramOptionsChanged: ((SpectrogramOptions) -> Void)?
    @ObservationIgnored var onSharpStretchChanged: (() -> Void)?
    @ObservationIgnored var onClampToSongLengthChanged: ((Bool) -> Void)?

    // MARK: 音量・キー音
    var musicVolume: Double = 1.0 {
        didSet {
            guard !isLoading else { return }
            schedulePersist(musicVolume, forKey: "editor.musicVolume")
            onVolumesChanged?()
        }
    }
    var noteVolume: Double = 0.8 {
        didSet {
            guard !isLoading else { return }
            schedulePersist(noteVolume, forKey: "editor.noteVolume")
            onVolumesChanged?()
        }
    }
    var noteSound: NoteSoundKind = .defaultKind {
        didSet {
            guard !isLoading else { return }
            persistImmediate(noteSound.rawValue, forKey: "editor.noteSound")
            onNoteSoundChanged?(noteSound)
        }
    }

    // MARK: 背景・操作・表示
    var bgDim: Double = 0.7 {
        didSet {
            guard !isLoading else { return }
            schedulePersist(bgDim, forKey: "editor.bgDim")
        }
    }
    var holdDeselectSec: Double = 2.0 {
        didSet {
            guard !isLoading else { return }
            schedulePersist(holdDeselectSec, forKey: "editor.holdDeselectSec")
        }
    }
    var touchEffect: Bool = false {
        didSet {
            guard !isLoading else { return }
            persistImmediate(touchEffect, forKey: "editor.touchEffect")
        }
    }
    var showWaveform: Bool = false {
        didSet {
            guard !isLoading else { return }
            persistImmediate(showWaveform, forKey: "editor.showWaveform")
            onShowWaveformChanged?(showWaveform)
        }
    }
    var waveformOpacity: Double = 0.36 {
        didSet {
            guard !isLoading else { return }
            schedulePersist(waveformOpacity, forKey: "editor.waveformOpacity")
        }
    }
    var waveformContrast: Double = 1.0 {
        didSet {
            guard !isLoading else { return }
            schedulePersist(waveformContrast, forKey: "editor.waveformContrast")
        }
    }
    var showSpectrogram: Bool = false {
        didSet {
            guard !isLoading else { return }
            persistImmediate(showSpectrogram, forKey: "editor.showSpectrogram")
            onShowSpectrogramChanged?(showSpectrogram)
        }
    }
    var spectrogramMode: SpectrogramMode = .standard {
        didSet {
            guard !isLoading else { return }
            persistImmediate(spectrogramMode.rawValue, forKey: "editor.spectrogramMode")
            onSpectrogramOptionsChanged?(spectrogramOptions)
        }
    }
    var spectrogramChannel: SpectrogramChannel = .mid {
        didSet {
            guard !isLoading else { return }
            persistImmediate(spectrogramChannel.rawValue, forKey: "editor.spectrogramChannel")
            onSpectrogramOptionsChanged?(spectrogramOptions)
        }
    }
    var spectrogramSuppressFlutter: Bool = false {
        didSet {
            guard !isLoading else { return }
            persistImmediate(spectrogramSuppressFlutter, forKey: "editor.spectrogramSuppressFlutter")
            onSpectrogramOptionsChanged?(spectrogramOptions)
        }
    }
    var spectrogramOptions: SpectrogramOptions {
        SpectrogramOptions(
            mode: spectrogramMode,
            channel: spectrogramChannel,
            suppressFlutter: spectrogramSuppressFlutter
        )
    }
    var spectrogramOpacity: Double = 0.90 {
        didSet {
            guard !isLoading else { return }
            schedulePersist(spectrogramOpacity, forKey: "editor.spectrogramOpacity")
        }
    }
    var spectrogramContrast: Double = 1.0 {
        didSet {
            guard !isLoading else { return }
            schedulePersist(spectrogramContrast, forKey: "editor.spectrogramContrast")
        }
    }
    var melodyStrength: Double = 0.70 {
        didSet {
            guard !isLoading else { return }
            schedulePersist(melodyStrength, forKey: "editor.melodyStrength")
        }
    }
    var melodyThreshold: Double = 0.15 {
        didSet {
            guard !isLoading else { return }
            schedulePersist(melodyThreshold, forKey: "editor.melodyThreshold")
        }
    }
    var edgeStrength: Double = 0.85 {
        didSet {
            guard !isLoading else { return }
            schedulePersist(edgeStrength, forKey: "editor.edgeStrength")
        }
    }
    var edgeThreshold: Double = 0.22 {
        didSet {
            guard !isLoading else { return }
            schedulePersist(edgeThreshold, forKey: "editor.edgeThreshold")
        }
    }
    var smallTextScale: Double = 1.5 {
        didSet {
            guard !isLoading else { return }
            schedulePersist(smallTextScale, forKey: "editor.smallTextScale")
        }
    }
    var noteHeightScale: Double = 1.0 {
        didSet {
            guard !isLoading else { return }
            schedulePersist(noteHeightScale, forKey: "editor.noteHeightScale")
        }
    }
    var menuScale: Double = 1.0 {
        didSet {
            guard !isLoading else { return }
            schedulePersist(menuScale, forKey: "editor.menuScale")
        }
    }
    var stripWidth: CGFloat = UIAdjust.stripWidthDefault {
        didSet {
            guard !isLoading else { return }
            schedulePersist(Double(stripWidth), forKey: "editor.stripWidth")
        }
    }
    var rightPanelWidth: CGFloat = UIAdjust.panelWidthInitial {
        didSet {
            guard !isLoading else { return }
            schedulePersist(Double(rightPanelWidth), forKey: "editor.rightPanelWidth")
        }
    }
    var advPanelWidth: Double = 196 {
        didSet {
            guard !isLoading else { return }
            schedulePersist(advPanelWidth, forKey: "editor.advPanelWidth")
        }
    }
    var clipNotesToTrack: Bool = false {
        didSet {
            guard !isLoading else { return }
            persistImmediate(clipNotesToTrack, forKey: "editor.clipNotesToTrack")
        }
    }
    var sharpStretch: Bool = false {
        didSet {
            guard !isLoading else { return }
            persistImmediate(sharpStretch, forKey: "editor.sharpStretch")
            onSharpStretchChanged?()
        }
    }
    var allowUnorderedSeg: Bool = false {
        didSet {
            guard !isLoading else { return }
            persistImmediate(allowUnorderedSeg, forKey: "editor.allowUnorderedSeg")
        }
    }
    var gridCenterAlign: Bool = true {
        didSet {
            guard !isLoading else { return }
            persistImmediate(gridCenterAlign, forKey: "editor.gridCenterAlign")
        }
    }
    var allowNoteOverflow: Bool = false {
        didSet {
            guard !isLoading else { return }
            persistImmediate(allowNoteOverflow, forKey: "editor.allowNoteOverflow")
        }
    }
    var allowSegVerticalMove: Bool = false {
        didSet {
            guard !isLoading else { return }
            persistImmediate(allowSegVerticalMove, forKey: "editor.allowSegVerticalMove")
        }
    }
    var addSegPromoteHead: Bool = false {
        didSet {
            guard !isLoading else { return }
            persistImmediate(addSegPromoteHead, forKey: "editor.addSegPromoteHead")
        }
    }
    var snapViewToLFB: Bool = true {
        didSet {
            guard !isLoading else { return }
            persistImmediate(snapViewToLFB, forKey: "editor.snapViewToLFB")
        }
    }
    var clampToSongLength: Bool = true {
        didSet {
            guard !isLoading else { return }
            persistImmediate(clampToSongLength, forKey: "editor.clampToSongLength")
            if clampToSongLength != oldValue {
                onClampToSongLengthChanged?(clampToSongLength)
            }
        }
    }
    var twoFingerUndoRedo: Bool = false {
        didSet {
            guard !isLoading else { return }
            persistImmediate(twoFingerUndoRedo, forKey: "editor.twoFingerUndoRedo")
        }
    }
    var resnapExistingNotes: Bool = false {
        didSet {
            guard !isLoading else { return }
            persistImmediate(resnapExistingNotes, forKey: "editor.resnapExistingNotes")
        }
    }
    var copyKeepsRangeOffset: Bool = false {
        didSet {
            guard !isLoading else { return }
            persistImmediate(copyKeepsRangeOffset, forKey: "editor.copyKeepsRangeOffset")
        }
    }

    // MARK: SETTING UI の状態 (説明文の一括表示・ピン留め項目)
    var showSettingNotes: Bool = false {
        didSet {
            guard !isLoading else { return }
            persistImmediate(showSettingNotes, forKey: "editor.showSettingNotes")
        }
    }
    var pinnedSettingIDs: [String] = [] {
        didSet {
            guard !isLoading else { return }
            persistImmediate(pinnedSettingIDs, forKey: "editor.pinnedSettingIDs")
        }
    }

    func isSettingPinned(_ id: String) -> Bool {
        pinnedSettingIDs.contains(id)
    }

    func toggleSettingPin(_ id: String) {
        if let idx = pinnedSettingIDs.firstIndex(of: id) {
            pinnedSettingIDs.remove(at: idx)
        } else {
            pinnedSettingIDs.append(id)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        loadFromDefaults()
        isLoading = false
    }

    deinit {
        flushPendingSaves()
    }

    private func loadFromDefaults() {
        let ud = defaults
        if let v = ud.object(forKey: "editor.musicVolume") as? Double { musicVolume = min(max(v, 0), 1) }
        if let v = ud.object(forKey: "editor.noteVolume") as? Double { noteVolume = min(max(v, 0), 1) }
        if let s = ud.string(forKey: "editor.noteSound"), let k = NoteSoundKind(rawValue: s) { noteSound = k }
        if let v = ud.object(forKey: "editor.bgDim") as? Double { bgDim = min(max(v, 0), 0.95) }
        if let v = ud.object(forKey: "editor.sharpStretch") as? Bool { sharpStretch = v }
        if let v = ud.object(forKey: "editor.allowUnorderedSeg") as? Bool {
            allowUnorderedSeg = v
        } else if let v = ud.object(forKey: "editor.allowNegativeSeg") as? Bool {
            // 前の版の設定「beatがマイナスのsegを置くのを許可する」の値を引き継ぐ
            allowUnorderedSeg = v
        }
        if let v = ud.object(forKey: "editor.allowSegVerticalMove") as? Bool { allowSegVerticalMove = v }
        if let v = ud.object(forKey: "editor.addSegPromoteHead") as? Bool { addSegPromoteHead = v }
        if let v = ud.object(forKey: "editor.snapViewToLFB") as? Bool { snapViewToLFB = v }
        if let v = ud.object(forKey: "editor.clampToSongLength") as? Bool { clampToSongLength = v }
        if let v = ud.object(forKey: "editor.twoFingerUndoRedo") as? Bool { twoFingerUndoRedo = v }
        if let v = ud.object(forKey: "editor.gridCenterAlign") as? Bool { gridCenterAlign = v }
        if let v = ud.object(forKey: "editor.allowNoteOverflow") as? Bool { allowNoteOverflow = v }
        if let v = ud.object(forKey: "editor.resnapExistingNotes") as? Bool { resnapExistingNotes = v }
        if let v = ud.object(forKey: "editor.copyKeepsRangeOffset") as? Bool { copyKeepsRangeOffset = v }
        if let v = ud.object(forKey: "editor.touchEffect") as? Bool { touchEffect = v }
        if let v = ud.object(forKey: "editor.holdDeselectSec") as? Double {
            holdDeselectSec = min(max(v, Self.holdRange.lowerBound), Self.holdRange.upperBound)
        }
        if let v = ud.object(forKey: "editor.smallTextScale") as? Double {
            smallTextScale = min(max(v, Self.smallTextScaleRange.lowerBound), Self.smallTextScaleRange.upperBound)
        }
        if let v = ud.object(forKey: "editor.menuScale") as? Double {
            menuScale = min(max(v, Self.menuScaleRange.lowerBound), Self.menuScaleRange.upperBound)
        }
        if let v = ud.object(forKey: "editor.noteHeightScale") as? Double {
            noteHeightScale = min(max(v, Self.noteHeightScaleRange.lowerBound), Self.noteHeightScaleRange.upperBound)
        }
        if let v = ud.object(forKey: "editor.stripWidth") as? Double {
            stripWidth = min(max(CGFloat(v), UIAdjust.stripWidthDefault), UIAdjust.stripWidthMax)
        }
        if let v = ud.object(forKey: "editor.rightPanelWidth") as? Double {
            rightPanelWidth = min(max(CGFloat(v), UIAdjust.panelWidthDefault), UIAdjust.panelWidthMax)
        }
        if let v = ud.object(forKey: "editor.advPanelWidth") as? Double {
            advPanelWidth = min(max(v, Self.advPanelWidthRange.lowerBound), Self.advPanelWidthRange.upperBound)
        }
        if let v = ud.object(forKey: "editor.clipNotesToTrack") as? Bool { clipNotesToTrack = v }
        if let v = ud.object(forKey: "editor.showWaveform") as? Bool { showWaveform = v }
        if let v = ud.object(forKey: "editor.waveformOpacity") as? Double {
            waveformOpacity = min(max(v, Self.visualOpacityRange.lowerBound), Self.visualOpacityRange.upperBound)
        }
        if let v = ud.object(forKey: "editor.waveformContrast") as? Double {
            waveformContrast = min(max(v, Self.visualContrastRange.lowerBound), Self.visualContrastRange.upperBound)
        }
        if let v = ud.object(forKey: "editor.showSpectrogram") as? Bool { showSpectrogram = v }
        if let s = ud.string(forKey: "editor.spectrogramMode"), let m = SpectrogramMode.fromStoredRawValue(s) {
            spectrogramMode = m
        }
        if let s = ud.string(forKey: "editor.spectrogramChannel"), let c = SpectrogramChannel(rawValue: s) {
            spectrogramChannel = c
        }
        if let v = ud.object(forKey: "editor.spectrogramSuppressFlutter") as? Bool {
            spectrogramSuppressFlutter = v
        }
        if let v = ud.object(forKey: "editor.spectrogramOpacity") as? Double {
            spectrogramOpacity = min(max(v, Self.visualOpacityRange.lowerBound), Self.visualOpacityRange.upperBound)
        }
        if let v = ud.object(forKey: "editor.spectrogramContrast") as? Double {
            spectrogramContrast = min(max(v, Self.visualContrastRange.lowerBound), Self.visualContrastRange.upperBound)
        }
        if let v = ud.object(forKey: "editor.melodyStrength") as? Double {
            melodyStrength = min(max(v, Self.visualStrengthRange.lowerBound), Self.visualStrengthRange.upperBound)
        } else if let v = ud.object(forKey: "editor.harmonicStrength") as? Double {
            melodyStrength = min(max(v, Self.visualStrengthRange.lowerBound), Self.visualStrengthRange.upperBound)
        }
        if let v = ud.object(forKey: "editor.melodyThreshold") as? Double {
            melodyThreshold = min(max(v, Self.visualThresholdRange.lowerBound), Self.visualThresholdRange.upperBound)
        } else if let v = ud.object(forKey: "editor.harmonicThreshold") as? Double {
            melodyThreshold = min(max(v, Self.visualThresholdRange.lowerBound), Self.visualThresholdRange.upperBound)
        }
        if let v = ud.object(forKey: "editor.edgeStrength") as? Double {
            edgeStrength = min(max(v, Self.visualStrengthRange.lowerBound), Self.visualStrengthRange.upperBound)
        }
        if let v = ud.object(forKey: "editor.edgeThreshold") as? Double {
            edgeThreshold = min(max(v, Self.visualThresholdRange.lowerBound), Self.visualThresholdRange.upperBound)
        }
        if let v = ud.object(forKey: "editor.showSettingNotes") as? Bool {
            showSettingNotes = v
        }
        if let arr = ud.stringArray(forKey: "editor.pinnedSettingIDs") {
            var seen = Set<String>()
            pinnedSettingIDs = arr.filter { seen.insert($0).inserted }
        }
    }

    private func persistImmediate(_ value: Any, forKey key: String) {
        pendingValues.removeValue(forKey: key)
        defaults.set(value, forKey: key)
    }

    private func schedulePersist(_ value: Any, forKey key: String) {
        pendingValues[key] = value
        flushWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.flushPendingSaves() }
        flushWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.debounceInterval, execute: w)
    }

    /// 遅延書き込み待ちの設定値を即座に UserDefaults へ反映する
    func flushPendingSaves() {
        flushWork?.cancel()
        flushWork = nil
        guard !pendingValues.isEmpty else { return }
        for (k, v) in pendingValues {
            defaults.set(v, forKey: k)
        }
        pendingValues.removeAll()
    }
}
