import Foundation

// MARK: - トレースレイヤー (Trace Slide Layer)
//
// 本家 Malody Slide モード (mode 7) 互換の飾りスライド（トレーススライド）を
// 通常譜面と分離したまま非破壊で編集・自動コンパイルする機能。
//
// ・Normal タブ:
//   - 盤面 (`document.chart`) には通常ノーツ＋元の短いホストスライドだけを保持し、軽量・見やすく保つ。
//   - ホストスライドは選択（Unset Trace Host 用）のみ許可し、移動・削除・幅変更・seg編集等はロックする。
// ・Trace タブ:
//   - 通常ノーツ（元ホスト含む）を半透明ロックし、バラバラのトレーススライドを通常ツールで直接編集する。
//   - 独立 Undo 履歴 (`beginScopedHistory`) を使い、Normal へ戻る際に 1 回分の Undo へまとめる。
// ・FX 表示 / TestPlay / .mc 保存 / .mcz 書き出し:
//   - 常に `TraceLayerCompiler.compile` で本家互換の合体ホスト＋jump ペア＋開幕ワイプ栓を生成して出力する。

extension EditorState {
    var traceLayerActive: Bool {
        get { tools.traceLayerActive }
        set { tools.traceLayerActive = newValue }
    }

    var traceHosts: [TraceHostEntry] {
        get { tools.traceHosts }
        set { tools.traceHosts = newValue }
    }

    var traceSlides: [Note] {
        get { tools.traceSlides }
        set { tools.traceSlides = newValue }
    }

    var hasTraceHosts: Bool {
        !tools.traceHosts.isEmpty
    }

    /// 登録済みホストスライドの NoteID 集合
    var traceHostNoteIDs: Set<NoteID> {
        Set(tools.traceHosts.map(\.noteID))
    }

    /// 指定 NoteID がトレースホストとして登録されているか
    func isTraceHost(_ id: NoteID) -> Bool {
        tools.traceHosts.contains { $0.noteID == id }
    }

    /// 現在の編集中のトレーススライド本数（切替バーのバッジ表示用）
    var currentTraceSlideCount: Int {
        if tools.traceLayerActive {
            let normalIDs = tools.traceTabNormalNoteIDs
            var count = 0
            for n in document.chart.notes where !normalIDs.contains(n.id) && n.isSlide {
                count += 1
            }
            return count
        }
        return tools.traceSlides.filter(\.isSlide).count
    }

    /// 始点拍昇順に並べたホスト一覧（レーン上の Host #1, #2... 表示用）
    var sortedTraceHostsForDisplay: [(hostNumber: Int, beat: Double, x: Int, noteID: NoteID)] {
        guard !tools.traceHosts.isEmpty else { return [] }
        var items: [(beat: Beat, x: Int, noteID: NoteID, order: Int)] = []
        items.reserveCapacity(tools.traceHosts.count)
        for (idx, h) in tools.traceHosts.enumerated() {
            if let noteIdx = indexOfNote(id: h.noteID) {
                let n = document.chart.notes[noteIdx]
                items.append((beat: n.beat, x: n.x, noteID: n.id, order: idx))
            }
        }
        items.sort { a, b in
            if a.beat != b.beat { return a.beat < b.beat }
            return a.order < b.order
        }
        return items.enumerated().map { (hostNumber: $0.offset + 1, beat: $0.element.beat.value, x: $0.element.x, noteID: $0.element.noteID) }
    }

    /// Normal タブで単一選択中のスライドをホスト登録できるか
    var canSetTraceHost: Bool {
        guard tools.editing, !tools.traceWipeMode, !tools.traceLayerActive else { return false }
        guard tools.selectedIDs.count == 1, let id = tools.selectedIDs.first else { return false }
        guard !isTraceHost(id), let idx = indexOfNote(id: id) else { return false }
        let n = document.chart.notes[idx]
        return n.isSlide && !isNoteLocked(n)
    }

    /// Normal タブで単一選択中のスライドのホスト登録を解除できるか
    var canUnsetTraceHost: Bool {
        guard tools.editing, !tools.traceWipeMode, !tools.traceLayerActive else { return false }
        guard tools.selectedIDs.count == 1, let id = tools.selectedIDs.first else { return false }
        guard isTraceHost(id), let idx = indexOfNote(id: id) else { return false }
        return !isNoteLocked(document.chart.notes[idx])
    }

    /// 単一選択中のスライドをトレースホストとして登録する (Undo 可能)
    func setSelectedAsTraceHost() {
        guard canSetTraceHost, let id = tools.selectedIDs.first, let idx = indexOfNote(id: id) else {
            showToast("スライドを 1 本選択してから Set Trace Host を実行してください")
            return
        }
        if viewport.isPlaying { pause() }
        flushActiveDragAndWidth()
        let note = document.chart.notes[idx]
        pushUndo()
        let entry = TraceHostEntry(noteID: note.id, originalNote: TraceSavedNote(note: note))
        tools.traceHosts.append(entry)
        tools.selectedIDs = []
        chartChanged()
        let displayNum = sortedTraceHostsForDisplay.first(where: { $0.noteID == note.id })?.hostNumber ?? tools.traceHosts.count
        showToast("Host #\(displayNum) として登録しました（上部の Trace タブで飾りスライドを編集できます）", seconds: 3.0)
    }

    /// 単一選択中のスライドのトレースホスト登録を解除する (Undo 可能)
    func unsetSelectedTraceHost() {
        guard canUnsetTraceHost, let id = tools.selectedIDs.first else { return }
        if viewport.isPlaying { pause() }
        flushActiveDragAndWidth()
        pushUndo()
        tools.traceHosts.removeAll { $0.noteID == id }
        tools.selectedIDs = []
        chartChanged()
        if tools.traceHosts.isEmpty {
            let slideCount = tools.traceSlides.filter(\.isSlide).count
            let wipeCount = tools.traceSlides.count - slideCount
            if slideCount == 0 && wipeCount == 0 {
                showToast("ホスト登録を解除しました")
            } else if slideCount > 0 && wipeCount > 0 {
                showToast("ホスト登録を解除しました（トレース \(slideCount) 本・作業中ワイプ \(wipeCount) 個は保持されています）", seconds: 3.0)
            } else if slideCount > 0 {
                showToast("ホスト登録を解除しました（編集済みのトレース \(slideCount) 本は保持されています）", seconds: 3.0)
            } else {
                showToast("ホスト登録を解除しました（作業中ワイプ \(wipeCount) 個は保持されています）", seconds: 3.0)
            }
        } else {
            showToast("ホスト登録を解除しました（残りホスト \(tools.traceHosts.count) 本）")
        }
    }

    /// 盤面から消えたホスト（Layer 2 削除等）をホスト一覧から掃除する
    func pruneMissingTraceHosts() {
        guard !tools.traceHosts.isEmpty else { return }
        let existing = Set(document.chart.notes.map(\.id))
        let before = tools.traceHosts.count
        tools.traceHosts.removeAll { !existing.contains($0.noteID) }
        if tools.traceHosts.count != before && tools.traceHosts.isEmpty && tools.traceLayerActive {
            leaveTraceLayerTab()
        }
    }

    // MARK: - Normal / Trace タブ切替

    /// レーン上部の切替バーから Trace タブへ切り替える
    func enterTraceLayerTab() {
        guard tools.editing, !tools.traceWipeMode, !tools.traceLayerActive, hasTraceHosts else { return }
        if document.diskConflict {
            showToast("Malody側との競合を先に解決してください")
            return
        }
        if viewport.isPlaying { pause() }
        flushActiveDragAndWidth()
        stopInteractivePlugin()
        overlay.popup = .none
        overlay.closeSidePanel()

        tools.selectedIDs = []
        tools.stashedSelectedIDs = []
        tools.orderIDs = []
        tools.slideDraft = nil
        tools.modifySlideID = nil
        tools.modifyPoint = nil
        tools.lassoPoints = []
        tools.rangeStart = nil
        tools.rangeEnd = nil

        // 切替前に未保存の変更があれば先に確定保存する
        if document.saveState == .pending {
            document.saveNow()
            if document.diskConflict { return }
        }
        document.cancelScheduledSave()

        let entrySnap = document.makeSnapshot()
        let normalIDs = Set(document.chart.notes.map(\.id))
        tools.traceTabEntrySnapshot = entrySnap
        tools.traceTabNormalNoteIDs = normalIDs

        document.suppressAutoSave = true
        document.beginScopedHistory()

        // 編集用トレーススライドを盤面へ展開して通常ツールで直接編集できるようにする
        if !tools.traceSlides.isEmpty {
            document.mutateNotesInPlace { notes in
                notes.append(contentsOf: tools.traceSlides)
            }
            document.commitChartChange()
        }

        tools.traceLayerActive = true
        // 通常タップが選択されていたら Slide ツールへ切り替える（Wipe はそのまま使える）
        if tools.tool == .note {
            tools.tool = .slide
        }
        markKeySoundsDirty()
    }

    /// Trace タブから Normal タブ（または指定 Layer 1 / 2）へ戻る
    func leaveTraceLayerTab(switchToLayer targetLayer: Int? = nil) {
        guard tools.traceLayerActive else { return }
        if viewport.isPlaying { pause() }
        flushActiveDragAndWidth()
        stopInteractivePlugin()
        overlay.popup = .none

        tools.slideDraft = nil
        tools.selectedIDs = []
        tools.stashedSelectedIDs = []
        tools.orderIDs = []
        tools.modifySlideID = nil
        tools.modifyPoint = nil
        tools.lassoPoints = []
        tools.rangeStart = nil
        tools.rangeEnd = nil

        let normalIDs = tools.traceTabNormalNoteIDs
        let hadEdits = document.undoCount > 0
        let entrySnap = tools.traceTabEntrySnapshot

        // 盤面から編集済みトレース（スライド＋作業中のワイプ）を回収し、通常ノーツだけに戻す
        var normalNotes: [Note] = []
        var editedTraces: [Note] = []
        normalNotes.reserveCapacity(normalIDs.count)
        for n in document.chart.notes {
            if normalIDs.contains(n.id) {
                normalNotes.append(n)
            } else if n.isSlide || n.isWipe {
                var t = n
                t.layer = 1
                editedTraces.append(t)
            }
        }

        document.chart.notes = normalNotes
        if let snap = entrySnap, !hadEdits {
            document.chart.times = snap.times
            document.chart.effects = snap.effects
        }

        tools.traceSlides = editedTraces
        tools.traceLayerActive = false
        tools.traceTabNormalNoteIDs = []
        tools.traceTabEntrySnapshot = nil

        if let target = targetLayer, tools.hasLayer2, (target == 1 || target == 2) {
            tools.activeLayer = target
        }

        document.endScopedHistory(entrySnapshot: entrySnap, changed: hadEdits)

        if hadEdits {
            document.suppressAutoSave = false
            document.commitChartChange()
            // コンパイル検証を行い、警告があればトーストで知らせる
            let res = TraceLayerCompiler.compile(
                baseChart: document.chart,
                hosts: tools.traceHosts,
                traceSlides: tools.traceSlides
            )
            notifyTraceCompileWarnings(res.warnings)
        } else {
            document.commitChartChange()
            document.suppressAutoSave = false
            if targetLayer != nil {
                persistLayers()
            }
        }
        markKeySoundsDirty()
    }

    // MARK: - 出力・プレビュー用コンパイル

    /// 現在の編集状態から保存・エクスポート・プレビュー用のコンパイルスナップショットを作る。
    func makeTraceCompileSnapshot() -> TraceLayerCompileSnapshot? {
        if tools.traceLayerActive {
            let normalIDs = tools.traceTabNormalNoteIDs
            var base = document.chart
            var normalNotes: [Note] = []
            var liveTraces: [Note] = []
            normalNotes.reserveCapacity(normalIDs.count)
            for n in document.chart.notes {
                if normalIDs.contains(n.id) {
                    normalNotes.append(n)
                } else if n.isSlide || n.isWipe {
                    liveTraces.append(n)
                }
            }
            base.notes = normalNotes
            if tools.traceHosts.isEmpty && liveTraces.isEmpty { return nil }
            return TraceLayerCompileSnapshot(
                hosts: tools.traceHosts,
                traceSlides: liveTraces,
                baseChartOverride: base
            )
        }
        if tools.traceHosts.isEmpty && tools.traceSlides.isEmpty { return nil }
        return TraceLayerCompileSnapshot(
            hosts: tools.traceHosts,
            traceSlides: tools.traceSlides,
            baseChartOverride: nil
        )
    }

    /// TestPlay・FX 表示向けに、必要時のみトレースレイヤーをコンパイルした本家互換 `ChartData` を返す。
    func compiledChartForPlayback(notifyWarnings: Bool) -> ChartData {
        guard let snap = makeTraceCompileSnapshot(), !snap.hosts.isEmpty else {
            return document.chart
        }
        let base = snap.baseChartOverride ?? document.chart
        let res = TraceLayerCompiler.compile(
            baseChart: base,
            hosts: snap.hosts,
            traceSlides: snap.traceSlides
        )
        if notifyWarnings {
            notifyTraceCompileWarnings(res.warnings)
        }
        return res.chart
    }

    /// BPM・Effect 編集後にトレースレイヤーのコンパイル警告が発生していないか確認し、問題があれば通知する。
    func checkTraceCompileWarnings() {
        guard hasTraceHosts, !tools.traceLayerActive else { return }
        let res = TraceLayerCompiler.compile(
            baseChart: document.chart,
            hosts: tools.traceHosts,
            traceSlides: tools.traceSlides
        )
        if !res.warnings.isEmpty {
            notifyTraceCompileWarnings(res.warnings)
        }
    }

    func notifyTraceCompileWarnings(_ warnings: [TraceLayerCompiler.CompileWarning]) {
        guard let first = warnings.first else { return }
        if warnings.count == 1 {
            showToast("トレース警告: \(first.message)", seconds: 3.6)
        } else {
            showToast("トレース警告 (\(warnings.count)件): \(first.message)", seconds: 4.0)
        }
    }

    // MARK: - 永続化復元

    /// 起動時・再読込時に、コンパイル済み `.mc` からトレースレイヤー元データを復元する。
    /// `restorePersistedLayers` の直後に呼ぶこと（ホストの Layer 1/2 割り当てを維持するため）。
    func restorePersistedTraceLayer(rawMCData: Data? = nil, rawMCDigestHex: String? = nil, directory: URL? = nil) {
        guard let saved = TraceLayerPersistence.load(for: document.mcURL, directory: directory) else {
            tools.traceHosts = []
            tools.traceSlides = []
            tools.traceLayerActive = false
            tools.traceTabNormalNoteIDs = []
            return
        }
        let restored = TraceLayerPersistence.restore(
            saved,
            into: &document.chart,
            rawMCData: rawMCData,
            rawMCDigestHex: rawMCDigestHex
        )
        tools.traceHosts = restored.hosts
        tools.traceSlides = restored.traceSlides
        tools.traceLayerActive = false
        tools.traceTabNormalNoteIDs = []
        if restored.missingHostCount > 0 {
            showToast("トレースホスト \(restored.missingHostCount) 本が見つかりませんでした（外部編集で変更された可能性があります）", seconds: 4.0)
        }
    }
}
