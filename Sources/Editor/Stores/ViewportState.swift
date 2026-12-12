import Foundation
import Observation

/// 再生位置・ズーム・再生速度・分割・FX 表示など、高頻度更新される表示状態を隔離するストア。
/// `@Observable` のプロパティ単位追跡により、`viewBeat` の 60〜120Hz 更新が
/// 右パネル・背景・サイドウィンドウ・ポップアップの再評価を引き起こさない。
@Observable
final class ViewportState {
    static let speeds: [Double] = [1.0, 0.75, 0.5, 0.25, 0.1]
    static let divides: [Int] = [2, 3, 4, 6, 8, 12, 16, 24, 32]
    static let speedRange = 0.1...1.0
    static let divideRange = 2...1024
    static let zoomCount = 17                  // 0...15 が通常16段階、16 が細部用(1/32拍)
    static let hardBeatLimit = 1.0e9

    // MARK: 監視対象プロパティ
    var viewBeat: Double = 0 {
        didSet { if viewBeat != oldValue { onViewBeatChanged?() } }
    }
    var isPlaying: Bool = false
    var zoomLevel: Double = 8                  // 0...16。ピンチ中は小数になる
    var fxMode: Bool = false
    var compactLayout: Bool = false
    var snapDen: Int = 4
    var playSpeed: Double = 1.0
    var playInfo: String = ""
    var audioVisualRevision: Int = 0
    /// 単一 120Hz CADisplayLink が再生中に毎フレーム加算する同期カウンタ (Strip / Seek / TimeLabel のみが購読)
    var displayTick: UInt64 = 0

    // MARK: 変更通知不要のキャッシュ・再生クロック内部状態
    @ObservationIgnored var fxCache = EffectMap.none
    @ObservationIgnored var fxKey: Int? = nil
    @ObservationIgnored var fxChartCache: ChartData? = nil
    @ObservationIgnored var fxChartKey: Int? = nil
    @ObservationIgnored var startWall: Double = 0
    @ObservationIgnored var startSec: Double = 0
    @ObservationIgnored var rateNow: Double = 1
    @ObservationIgnored var useEngine: Bool = false
    @ObservationIgnored var frameHost: Double = 0
    @ObservationIgnored var seekWasPlaying: Bool = false
    @ObservationIgnored var onViewBeatChanged: (() -> Void)?

    // MARK: ズーム・拍計算

    /// ズーム段階 → レーンに表示する拍数。0...15 は従来と同じ、15〜16 の間は 1拍 → 1/32拍 をなめらかにつなぐ
    static func visibleBeats(forLevel z: Double) -> Double {
        let zz = max(0.0, min(Double(zoomCount - 1), z))
        if zz <= 15.0 { return 16.0 * pow(1.0 / 16.0, zz / 15.0) }
        return pow(1.0 / 32.0, zz - 15.0)
    }

    /// visibleBeats(forLevel:) の逆変換 (ピンチ操作用)
    static func level(forVisibleBeats v: Double) -> Double {
        let vb = max(1.0 / 32.0, min(16.0, v))
        if vb >= 1.0 { return 15.0 * (1.0 - log(vb) / log(16.0)) }
        return 15.0 + (-log(vb)) / log(32.0)
    }

    var zoomIndex: Int { Int(zoomLevel.rounded()) }
    var visibleBeats: Double { Self.visibleBeats(forLevel: zoomLevel) }
    var stripBeats: Double { 4.6 }
    var stripScrollBeats: Double { visibleBeats }
    var zoomLabel: String { zoomIndex >= 16 ? "1/32拍" : "\(zoomIndex + 1)/16" }

    func zoomIn() {
        zoomLevel = min(Double(Self.zoomCount - 1), zoomLevel.rounded(.down) + 1)
    }

    func zoomOut() {
        zoomLevel = max(0, zoomLevel.rounded(.up) - 1)
    }

    func pinchZoom(startVisibleBeats: Double, scale: Double) {
        guard scale.isFinite, scale > 0.01 else { return }
        zoomLevel = Self.level(forVisibleBeats: startVisibleBeats / scale)
    }

    func clampedBeat(_ b: Double, maxBeat: Double, clampToSongLength: Bool) -> Double {
        if clampToSongLength { return min(max(0, b), maxBeat) }
        guard b.isFinite else { return viewBeat }
        return min(max(-Self.hardBeatLimit, b), Self.hardBeatLimit)
    }
}
