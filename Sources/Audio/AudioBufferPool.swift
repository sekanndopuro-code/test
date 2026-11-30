import Foundation
import AVFoundation

/// ストリーミング再生用の `AVAudioPCMBuffer` を事前確保して使い回すリングプール。
/// `GameAudio` の専用 `decodeQueue` 上でのみ操作する (ロック不要)。
/// 通常再生・Rubber Band 伸縮再生中のチャンク単位のヒープ確保 (64 KB / chunk) をゼロ化する。
final class AudioBufferPool {
    let frameCapacity: AVAudioFrameCount
    let maxCount: Int

    private(set) var format: AVAudioFormat
    private var available: [AVAudioPCMBuffer] = []

    /// 現在プール内に待機しているバッファ数 (単体テスト・診断用)
    var availableCount: Int { available.count }

    init(format: AVAudioFormat, frameCapacity: AVAudioFrameCount, count: Int) {
        self.format = format
        self.frameCapacity = frameCapacity
        self.maxCount = max(1, count)
        preallocate()
    }

    /// 曲のフォーマット (サンプルレート等) が変わったときにプールを作り直す
    func reconfigure(format newFormat: AVAudioFormat) {
        if newFormat.sampleRate == format.sampleRate &&
            newFormat.channelCount == format.channelCount &&
            newFormat.commonFormat == format.commonFormat &&
            newFormat.isInterleaved == format.isInterleaved {
            return
        }
        format = newFormat
        preallocate()
    }

    /// プールから 1 枚借り出す。枯渇時のみ新規確保してフォールバックする
    func checkout() -> AVAudioPCMBuffer? {
        if let buf = available.popLast() {
            buf.frameLength = 0
            return buf
        }
        return AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCapacity)
    }

    /// 使い終わったバッファをプールへ返却する (別フォーマットや上限超過分は破棄)
    func release(_ buffer: AVAudioPCMBuffer) {
        guard available.count < maxCount,
              buffer.frameCapacity == frameCapacity,
              buffer.format.sampleRate == format.sampleRate,
              buffer.format.channelCount == format.channelCount else {
            return
        }
        buffer.frameLength = 0
        available.append(buffer)
    }

    private func preallocate() {
        available.removeAll(keepingCapacity: true)
        available.reserveCapacity(maxCount)
        for _ in 0..<maxCount {
            if let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCapacity) {
                available.append(buf)
            }
        }
    }
}
