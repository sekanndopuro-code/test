import Foundation
import Observation
import UIKit
import ImageIO
import CryptoKit

/// 自動保存の状態 (従来の生文字列比較 `saveStatus != "保存済み"` を型安全な enum へ置換)。
enum SaveState: Equatable, Sendable {
    case saved
    case pending
    case conflict
    case localOnly
    case failed

    var label: String {
        switch self {
        case .saved:     return "保存済み"
        case .pending:   return "未保存…"
        case .conflict:  return "外部で変更あり(上書きせず)"
        case .localOnly: return "元ファイルに書込不可(アプリ内に保存)"
        case .failed:    return "保存失敗"
        }
    }

    var hasUnsavedChanges: Bool {
        self != .saved
    }
}

/// 譜面データ・時間テーブル・ノーツ索引・Undo/Redo 履歴・自動保存・外部変更検知を担当するストア。
/// `mutate(recordUndo:_:)` トランザクションにより、複数編集やネスト編集でも
/// Undo 記録・TimeMap 再構築・NoteIndex 無効化・自動保存予約を 1 回に集約する。
@Observable
final class ChartDocument {
    // MARK: 監視対象プロパティ
    var chart: ChartData
    private(set) var timeMap: TimeMap
    private(set) var revision: Int = 0
    private(set) var undoCount: Int = 0
    private(set) var redoCount: Int = 0
    var saveState: SaveState = .saved
    /// Malody など外部アプリが元ファイルを書き換えたとき true (確認ダイアログを表示)
    var diskConflict: Bool = false
    /// 背景画像の URL (RAM に生データを常駐させずディスク参照のみ保持)
    var bgURL: URL?
    var bgFileName: String
    var bgImage: UIImage?

    // MARK: 変更通知不要の内部状態
    @ObservationIgnored let mcURL: URL
    @ObservationIgnored let mcName: String
    @ObservationIgnored let oggURL: URL?
    @ObservationIgnored let oggFileName: String
    @ObservationIgnored let baseline: DiskBaseline
    @ObservationIgnored private var history = UndoHistory<ChartSnapshot>()
    @ObservationIgnored private var savedHistoryStack: [UndoHistory<ChartSnapshot>] = []
    /// トレースモード中など、一時的な盤面状態を .mc へ自動保存したくない間 true
    @ObservationIgnored var suppressAutoSave: Bool = false

    @ObservationIgnored private var noteIndexCache = NoteIndex()
    @ObservationIgnored private var noteIndexRevision = -1
    @ObservationIgnored private var memoID: NoteID = 0
    @ObservationIgnored private var memoPos = -1

    @ObservationIgnored private var totalCache = 1.0
    @ObservationIgnored private var minCache = 0.0
    @ObservationIgnored private var ignoredCache = 0
    @ObservationIgnored private var totalDirty = true

    @ObservationIgnored private var densityRatios: [Double] = []
    @ObservationIgnored private var densityDirty = true
    @ObservationIgnored private var densityTotal = -1.0

    @ObservationIgnored private var mutationDepth = 0
    @ObservationIgnored private var mutationDirty = false
    @ObservationIgnored private var mutationUndoPushed = false

    @ObservationIgnored private static let saveQueue = DispatchQueue(label: "malody.save", qos: .utility)
    @ObservationIgnored private var saveWork: DispatchWorkItem?
    @ObservationIgnored private var saveGeneration = 0
    @ObservationIgnored private var memoryWarningObserver: NSObjectProtocol?

    /// 曲の長さ計算に使う音源尺 (秒)。EditorState 初期化時に設定
    @ObservationIgnored var songDuration: Double = 0
    /// 曲の長さクランプ設定の参照 (EditorSettings.clampToSongLength)
    @ObservationIgnored var clampToSongLengthProvider: () -> Bool = { true }
    /// スナップショット保存時の選択ノーツ ID を問い合わせるクロージャ
    @ObservationIgnored var selectedIDsProvider: () -> Set<NoteID> = { [] }
    /// スナップショット保存時の Order 選択ノーツ ID 列を問い合わせるクロージャ
    @ObservationIgnored var orderIDsProvider: () -> [NoteID] = { [] }
    /// スナップショット・保存時のレイヤー状態を問い合わせるクロージャ
    @ObservationIgnored var layerStateProvider: () -> (hasLayer2: Bool, activeLayer: Int) = { (false, 1) }
    /// スナップショット保存時のトレースレイヤー状態を問い合わせるクロージャ
    @ObservationIgnored var traceLayerStateProvider: () -> (hosts: [TraceHostEntry], traceSlides: [Note]) = { ([], []) }
    /// 保存・エクスポート時に本家互換コンパイルを行うためのスナップショットを問い合わせるクロージャ
    @ObservationIgnored var traceLayerCompileProvider: () -> TraceLayerCompileSnapshot? = { nil }
    /// 直前の undo()/redo() で復元されたスナップショットに記録されていた選択 ID
    @ObservationIgnored private(set) var lastRestoredSelectedIDs: Set<NoteID> = []
    /// 直前の undo()/redo() で復元されたスナップショットに記録されていた Order 選択 ID 列
    @ObservationIgnored private(set) var lastRestoredOrderIDs: [NoteID] = []
    /// 直前の undo()/redo() で復元されたレイヤー状態
    @ObservationIgnored private(set) var lastRestoredLayerState: (hasLayer2: Bool, activeLayer: Int)? = nil
    /// 直前の undo()/redo() で復元されたトレースレイヤー状態
    @ObservationIgnored private(set) var lastRestoredTraceLayerState: (hosts: [TraceHostEntry], traceSlides: [Note])? = nil
    /// 直前の undo()/redo() 適用直前に盤面へ存在していたノーツ ID 集合
    @ObservationIgnored private(set) var lastBeforeUndoRedoNoteIDs: Set<NoteID> = []
    /// 譜面変更確定時に EditorState へ通知 (選択掃除・キー音ダーティ・先読み予約等)
    @ObservationIgnored var onChartDidChange: (() -> Void)?
    /// 外部変更により保存を止めたときに EditorState へ通知 (トースト表示等)
    @ObservationIgnored var onConflictDetected: (() -> Void)?

    var saveStatus: String { saveState.label }
    var hasUnsavedChanges: Bool { saveState.hasUnsavedChanges }

    init(
        chart: ChartData,
        mcURL: URL,
        mcName: String,
        songDuration: Double = 0,
        oggURL: URL? = nil,
        oggFileName: String = "",
        bgURL: URL? = nil,
        bgFileName: String = "",
        bgImage: UIImage? = nil,
        baselineDigest: SHA256Digest? = nil
    ) {
        var c = chart
        c.times.sort { $0.beat < $1.beat }
        self.chart = c
        self.timeMap = TimeMap(c.times)
        self.mcURL = mcURL
        self.mcName = mcName
        self.songDuration = songDuration
        self.oggURL = oggURL
        self.oggFileName = oggFileName
        self.bgURL = bgURL
        self.bgFileName = bgFileName
        self.bgImage = bgImage
        self.baseline = DiskBaseline(digest: baselineDigest)
        if baselineDigest == nil, let d = try? Data(contentsOf: mcURL) {
            self.baseline.set(data: d)
        }
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleMemoryWarning()
        }
    }

    deinit {
        saveWork?.cancel()
        if let obs = memoryWarningObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    /// メモリ警告時に Redo 履歴を破棄し Undo 履歴を最小限へ圧縮する
    func handleMemoryWarning() {
        history.trimForMemoryWarning()
        undoCount = history.undoCount
        redoCount = history.redoCount
    }

    // MARK: - バッチ編集トランザクション

    /// 複数の譜面編集処理 (`mutate` を呼ぶヘルパー群など) を 1 つの Undo / 保存トランザクションにまとめる。
    /// ネストして呼ばれても最外層の終了時に 1 回だけ `commitChartChange()` を実行し、
    /// 変更が無ければ積んだ Undo も自動で取り消す。
    @discardableResult
    func batch<T>(recordUndo: Bool = true, _ body: () -> T) -> T {
        let isOuter = (mutationDepth == 0)
        if isOuter {
            mutationDirty = false
            mutationUndoPushed = false
            if recordUndo {
                pushUndo()
                mutationUndoPushed = true
            }
        }
        mutationDepth += 1
        let result = body()
        mutationDepth -= 1

        if isOuter {
            if mutationDirty {
                commitChartChange()
            } else if mutationUndoPushed {
                dropLastUndo()
            }
            mutationDirty = false
            mutationUndoPushed = false
        }
        return result
    }

    /// 譜面を編集するトランザクション (`body` が `true` を返したときだけ変更ありとみなす)。
    /// `batch` の内側から複数回呼んでも `&chart` の排他アクセスが競合せず、最外層で 1 回だけ確定される。
    @discardableResult
    func mutate(recordUndo: Bool = true, _ body: (inout ChartData) -> Bool) -> Bool {
        batch(recordUndo: recordUndo) {
            let changed = body(&chart)
            if changed { mutationDirty = true }
            return changed
        }
    }

    /// `chart.notes` をインプレースで一括更新する (ドラッグ移動・幅変更・反転などの高頻度編集用)。
    /// `EditorState.chart` の computed `{ get set }` 経由で 1 要素ごとに代入すると
    /// 毎回 `notes` 配列全体の Copy-on-Write コピーと `@Observable` 通知が走るため、
    /// `ChartDocument` 側で直接 `&chart.notes` を渡して 1 回の更新に集約する。
    func mutateNotesInPlace(_ body: (inout [Note]) -> Void) {
        body(&chart.notes)
    }

    /// 譜面の変更を確定する (TimeMap 再構築・総尺無効化・リビジョン更新・コールバック通知・自動保存予約)
    func commitChartChange() {
        noteIndexRevision = -1
        memoPos = -1
        timeMap = TimeMap(chart.times)
        recomputeTotal()
        revision &+= 1
        onChartDidChange?()
        scheduleSave()
    }

    // MARK: - Undo / Redo

    private func makeCurrentSnapshot() -> ChartSnapshot {
        let ls = layerStateProvider()
        let tl = traceLayerStateProvider()
        return ChartSnapshot(
            notes: chart.notes,
            times: chart.times,
            effects: chart.effects,
            selectedIDs: selectedIDsProvider(),
            orderIDs: orderIDsProvider(),
            hasLayer2: ls.hasLayer2,
            activeLayer: ls.activeLayer,
            traceHosts: tl.hosts,
            traceSlides: tl.traceSlides
        )
    }

    func pushUndo() {
        let snap = makeCurrentSnapshot()
        history.push(snap, estimatedBytes: snap.estimatedBytes)
        undoCount = history.undoCount
        redoCount = history.redoCount
    }

    /// 直前の pushUndo を取り消す (結局動かさなかった移動など、何も変わっていないときに使う)
    func dropLastUndo() {
        history.dropLast()
        undoCount = history.undoCount
        redoCount = history.redoCount
    }

    @discardableResult
    func undo() -> Bool {
        let cur = makeCurrentSnapshot()
        guard let s = history.undo(current: cur, currentBytes: cur.estimatedBytes) else { return false }
        lastBeforeUndoRedoNoteIDs = Set(chart.notes.map(\.id))
        chart.notes = s.notes
        chart.times = s.times
        chart.effects = s.effects
        lastRestoredSelectedIDs = s.selectedIDs
        lastRestoredOrderIDs = s.orderIDs
        lastRestoredLayerState = (s.hasLayer2, s.activeLayer)
        lastRestoredTraceLayerState = (s.traceHosts, s.traceSlides)
        undoCount = history.undoCount
        redoCount = history.redoCount
        commitChartChange()
        lastRestoredSelectedIDs = []
        lastRestoredOrderIDs = []
        lastRestoredLayerState = nil
        lastRestoredTraceLayerState = nil
        lastBeforeUndoRedoNoteIDs = []
        return true
    }

    @discardableResult
    func redo() -> Bool {
        let cur = makeCurrentSnapshot()
        guard let s = history.redo(current: cur, currentBytes: cur.estimatedBytes) else { return false }
        lastBeforeUndoRedoNoteIDs = Set(chart.notes.map(\.id))
        chart.notes = s.notes
        chart.times = s.times
        chart.effects = s.effects
        lastRestoredSelectedIDs = s.selectedIDs
        lastRestoredOrderIDs = s.orderIDs
        lastRestoredLayerState = (s.hasLayer2, s.activeLayer)
        lastRestoredTraceLayerState = (s.traceHosts, s.traceSlides)
        undoCount = history.undoCount
        redoCount = history.redoCount
        commitChartChange()
        lastRestoredSelectedIDs = []
        lastRestoredOrderIDs = []
        lastRestoredLayerState = nil
        lastRestoredTraceLayerState = nil
        lastBeforeUndoRedoNoteIDs = []
        return true
    }

    func clearHistory() {
        history.removeAll()
        undoCount = 0
        redoCount = 0
    }

    /// 現在の譜面・選択状態のスナップショットを返す
    func makeSnapshot() -> ChartSnapshot {
        makeCurrentSnapshot()
    }

    /// モード専用の独立した Undo/Redo 履歴へ一時切替する（元の履歴は退避）
    func beginScopedHistory() {
        savedHistoryStack.append(history)
        history = UndoHistory<ChartSnapshot>()
        undoCount = 0
        redoCount = 0
    }

    /// モード専用の Undo/Redo 履歴を破棄し、元の履歴へ復帰する。
    /// `changed == true` かつ `entrySnapshot` がある場合は、モード開始前の状態を 1 回分の Undo として積む。
    func endScopedHistory(entrySnapshot: ChartSnapshot?, changed: Bool) {
        if let prev = savedHistoryStack.popLast() {
            history = prev
        }
        if changed, let entrySnapshot {
            history.push(entrySnapshot, estimatedBytes: entrySnapshot.estimatedBytes)
        }
        undoCount = history.undoCount
        redoCount = history.redoCount
    }

    // MARK: - 曲の長さ・シークバー密度

    var totalSec: Double {
        if totalDirty { computeTotal() }
        return totalCache
    }

    var minSec: Double {
        if totalDirty { computeTotal() }
        return minCache
    }

    var ignoredBeatCount: Int {
        if totalDirty { computeTotal() }
        return ignoredCache
    }

    var maxBeat: Double {
        max(1, timeMap.beat(atSec: totalSec))
    }

    func recomputeTotal() {
        totalDirty = true
        densityDirty = true
    }

    private func computeTotal() {
        totalDirty = false
        let clamp = clampToSongLengthProvider()
        let audioSec = songDuration + Double(chart.offsetMs) / 1000.0
        let limitSec = audioSec > 1 ? audioSec + 60.0 : 3.0 * 3600.0
        let limitBeat = clamp ? timeMap.beat(atSec: limitSec) : Double.infinity
        var first = 0.0
        var last = 0.0
        var ignored = 0
        for n in chart.notes {
            let s = n.beat.value
            if s.isFinite && abs(s) <= limitBeat {
                if s < first { first = s }
                if s > last { last = s }
            } else {
                ignored += 1
                continue
            }
            for g in n.segs {
                let b = s + g.beat.value
                if b.isFinite && abs(b) <= limitBeat {
                    if b < first { first = b }
                    if b > last { last = b }
                } else {
                    ignored += 1
                }
            }
        }
        if let ts = traceLayerCompileProvider(), !ts.traceSlides.isEmpty {
            for n in ts.traceSlides {
                let s = n.beat.value
                if s.isFinite && abs(s) <= limitBeat {
                    if s < first { first = s }
                    if s > last { last = s }
                }
                for g in n.segs {
                    let b = s + g.beat.value
                    if b.isFinite && abs(b) <= limitBeat {
                        if b < first { first = b }
                        if b > last { last = b }
                    }
                }
            }
        }
        for e in chart.effects {
            let b = e.beat.value
            if b.isFinite && abs(b) <= limitBeat && b < first {
                first = b
            }
        }
        ignoredCache = ignored
        let noteSec = timeMap.sec(atBeat: last) + 2.0
        totalCache = max(audioSec, noteSec, 1.0)
        minCache = min(0.0, timeMap.sec(atBeat: first))
    }

    func seekDensityRatios() -> [Double] {
        let clamp = clampToSongLengthProvider()
        if densityDirty || densityTotal != totalSec || densityRatios.isEmpty {
            let counts = SeekDensity.counts(notes: chart.notes, timeMap: timeMap, totalSec: totalSec,
                                            clampOutside: !clamp)
            densityRatios = SeekDensity.ratios(counts)
            densityTotal = totalSec
            densityDirty = false
        }
        return densityRatios
    }

    // MARK: - ノーツ索引 (NoteIndex)

    private var currentNoteIndex: NoteIndex {
        let rev = chart.notesRevision
        if rev != noteIndexRevision {
            noteIndexCache = NoteIndex()
            noteIndexRevision = rev
        }
        return noteIndexCache
    }

    func resetNoteMemo() {
        memoPos = -1
    }

    func indexOfNote(id: NoteID) -> Int? {
        let ns = chart.notes
        if memoPos >= 0, memoPos < ns.count, memoID == id, ns[memoPos].id == id { return memoPos }
        guard let p = currentNoteIndex.position(ofID: id, in: ns) else { return nil }
        memoID = id
        memoPos = p
        return p
    }

    func notesOverlapping(lo: Double, hi: Double) -> [Int] {
        currentNoteIndex.indices(lo: lo, hi: hi, in: chart.notes)
    }

    func isNoteSegMonotone(at index: Int) -> Bool {
        currentNoteIndex.isSegBeatMonotone(at: index, in: chart.notes)
    }

    // MARK: - 保存・外部変更検知

    func scheduleSave() {
        if suppressAutoSave { return }
        saveState = .pending
        saveGeneration &+= 1
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.saveInBackground() }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: w)
    }

    func cancelScheduledSave() {
        saveWork?.cancel()
        saveGeneration += 1
    }

    func saveInBackground() {
        if suppressAutoSave { return }
        saveWork?.cancel()
        saveGeneration += 1
        let gen = saveGeneration
        let snapshot = chart
        let name = mcName
        let url = mcURL
        let base = baseline
        let ls = layerStateProvider()
        let ts = traceLayerCompileProvider()
        Self.saveQueue.async { [weak self] in
            let r = Self.writeChart(snapshot, name: name, url: url, baseline: base, layerState: ls, traceSnapshot: ts)
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard self.saveGeneration == gen else { return }
                if r.conflict { self.onConflictDetected?() }
                self.saveState = r.state
            }
        }
    }

    func saveNow(force: Bool = false) {
        saveWork?.cancel()
        if !force && !saveState.hasUnsavedChanges { return }
        saveGeneration += 1
        let snapshot = chart
        let name = mcName
        let url = mcURL
        let base = baseline
        let ls = layerStateProvider()
        let ts = traceLayerCompileProvider()
        let r = Self.saveQueue.sync { Self.writeChart(snapshot, name: name, url: url, baseline: base, layerState: ls, traceSnapshot: ts) }
        saveState = r.state
        if r.conflict { onConflictDetected?() }
    }

    /// バックグラウンド／非アクティブ移行時のフラッシュ。
    /// 未保存変更があるとき (`.pending`) のみ `beginBackgroundTask` 付きで非同期保存し、
    /// 無変更ファイルへの不要な上書きとメインスレッドの同期ブロックを防ぐ。
    func flushForBackground() {
        saveWork?.cancel()
        guard saveState == .pending else { return }
        saveGeneration += 1
        let gen = saveGeneration
        let snapshot = chart
        let name = mcName
        let url = mcURL
        let base = baseline
        let ls = layerStateProvider()
        let ts = traceLayerCompileProvider()

        var bgTaskID: UIBackgroundTaskIdentifier = .invalid
        let finishTask = {
            if bgTaskID != .invalid {
                let id = bgTaskID
                bgTaskID = .invalid
                UIApplication.shared.endBackgroundTask(id)
            }
        }
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "MalodyChartSave") {
            finishTask()
        }

        Self.saveQueue.async { [weak self] in
            let r = Self.writeChart(snapshot, name: name, url: url, baseline: base, layerState: ls, traceSnapshot: ts)
            DispatchQueue.main.async {
                defer { finishTask() }
                guard let self = self else { return }
                guard self.saveGeneration == gen else { return }
                if r.conflict { self.onConflictDetected?() }
                self.saveState = r.state
            }
        }
    }

    /// 外部変更チェックを保存キュー上で実行する (NSFileCoordinator 経由)
    func checkExternalChange(onChanged: @escaping (Data) -> Void) {
        let url = mcURL
        let base = baseline
        Self.saveQueue.async {
            guard let now = try? Self.coordinatedRead(from: url), base.hasConflict(with: now) else { return }
            DispatchQueue.main.async { onChanged(now) }
        }
    }

    /// 外部ファイルを保存キュー上で NSFileCoordinator 経由読み込みする (競合解決用)
    func readExternalChartDataAsync(completion: @escaping (Data?) -> Void) {
        let url = mcURL
        Self.saveQueue.async {
            let data = try? Self.coordinatedRead(from: url)
            DispatchQueue.main.async { completion(data) }
        }
    }

    /// ディスクから読み直した ChartData を反映する
    func applyReloadedChart(_ loaded: ChartData, rawData: Data) {
        saveWork?.cancel()
        saveGeneration += 1
        var c = loaded
        c.times.sort { $0.beat < $1.beat }
        c.notesRevision = chart.notesRevision &+ 1
        memoPos = -1
        chart = c
        timeMap = TimeMap(c.times)
        revision &+= 1
        clearHistory()
        baseline.set(data: rawData)
        saveState = .saved
        diskConflict = false
        recomputeTotal()
    }

    /// 外部競合時に Malody 側の内容を控え保存してからベースラインを更新する
    func backupMalodyCopyAndAcceptCurrentDisk() {
        let url = mcURL
        let name = mcName
        let base = baseline
        Self.saveQueue.sync {
            if let d = try? Self.coordinatedRead(from: url) {
                try? d.write(to: Self.appFolder().appendingPathComponent(Self.copyName(name, "malody")), options: .atomic)
                base.set(data: d)
            }
        }
    }

    /// エディタ側の現在内容を控え保存する
    func backupEditorCopy(_ customChart: ChartData? = nil) {
        let target = customChart ?? chart
        if let mine = try? target.serialized() {
            try? mine.write(to: Self.appFolder().appendingPathComponent(Self.copyName(mcName, "editor")), options: .atomic)
        }
    }

    /// 譜面を保存しつつ、同じシリアライズ済みデータで .mcz パッケージを非同期構築する
    @MainActor
    func exportPackageAsync() async throws -> URL {
        saveWork?.cancel()
        saveGeneration += 1
        let gen = saveGeneration
        let snapshot = chart
        let name = mcName
        let url = mcURL
        let base = baseline
        let ls = layerStateProvider()
        let ts = traceLayerCompileProvider()
        let audioURL = oggURL
        let audioName = snapshot.soundFile.isEmpty ? oggFileName : snapshot.soundFile
        let imageURL = bgURL
        let bgMeta = snapshot.metaString(["background"])
        let imageName = bgMeta.isEmpty ? bgFileName : bgMeta
        let title = snapshot.metaString(["song", "title"])

        let result = try await Task.detached(priority: .userInitiated) {
            () throws -> (url: URL, state: SaveState, conflict: Bool) in
            let (outputChart, compileResult) = Self.resolveCompiledChart(baseChart: snapshot, traceSnapshot: ts)
            let mcData = try outputChart.serialized()
            let saveResult = Self.saveQueue.sync {
                let r = Self.writeSerializedChart(mcData, name: name, url: url, baseline: base)
                if r.state == .saved {
                    Self.persistLayerSidecar(chart: outputChart, serializedMCData: mcData, url: url, layerState: ls)
                    Self.persistTraceLayerSidecar(
                        compiledChart: outputChart,
                        compileResult: compileResult,
                        serializedMCData: mcData,
                        url: url,
                        traceSnapshot: ts
                    )
                } else if r.state == .localOnly {
                    let backupURL = Self.backupFolder(for: url, baseDir: Self.appFolder()).appendingPathComponent(name)
                    Self.persistLayerSidecar(chart: outputChart, serializedMCData: mcData, url: backupURL, layerState: ls)
                    Self.persistTraceLayerSidecar(
                        compiledChart: outputChart,
                        compileResult: compileResult,
                        serializedMCData: mcData,
                        url: backupURL,
                        traceSnapshot: ts
                    )
                }
                return r
            }
            let mczURL = try Self.buildPackage(
                mcData: mcData,
                mcName: name,
                oggURL: audioURL,
                oggFileName: audioName,
                bgURL: imageURL,
                bgFileName: imageName,
                chartTitle: title
            )
            return (mczURL, saveResult.state, saveResult.conflict)
        }.value

        if saveGeneration == gen {
            saveState = result.state
            if result.conflict { onConflictDetected?() }
        }
        return result.url
    }

    // MARK: - 静的 I/O ヘルパー

    /// レイヤー作成・切替・統合など `.mc` 自体を書き換えない操作時に補助ファイルだけ保存する
    func saveLayers(hasLayer2: Bool, activeLayer: Int, sync: Bool = false) {
        let snapshot = chart
        let url = mcURL
        let ls = (hasLayer2: hasLayer2, activeLayer: activeLayer)
        let ts = traceLayerCompileProvider()
        let work = {
            let (outputChart, _) = Self.resolveCompiledChart(baseChart: snapshot, traceSnapshot: ts)
            Self.persistLayerSidecar(chart: outputChart, serializedMCData: nil, url: url, layerState: ls)
        }
        if sync {
            Self.saveQueue.sync(execute: work)
        } else {
            Self.saveQueue.async(execute: work)
        }
    }

    /// キューに積まれている非同期のレイヤーサイドカー保存完了を待つ (エディタ終了時用)
    func flushLayerSaves() {
        Self.saveQueue.sync {}
    }

    private static func persistLayerSidecar(
        chart: ChartData,
        serializedMCData: Data?,
        url: URL,
        layerState: (hasLayer2: Bool, activeLayer: Int)
    ) {
        if layerState.hasLayer2 {
            let store = LayerPersistence.makeStoreData(
                from: chart,
                serializedMCData: serializedMCData,
                hasLayer2: true,
                activeLayer: layerState.activeLayer
            )
            LayerPersistence.save(store, for: url)
        } else {
            LayerPersistence.delete(for: url)
        }
    }

    private static func resolveCompiledChart(
        baseChart: ChartData,
        traceSnapshot: TraceLayerCompileSnapshot?
    ) -> (ChartData, TraceLayerCompiler.CompileResult?) {
        guard let ts = traceSnapshot, !ts.hosts.isEmpty else {
            return (baseChart, nil)
        }
        let sourceBase = ts.baseChartOverride ?? baseChart
        let res = TraceLayerCompiler.compile(
            baseChart: sourceBase,
            hosts: ts.hosts,
            traceSlides: ts.traceSlides
        )
        return (res.chart, res)
    }

    private static func persistTraceLayerSidecar(
        compiledChart: ChartData,
        compileResult: TraceLayerCompiler.CompileResult?,
        serializedMCData: Data?,
        url: URL,
        traceSnapshot: TraceLayerCompileSnapshot?
    ) {
        guard let ts = traceSnapshot, !ts.isEmpty else {
            TraceLayerPersistence.delete(for: url)
            return
        }
        let dummyResult = compileResult ?? TraceLayerCompiler.CompileResult(
            chart: compiledChart,
            warnings: [],
            hostOutputNoteIDs: ts.hosts.map(\.noteID),
            compiledHostCount: 0,
            openingWipeNoteID: nil,
            managedEffects: [],
            totalCompiledSegments: 0,
            uncompiledTraceCount: 0
        )
        let store = TraceLayerPersistence.makeStoreData(
            hosts: ts.hosts,
            traceSlides: ts.traceSlides,
            compiledChart: compiledChart,
            compileResult: dummyResult,
            serializedMCData: serializedMCData
        )
        TraceLayerPersistence.save(store, for: url)
    }

    private static func writeChart(
        _ chart: ChartData,
        name: String,
        url: URL,
        baseline: DiskBaseline,
        layerState: (hasLayer2: Bool, activeLayer: Int) = (false, 1),
        traceSnapshot: TraceLayerCompileSnapshot? = nil
    ) -> (state: SaveState, conflict: Bool) {
        do {
            let (outputChart, compileResult) = resolveCompiledChart(baseChart: chart, traceSnapshot: traceSnapshot)
            let data = try outputChart.serialized()
            let r = writeSerializedChart(data, name: name, url: url, baseline: baseline)
            if r.state == .saved {
                persistLayerSidecar(chart: outputChart, serializedMCData: data, url: url, layerState: layerState)
                persistTraceLayerSidecar(
                    compiledChart: outputChart,
                    compileResult: compileResult,
                    serializedMCData: data,
                    url: url,
                    traceSnapshot: traceSnapshot
                )
            } else if r.state == .localOnly {
                let backupURL = backupFolder(for: url, baseDir: appFolder()).appendingPathComponent(name)
                persistLayerSidecar(chart: outputChart, serializedMCData: data, url: backupURL, layerState: layerState)
                persistTraceLayerSidecar(
                    compiledChart: outputChart,
                    compileResult: compileResult,
                    serializedMCData: data,
                    url: backupURL,
                    traceSnapshot: traceSnapshot
                )
            }
            return r
        } catch {
            return (.failed, false)
        }
    }

    /// Open-in-Place の外部ファイルや iCloud Drive と競合しないよう `NSFileCoordinator` 経由で読み込む。
    /// デッドロック防止のため、必ずメインスレッド以外 (`saveQueue` や `Task.detached`) から呼ぶこと。
    static func coordinatedRead(from url: URL, options: Data.ReadingOptions = []) throws -> Data {
        var coordError: NSError?
        var readResult: Result<Data, Error>?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordError) { readURL in
            readResult = Result { try Data(contentsOf: readURL, options: options) }
        }
        if let coordError = coordError { throw coordError }
        guard let readResult = readResult else {
            throw CocoaError(.fileReadUnknown)
        }
        return try readResult.get()
    }

    /// Open-in-Place の外部ファイルや iCloud Drive と競合しないよう `NSFileCoordinator` 経由で書き込む。
    /// デッドロック防止のため、必ずメインスレッド以外 (`saveQueue`) から呼ぶこと。
    static func coordinatedWrite(_ data: Data, to url: URL) throws {
        var coordError: NSError?
        var writeError: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordError) { writeURL in
            do {
                try data.write(to: writeURL, options: .atomic)
            } catch {
                writeError = error
            }
        }
        if let coordError = coordError { throw coordError }
        if let writeError = writeError { throw writeError }
    }

    private static func backupFolder(for url: URL, baseDir: URL) -> URL {
        let key = url.standardizedFileURL.path
        let digest = SHA256.hash(data: Data(key.utf8))
        let prefix = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return baseDir
            .appendingPathComponent("Backups", isDirectory: true)
            .appendingPathComponent(prefix, isDirectory: true)
    }

    static func writeSerializedChart(_ data: Data, name: String, url: URL, baseline: DiskBaseline, localDir: URL? = nil) -> (state: SaveState, conflict: Bool) {
        let dir = localDir ?? appFolder()
        // 外部競合チェックをローカル控え書き込みより先に行い、appFolder() 直下の元ファイルを自己上書きしないようにする
        if let now = try? coordinatedRead(from: url), baseline.hasConflict(with: now) {
            try? data.write(to: dir.appendingPathComponent(copyName(name, "editor")), options: .atomic)
            return (.conflict, true)
        }
        let localSaved: Bool
        let baseExists = (localDir == nil) || FileManager.default.fileExists(atPath: dir.path)
        if baseExists {
            let backupDir = backupFolder(for: url, baseDir: dir)
            do {
                try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
                try data.write(to: backupDir.appendingPathComponent(name), options: .atomic)
                localSaved = true
            } catch {
                localSaved = false
            }
        } else {
            localSaved = false
        }
        do {
            try coordinatedWrite(data, to: url)
            baseline.set(data: data)
            return (.saved, false)
        } catch {
            return (localSaved ? .localOnly : .failed, false)
        }
    }

    static func appFolder() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("MalodySlideEditor", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func copyName(_ name: String, _ tag: String) -> String {
        let base = (name as NSString).deletingPathExtension
        return "\(base.isEmpty ? "chart" : base)_\(tag)_copy.mc"
    }

    static func buildPackage(
        mcData: Data,
        mcName: String,
        oggURL: URL?,
        oggFileName: String,
        bgURL: URL?,
        bgFileName: String,
        chartTitle: String,
        outputDirectory: URL = FileManager.default.temporaryDirectory
    ) throws -> URL {
        func sanitizeEntryName(_ raw: String, fallback: String) -> String {
            let last = (raw as NSString).lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if last.isEmpty || last == "." || last == ".." { return fallback }
            return last
        }
        func readMediaData(from u: URL) throws -> Data {
            let scoped = u.startAccessingSecurityScopedResource()
            defer { if scoped { u.stopAccessingSecurityScopedResource() } }
            return try Data(contentsOf: u, options: .mappedIfSafe)
        }

        var zip = ZipWriter()
        let safeMcName = sanitizeEntryName(mcName, fallback: "chart.mc")
        let base = (safeMcName as NSString).deletingPathExtension
        let folder = base.isEmpty ? "chart" : base
        var addedNames: Set<String> = []
        try zip.addChecked(name: "\(folder)/\(safeMcName)", data: mcData, compress: true)
        addedNames.insert(safeMcName.lowercased())

        if let ou = oggURL, !oggFileName.isEmpty {
            let safeOgg = sanitizeEntryName(oggFileName, fallback: "music.ogg")
            if !addedNames.contains(safeOgg.lowercased()) {
                let od = try readMediaData(from: ou)
                try zip.addChecked(name: "\(folder)/\(safeOgg)", data: od, compress: false)
                addedNames.insert(safeOgg.lowercased())
            }
        }
        if let bu = bgURL, !bgFileName.isEmpty {
            let safeBg = sanitizeEntryName(bgFileName, fallback: "bg.png")
            if !addedNames.contains(safeBg.lowercased()) {
                let bd = try readMediaData(from: bu)
                try zip.addChecked(name: "\(folder)/\(safeBg)", data: bd, compress: false)
                addedNames.insert(safeBg.lowercased())
            }
        }
        let title = chartTitle.isEmpty ? folder : chartTitle
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let safe = title.components(separatedBy: bad).joined(separator: "_")
        let url = outputDirectory.appendingPathComponent("\(safe).mcz")
        try zip.finishChecked().write(to: url, options: .atomic)
        return url
    }
}
