import Foundation
import AVFoundation
import CoreGraphics
import CoreMedia

/// プラグインから動画を扱うためのメタ情報。
struct PluginVideoInfo: Sendable {
    var duration: Double   // 秒
    var width: Int         // 回転補正後のピクセル幅
    var height: Int        // 回転補正後のピクセル高さ
    var fps: Double        // 公称フレームレート (取得できない場合は 30.0)
}

/// Lua プラグイン (Editor:ReadVideoSelect / Editor:DecodeVideoFrames) 向けの動画デコード処理。
/// グレースケール変換は PluginImageTools.gray と共通化し、DecodeImage と同じ画素配置 (上から下・0=黒〜255=白) を保つ。
enum PluginVideoTools {
    /// 1 回の DecodeVideoFrames で許可する最大フレーム数・総バイト数の安全上限
    static let maxFrameCount = 600
    static let maxTotalBytes = 16_000_000

    /// 動画ファイルの基本情報を取得する。動画トラックが無ければ nil。
    static func inspect(url: URL) -> PluginVideoInfo? {
        let asset = AVURLAsset(url: url)
        let durSec = CMTimeGetSeconds(asset.duration)
        guard durSec.isFinite, durSec > 0 else { return nil }
        guard let track = asset.tracks(withMediaType: .video).first else { return nil }
        let transformed = track.naturalSize.applying(track.preferredTransform)
        let w = max(1, Int(abs(transformed.width).rounded()))
        let h = max(1, Int(abs(transformed.height).rounded()))
        let rawFps = Double(track.nominalFrameRate)
        let fps = (rawFps.isFinite && rawFps > 0.1) ? rawFps : 30.0
        return PluginVideoInfo(duration: durSec, width: w, height: h, fps: fps)
    }

    /// 指定範囲 [startSec, startSec + durationSec) から fps 間隔でフレームを切り出し、
    /// 幅 w x 高さ h のグレースケール配列 (1ピクセル 1バイト, 0=黒〜255=白) の列を返す。
    /// 中断された場合は nil。
    static func decodeFrames(
        url: URL,
        width w: Int,
        height h: Int,
        fps: Double,
        startSec: Double,
        durationSec: Double,
        maxFrames: Int = maxFrameCount,
        isCancelled: () -> Bool = { false }
    ) -> [[UInt8]]? {
        guard w >= 1, h >= 1, w <= 256, h <= 256 else { return nil }
        guard fps.isFinite, fps >= 0.5, fps <= 30.0 else { return nil }
        guard startSec.isFinite, durationSec.isFinite, durationSec > 0 else { return nil }

        let asset = AVURLAsset(url: url)
        let totalDur = CMTimeGetSeconds(asset.duration)
        guard totalDur.isFinite, totalDur > 0 else { return nil }

        let clampedStart = max(0.0, min(totalDur, startSec))
        let remaining = totalDur - clampedStart
        if remaining <= 0 { return [] }
        let effectiveDur = min(remaining, durationSec)

        let bytesPerFrame = w * h
        let byteCapFrames = max(1, maxTotalBytes / max(1, bytesPerFrame))
        let hardLimit = max(1, min(maxFrames, byteCapFrames))
        let requestedCount = max(1, Int(floor(effectiveDur * fps + 1e-6)))
        let count = min(requestedCount, hardLimit)

        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        // 縮小先より少し大きめにデコードしてから CGContext(.high) でダウンサンプルする
        gen.maximumSize = CGSize(width: max(w * 2, 128), height: max(h * 2, 128))
        let tol = CMTime(seconds: min(0.05, 0.4 / fps), preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tol
        gen.requestedTimeToleranceAfter = tol

        var frames: [[UInt8]] = []
        frames.reserveCapacity(count)
        var lastGood: [UInt8]? = nil

        for i in 0..<count {
            if isCancelled() { return nil }
            let tSec = min(totalDur - 0.001, clampedStart + Double(i) / fps)
            let cm = CMTime(seconds: max(0.0, tSec), preferredTimescale: 600)
            if let cg = try? gen.copyCGImage(at: cm, actualTime: nil),
               let gray = PluginImageTools.gray(cg, w: w, h: h) {
                frames.append(gray)
                lastGood = gray
            } else if let prev = lastGood {
                frames.append(prev)
            }
        }
        return frames
    }
}
