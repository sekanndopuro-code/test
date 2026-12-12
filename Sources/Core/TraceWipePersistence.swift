import Foundation
import CryptoKit

/// トレースモードで配置したワイプの「マイナス側変換後シグネチャ → 元の曲中拍」の対応エントリ。
/// 逆走 (`scroll < 0`)・負ジャンプ・停止 (`scroll == 0`) を含む譜面で再編集するときの
/// 復元先ヒントとしてアプリ内ローカル領域にのみ保存し、`.mc` / `.mcz` には一切書き出さない。
struct TraceWipeHintEntry: Codable, Sendable, Equatable {
    /// マイナス側へ退避された後の拍 `[m, n, d]`
    var placedBeat: [Int]
    /// 中心 x 座標
    var x: Int
    /// 幅 w
    var w: Int
    /// ユーザーが編集画面で配置した元の拍 `[m, n, d]`
    var originalBeat: [Int]

    init(placedBeat: Beat, x: Int, w: Int, originalBeat: Beat) {
        let pb = placedBeat.normalizedBeat
        let ob = originalBeat.normalizedBeat
        self.placedBeat = [pb.m, pb.n, pb.d]
        self.x = x
        self.w = w
        self.originalBeat = [ob.m, ob.n, ob.d]
    }

    var originalBeatValue: Beat? {
        guard originalBeat.count == 3, originalBeat[2] > 0 else { return nil }
        return Beat(originalBeat[0], originalBeat[1], originalBeat[2]).normalizedBeat
    }
}

struct TraceWipeHintStore: Codable, Sendable, Equatable {
    var version: Int = 1
    var entries: [TraceWipeHintEntry]
}

/// `.mc` 本体を汚さず、譜面ごとのトレースワイプ復元ヒントを保存・読み込みする。
enum TraceWipePersistence {
    static func defaultDirectory() -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        return base.appendingPathComponent("MalodySlideEditor/TraceWipes", isDirectory: true)
    }

    static func fileURL(for chartURL: URL, directory: URL? = nil) -> URL {
        let dir = directory ?? defaultDirectory()
        let key = chartURL.standardizedFileURL.path
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent("\(hex).json")
    }

    static func load(for chartURL: URL, directory: URL? = nil) -> TraceWipeHintStore? {
        let url = fileURL(for: chartURL, directory: directory)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(TraceWipeHintStore.self, from: data)
    }

    @discardableResult
    static func save(_ entries: [TraceWipeHintEntry], for chartURL: URL, directory: URL? = nil) -> Bool {
        if entries.isEmpty {
            delete(for: chartURL, directory: directory)
            return true
        }
        let dir = directory ?? defaultDirectory()
        let url = fileURL(for: chartURL, directory: dir)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let store = TraceWipeHintStore(version: 1, entries: entries)
            let data = try JSONEncoder().encode(store)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func delete(for chartURL: URL, directory: URL? = nil) {
        let url = fileURL(for: chartURL, directory: directory)
        try? FileManager.default.removeItem(at: url)
    }
}
