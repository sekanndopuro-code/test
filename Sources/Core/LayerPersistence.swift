import Foundation
import CryptoKit

/// ノーツの属性に基づくフォールバック照合用シグネチャ。
/// 外部アプリ (本家 Malody 等) で `.mc` が編集されてインデックスがずれた場合に、
/// 可能な限りレイヤー2の割り当てを復元するために使う。
struct LayerNoteSignature: Codable, Hashable, Sendable {
    struct SegSig: Codable, Hashable, Sendable {
        var beat: [Int]
        var x: Int
    }

    var beat: [Int]
    var x: Int
    var w: Int
    var type: Int?
    var segs: [SegSig]

    init(note: Note) {
        self.beat = [note.beat.m, note.beat.n, note.beat.d]
        self.x = note.x
        self.w = note.w
        self.type = (note.type == 0) ? nil : note.type
        self.segs = note.segs.map { s in
            SegSig(beat: [s.beat.m, s.beat.n, s.beat.d], x: s.x)
        }
    }
}

/// 譜面ごとのレイヤー永続化データ。
/// `.mc` / `.mcz` には一切書き出さず、アプリ内の補助領域へ保存する。
struct LayerStoreData: Codable, Sendable, Equatable {
    var version: Int = 1
    var hasLayer2: Bool
    var activeLayer: Int
    /// 保存時点の `.mc` シリアライズ済みバイト列の SHA-256 (hex)。
    var mcDigest: String?
    /// `.mc` 書き出し順 (`sortedNotesForSerialization`) におけるレイヤー2ノーツの添字一覧。
    var layer2Indices: [Int]
    /// 外部編集などで `mcDigest` が一致しない場合のフォールバック照合用シグネチャ一覧。
    var layer2Signatures: [LayerNoteSignature]
}

/// `.mc` 本体を汚さず、アプリ内のローカル領域へ譜面ごとのレイヤー分けを保存・復元する。
enum LayerPersistence {
    static func defaultDirectory() -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        return base.appendingPathComponent("MalodySlideEditor/Layers", isDirectory: true)
    }

    static func fileURL(for chartURL: URL, directory: URL? = nil) -> URL {
        let dir = directory ?? defaultDirectory()
        let key = chartURL.standardizedFileURL.path
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent("\(hex).json")
    }

    static func digestHex(of digest: SHA256Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    static func digestHex(of data: Data) -> String {
        digestHex(of: SHA256.hash(data: data))
    }

    static func load(for chartURL: URL, directory: URL? = nil) -> LayerStoreData? {
        let url = fileURL(for: chartURL, directory: directory)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(LayerStoreData.self, from: data)
    }

    @discardableResult
    static func save(_ store: LayerStoreData, for chartURL: URL, directory: URL? = nil) -> Bool {
        let dir = directory ?? defaultDirectory()
        let url = fileURL(for: chartURL, directory: dir)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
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

    /// 現在の譜面とレイヤー状態から保存用ペイロードを組み立てる。
    /// `serializedMCData` を渡せば再シリアライズを省略できる。
    static func makeStoreData(
        from chart: ChartData,
        serializedMCData: Data? = nil,
        hasLayer2: Bool,
        activeLayer: Int
    ) -> LayerStoreData {
        let sorted = chart.sortedNotesForSerialization
        var indices: [Int] = []
        var sigs: [LayerNoteSignature] = []
        for (idx, note) in sorted.enumerated() where note.layer == 2 {
            indices.append(idx)
            sigs.append(LayerNoteSignature(note: note))
        }
        let mcData = serializedMCData ?? (try? chart.serialized())
        let digest = mcData.map { digestHex(of: $0) }
        return LayerStoreData(
            version: 1,
            hasLayer2: hasLayer2,
            activeLayer: (hasLayer2 && activeLayer == 2) ? 2 : 1,
            mcDigest: digest,
            layer2Indices: indices,
            layer2Signatures: sigs
        )
    }

    /// 保存済みレイヤー情報を読み込み直後の `ChartData` へ適用する。
    /// - 通常の再起動 (`.mc` のハッシュ一致時): インデックス指定で 100% 正確に復元 (完全重複ノーツも維持)
    /// - 外部編集でハッシュ不一致時: 属性シグネチャで可能な限り復元
    @discardableResult
    static func apply(
        _ store: LayerStoreData,
        to chart: inout ChartData,
        rawMCData: Data? = nil,
        rawMCDigestHex: String? = nil
    ) -> (hasLayer2: Bool, activeLayer: Int) {
        for i in chart.notes.indices {
            chart.notes[i].layer = 1
        }
        guard store.hasLayer2 else {
            return (false, 1)
        }

        let currentDigest: String? = {
            if let hex = rawMCDigestHex { return hex }
            if let raw = rawMCData { return digestHex(of: raw) }
            if let ser = try? chart.serialized() { return digestHex(of: ser) }
            return nil
        }()

        let indicesValid = store.layer2Indices.allSatisfy { $0 >= 0 && $0 < chart.notes.count }
        if let savedDigest = store.mcDigest,
           let cur = currentDigest,
           savedDigest == cur,
           indicesValid {
            // 未ソート .mc でも書き出し順添字と元配列添字がずれないよう対応表経由で適用する
            let sortedOrder = chart.sortedNoteIndicesForSerialization
            for idx in store.layer2Indices {
                chart.notes[sortedOrder[idx]].layer = 2
            }
        } else if !store.layer2Signatures.isEmpty {
            var remaining: [LayerNoteSignature: Int] = [:]
            remaining.reserveCapacity(store.layer2Signatures.count)
            for sig in store.layer2Signatures {
                remaining[sig, default: 0] += 1
            }
            for i in chart.notes.indices {
                let sig = LayerNoteSignature(note: chart.notes[i])
                if let cnt = remaining[sig], cnt > 0 {
                    chart.notes[i].layer = 2
                    if cnt == 1 {
                        remaining.removeValue(forKey: sig)
                    } else {
                        remaining[sig] = cnt - 1
                    }
                }
            }
        }

        let restoredActive = (store.activeLayer == 2) ? 2 : 1
        return (true, restoredActive)
    }
}
