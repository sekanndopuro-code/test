import Foundation
import AVFoundation

struct AudioLoadError: Error, LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

/// オーディオセッションの起こし方を1か所にまとめたもの。
/// 出力バッファを 5ms に絞る設定も、ここで必ず一緒に行う (どの経路が先にセッションを起こしても同じ状態になる)。
/// 既定のままだと出力バッファが 20ms 前後あり、キー音・曲の出だしがその分だけ遅れる。
enum AudioSessionSetup {
    static let ioBufferSec = 0.005
    static func activate() {
        let s = AVAudioSession.sharedInstance()
        if s.category != .playback {
            try? s.setCategory(.playback)
        }
        if abs(s.preferredIOBufferDuration - ioBufferSec) > 0.0005 {
            try? s.setPreferredIOBufferDuration(ioBufferSec)
        }
        try? s.setActive(true)
    }
}

// MARK: - PCM ソース抽象

protocol PCMSource: AnyObject {
    var sampleRate: Double { get }
    func seek(to frame: Int64)
    /// 最大 frames フレームを左右の配列に書く。返り値は書いたフレーム数 (0 = 終端)
    func read(into l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, frames: Int) -> Int
}

/// Ogg 以外 (mp3 / wav / m4a 等) を AVAudioFile 経由で読むソース。
/// `estimatedFrames` と `isMono` を公開し、SongPCM 展開時の事前確保とモノラル省メモリ化を可能にする。
final class FilePCMSource: PCMSource {
    let sampleRate: Double
    let estimatedFrames: Int
    let isMono: Bool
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
        estimatedFrames = Int(max(0, f.length))
        isMono = f.processingFormat.channelCount <= 1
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
        if r != l {
            memcpy(r, buf.format.channelCount > 1 ? cd[1] : cd[0], bytes)
        }
        return n
    }
}

// MARK: - 曲を 1 回だけ PCM に展開して、全員で共有する (SongPCM)
//
// 曲を開くときに 1 回だけ Float32 の左右 PCM へ展開し、エディタ再生・テストプレイ・波形／スペクトログラム・
// 曲長計算のすべてがこの共有 PCM を読む。展開した PCM はイミュータブルなため複数スレッドから同時参照可能。
//   ・ogg: `stb_vorbis` (StbVorbisBridge.c) で高速展開
//   ・ogg 以外 (mp3 / wav / m4a 等): `AVAudioFile` (`FilePCMSource`) で直接展開

final class SongPCM: @unchecked Sendable {
    /// 展開できる長さの上限 (フレーム数)。48kHz ステレオで 20 分 = 約 460MB。これを超える曲は読み込まない
    static let maxFrames = 48_000 * 60 * 20

    let sampleRate: Double
    let frames: Int
    let left: UnsafeMutablePointer<Float>
    let right: UnsafeMutablePointer<Float>      // モノラルの曲では left と同じ場所を指す (メモリを倍にしない)
    let info: String                            // どう読み込んだか (SETTING の音源表示用)
    let isMono: Bool

    var duration: Double { Double(frames) / sampleRate }

    /// malloc で確保した左右の波形の持ち主になる (deinit で free する)。right が nil ならモノラル
    init(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>?,
         frames: Int, sampleRate: Double, info: String) {
        self.left = left
        self.right = right ?? left
        self.isMono = (right == nil)
        self.frames = frames
        self.sampleRate = sampleRate
        self.info = info
    }

    deinit {
        free(left)
        if !isMono { free(right) }
    }

    // MARK: 展開

    /// ディスク上の音源ファイルを最初から最後まで PCM に展開する。重いのでメインスレッドでは呼ばない。
    /// - Ogg: `mappedIfSafe` で一時的に読んで `stb_vorbis` へ渡す (展開後に即解放、RAM に常駐させない)
    /// - Ogg 以外 (mp3 / wav / m4a 等): 一時ファイルへ書き直さず `AVAudioFile` で直接開く
    static func decode(url: URL) throws -> SongPCM {
        let t0 = ProcessInfo.processInfo.systemUptime
        var isOgg = false
        if let fh = try? FileHandle(forReadingFrom: url) {
            defer { try? fh.close() }
            if let head = try? fh.read(upToCount: 4), head.count == 4 {
                isOgg = head.starts(with: [0x4F, 0x67, 0x67, 0x53])      // "OggS"
            }
        }
        var firstError: Error? = nil

        if isOgg {
            do {
                let mapped = try Data(contentsOf: url, options: .mappedIfSafe)
                return try decodeWithStbVorbis(mapped, t0: t0)
            } catch {
                firstError = error          // stb_vorbis が読めない ogg (Opus など) は AVAudioFile も試す
            }
        }

        do {
            let src = try FilePCMSource(url: url)
            return try drain(src, estimatedFrames: src.estimatedFrames, isMono: src.isMono, label: "AVAudioFile", t0: t0)
        } catch {
            throw firstError ?? error
        }
    }

    /// 音源ファイルの中身を、最初から最後まで PCM に展開する (メモリ上の Data 向け)。重いのでメインスレッドでは呼ばない。
    static func decode(data: Data, fileName: String) throws -> SongPCM {
        let t0 = ProcessInfo.processInfo.systemUptime
        let isOgg = data.count >= 4 && data.starts(with: [0x4F, 0x67, 0x67, 0x53])      // "OggS"
        var firstError: Error? = nil

        if isOgg {
            do {
                return try decodeWithStbVorbis(data, t0: t0)
            } catch {
                firstError = error          // stb_vorbis が読めない ogg (Opus など) は AVAudioFile も試す
            }
        }

        do {
            return try decodeWithFileSources(data, fileName: fileName, isOgg: isOgg, t0: t0)
        } catch {
            throw firstError ?? error
        }
    }

    private static func decodeWithStbVorbis(_ data: Data, t0: Double) throws -> SongPCM {
        guard data.count > 0, data.count < Int(Int32.max) else {
            throw AudioLoadError(text: "oggのサイズが不正です")
        }
        var l: UnsafeMutablePointer<Float>? = nil
        var r: UnsafeMutablePointer<Float>? = nil
        var frames: Int32 = 0
        var rate: Int32 = 0
        var channels: Int32 = 0
        let length = Int32(data.count)
        let code: Int32 = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int32 in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
            return msd_vorbis_decode(p, length, &l, &r, &frames, &rate, &channels, Int32(SongPCM.maxFrames))
        }
        guard code == 0, let left = l, frames > 0, rate > 0 else {
            if let l = l { free(l) }
            if let r = r { free(r) }
            switch code {
            case -2: throw AudioLoadError(text: "曲が長すぎます (20分まで)")
            case -3: throw AudioLoadError(text: "曲を展開するメモリが足りません")
            default: throw AudioLoadError(text: "stb_vorbis で読めませんでした (エラー \(code))")
            }
        }
        let ms = (ProcessInfo.processInfo.systemUptime - t0) * 1000
        let info = String(format: "stb_vorbis で展開 (%d Hz・%dch・%.0f ms)", rate, channels, ms)
        return SongPCM(left: left, right: r, frames: Int(frames), sampleRate: Double(rate), info: info)
    }

    /// AVAudioFile 経由での展開 (mp3 / wav / m4a や stb_vorbis 非対応コンテナ用)
    private static func decodeWithFileSources(_ data: Data, fileName: String, isOgg: Bool, t0: Double) throws -> SongPCM {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("songdecode", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ext0 = (fileName as NSString).pathExtension.lowercased()
        let ext = ext0.isEmpty ? (isOgg ? "ogg" : "dat") : ext0
        let url = dir.appendingPathComponent("\(UUID().uuidString).\(ext)")
        try data.write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }

        let src = try FilePCMSource(url: url)
        return try drain(src, estimatedFrames: src.estimatedFrames, isMono: src.isMono, label: "AVAudioFile", t0: t0)
    }

    /// PCMSource を最後まで読んで 1 つの SongPCM にまとめる。
    /// - `estimatedFrames > 0` なら初期確保を実長に合わせて `realloc` を回避
    /// - `isMono` なら左チャンネル 1 本のみ確保してメモリを半減
    /// - 展開完了後に余剰容量があれば `realloc` で実サイズへトリム
    private static func drain(_ src: PCMSource, estimatedFrames: Int, isMono: Bool, label: String, t0: Double) throws -> SongPCM {
        let sr = src.sampleRate
        guard sr > 0 else { throw AudioLoadError(text: "音源のサンプルレートが不正です") }
        let chunk = 16384
        var cap: Int
        if estimatedFrames > 0 {
            if estimatedFrames > maxFrames {
                throw AudioLoadError(text: "曲が長すぎます (20分まで)")
            }
            cap = min(maxFrames + chunk, max(estimatedFrames + 4096, chunk))
        } else {
            cap = max(Int(sr) * 60, chunk * 4)
        }
        let unit = MemoryLayout<Float>.size
        guard var lp = malloc(cap * unit)?.assumingMemoryBound(to: Float.self) else {
            throw AudioLoadError(text: "曲を展開するメモリが足りません")
        }
        var rp: UnsafeMutablePointer<Float>? = nil
        if !isMono {
            guard let rAlloc = malloc(cap * unit)?.assumingMemoryBound(to: Float.self) else {
                free(lp)
                throw AudioLoadError(text: "曲を展開するメモリが足りません")
            }
            rp = rAlloc
        }

        func freeBuffers() {
            free(lp)
            if let r = rp { free(r) }
        }

        src.seek(to: 0)
        var n = 0
        while true {
            if cap - n < chunk {
                let ncap = min(maxFrames + chunk, cap + cap / 2 + chunk)
                guard ncap > cap,
                      let nl = realloc(lp, ncap * unit)?.assumingMemoryBound(to: Float.self) else {
                    freeBuffers()
                    throw AudioLoadError(text: "曲を展開するメモリが足りません")
                }
                lp = nl
                if let r = rp {
                    guard let nr = realloc(r, ncap * unit)?.assumingMemoryBound(to: Float.self) else {
                        freeBuffers()
                        throw AudioLoadError(text: "曲を展開するメモリが足りません")
                    }
                    rp = nr
                }
                cap = ncap
            }
            let got = src.read(into: lp + n, (rp ?? lp) + n, frames: chunk)
            if got <= 0 { break }
            n += got
            if n > maxFrames {
                freeBuffers()
                throw AudioLoadError(text: "曲が長すぎます (20分まで)")
            }
        }
        if n <= 0 {
            freeBuffers()
            throw AudioLoadError(text: "音源にデータがありません")
        }

        // 余剰確保をトリムして常駐 RAM を最小化
        if cap > n + 4096 {
            if let tl = realloc(lp, n * unit)?.assumingMemoryBound(to: Float.self) {
                lp = tl
            }
            if let r = rp, let tr = realloc(r, n * unit)?.assumingMemoryBound(to: Float.self) {
                rp = tr
            }
        }

        let ms = (ProcessInfo.processInfo.systemUptime - t0) * 1000
        let chLabel = isMono ? "1ch" : "2ch"
        let info = String(format: "%@で展開 (%ld Hz・%@・%.0f ms)", label, Int(sr), chLabel, ms)
        return SongPCM(left: lp, right: rp, frames: n, sampleRate: sr, info: info)
    }
}

/// SongPCM を PCMSource として読むだけの薄い入れ物 (メモリのコピーだけ。デコードもシークの探し直しも無い)。
/// GameAudio ごとに 1 つ持つ (位置 pos は持ち主ごと。PCM 本体は共有)。audioQueue 上でだけ触る。
final class SongPCMSource: PCMSource {
    let song: SongPCM
    private var pos = 0

    init(_ song: SongPCM) { self.song = song }

    var sampleRate: Double { song.sampleRate }

    func seek(to frame: Int64) {
        pos = Int(max(0, min(frame, Int64(song.frames))))
    }

    func read(into l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, frames: Int) -> Int {
        let n = min(frames, song.frames - pos)
        if n <= 0 { return 0 }
        let bytes = n * MemoryLayout<Float>.size
        memcpy(l, song.left + pos, bytes)
        memcpy(r, song.right + pos, bytes)
        pos += n
        return n
    }
}
