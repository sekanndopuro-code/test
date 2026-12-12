import Foundation

/// 譜面編集の Undo / Redo スナップショット。
struct ChartSnapshot {
    var notes: [Note]
    var times: [TimePoint]
    var effects: [EffectPoint]
    var selectedIDs: Set<NoteID> = []
    var orderIDs: [NoteID] = []
    var hasLayer2: Bool = false
    var activeLayer: Int = 1
    var traceHosts: [TraceHostEntry] = []
    var traceSlides: [Note] = []

    /// このスナップショットが専有しうるメモリ量の上限推定 (バイト)。
    /// Swift の Copy-on-Write により未変更の `segs` 配列は共有されるため実使用量はこれより小さいが、
    /// プラグイン一括編集などの最悪ケースでも上限を超えないよう安全側で見積もる。
    var estimatedBytes: Int {
        var segCount = 0
        for n in notes { segCount += n.segs.count }
        for n in traceSlides { segCount += n.segs.count }
        return (notes.count + traceSlides.count) * MemoryLayout<Note>.stride
            + segCount * MemoryLayout<Seg>.stride
            + traceHosts.count * MemoryLayout<TraceHostEntry>.stride
            + times.count * MemoryLayout<TimePoint>.stride
            + effects.count * MemoryLayout<EffectPoint>.stride
    }
}

/// メモリ上限付き Undo / Redo 履歴。
/// 通常サイズの譜面では最大 `maxCount` (既定 60) ステップを保持し、
/// 7 万 seg 級の巨大譜面では合計推定バイト数が `maxBytes` (既定 48 MB) を超えないよう古い履歴から破棄する。
/// ただし極端に巨大な譜面でも操作を取り消せるよう、最低 `minCount` (既定 3) ステップは必ず残す。
struct UndoHistory<Snapshot> {
    private struct Entry {
        let snapshot: Snapshot
        let bytes: Int
    }

    let maxCount: Int
    let maxBytes: Int
    let minCount: Int

    private var undoEntries: [Entry] = []
    private var redoEntries: [Entry] = []
    private(set) var undoBytes: Int = 0
    private(set) var redoBytes: Int = 0
    /// 直前の `push` で消去した Redo 履歴の一時退避（未変更終了の `dropLast()` で復元する）
    private var stashedRedo: (entries: [Entry], bytes: Int)? = nil

    init(maxCount: Int = 60, maxBytes: Int = 48 * 1024 * 1024, minCount: Int = 3) {
        self.maxCount = max(1, maxCount)
        self.maxBytes = max(0, maxBytes)
        self.minCount = max(1, min(minCount, maxCount))
    }

    var undoCount: Int { undoEntries.count }
    var redoCount: Int { redoEntries.count }

    /// 変更前のスナップショットを Undo 履歴へ積み、Redo 履歴をクリアする
    mutating func push(_ snapshot: Snapshot, estimatedBytes: Int) {
        let cost = max(0, estimatedBytes)
        stashedRedo = redoEntries.isEmpty ? nil : (redoEntries, redoBytes)
        undoEntries.append(Entry(snapshot: snapshot, bytes: cost))
        undoBytes += cost
        trimUndo()
        redoEntries.removeAll()
        redoBytes = 0
    }

    /// 直前の `push` を取り消す (何も変更しなかったドラッグ終了時など。直前の Redo 履歴も復元する)
    mutating func dropLast() {
        guard let removed = undoEntries.popLast() else { return }
        undoBytes = max(0, undoBytes - removed.bytes)
        if let saved = stashedRedo {
            redoEntries = saved.entries
            redoBytes = saved.bytes
            stashedRedo = nil
        }
    }

    /// 1 つ戻す。戻す履歴が無ければ nil を返す
    mutating func undo(current: Snapshot, currentBytes: Int) -> Snapshot? {
        stashedRedo = nil
        guard let prev = undoEntries.popLast() else { return nil }
        undoBytes = max(0, undoBytes - prev.bytes)
        let cost = max(0, currentBytes)
        redoEntries.append(Entry(snapshot: current, bytes: cost))
        redoBytes += cost
        trimRedo()
        return prev.snapshot
    }

    /// 1 つやり直す。やり直す履歴が無ければ nil を返す
    mutating func redo(current: Snapshot, currentBytes: Int) -> Snapshot? {
        stashedRedo = nil
        guard let next = redoEntries.popLast() else { return nil }
        redoBytes = max(0, redoBytes - next.bytes)
        let cost = max(0, currentBytes)
        undoEntries.append(Entry(snapshot: current, bytes: cost))
        undoBytes += cost
        trimUndo()
        return next.snapshot
    }

    mutating func removeAll() {
        undoEntries.removeAll()
        redoEntries.removeAll()
        undoBytes = 0
        redoBytes = 0
        stashedRedo = nil
    }

    /// メモリ警告時: Redo 履歴を全破棄し、Undo 履歴を最低保持数 (`minCount`) まで圧縮する
    mutating func trimForMemoryWarning() {
        redoEntries.removeAll()
        redoBytes = 0
        stashedRedo = nil
        while undoEntries.count > minCount {
            let removed = undoEntries.removeFirst()
            undoBytes = max(0, undoBytes - removed.bytes)
        }
    }

    private mutating func trimUndo() {
        while undoEntries.count > maxCount || (undoBytes > maxBytes && undoEntries.count > minCount) {
            let removed = undoEntries.removeFirst()
            undoBytes = max(0, undoBytes - removed.bytes)
        }
    }

    private mutating func trimRedo() {
        while redoEntries.count > maxCount || (redoBytes > maxBytes && redoEntries.count > minCount) {
            let removed = redoEntries.removeFirst()
            redoBytes = max(0, redoBytes - removed.bytes)
        }
    }
}
