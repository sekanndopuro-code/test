import Foundation
import CryptoKit

/// `.mc` / `.mcz` を本家互換のまま保ちつつ、トレースレイヤーの編集用元データ
/// （ホスト一覧・バラバラのトレーススライド群・自動生成物の識別情報）を
/// アプリ内ローカル領域 (`Application Support/MalodySlideEditor/TraceLayers/`) へ保存・復元する。
enum TraceLayerPersistence {
    static func defaultDirectory() -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        return base.appendingPathComponent("MalodySlideEditor/TraceLayers", isDirectory: true)
    }

    /// iOS サンドボックスのコンテナ UUID が変わっても紐付けが切れにくいよう、
    /// `NSHomeDirectory()` 配下のパスはホーム相対パスへ正規化してキーにする。
    private static func normalizedStorageKey(for chartURL: URL) -> String {
        let path = chartURL.standardizedFileURL.path
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        if path.hasPrefix(home + "/") {
            return "home:" + String(path.dropFirst(home.count + 1))
        }
        return path
    }

    private static func legacyFileURL(for chartURL: URL, directory: URL? = nil) -> URL {
        let dir = directory ?? defaultDirectory()
        let key = chartURL.standardizedFileURL.path
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent("\(hex).json")
    }

    static func fileURL(for chartURL: URL, directory: URL? = nil) -> URL {
        let dir = directory ?? defaultDirectory()
        let key = normalizedStorageKey(for: chartURL)
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent("\(hex).json")
    }

    static func load(for chartURL: URL, directory: URL? = nil) -> TraceLayerStoreData? {
        let url = fileURL(for: chartURL, directory: directory)
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(TraceLayerStoreData.self, from: data) {
            return decoded
        }
        // 旧バージョン（フルパス SHA-256 キー）との後方互換フォールバック
        let legacyURL = legacyFileURL(for: chartURL, directory: directory)
        guard legacyURL != url,
              let data = try? Data(contentsOf: legacyURL) else { return nil }
        return try? JSONDecoder().decode(TraceLayerStoreData.self, from: data)
    }

    @discardableResult
    static func save(_ store: TraceLayerStoreData, for chartURL: URL, directory: URL? = nil) -> Bool {
        if store.hosts.isEmpty && store.traceSlides.isEmpty {
            delete(for: chartURL, directory: directory)
            return true
        }
        let dir = directory ?? defaultDirectory()
        let url = fileURL(for: chartURL, directory: dir)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(store)
            try data.write(to: url, options: .atomic)
            let legacyURL = legacyFileURL(for: chartURL, directory: dir)
            if legacyURL != url {
                try? FileManager.default.removeItem(at: legacyURL)
            }
            return true
        } catch {
            return false
        }
    }

    static func delete(for chartURL: URL, directory: URL? = nil) {
        let url = fileURL(for: chartURL, directory: directory)
        try? FileManager.default.removeItem(at: url)
        let legacyURL = legacyFileURL(for: chartURL, directory: directory)
        if legacyURL != url {
            try? FileManager.default.removeItem(at: legacyURL)
        }
    }

    /// コンパイル済み譜面と元データから永続化ペイロードを組み立てる。
    static func makeStoreData(
        hosts: [TraceHostEntry],
        traceSlides: [Note],
        compiledChart: ChartData,
        compileResult: TraceLayerCompiler.CompileResult,
        serializedMCData: Data? = nil
    ) -> TraceLayerStoreData {
        let sorted = compiledChart.sortedNotesForSerialization
        var idToSortedIndex: [NoteID: Int] = [:]
        idToSortedIndex.reserveCapacity(sorted.count)
        for (idx, n) in sorted.enumerated() {
            idToSortedIndex[n.id] = idx
        }

        var hostIndices: [Int] = []
        var hostSigs: [TraceCompiledHostSig] = []
        hostIndices.reserveCapacity(hosts.count)
        hostSigs.reserveCapacity(hosts.count)

        for (i, h) in hosts.enumerated() {
            let outID = (i < compileResult.hostOutputNoteIDs.count) ? compileResult.hostOutputNoteIDs[i] : h.noteID
            if let sIdx = idToSortedIndex[outID] {
                hostIndices.append(sIdx)
                hostSigs.append(TraceCompiledHostSig(note: sorted[sIdx]))
            } else {
                hostIndices.append(-1)
                hostSigs.append(TraceCompiledHostSig(note: h.originalNote.toNote()))
            }
        }

        let wipeIdx: Int?
        let wipeSig: LayerNoteSignature?
        if let wid = compileResult.openingWipeNoteID, let sIdx = idToSortedIndex[wid] {
            wipeIdx = sIdx
            wipeSig = LayerNoteSignature(note: sorted[sIdx])
        } else {
            wipeIdx = nil
            wipeSig = nil
        }

        let mcData = serializedMCData ?? (try? compiledChart.serialized())
        let digest = mcData.map { LayerPersistence.digestHex(of: $0) }
        let meta = TraceCompiledMetadata(
            mcDigest: digest,
            hostNoteIndices: hostIndices,
            hostNoteSignatures: hostSigs,
            openingWipeNoteIndex: wipeIdx,
            openingWipeSignature: wipeSig,
            managedEffects: compileResult.managedEffects
        )

        return TraceLayerStoreData(
            version: 1,
            hosts: hosts,
            traceSlides: traceSlides.filter { $0.isSlide || $0.isWipe }.map { TraceSavedNote(note: $0) },
            compiled: meta
        )
    }

    struct RestoreResult: Sendable {
        var hosts: [TraceHostEntry]
        var traceSlides: [Note]
        var missingHostCount: Int
    }

    /// 起動時・再読込時に、コンパイル済み `.mc` (`chart`) から自動生成物（合体ホスト・開幕ワイプ栓・自動生成 effect）
    /// を識別して元の編集用状態（元ホストスライド＋バラバラのトレーススライド群）へ復元する。
    /// `LayerPersistence.apply` の直後に呼ぶことで、ホストの `layer` 番号 (1/2) もそのまま維持する。
    static func restore(
        _ store: TraceLayerStoreData,
        into chart: inout ChartData,
        rawMCData: Data? = nil,
        rawMCDigestHex: String? = nil
    ) -> RestoreResult {
        let savedTraces = store.traceSlides.map { $0.toNote() }
        guard !store.hosts.isEmpty else {
            return RestoreResult(hosts: [], traceSlides: savedTraces, missingHostCount: 0)
        }

        let currentDigest: String? = {
            if let hex = rawMCDigestHex { return hex }
            if let raw = rawMCData { return LayerPersistence.digestHex(of: raw) }
            if let ser = try? chart.serialized() { return LayerPersistence.digestHex(of: ser) }
            return nil
        }()

        let sortedOrder = chart.sortedNoteIndicesForSerialization
        let meta = store.compiled
        let digestMatches: Bool = {
            guard let m = meta, let saved = m.mcDigest, let cur = currentDigest else { return false }
            return saved == cur
        }()

        var usedNoteIndices = Set<Int>()
        var restoredHosts: [TraceHostEntry] = []
        var missingHostCount = 0

        // 1) ホストスライドを照合し、盤面上は「元のホストスライド」へ戻す
        for (i, savedHost) in store.hosts.enumerated() {
            var matchedArrayIndex: Int? = nil

            if digestMatches, let m = meta, i < m.hostNoteIndices.count {
                let sIdx = m.hostNoteIndices[i]
                if sIdx >= 0, sIdx < sortedOrder.count {
                    let arrIdx = sortedOrder[sIdx]
                    if !usedNoteIndices.contains(arrIdx) {
                        matchedArrayIndex = arrIdx
                    }
                }
            }

            // フォールバック 1: コンパイル済みシグネチャで照合
            if matchedArrayIndex == nil, let m = meta, i < m.hostNoteSignatures.count {
                let targetSig = m.hostNoteSignatures[i]
                for idx in chart.notes.indices where !usedNoteIndices.contains(idx) {
                    if TraceCompiledHostSig(note: chart.notes[idx]) == targetSig {
                        matchedArrayIndex = idx
                        break
                    }
                }
            }

            // フォールバック 2: 未コンパイル時の元ホストシグネチャで照合
            if matchedArrayIndex == nil {
                let origSig = TraceCompiledHostSig(note: savedHost.originalNote.toNote())
                for idx in chart.notes.indices where !usedNoteIndices.contains(idx) {
                    if TraceCompiledHostSig(note: chart.notes[idx]) == origSig {
                        matchedArrayIndex = idx
                        break
                    }
                }
            }

            if let arrIdx = matchedArrayIndex {
                usedNoteIndices.insert(arrIdx)
                let existing = chart.notes[arrIdx]
                // 盤面上の合体ホストを元のホストスライドへ戻す（ID と LayerPersistence が復元した layer を引き継ぐ）
                var restoredNote = savedHost.originalNote.toNote(id: existing.id)
                restoredNote.layer = existing.layer
                chart.notes[arrIdx] = restoredNote
                var entry = savedHost
                entry.noteID = existing.id
                entry.originalNote = TraceSavedNote(note: restoredNote)
                restoredHosts.append(entry)
            } else {
                missingHostCount += 1
            }
        }

        // 外部編集で一部でもホスト照合に失敗した場合、盤面上に合体済み巨大ホストが残っている可能性があるため、
        // 開幕ワイプ栓と自動生成 jump ペアを無条件に消さない（全ホストが正常照合できたときのみ除去する）
        if missingHostCount == 0 {
            // 2) 開幕ワイプ栓を盤面から除去する（保存・TestPlay・FX 時に再生成される）
            var removeNoteIndices = Set<Int>()
            if let m = meta {
                if digestMatches, let wSortedIdx = m.openingWipeNoteIndex,
                   wSortedIdx >= 0, wSortedIdx < sortedOrder.count {
                    let arrIdx = sortedOrder[wSortedIdx]
                    if !usedNoteIndices.contains(arrIdx), chart.notes[arrIdx].isWipe && !chart.notes[arrIdx].isSlide {
                        removeNoteIndices.insert(arrIdx)
                    }
                } else if let wSig = m.openingWipeSignature {
                    for idx in chart.notes.indices where !usedNoteIndices.contains(idx) {
                        if LayerNoteSignature(note: chart.notes[idx]) == wSig {
                            removeNoteIndices.insert(idx)
                            break
                        }
                    }
                }
            }
            if !removeNoteIndices.isEmpty {
                chart.notes = chart.notes.enumerated().compactMap { removeNoteIndices.contains($0.offset) ? nil : $0.element }
            }

            // 3) 自動生成した effect を盤面から除去する（手動 effect は完全に保護）
            if let m = meta, !m.managedEffects.isEmpty {
                var remaining = m.managedEffects
                var keptEffects: [EffectPoint] = []
                keptEffects.reserveCapacity(chart.effects.count)
                for fx in chart.effects {
                    if let matchPos = remaining.firstIndex(where: { $0.matches(fx) }) {
                        remaining.remove(at: matchPos)
                    } else {
                        keptEffects.append(fx)
                    }
                }
                chart.effects = keptEffects
            }
        }

        return RestoreResult(hosts: restoredHosts, traceSlides: savedTraces, missingHostCount: missingHostCount)
    }
}
