import Foundation
import CoreGraphics
import ImageIO
import CLua

// Lua プラグイン (別スレッドで動く) から、メインスレッドの EditorState を触るための橋渡し。
//
// ■ 実行モデル (スナップショット方式)
//   ・Run() の開始前 (メインスレッド) に captureSnapshot() で譜面・選択・表示位置を丸ごと手元へ写し取る (配列は Copy-on-Write なので、写すだけならほぼ無料)。
//   ・Lua の Editor:〇〇() は、すべてこのスナップショットを (Lua のスレッドで) 直接読み書きする。メインスレッドとのやり取りは 0 回
//     (以前は、API を 1 回呼ぶたびに DispatchQueue.main.sync で往復していた)。
//   ・EditorState へ書き戻す (flushMain) のは、「ダイアログを出す直前」と「正常終了 (.ok) のとき」だけ。
//     そのとき pushUndo を 1 回 (Run() 全体で Undo 1 回分)、chartChanged を 1 回だけ呼ぶ。
//   ・ダイアログを出す前にエラー / 中断で終わったときは、書き戻さずに捨てる (譜面を壊さず、余計な Undo も積まない)。
//   ・操作型プラグイン (PluginSession) も、1 イベントごとに captureSnapshot() → 実行 → flushMain() の同じ流れ。
//
// ■ ノーツは、Lua へは 1, 2, 3… の整数 (ハンドル) で渡す。本物の Malody もノーツ ID は数値なので、'm-' .. note .. 'grip' のように文字列と連結できる。

/// 実行の中断 (停止ボタン) を、別スレッドから安全に読み書きするための旗 (実体は C 層の C11 アトミック。Lua の実行フックが直接読む)
final class PluginCancel {
    let cToken: OpaquePointer

    init() {
        cToken = mlua_cancel_create()
    }

    deinit {
        mlua_cancel_destroy(cToken)
    }

    var isCancelled: Bool {
        return mlua_cancel_is_set(cToken)
    }

    func cancel() {
        mlua_cancel_set(cToken)
    }
}

/// プラグインが出した ShowMessage / GetUserInput の画面表示 (1つ出ている間、Lua は待っている)
final class PluginDialog: Identifiable {
    enum Kind {
        case message
        case input
        case scrollInput // AddScroll 用: 始点scroll / 終点scroll / 個数 の3欄専用数値ダイアログ (答えは "始点, 終点, 個数")
        case choice // GetUserOption: 選択肢の一覧から1つ選ばせる (答えは、選んだ番号を文字列にしたもの)
        case imagePreview // ShowImagePreview: 画像のプレビューを見ながら 長さ / 分割数 / しきい値 / 反転 を決めさせる (答えは "長さ 分割数 しきい値 反転(0/1)")
    }

    let id = UUID()
    let kind: Kind
    let title: String
    let message: String
    let defaultText: String
    let options: [String]
    let imageData: Data? // imagePreview のとき: プレビューする画像の元のデータ
    let imageParams: PluginImageParams? // imagePreview のとき: 最初の設定
    private var completion: ((String?) -> Void)?

    init(kind: Kind, title: String, message: String, defaultText: String = "", options: [String] = [],
         imageData: Data? = nil, imageParams: PluginImageParams? = nil,
         completion: ((String?) -> Void)? = nil) {
        self.kind = kind
        self.title = title
        self.message = message
        self.defaultText = defaultText
        self.options = options
        self.imageData = imageData
        self.imageParams = imageParams
        self.completion = completion
    }

    /// 答えを返して、待っている Lua を再開させる。2回呼んでも、2回目は何もしない
    func finish(_ text: String?) {
        let c = completion
        completion = nil
        c?(text)
    }

    deinit {
        finish(nil)
    }
}

/// Run() の間だけ使う、譜面の作業コピー
struct WorkingSnapshot {
    var chart: ChartData
    var selectedIDs: Set<NoteID>
    var orderIDs: [NoteID]
    var currentSec: Double
    var currentBeatSnapped: Beat
    var snapDen: Int
    var widthUnits: Int
    var visibleBeats: Double
    var timeMap: TimeMap
    var timeMapDirty = false          // AddTime / DeleteTime のあと、GetNoteTime のときに作り直す
    var selectionDirty = false
    var orderDirty = false
    var gridLinesPending: Int? = nil
    var seekBeatPending: Double? = nil
    /// トレースモード中に編集ロックされた既存ノーツ（プラグインから不可視・不変に保護する）
    var preservedLockedNotes: [Note] = []
    /// トレースモード中か（times/effects 不変・非ワイプ生成抑止）
    var traceWipeMode: Bool = false
    /// トレースレイヤー（Trace タブ）中か（times/effects 不変・非スライド生成抑止）
    var traceLayerActive: Bool = false
    /// トレースモード／トレースレイヤー中に保護する元の times / effects
    var preservedTimes: [TimePoint] = []
    var preservedEffects: [EffectPoint] = []
}

/// Lua の MLuaBlob (画像データの不透明ハンドル) の実体。C のメモリに 1 回だけコピーして持ち、Lua の GC (__gc) で解放される
final class BlobBuffer {
    let ptr: UnsafeMutablePointer<UInt8>
    let count: Int

    init(data: Data) {
        count = data.count
        ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, data.count))
        if data.count > 0 { data.copyBytes(to: ptr, count: data.count) }
    }

    deinit {
        ptr.deallocate()
    }

    func toData() -> Data {
        return Data(bytes: ptr, count: count)
    }
}

final class PluginBridge {
    weak var state: EditorState?
    let pluginName: String
    let assetDir: URL? // スプライトの画像を探すフォルダ (プラグインのファイルがあるフォルダ)
    let cancel = PluginCancel()

    // Lua を実行しているスレッド (Run) / メインスレッド (操作型プラグイン・flushMain) のどちらか 1 つだけが、同時に触る
    var snap: WorkingSnapshot? = nil
    private var undoPushed = false
    var dirty = false
    var indexMap: [NoteID: Int] = [:]
    var sortedCache: [NoteID]? = nil
    var pendingSlides = Set<NoteID>() // AddNote(2048) で作った、まだ seg を持たないスライド

    // ノーツのハンドル (Lua へ渡す番号)
    private var idToHandle: [NoteID: Int64] = [:]
    private var handleToID: [Int64: NoteID] = [:]
    private var nextHandle: Int64 = 1

    // 複数のスレッドから触る
    private let lock = NSLock()
    /// プラグイン出力ログの最大文字数 (大量 print による UI 凍結を防ぐ)
    static let maxLogChars = 65_536
    private var logText = ""
    private var logTruncated = false
    private var unsupportedList: [String] = []
    private var notified = false // プラグイン自身が ShowMessage / ShowTip で知らせたか (終了時の「実行しました」で上書きしないため)
    private var clickXValue: Double = 127 // 操作型プラグインに渡す、いま触れているレーン上の位置
    private var clickBeatSnapped = Beat.zero
    private var clickBeatFreeValue: Double = 0

    // 画像データ (MLuaBlob の実体)
    private let blobLock = NSLock()
    private var blobs: [UInt64: BlobBuffer] = [:]
    private var nextBlobID: UInt64 = 1

    // 動画ファイルのハンドル (メモリに丸ごと載せず一時 URL を管理し、終了時に削除する)
    private struct VideoEntry {
        let url: URL
        let info: PluginVideoInfo
        let ownsFile: Bool
    }
    private let videoLock = NSLock()
    private var videos: [UInt64: VideoEntry] = [:]
    private var nextVideoID: UInt64 = 1

    /// img2hold 用の合図 (このエディタ独自)。GetUserInput の見出しがこれで始まるときは、ダイアログを出さずに、ホールドを一括で置く。
    /// (新しい AddHoldsBulk があればそちらが速い。この合図は、これまでのプラグインとの互換のために残してある)
    static let bulkHoldsTag = "@@BM_ADD_HOLDS@@"

    /// quad_InOut / quad_OutIn 用の合図 (このエディタ独自)。見出しがこれで始まる GetUserInput は、ダイアログを出さずに、ウィップを全部まとめて置く
    static let bulkWipesTag = "@@MSE_ADD_WIPES@@"
    /// AddScroll 用の合図 (このエディタ独自)。見出しがこれで始まる GetUserInput は、3項目（始点scroll / 終点scroll / 個数）専用の数値ダイアログを出す
    static let scrollInputTag = "[scroll3]"

    /// 操作型プラグイン (メインスレッド) から GetUserInput がコールバック付きで呼ばれたときの受け皿 (PluginSession が設定)
    var onMainInputRequest: ((PluginDialog.Kind, String, String, Int32) -> Void)?
    init(state: EditorState?, pluginName: String, assetDir: URL? = nil) {
        self.state = state
        self.pluginName = pluginName
        self.assetDir = assetDir
    }

    deinit {
        releaseAllBlobs()
        releaseAllVideos()
    }

    /// 触れている位置を、プラグインに渡す値として覚える (GetClickX / GetClickBeat / GetClickBeatFree)
    func setClick(x: Double, snapped: Beat, free: Double) {
        lock.lock()
        clickXValue = x
        clickBeatSnapped = snapped
        clickBeatFreeValue = free
        lock.unlock()
    }

    func clickValues() -> (x: Double, snapped: Beat, free: Double) {
        lock.lock()
        defer { lock.unlock() }
        return (clickXValue, clickBeatSnapped, clickBeatFreeValue)
    }

    /// 新しい操作 (ドラッグなど) の始まり。この操作の最初の書き換えで、Undo を1つ積む
    func beginGesture() {
        undoPushed = false
    }

    // MARK: - ログ・知らせ

    func appendLog(_ s: String) {
        lock.lock()
        logText += s
        if logText.count > Self.maxLogChars {
            logText.removeFirst(logText.count - Self.maxLogChars)
            logTruncated = true
        }
        lock.unlock()
    }

    func recordUnsupported(_ name: String) {
        lock.lock()
        if !unsupportedList.contains(name) { unsupportedList.append(name) }
        lock.unlock()
    }

    func markNotified() {
        lock.lock()
        notified = true
        lock.unlock()
    }

    func takeLog() -> String {
        lock.lock()
        defer { lock.unlock() }
        if logTruncated {
            return "[ログが長すぎるため先頭を省略しました]\n" + logText
        }
        return logText
    }

    func takeUnsupported() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return unsupportedList
    }

    /// 実行中に、プラグイン自身が ShowMessage / ShowTip で知らせたか
    func wasNotified() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return notified
    }

    /// 画面の下に、止まらない知らせを出す (どのスレッドからでも呼べる)
    func notice(_ s: String) {
        if Thread.isMainThread {
            state?.showPluginNotice(s)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.state?.showPluginNotice(s)
            }
        }
    }

    /// メインスレッドで実行する (すでにメインスレッドならそのまま、ワーカースレッドからは非同期でデッドロックを防ぐ)
    func onMain(_ body: @escaping () -> Void) {
        if Thread.isMainThread {
            body()
        } else {
            DispatchQueue.main.async(execute: body)
        }
    }

    // MARK: - ハンドル

    func noteHandle(for id: NoteID) -> Int64 {
        if let h = idToHandle[id] { return h }
        let h = nextHandle
        nextHandle += 1
        idToHandle[id] = h
        handleToID[h] = id
        return h
    }

    func noteID(forHandle h: Int64) -> NoteID? {
        return handleToID[h]
    }

    // MARK: - スナップショット (メインスレッドで呼ぶ)

    /// 譜面・選択・表示位置を、作業コピーへ写し取る。Run() の開始前 / 操作型プラグインの 1 イベントの前に呼ぶ
    func captureSnapshot() {
        guard let st = state else {
            snap = nil
            return
        }
        var workingChart = st.chart
        var preservedLocked: [Note] = []
        var selIDs = st.selectedIDs
        var ordIDs = st.orderIDs
        var locked = st.effectiveLockedNoteIDs
        if !st.traceLayerActive && st.hasTraceHosts {
            locked.formUnion(st.traceHostNoteIDs)
        }
        if !locked.isEmpty {
            var editable: [Note] = []
            editable.reserveCapacity(workingChart.notes.count)
            preservedLocked.reserveCapacity(locked.count)
            for n in workingChart.notes {
                if locked.contains(n.id) {
                    preservedLocked.append(n)
                } else {
                    editable.append(n)
                }
            }
            workingChart.notes = editable
            selIDs.subtract(locked)
            ordIDs.removeAll { locked.contains($0) }
        }
        snap = WorkingSnapshot(chart: workingChart,
                               selectedIDs: selIDs,
                               orderIDs: ordIDs,
                               currentSec: st.currentSec(),
                               currentBeatSnapped: st.snapBeat(st.currentBeat()),
                               snapDen: st.snapDen,
                               widthUnits: st.widthUnits,
                               visibleBeats: st.visibleBeats,
                               timeMap: st.timeMap,
                               preservedLockedNotes: preservedLocked,
                               traceWipeMode: st.traceWipeMode,
                               traceLayerActive: st.traceLayerActive,
                               preservedTimes: (st.traceWipeMode || st.traceLayerActive) ? workingChart.times : [],
                               preservedEffects: (st.traceWipeMode || st.traceLayerActive) ? workingChart.effects : [])
        indexMap.removeAll(keepingCapacity: true)
        sortedCache = nil
        dirty = false
    }

    private static func chartsDiffer(_ a: ChartData, _ b: ChartData) -> Bool {
        if a.notes.count != b.notes.count || a.times.count != b.times.count || a.effects.count != b.effects.count {
            return true
        }
        for i in a.times.indices {
            if a.times[i].beat != b.times[i].beat || a.times[i].bpm != b.times[i].bpm { return true }
        }
        for i in a.effects.indices {
            if a.effects[i].beat != b.effects[i].beat
                || a.effects[i].kind != b.effects[i].kind
                || a.effects[i].value != b.effects[i].value {
                return true
            }
        }
        for i in a.notes.indices {
            let na = a.notes[i], nb = b.notes[i]
            if na.id != nb.id || na.beat != nb.beat || na.x != nb.x || na.w != nb.w
                || na.type != nb.type || na.layer != nb.layer || na.segs.count != nb.segs.count {
                return true
            }
            for j in na.segs.indices {
                if na.segs[j].beat != nb.segs[j].beat || na.segs[j].x != nb.segs[j].x { return true }
            }
        }
        return false
    }

    /// 作業コピーの変更を、画面・保存に反映する。必ずメインスレッドから呼ぶ。
    /// (Run() が .ok で終わったとき / ダイアログを出す直前 / 操作型の 1 イベントが終わったとき)
    func flushMain() {
        guard let st = state, snap != nil else { return }
        var chartChanged = false
        if dirty {
            if let s = snap {
                var editedChart = s.chart
                if st.traceWipeMode {
                    editedChart.times = s.preservedTimes
                    editedChart.effects = s.preservedEffects
                    let dropped = Set(editedChart.notes.filter { !$0.isWipe || $0.isSlide }.map(\.id))
                    if !dropped.isEmpty {
                        editedChart.notes.removeAll { dropped.contains($0.id) }
                        snap?.selectedIDs.subtract(dropped)
                        snap?.orderIDs.removeAll { dropped.contains($0) }
                    }
                } else if st.traceLayerActive {
                    editedChart.times = s.preservedTimes
                    editedChart.effects = s.preservedEffects
                    let dropped = Set(editedChart.notes.filter {
                        !$0.isSlide && !$0.isWipe && !pendingSlides.contains($0.id)
                    }.map(\.id))
                    if !dropped.isEmpty {
                        editedChart.notes.removeAll { dropped.contains($0.id) }
                        snap?.selectedIDs.subtract(dropped)
                        snap?.orderIDs.removeAll { dropped.contains($0) }
                    }
                    for i in editedChart.notes.indices {
                        editedChart.notes[i].layer = 1
                    }
                }
                if st.isLayerLockActive && !st.traceLayerActive {
                    let targetLayer = st.activeLayer
                    for i in editedChart.notes.indices {
                        editedChart.notes[i].layer = targetLayer
                    }
                }
                if !s.preservedLockedNotes.isEmpty {
                    editedChart.notes = s.preservedLockedNotes + editedChart.notes
                }
                let actuallyChanged = Self.chartsDiffer(editedChart, st.chart)
                if actuallyChanged {
                    if !undoPushed {
                        st.pushUndo()
                        undoPushed = true
                    }
                    st.chart = editedChart
                    chartChanged = true
                }
            }
            dirty = false
        }
        var lockedNow = st.effectiveLockedNoteIDs
        if !st.traceLayerActive && st.hasTraceHosts {
            lockedNow.formUnion(st.traceHostNoteIDs)
        }
        if snap?.selectionDirty == true {
            if let s = snap {
                st.selectedIDs = lockedNow.isEmpty ? s.selectedIDs : s.selectedIDs.subtracting(lockedNow)
            }
            snap?.selectionDirty = false
        }
        if snap?.orderDirty == true {
            if let s = snap {
                st.orderIDs = lockedNow.isEmpty ? s.orderIDs : s.orderIDs.filter { !lockedNow.contains($0) }
            }
            snap?.orderDirty = false
        }
        if let g = snap?.gridLinesPending {
            st.gridLines = g
            snap?.gridLinesPending = nil
        }
        if let b = snap?.seekBeatPending {
            st.setViewBeat(b)
            snap?.seekBeatPending = nil
        }
        if chartChanged { st.chartChanged() }
    }

    /// 未反映の変更を捨てる (エラー / 中断で終わったとき)
    func discardSnapshot() {
        snap = nil
        dirty = false
        sortedCache = nil
        indexMap.removeAll(keepingCapacity: true)
    }

    // MARK: - ノーツの探索 (スナップショットの上)

    func noteIndex(id u: NoteID) -> Int? {
        guard let notes = snap?.chart.notes else { return nil }
        if let i = indexMap[u], i < notes.count, notes[i].id == u { return i }
        indexMap.removeAll(keepingCapacity: true)
        for (i, n) in notes.enumerated() {
            indexMap[n.id] = i
        }
        return indexMap[u]
    }

    func sortedIDs() -> [NoteID] {
        if let c = sortedCache { return c }
        guard let notes = snap?.chart.notes else { return [] }
        let ids = notes
            .sorted { x, y in x.beat == y.beat ? x.x < y.x : x.beat < y.beat }
            .map { $0.id }
        sortedCache = ids
        return ids
    }

    /// ノーツの終点の拍 (スライドなら、始点 + 最後の seg の相対 beat)
    func tailBeat(_ n: Note) -> Beat {
        if let last = n.segs.last { return n.beat + last.beat }
        return n.beat
    }

    func typeCode(_ n: Note) -> Int {
        if n.isSlide || pendingSlides.contains(n.id) { return 2048 }
        return n.isWipe ? 1024 : 1
    }

    /// 譜面を書き換えたことを覚える (書き戻し (flushMain) のとき pushUndo と chartChanged が 1 回ずつ走る)
    func touch() {
        dirty = true
        sortedCache = nil
    }

    /// BPM 表が変わっていたら、時刻の計算表を作り直す
    func currentTimeMap() -> TimeMap? {
        guard snap != nil else { return nil }
        if snap?.timeMapDirty == true, let times = snap?.chart.times {
            snap?.timeMap = TimeMap(times)
            snap?.timeMapDirty = false
        }
        return snap?.timeMap
    }

    // MARK: - 一括追加 (スナップショットの上)

    /// ホールド (幅 1 のスライド) を一括で置く。v = [頭tick, x, 長さtick] を並べた配列
    func addHolds(_ v: [Int], _ den: Int) -> Int {
        guard snap != nil else { return 0 }
        let n = v.count / 3
        if n == 0 { return 0 }
        touch()
        var made: [Note] = []
        made.reserveCapacity(n)
        for k in 0..<n {
            let head = max(0, v[k * 3])
            let x = max(0, min(255, v[k * 3 + 1]))
            let dur = max(1, v[k * 3 + 2])
            let headBeat = PluginBridge.makeBeat(Double(head / den), Double(head % den), Double(den))
            let durBeat = PluginBridge.makeBeat(Double(dur / den), Double(dur % den), Double(den))
            var note = Note(beat: headBeat, x: x, w: 1, type: nil)
            note.segs = [Seg(beat: durBeat, x: 0)]
            made.append(note)
        }
        appendNotes(made)
        return n
    }

    /// ウィップを一括で置く。v = [整数部, 分子, 分母, x, 幅] を並べた配列
    func addWipes(_ v: [Double]) -> Int {
        guard snap != nil else { return 0 }
        let n = v.count / 5
        if n == 0 { return 0 }
        touch()
        var made: [Note] = []
        made.reserveCapacity(n)
        for k in 0..<n {
            let b = PluginBridge.makeBeat(v[k * 5], v[k * 5 + 1], v[k * 5 + 2])
            made.append(Note(beat: b, x: clampInt(v[k * 5 + 3], 0, 255), w: clampInt(v[k * 5 + 4], 1, 255), type: 4))
        }
        appendNotes(made)
        return n
    }

    private func appendNotes(_ made: [Note]) {
        let first = snap?.chart.notes.count ?? 0
        snap?.chart.notes.append(contentsOf: made)
        for (k, note) in made.enumerated() {
            indexMap[note.id] = first + k
        }
    }

    // MARK: - スプライト (レーンの上に重ねる画像。画面に直結するので、メインスレッドで行う)

    func spriteAdd(name: String, image: String) {
        guard let st = state else { return }
        let dir = assetDir
        onMain {
            if let idx = st.pluginSprites.firstIndex(where: { $0.id == name }) {
                st.pluginSprites[idx].image = image
            } else {
                st.pluginSprites.append(PluginSprite(id: name, image: image, dir: dir))
            }
        }
    }

    func spriteRemove(name: String) {
        guard let st = state else { return }
        onMain {
            st.pluginSprites.removeAll { $0.id == name }
        }
    }

    /// 値は、呼び出し元のスレッドで読み取って渡す (Lua の値は、Lua のスレッドでしか読めないため)
    func spriteSet(name: String, key: String, beat: Double?, number: Double?, flag: Bool?, clearBeat: Bool) {
        guard let st = state else { return }
        onMain {
            guard let idx = st.pluginSprites.firstIndex(where: { $0.id == name }) else { return }
            switch key {
            case "Beat":
                if let b = beat { st.pluginSprites[idx].beat = b }
            case "EndBeat":
                // 範囲の反対側の端。拍の表なら画像を Beat〜EndBeat に引き伸ばす / 拍ではない値なら解除して、画像の縦横比のままに戻す
                if let b = beat {
                    st.pluginSprites[idx].endBeat = b
                } else if clearBeat {
                    st.pluginSprites[idx].endBeat = nil
                }
            case "X":
                if let d = number { st.pluginSprites[idx].x = d }
            case "Width":
                if let d = number { st.pluginSprites[idx].width = d }
            case "Visible":
                if let b = flag { st.pluginSprites[idx].visible = b }
            default:
                break
            }
        }
    }

    // MARK: - 画像データ (MLuaBlob の実体)

    func storeBlob(_ data: Data) -> UInt64 {
        let buf = BlobBuffer(data: data)
        blobLock.lock()
        let id = nextBlobID
        nextBlobID += 1
        blobs[id] = buf
        blobLock.unlock()
        return id
    }

    func blobBuffer(_ id: UInt64) -> BlobBuffer? {
        blobLock.lock()
        defer { blobLock.unlock() }
        return blobs[id]
    }

    func releaseBlob(_ id: UInt64) {
        blobLock.lock()
        blobs[id] = nil
        blobLock.unlock()
    }

    func releaseAllBlobs() {
        blobLock.lock()
        blobs.removeAll()
        blobLock.unlock()
    }

    // MARK: - ダイアログ

    /// メインスレッドで動く操作型プラグイン用。表示だけして、答えは待たない
    func dialogOnMain(message: String) {
        guard let st = state else { return }
        flushMain()
        st.pluginDialog = PluginDialog(kind: .message, title: pluginName, message: message)
    }

    /// Lua のスレッドで、メインスレッドにダイアログを出させて、答えが返るまで待つ。
    /// 停止ボタンが押されていたときは、出さずに nil を返す
    private func runDialogAndWait(build: @escaping (EditorState, @escaping (String?) -> Void) -> PluginDialog) -> String? {
        if state == nil { return nil }
        let sem = DispatchSemaphore(value: 0)
        var answer: String? = nil
        DispatchQueue.main.async { [weak self] in
            guard let me = self, let st = me.state, !me.cancel.isCancelled else {
                sem.signal()
                return
            }
            me.flushMain()
            let d = build(st) { r in
                answer = r
                sem.signal()
            }
            st.pluginDialog = d
        }
        sem.wait()
        return answer
    }

    /// GetUserInput: 文字を入力させる。キャンセルは nil
    func askInput(kind: PluginDialog.Kind = .input, message: String, defaultText: String) -> String? {
        let title = pluginName
        return runDialogAndWait { _, done in
            PluginDialog(kind: kind, title: title, message: message, defaultText: defaultText, completion: done)
        }
    }

    /// GetUserOption: 選択肢の一覧を出して、選んだ番号 (0 始まり) を返す。キャンセルは nil
    func askChoice(title msg: String, options: [String]) -> Int? {
        let title = pluginName
        let answer = runDialogAndWait { _, done in
            PluginDialog(kind: .choice, title: title, message: msg, options: options, completion: done)
        }
        if let s = answer, let i = Int(s) { return i }
        return nil
    }

    /// ReadBytesSelect: ファイルを1つ選ばせて、中身を返す (キャンセル・読めないときは nil)。
    /// fromPhotos = 「写真」アプリ (フォトライブラリ。画像だけ) / それ以外: 「ファイル」アプリ
    func pickBytes(fromPhotos: Bool) -> Data? {
        if state == nil { return nil }
        let sem = DispatchSemaphore(value: 0)
        var picked: Data? = nil
        DispatchQueue.main.async { [weak self] in
            guard let me = self, me.state != nil, !me.cancel.isCancelled else {
                sem.signal()
                return
            }
            me.flushMain()
            if fromPhotos {
                PluginPhotoPicker.present { data in
                    picked = data
                    sem.signal()
                }
            } else {
                PluginFilePicker.present(multiple: false, cancelled: {
                    sem.signal()
                }, completion: { urls in
                    if let u = urls.first {
                        let scoped = u.startAccessingSecurityScopedResource()
                        picked = try? Data(contentsOf: u)
                        if scoped { u.stopAccessingSecurityScopedResource() }
                    }
                    sem.signal()
                })
            }
        }
        while sem.wait(timeout: .now() + 0.1) == .timedOut {
            if cancel.isCancelled || state == nil {
                DispatchQueue.main.async {
                    if fromPhotos {
                        PluginPhotoPicker.cancelActive()
                    } else {
                        PluginFilePicker.cancelActive()
                    }
                }
                return nil
            }
        }
        guard let d = picked, d.count > 0, d.count <= 64 * 1024 * 1024 else { return nil }
        return d
    }

    /// ShowImagePreview: 画像のプレビュー画面を出して、答え ("長さ 分割数 しきい値 反転(0/1)") を返す。キャンセルは nil
    func askImagePreview(title msg: String, data: Data, length: Double, ticks: Int, threshold: Int, invert: Bool) -> String? {
        if data.count == 0 { return nil }
        let title = pluginName
        return runDialogAndWait { st, done in
            // レーンの比率でプレビューするための、1拍の高さ ÷ レーンの幅 (現在のズーム。設計画面 高さ 820pt・レーンの幅 837.6pt が基準)
            let vb = st.visibleBeats
            let aspect = (vb.isFinite && vb > 0) ? (820.0 / vb) / 837.6 : 0.85
            let params = PluginImageParams(length: length,
                                           ticks: ticks,
                                           threshold: threshold,
                                           invert: invert,
                                           beatAspect: aspect)
            return PluginDialog(kind: .imagePreview, title: title, message: msg,
                                imageData: data, imageParams: params, completion: done)
        }
    }

    /// DecodeImage: 画像を 幅 w x 高さ h に引き伸ばして、白黒 (0 = 黒 〜 255 = 白) の 1ピクセル 1バイトにする。
    /// 上の行から順に並ぶ。透明な所は白になる。写真の向き (EXIF) は直して読む。読めない画像は nil
    func decodeImage(_ data: Data, w: Int, h: Int) -> [UInt8]? {
        if w < 1 || h < 1 || w > 4096 || h > 65536 || w * h > 64_000_000 { return nil }
        // 読み込みと白黒化は、プレビュー画面 (PluginImagePreview.swift) と同じ関数。プレビューと結果がずれないようにしてある
        guard let img = PluginImageTools.load(data) else { return nil }
        return PluginImageTools.gray(img, w: w, h: h)
    }

    // MARK: - 動画の選択・デコード (ReadVideoSelect / DecodeVideoFrames)

    /// 動画 URL を登録してハンドルとメタ情報を返す (テストからも直接呼べる)。動画として読めなければ nil
    func registerVideoURL(_ url: URL, ownsFile: Bool) -> (id: UInt64, info: PluginVideoInfo)? {
        guard let info = PluginVideoTools.inspect(url: url) else {
            if ownsFile { try? FileManager.default.removeItem(at: url) }
            return nil
        }
        videoLock.lock()
        let id = nextVideoID
        nextVideoID &+= 1
        videos[id] = VideoEntry(url: url, info: info, ownsFile: ownsFile)
        videoLock.unlock()
        return (id, info)
    }

    func videoInfo(for id: UInt64) -> PluginVideoInfo? {
        videoLock.lock()
        defer { videoLock.unlock() }
        return videos[id]?.info
    }

    func releaseAllVideos() {
        videoLock.lock()
        let entries = Array(videos.values)
        videos.removeAll()
        videoLock.unlock()
        for e in entries where e.ownsFile {
            try? FileManager.default.removeItem(at: e.url)
        }
    }

    /// ReadVideoSelect: 「ファイル」アプリ (fromPhotos = false) か「写真」アプリ (true) から動画を 1 本選ぶ。
    func pickVideo(fromPhotos: Bool) -> (id: UInt64, info: PluginVideoInfo)? {
        let sem = DispatchSemaphore(value: 0)
        var pickedURL: URL? = nil
        var ownsPicked = false
        DispatchQueue.main.async {
            if fromPhotos {
                PluginVideoPhotoPicker.present { url in
                    pickedURL = url
                    ownsPicked = (url != nil)
                    sem.signal()
                }
            } else {
                PluginFilePicker.presentVideo(cancelled: {
                    sem.signal()
                }, completion: { urls in
                    if let src = urls.first {
                        let scoped = src.startAccessingSecurityScopedResource()
                        let ext = src.pathExtension.isEmpty ? "mov" : src.pathExtension
                        let dst = FileManager.default.temporaryDirectory
                            .appendingPathComponent("mse_plugin_video_\(UUID().uuidString).\(ext)")
                        if (try? FileManager.default.copyItem(at: src, to: dst)) != nil {
                            pickedURL = dst
                            ownsPicked = true
                        }
                        if scoped { src.stopAccessingSecurityScopedResource() }
                    }
                    sem.signal()
                })
            }
        }
        while sem.wait(timeout: .now() + 0.1) == .timedOut {
            if cancel.isCancelled || state == nil {
                DispatchQueue.main.async {
                    if fromPhotos {
                        PluginVideoPhotoPicker.cancelActive()
                    } else {
                        PluginFilePicker.cancelActive()
                    }
                }
                return nil
            }
        }
        guard let url = pickedURL else { return nil }
        return registerVideoURL(url, ownsFile: ownsPicked)
    }

    /// DecodeVideoFrames: 登録済み動画ハンドルからグレースケールフレーム列を切り出す
    func decodeVideoFrames(id: UInt64, w: Int, h: Int, fps: Double, startSec: Double, durationSec: Double) -> [[UInt8]]? {
        videoLock.lock()
        let entry = videos[id]
        videoLock.unlock()
        guard let e = entry else { return nil }
        return PluginVideoTools.decodeFrames(
            url: e.url,
            width: w,
            height: h,
            fps: fps,
            startSec: startSec,
            durationSec: durationSec,
            isCancelled: { [cancel] in cancel.isCancelled }
        )
    }

    // MARK: - 数値の変換

    func clampInt(_ v: Double, _ lo: Int, _ hi: Int) -> Int {
        if !v.isFinite { return lo }
        return Int(max(Double(lo), min(Double(hi), v.rounded())))
    }

    /// プラグインから来た [整数部, 分子, 分母] を Beat にする。
    /// 約分して分母を小さく保つ。極端に大きい値は 1/1048576 拍に丸める (Beat の計算で桁あふれしないように)
    static func makeBeat(_ m: Double, _ n: Double, _ d: Double) -> Beat {
        guard m.isFinite, n.isFinite, d.isFinite, d >= 1 else { return Beat.zero }
        if d > 4_194_304 || abs(m) > 100_000 || abs(n) > 4_000_000_000 {
            let v = max(-100_000.0, min(100_000.0, m + n / d))
            return reduced(Int((v * 1_048_576.0).rounded()), 1_048_576)
        }
        let mi = Int(m.rounded(.towardZero))
        let ni = Int(n.rounded(.towardZero))
        let di = Int(d.rounded(.towardZero))
        return reduced(mi * di + ni, di)
    }

    private static func reduced(_ t: Int, _ d: Int) -> Beat {
        let g = gcdInt(t, d)
        return Beat.ticks(t / g, den: d / g)
    }
}
