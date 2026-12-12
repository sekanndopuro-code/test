import Foundation

// MARK: - トレースモード (Trace Wipe)
//
// 本家 Malody の「曲開始前 (-2 秒より前) に置いた type: 4 ワイプ + 1 組の +jump / -jump」を、
// 曲中の見かけ位置で直感的に配置・再編集できるようにする専用モード。
//
// ・開始時: 既存ノーツをロック＆半透明化し、既にマイナス側にあるトレースワイプがあれば
//          曲中の見かけ位置へ一時的に復元する。モード中の Undo/Redo は独立し、.mc 自動保存は抑止。
// ・終了時: ロック外の type: 4 ワイプを -3500ms 以前のマイナス側へ自動退避し、
//          +jump / -jump ペアを 1 組だけ生成。モード全体の編集を 1 回分の Undo にまとめて保存する。

extension EditorState {
    /// トレースモードへ入る（META メニューの「Trace Wipe」から起動）。
    func enterTraceWipeMode() {
        guard !tools.traceWipeMode else { return }
        if document.diskConflict {
            showToast("Malody側との競合を先に解決してください")
            return
        }
        if viewport.isPlaying { pause() }
        overlay.popup = .none
        overlay.metaOpen = false
        overlay.closeSidePanel()
        if tools.traceLayerActive { leaveTraceLayerTab() }
        if tools.editing { leaveEdit() }
        if bpmDetect.active { leaveBPMDetectMode() }
        setFX(false)

        tools.selectedIDs = []
        tools.stashedSelectedIDs = []
        tools.orderIDs = []
        tools.lassoPoints = []
        tools.rangeStart = nil
        tools.rangeEnd = nil
        tools.slideDraft = nil
        tools.modifySlideID = nil
        tools.modifyPoint = nil

        // モード突入前に未保存の予約タイマーが残っていたら先に確定保存し、
        // モード中に一時盤面 (editingChart) が .mc へ上書きされる競合を防ぐ
        if document.saveState == .pending {
            document.saveNow()
            if document.diskConflict {
                return
            }
        }
        document.cancelScheduledSave()

        let entrySnapshot = document.makeSnapshot()
        let savedHints = TraceWipePersistence.load(for: document.mcURL)?.entries ?? []
        let extracted = TraceWipeConverter.extractForEditing(from: document.chart, hints: savedHints)

        tools.traceWipeEntrySnapshot = entrySnapshot
        tools.lockedNoteIDs = extracted.lockedNoteIDs
        document.suppressAutoSave = true
        document.beginScopedHistory()

        document.chart = extracted.editingChart
        document.commitChartChange()

        tools.traceWipeMode = true
        tools.tool = .wipe
        markKeySoundsDirty()

        if extracted.restoredCount > 0 {
            if extracted.ambiguousCount > 0 {
                showToast("トレースモード: 既存の飾りワイプ \(extracted.restoredCount) 個を戻しました（逆走・停止区間などで候補が複数ある \(extracted.ambiguousCount) 個は先頭候補へ配置）", seconds: 4)
            } else {
                showToast("トレースモード: 既存の飾りワイプ \(extracted.restoredCount) 個を編集位置へ戻しました")
            }
        } else {
            showToast("トレースモード: 飾りワイプを置きたい拍に配置してください")
        }
    }

    /// トレースモードを終了し、配置した飾りワイプをマイナス側 + 1 組の jump ペアへ自動変換して戻る。
    func leaveTraceWipeMode() {
        guard tools.traceWipeMode else { return }
        if viewport.isPlaying { pause() }
        flushActiveDragAndWidth()
        advOpen = false
        stopInteractivePlugin()

        tools.tool = .unselected
        tools.slideDraft = nil
        tools.selectedIDs = []
        tools.stashedSelectedIDs = []
        tools.orderIDs = []
        tools.modifySlideID = nil
        tools.modifyPoint = nil
        tools.lassoPoints = []
        tools.rangeStart = nil
        tools.rangeEnd = nil
        overlay.popup = .none
        overlay.closeSidePanel()

        let hadEdits = document.undoCount > 0
        let lockedIDs = tools.lockedNoteIDs
        let entrySnap = tools.traceWipeEntrySnapshot

        if hadEdits {
            let committed = TraceWipeConverter.commitWithHints(editingChart: document.chart, lockedNoteIDs: lockedIDs)
            document.chart = committed.chart
            TraceWipePersistence.save(committed.hints, for: document.mcURL)
        } else if let snap = entrySnap {
            document.chart.notes = snap.notes
            document.chart.times = snap.times
            document.chart.effects = snap.effects
        }

        tools.traceWipeMode = false
        tools.lockedNoteIDs = []
        tools.traceWipeEntrySnapshot = nil

        document.endScopedHistory(entrySnapshot: entrySnap, changed: hadEdits)
        if hadEdits {
            document.suppressAutoSave = false
            document.commitChartChange()
        } else {
            // 変更なし時は saveState を .pending にせず描画と TimeMap だけ元へ戻す
            document.commitChartChange()
            document.suppressAutoSave = false
        }
    }
}
