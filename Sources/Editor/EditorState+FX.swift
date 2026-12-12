import SwiftUI

// MARK: - FX 表示 (擬似テストプレイ)
//
// 左上のズームボタンの下の「FX」ボタンで切り替える。ON のあいだ、レーンは次のように描かれる (描画は RenderersFX.swift の `drawFX`)。
//   ・slide の点 (seg の丸) を出さない
//   ・effect (scroll / jump) を反映する。ノーツの高さは、テストプレイと同じ「表示位置 P(t) − P(今)」で決まる
//     (jump がマイナスなら、その時刻で、奥側へぴょいんと戻る。計算は Effects.swift の `EffectMap` をテストプレイと共有)
//   ・判定を過ぎたノーツ (時刻が今より前) は出さない (テストプレイでは、叩いたノーツが消えるのと同じ)
// 見るだけの表示で、編集はできない (編集ツールを使うときは FX を切る)。再生中も、そのまま流れる。
// 保存はしない (開くたびに OFF)。

extension EditorState {
    /// FX 表示で使う譜面データ（トレースホストがある場合は本家互換コンパイル済み譜面をキャッシュ）
    var fxDisplayChart: ChartData {
        guard hasTraceHosts else { return chart }
        let key = document.revision
        if viewport.fxChartKey == key, let cached = viewport.fxChartCache {
            return cached
        }
        let compiled = compiledChartForPlayback(notifyWarnings: false)
        viewport.fxChartCache = compiled
        viewport.fxChartKey = key
        return compiled
    }

    /// FX 表示で使う EffectMap。譜面リビジョンが変わったときだけ作り直し、それ以外は O(1) で使い回す
    var fxEffectMap: EffectMap {
        let key = document.revision
        if fxKey == key { return fxCache }

        let targetChart = fxDisplayChart
        var events: [EffectMap.Event] = []
        events.reserveCapacity(targetChart.effects.count)
        for e in targetChart.effects.sorted(by: { $0.beat < $1.beat }) {
            // テストプレイ (MalodyChartBuilder) と同じ作り方。jump は ms の単位で、scroll との掛け算は EffectMap 側でする
            events.append(EffectMap.Event(t: timeMap.sec(atBeat: e.beat.value),
                                          scroll: e.kind == .scroll ? e.value : nil,
                                          jumpMs: e.kind == .jump ? e.value : 0))
        }
        fxCache = EffectMap.make(events)
        fxKey = key
        return fxCache
    }

    func toggleFX() { setFX(!fxMode) }

    /// FX 表示の ON / OFF。ON にするときは、編集モードを抜ける (FX 表示のあいだは編集ツールが使えないため)
    func setFX(_ on: Bool) {
        if fxMode == on { return }
        if on {
            if bpmDetect.active { leaveBPMDetectMode() }
            if editing { leaveEdit() }
            if traceWipeMode { leaveTraceWipeMode() }
            popup = .none
            if hasTraceHosts {
                let res = TraceLayerCompiler.compile(
                    baseChart: document.chart,
                    hosts: tools.traceHosts,
                    traceSlides: tools.traceSlides
                )
                viewport.fxChartCache = res.chart
                viewport.fxChartKey = document.revision
                if !res.warnings.isEmpty {
                    notifyTraceCompileWarnings(res.warnings)
                } else {
                    showToast("FX: scroll / jump を反映して表示します (見るだけ。編集するときは FX を切ってください)")
                }
            } else {
                showToast("FX: scroll / jump を反映して表示します (見るだけ。編集するときは FX を切ってください)")
            }
        }
        fxMode = on
    }

    /// 編集モードを抜ける (右ボタン列の Back と同じ後始末)
    func leaveEdit() {
        if traceLayerActive { leaveTraceLayerTab() }
        flushActiveDragAndWidth()
        advOpen = false
        stopInteractivePlugin()
        editing = false
        tool = .unselected
        slideDraft = nil
        selectedIDs = []
        orderIDs = []
        lassoPoints = []
        rangeStart = nil
        rangeEnd = nil
        popup = .none
    }
}
