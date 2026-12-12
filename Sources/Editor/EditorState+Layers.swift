import Foundation

// MARK: - レイヤー機能 (Layer 1 / Layer 2)
//
// Edit モードの More メニューからレイヤー2を作成し、レーン上部の切替バーで Layer 1 / 2 を行き来できる。
// 非アクティブ側レイヤーのノーツは既存のロック＆半透明機構 (トレースモードと同じ経路) を流用して
// 半透明表示 (alpha 0.28) かつ当たり判定・重複チェック・選択・削除・プラグイン対象外にする。
// レイヤー分けは `.mc` / `.mcz` へは書き出さず、アプリ内の補助領域 (`LayerPersistence`) へ自動保存する。

extension EditorState {
    var hasLayer2: Bool {
        get { tools.hasLayer2 }
        set { tools.hasLayer2 = newValue }
    }

    var activeLayer: Int {
        get { tools.activeLayer }
        set { tools.activeLayer = newValue }
    }

    /// 現在レイヤーによるロック＆半透明表示が有効か
    /// (Edit モード外・トレースモード中・レイヤー2未作成時は false で全ノーツ通常表示)
    var isLayerLockActive: Bool {
        tools.editing && !tools.traceWipeMode && !tools.traceLayerActive && tools.hasLayer2
    }

    /// 新規ノーツ配置・ペースト・スライド作成時に付与するレイヤー番号
    var currentPlacementLayer: Int {
        isLayerLockActive ? tools.activeLayer : 1
    }

    /// 描画 (Metal)・プラグイン保護・選択掃除で使う「現在ロック中の全ノーツ ID」
    var effectiveLockedNoteIDs: Set<NoteID> {
        if tools.traceWipeMode {
            return tools.lockedNoteIDs
        }
        if tools.traceLayerActive {
            return tools.traceTabNormalNoteIDs
        }
        guard isLayerLockActive else { return [] }
        let target = tools.activeLayer
        var out = Set<NoteID>()
        for n in document.chart.notes where n.layer != target {
            out.insert(n.id)
        }
        return out
    }

    /// 指定ノーツ ID が現在ロック中 (トレースモードの既存ノーツ、または非アクティブレイヤー) かどうか
    func isNoteLocked(_ id: NoteID) -> Bool {
        if tools.traceWipeMode {
            return tools.lockedNoteIDs.contains(id)
        }
        if tools.traceLayerActive {
            return tools.traceTabNormalNoteIDs.contains(id)
        }
        guard isLayerLockActive else { return false }
        guard let idx = indexOfNote(id: id) else { return false }
        return document.chart.notes[idx].layer != tools.activeLayer
    }

    /// 指定ノーツ本体が現在ロック中かどうか (すでに `Note` を持っている箇所向け高速版)
    func isNoteLocked(_ note: Note) -> Bool {
        if tools.traceWipeMode {
            return tools.lockedNoteIDs.contains(note.id)
        }
        if tools.traceLayerActive {
            return tools.traceTabNormalNoteIDs.contains(note.id)
        }
        guard isLayerLockActive else { return false }
        return note.layer != tools.activeLayer
    }

    /// 指定レイヤーに属するノーツ数（Trace タブ表示中は通常ノーツ側のみ集計する）
    func layerNoteCount(_ layer: Int) -> Int {
        let normalOnly = tools.traceLayerActive
        let normalIDs = tools.traceTabNormalNoteIDs
        var count = 0
        for n in document.chart.notes where n.layer == layer {
            if normalOnly && !normalIDs.contains(n.id) { continue }
            count += 1
        }
        return count
    }

    /// 指定レイヤーに属するトレースホスト本数
    func layerTraceHostCount(_ layer: Int) -> Int {
        guard !tools.traceHosts.isEmpty else { return 0 }
        let hostIDs = traceHostNoteIDs
        var count = 0
        for n in document.chart.notes where n.layer == layer && hostIDs.contains(n.id) {
            count += 1
        }
        return count
    }

    /// レイヤー切替・作成・統合・削除の前に進行中の選択やドラッグ状態を安全に解除する
    private func clearActiveLayerInteraction() {
        flushActiveDragAndWidth()
        stopInteractivePlugin()
        tools.selectedIDs = []
        tools.stashedSelectedIDs = []
        tools.orderIDs = []
        tools.slideDraft = nil
        tools.modifySlideID = nil
        tools.modifyPoint = nil
        tools.lassoPoints = []
        tools.rangeStart = nil
        tools.rangeEnd = nil
    }

    /// レイヤー2を作成して Layer 2 へ切り替える (Edit モードの More メニューから呼ぶ)
    func createLayer2() {
        guard !tools.traceWipeMode, !tools.traceLayerActive, !tools.hasLayer2 else { return }
        if viewport.isPlaying { pause() }
        clearActiveLayerInteraction()
        tools.hasLayer2 = true
        tools.activeLayer = 2
        persistLayers()
        showToast("レイヤー2を作成しました（レイヤー1は半透明・ロック中）")
    }

    /// Layer 1 / Layer 2 を切り替える
    func switchLayer(to target: Int) {
        if tools.traceLayerActive {
            leaveTraceLayerTab(switchToLayer: tools.hasLayer2 ? target : nil)
            return
        }
        guard tools.hasLayer2, (target == 1 || target == 2), tools.activeLayer != target else { return }
        clearActiveLayerInteraction()
        tools.activeLayer = target
        persistLayers()
    }

    /// レイヤー2の全ノーツをレイヤー1へ統合し、レイヤー2を閉じる (Undo 可能)
    func mergeLayer2IntoLayer1() {
        guard tools.hasLayer2, !tools.traceLayerActive else { return }
        if viewport.isPlaying { pause() }
        clearActiveLayerInteraction()
        let count = layerNoteCount(2)
        pushUndo()
        document.mutateNotesInPlace { notes in
            for i in notes.indices where notes[i].layer != 1 {
                notes[i].layer = 1
            }
        }
        tools.hasLayer2 = false
        tools.activeLayer = 1
        chartChanged()
        persistLayers()
        if count > 0 {
            showToast("レイヤー2のノーツ \(count) 個をレイヤー1に統合しました")
        } else {
            showToast("レイヤー2を閉じました")
        }
    }

    /// レイヤー2削除を要求する (ノーツがある場合は確認アラートを出す)
    func requestDeleteLayer2() {
        guard tools.hasLayer2 else { return }
        if layerNoteCount(2) == 0 {
            deleteLayer2Confirmed()
        } else {
            overlay.showDeleteLayer2Alert = true
        }
    }

    /// 確認後にレイヤー2のノーツごと削除して閉じる (Undo 可能)
    func deleteLayer2Confirmed() {
        guard tools.hasLayer2, !tools.traceLayerActive else { return }
        if viewport.isPlaying { pause() }
        clearActiveLayerInteraction()
        let count = layerNoteCount(2)
        let hostCount = layerTraceHostCount(2)
        pushUndo()
        document.mutateNotesInPlace { notes in
            notes.removeAll { $0.layer == 2 }
        }
        pruneMissingTraceHosts()
        tools.hasLayer2 = false
        tools.activeLayer = 1
        chartChanged()
        persistLayers()
        if count > 0 && hostCount > 0 {
            showToast("レイヤー2のノーツ \(count) 個（トレースホスト \(hostCount) 本含む）を削除しました", seconds: 3.2)
        } else if count > 0 {
            showToast("レイヤー2のノーツ \(count) 個を削除しました")
        } else {
            showToast("レイヤー2を削除しました")
        }
    }

    /// アプリ内補助領域から保存済みレイヤー分けを復元する (起動時・ディスク再読込時)
    func restorePersistedLayers(rawMCData: Data? = nil, rawMCDigestHex: String? = nil, directory: URL? = nil) {
        guard let saved = LayerPersistence.load(for: document.mcURL, directory: directory) else {
            tools.hasLayer2 = false
            tools.activeLayer = 1
            return
        }
        let applied = LayerPersistence.apply(
            saved,
            to: &document.chart,
            rawMCData: rawMCData,
            rawMCDigestHex: rawMCDigestHex
        )
        tools.hasLayer2 = applied.hasLayer2
        tools.activeLayer = applied.activeLayer
    }

    /// 現在のレイヤー分けをバックグラウンドでアプリ内補助領域へ保存する
    func persistLayers(sync: Bool = false) {
        if tools.traceWipeMode || tools.traceLayerActive { return }
        // .mc が未保存・競合・保存失敗状態のときはディスク上の .mc と食い違うサイドカーを先行上書きしない
        guard document.saveState == .saved, !document.diskConflict else { return }
        document.saveLayers(hasLayer2: tools.hasLayer2, activeLayer: tools.activeLayer, sync: sync)
    }
}
