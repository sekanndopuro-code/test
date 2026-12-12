import SwiftUI
import UIKit

// MARK: - META (Back / Information / More / Review / Quit)
//
// 本家は、META を押すとアイコンが 5〜6 個 (Back / Information / Delete all / Upload / More / Quit) 出て、
// More の先にもう一段メニューがある。ここでは使う 4 つだけにして、階層は作らない:
//   ・Information … 右ウィンドウ (BPM list / Effect list と同じ滑って入る窓) で曲名・作者・オフセットなどを編集
//   ・More (•••)  … 押した瞬間に mcz を作って、共有シートを出す (「譜面をパッケージ化してエクスポート」)
//   ・Review      … 押すと左にポップアップメニューが出る (EDIT の More と同じ形式):
//                     1) ノーツの重なり (該当箇所へジャンプ): 通常ノーツ (tap) 同士の重なり / 近すぎを探して、いちばん早い拍へ飛ぶ
//                     2) 中継点のタイミングの重なり (一括修正): 各スライド内の seg 重複 beat を 1/65536 (2^16) 刻みで後ろへずらす
//   ・Quit        … 押した瞬間に保存して、エディタを閉じてファイル選択へ戻る
// 右ボタン列の入れ替わり・名前 (Back / Information / ...) の出方は EDIT と同じ (EditorView.swift の RightPanel)。

extension EditorState {
    /// META を押す。右ボタン列が META 用の 5 つ (Back / Information / More / Review / Quit) に入れ替わる
    func openMetaMenu() {
        popup = .none
        metaOpen = true
    }

    /// META の列から、いつもの列に戻る
    func closeMetaMenu() {
        popup = .none
        metaOpen = false
    }

    /// More (•••): mcz を別スレッドで作成し、完了したら共有シート (保存 / AirDrop / ファイルなど) を出す
    func shareMCZNow() {
        popup = .none
        guard !isExporting else {
            showToast("エクスポート中です…", seconds: 1.5)
            return
        }
        isExporting = true
        showToast("mcz を作成しています…", seconds: 1.5)
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            defer { self.isExporting = false }
            do {
                let url = try await self.exportPackageAsync()
                MCZSharer.present(url: url, panelWidth: self.rightPanelWidth)
            } catch {
                self.showToast("エクスポートに失敗しました: \(error.localizedDescription)")
            }
        }
    }

    /// Review → ノーツの重なり (該当箇所へジャンプ): 通常ノーツ (tap) 同士の「重なり / 近すぎ」を探す。
    ///   ・同じ拍にある tap と tap で、端と端の間隔が 1 マス未満のものが対象。「1 マス」は Grid lines ではなく、
    ///     レーンの座標 (0...255) の 1 単位 (256 分割の 1 マス)。
    ///     完全に重なっている・一部だけ重なっている・ぴったり接している (間隔 0)・1 マスに届かず空いている、のどれも見つける
    ///   ・調べるのは tap どうしだけ。wipe やスライド (始点・seg) は、tap と重なっていても、wipe 同士・スライド同士でも調べない
    ///   ・見つかったら、いちばん早い拍へ飛ぶ (再生中なら止めてから飛ぶ)。複数あっても、時系列で最初の 1 か所だけ
    ///   ・見つからなければ、画面の上に「0 issue found」が一瞬だけ出る (`reviewNoticeTick` を進める。表示は ReviewNotice.swift)
    func reviewChart() {
        if let beat = firstOverlapBeat() {
            if isPlaying { pause() }
            setViewBeat(beat.value)
        } else {
            reviewNoticeTick &+= 1
        }
    }

    /// スライド中継点 (seg) のタイミング重複をずらすときの基準分母 (2^16 = 65536)。
    /// 3 連符など 2^16 を割り切らない分母の拍も、この分母に揃えて元の拍より確実に後ろの格子点へずらす
    fileprivate static let segShiftDen = 65_536

    /// 1/65536 拍の格子点 (m + n/65536、0 <= n < 65536)
    private struct SegGridSlot: Hashable {
        var m: Int
        var n: Int

        func next() -> SegGridSlot {
            let nn = n + 1
            if nn >= EditorState.segShiftDen {
                return SegGridSlot(m: m + 1, n: 0)
            }
            return SegGridSlot(m: m, n: nn)
        }

        var beat: Beat {
            n == 0 ? Beat(m, 0, 1) : Beat(m, n, EditorState.segShiftDen)
        }
    }

    /// 経路圧縮付き Union-Find で `start` 以降の最初の空き格子点を O(α(N)) で見つけて占有する (再帰なし)。
    /// 重複 seg が数万個連続していても O(N^2) やスタック溢れにならない
    private static func allocateGridSlot(from start: SegGridSlot,
                                         parent: inout [SegGridSlot: SegGridSlot],
                                         trail: inout [SegGridSlot]) -> SegGridSlot {
        trail.removeAll(keepingCapacity: true)
        var cur = start
        while let nxt = parent[cur] {
            trail.append(cur)
            cur = nxt
        }
        let after = cur.next()
        parent[cur] = after
        for s in trail {
            parent[s] = after
        }
        return cur
    }

    /// 全スライドの seg 配列から同一 beat の重複を解消する (純粋なデータ変換。Undo / 保存は呼び出し側で行う)。
    ///   ・スライド始点 ([0,0,1]) との重複はみなさず、seg 配列の要素どうしのみ調べる
    ///   ・隣り合っていない重複 ([2,0,1] → [4,0,1] → [2,0,1] など) や 3 点以上の重複もすべて解消する
    ///   ・順序が後の要素を、元の beat より厳密に後ろの最初の空き 1/65536 格子点へずらす
    static func deduplicateSegBeats(in notes: inout [Note], skippingIDs: Set<NoteID> = []) -> (slides: Int, segs: Int) {
        var fixedSlides = 0
        var fixedSegs = 0
        var used = Set<Beat>()
        var parent: [SegGridSlot: SegGridSlot] = [:]
        var trail: [SegGridSlot] = []

        for i in notes.indices {
            if skippingIDs.contains(notes[i].id) { continue }
            let count = notes[i].segs.count
            guard count >= 2 else { continue }
            used.removeAll(keepingCapacity: true)
            parent.removeAll(keepingCapacity: true)

            var slideFixed = 0
            var modifiedSegs: [Seg]? = nil

            for j in 0..<count {
                let b = notes[i].segs[j].beat
                let (nm, nn, nd) = b.normalized
                // 0 <= nn < nd なので prod = nn * 2^16 < nd * 2^64 が常に成り立ち、dividingFullWidth は桁あふれしない
                let prod = UInt(nn).multipliedFullWidth(by: UInt(segShiftDen))
                let (q, r) = UInt(nd).dividingFullWidth(prod)

                if used.insert(b).inserted {
                    if r == 0 {
                        let slot = SegGridSlot(m: nm, n: Int(q))
                        parent[slot] = slot.next()
                    }
                } else {
                    if modifiedSegs == nil {
                        modifiedSegs = notes[i].segs
                    }
                    // q = floor(nn * 2^16 / nd) なので、(nm, q).next() は元の拍より厳密に大きい最初の 1/2^16 格子点
                    let start = SegGridSlot(m: nm, n: Int(q)).next()
                    let free = allocateGridSlot(from: start, parent: &parent, trail: &trail)
                    let shifted = free.beat
                    used.insert(shifted)
                    modifiedSegs![j].beat = shifted
                    slideFixed += 1
                }
            }

            if let updated = modifiedSegs {
                notes[i].segs = updated
                fixedSlides += 1
                fixedSegs += slideFixed
            }
        }
        return (fixedSlides, fixedSegs)
    }

    /// Review → 中継点のタイミングの重なり (一括修正):
    /// 譜面全体の全スライドで、同一スライド内の seg 配列に同じ beat があれば後の要素を 1/65536 (2^16) 刻みで後ろへずらす。
    /// 重複が 0 件なら「0 issue found」を出し、1 件以上直したら Undo を積んで件数をトースト表示する
    func reviewFixDuplicateSegBeats() {
        if isPlaying { pause() }
        var result: (slides: Int, segs: Int) = (0, 0)
        let skipIDs = traceHostNoteIDs
        mutateChart { c in
            result = Self.deduplicateSegBeats(in: &c.notes, skippingIDs: skipIDs)
            return result.segs > 0
        }
        guard result.segs > 0 else {
            reviewNoticeTick &+= 1
            return
        }
        showToast("\(result.slides) 本のスライドで \(result.segs) 個の重複を修正しました (Undo で戻せます)", seconds: 3.0)
    }

    /// レーンの枠 (x: 0...255) から端がはみ出しているノーツを探す (SETTING の「はみ出しノーツを数える」用)。
    /// 判定は描画 (Renderers) と同じ: 端 = 中心 x ± w/2。スライドは始点と各 seg の絶対 x (始点 + 相対 x) で判定する。
    /// 描画はデータに忠実なので、データが範囲内に収まっていれば、ノーツが枠の外に描かれることはない
    func overflowNotes() -> (count: Int, firstBeat: Beat?) {
        var count = 0
        var first: Beat? = nil
        for n in chart.notes {
            if isNoteLocked(n.id) || isTraceHost(n.id) { continue }
            let half = Double(n.w) / 2
            var bad = Double(n.x) - half < 0 || Double(n.x) + half > 255
            if !bad {
                for s in n.segs {
                    let ax = Double(n.x + s.x)
                    if ax - half < 0 || ax + half > 255 { bad = true; break }
                }
            }
            if bad {
                count += 1
                if first == nil || n.beat < first! { first = n.beat }
            }
        }
        return (count, first)
    }

    /// はみ出しているノーツを、幅 (w) は変えずに中心を内側へ寄せて、枠に収める (SETTING の「はみ出しを枠に収める」用)。
    /// スライドは seg の相対位置を保ったまま始点ごとずらす。Undo で戻せる。
    /// 幅 + seg の広がりが 255 を超えるノーツは、寄せても収まりきらない (その場合は数え直して残数を伝える)
    func fixOverflowNotes() {
        let (count, _) = overflowNotes()
        if count == 0 {
            showToast("はみ出しているノーツはありません", seconds: 2.6)
            return
        }
        if isPlaying { pause() }
        mutateChart { c in
            for i in c.notes.indices {
                let n = c.notes[i]
                if self.isNoteLocked(n.id) || self.isTraceHost(n.id) { continue }
                var relMin = 0
                var relMax = 0
                for s in n.segs {
                    relMin = min(relMin, s.x)
                    relMax = max(relMax, s.x)
                }
                c.notes[i].x = self.laneFittedHead(n.x, width: n.w, relMin: relMin, relMax: relMax, origHead: nil)
            }
            return true
        }
        let (rest, _) = overflowNotes()
        if rest == 0 {
            showToast("\(count) 個のノーツを枠に収めました (Undo で戻せます)", seconds: 2.6)
        } else {
            showToast("\(count) 個を内側へ寄せました。幅が広すぎて収まりきらないものが \(rest) 個あります", seconds: 3.2)
        }
    }

    /// 同じ拍の tap 同士で、端と端の間隔が 1 マス未満のところのうち、いちばん早い拍。無ければ nil。
    /// 数え方は、描画 (Renderers) と同じ: スライド以外で、wipe でないものは tap。ノーツの両端は x ± w / 2。
    /// 「1 マス」は、Grid lines の 1 マスではなく、レーンの座標 (0...255) の 1 単位 (256 分割の 1 マス)。
    /// w が奇数のときは端が .5 になるが、Double で正確に表せるので、そのまま比べてよい (間隔 0.5 は 1 未満なので見つかる)
    private func firstOverlapBeat() -> Beat? {
        let minGap = 1.0
        struct Tap {
            let beat: Beat
            let left: Double
            let right: Double
        }
        var taps: [Tap] = []
        taps.reserveCapacity(chart.notes.count)
        for n in chart.notes where !n.isSlide && !n.isWipe {
            let half = Double(n.w) / 2
            taps.append(Tap(beat: n.beat, left: Double(n.x) - half, right: Double(n.x) + half))
        }
        // 拍の順に並べ、同じ拍の中では左端の順に並べる。すると、同じ拍の中で「それまでの右端のいちばん大きい値」と
        // 次の左端を比べるだけで、どの 2 つの組も調べたことになる (一方が他方を丸ごと含んでいる場合も、間隔がマイナスになって見つかる)。
        // 拍の順なので、最初に見つかった拍がいちばん早い拍
        taps.sort { $0.beat != $1.beat ? $0.beat < $1.beat : $0.left < $1.left }
        var i = 0
        while i < taps.count {
            let beat = taps[i].beat
            var maxRight = taps[i].right
            var j = i + 1
            while j < taps.count, taps[j].beat == beat {
                if taps[j].left - maxRight < minGap { return beat }
                maxRight = max(maxRight, taps[j].right)
                j += 1
            }
            i = j
        }
        return nil
    }

    /// Quit: 再生とプラグインを止めて、保存して、エディタを閉じる (保存成功および .localOnly は確認ダイアログなし)
    func quitEditor() {
        popup = .none
        if isPlaying { pause() }
        if traceWipeMode { leaveTraceWipeMode() }
        if traceLayerActive { leaveTraceLayerTab() }
        stopPlugin()
        stopInteractivePlugin()
        settings.flushPendingSaves()
        saveNow()
        if diskConflict { return }     // Malody 側が書き換えていて保存を止めたとき: 確認ダイアログの返事を待つ
        if saveState == .failed {
            overlay.showQuitSaveFailedAlert = true
            return
        }
        document.flushLayerSaves()
        isClosed = true
        shutdownAudio()
        onClose?()
    }

    /// 保存失敗時の警告ダイアログから、保存せずに強制終了する
    func forceQuitEditorWithoutSaving() {
        overlay.showQuitSaveFailedAlert = false
        popup = .none
        if isPlaying { pause() }
        stopPlugin()
        stopInteractivePlugin()
        isClosed = true
        shutdownAudio()
        onClose?()
    }

    /// 保存失敗時の退避エクスポート (.mc を一時ファイルへ書き出して共有シートを出す)
    func exportEmergencyMC() {
        do {
            let exportChart: ChartData
            if tools.traceWipeMode {
                let committed = TraceWipeConverter.commit(editingChart: document.chart, lockedNoteIDs: tools.lockedNoteIDs)
                if hasTraceHosts {
                    exportChart = TraceLayerCompiler.compile(
                        baseChart: committed,
                        hosts: tools.traceHosts,
                        traceSlides: tools.traceSlides
                    ).chart
                } else {
                    exportChart = committed
                }
            } else if tools.traceLayerActive || hasTraceHosts {
                exportChart = compiledChartForPlayback(notifyWarnings: false)
            } else {
                exportChart = chart
            }
            let data = try exportChart.serialized()
            let base = (mcName as NSString).deletingPathExtension
            let fileName = (base.isEmpty ? "chart" : base) + "_backup.mc"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
            try data.write(to: url, options: .atomic)
            MCZSharer.present(url: url, panelWidth: rightPanelWidth)
        } catch {
            showToast("書き出しに失敗しました")
        }
    }
}

// MARK: - 共有シートを、いちばん手前の画面から直接出す

/// mcz の共有シート。SwiftUI の ShareLink は「もう 1 回タップ」が要るので、UIKit の UIActivityViewController を直接出す。
/// iPad ではポップオーバーの基準 (sourceView) が無いとクラッシュするので、右ボタン列の More のあたりを基準にしている
enum MCZSharer {
    /// panelWidth: 右ボタン列の今の幅 (設計 pt。UI調整モードで広げられる)。ポップオーバーの矢印を、列の真ん中に向けるのに使う
    static func present(url: URL, panelWidth: CGFloat = RightPanel.width, deleteTempFileOnCompletion: Bool = true) {
        guard let top = topViewController() else { return }
        let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if deleteTempFileOnCompletion {
            vc.completionWithItemsHandler = { _, _, _, _ in
                let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
                let path = url.resolvingSymlinksInPath().path
                if path.hasPrefix(tmp + "/") {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
        if let pop = vc.popoverPresentationController {
            let b = top.view.bounds
            pop.sourceView = top.view
            // META の列の 3 番目 (More) の中心
            // 右ボタン列の寸法は設計画面 (高さ 820pt) の値なので、実際の画面の倍率をかける (DesignCanvas)
            let s = DesignScreen.scale(forHeight: b.height)
            pop.sourceRect = CGRect(x: b.maxX - panelWidth * s / 2,
                                    y: (RightPanel.edgeInset + RightPanel.slotPitch * 2.5) * s,
                                    width: 1, height: 1)
            pop.permittedArrowDirections = [.right]
        }
        top.present(vc, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}
