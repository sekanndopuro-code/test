import Foundation

/// トレースレイヤー（Trace Slide Layer）の本家 Malody Slide モード（mode 7）互換コンパイラ。
///
/// 通常ノーツ＋元ホストスライドからなる `baseChart` と、編集用のバラバラな `traceSlides` から、
/// 以下の仕様をすべて満たす本家互換の `ChartData` を生成する純粋ロジック:
///   1. 各トレーススライドを「始点拍より前にある一番近いホスト」へ自動振り分け
///   2. ホスト終点拍を本家と同一の `Float32` / `1/288` 量子化 / `slideTrunc` で +55〜95ms (目標 +80ms) に逆算
///   3. 終点時刻 `E` ms に対し `E + 0.95ms` に `jump: -99999`、`E + 1.05ms` に `jump: +99999` を配置（同一 E で共有）
///   4. `hostX >= 128` なら左端 `0`、`hostX < 128` なら右端 `255` を逃がし先とし、先頭 2 点・枝分かれ・
///      `maxBeat` 折り返し・左右両端シンメトリー垂直落下をすべて `ΔX == 0` の直角で生成
///   5. 幅 `w >= 2` は `first = x - floor(w / 2)` で幅 1 (`w = 1`) へ自動 shred 展開（範囲外の中継点は削除）
///   6. 曲開始前 (`<= -5000ms`) に開幕ワイプ栓 (`type: 4` + `-2000ms` 以前で相殺される `+jump/-jump`) を譜面全体で 1 個だけ配置
enum TraceLayerCompiler {
    /// 自動 shred 後の総 seg 数上限
    static let maxTotalSegments: Int = 300_000
    /// ホスト終点の垂直落下用 jump 量 (ms)
    static let hostJumpMagnitude: Double = 99_999.0
    /// ホスト終点の目標長・許容範囲 (ms)
    static let targetHostDurationMs: Double = 80.0
    static let minHostDurationMs: Int = 55
    static let maxHostDurationMs: Int = 95
    /// 開幕ワイプ栓の配置上限時刻 (ms)。-2170ms より十分手前に取る
    static let openingWipeLatestMs: Double = -5_000.0
    /// 開幕ワイプ栓の最小 jump 量 (ms)
    static let minOpeningWipeJumpMs: Double = 999_999.0

    enum CompileWarning: Sendable, Equatable {
        case traceBeforeFirstHost(count: Int)
        case traceOverlapsHost(count: Int)
        case nonPositiveScrollNearHost(hostIndex: Int, scroll: Double)
        case bpmOrEffectInsideHost(hostIndex: Int)
        case hostEndBeatOutOfRange(hostIndex: Int)
        case segmentLimitExceeded(total: Int, limit: Int)

        var message: String {
            switch self {
            case .traceBeforeFirstHost(let count):
                return "最初のホストより前にあるトレース \(count) 本は未コンパイルです"
            case .traceOverlapsHost(let count):
                return "ホスト区間と始点が重なるトレース \(count) 本は未コンパイルです"
            case .nonPositiveScrollNearHost(let hostIndex, let scroll):
                return "Host #\(hostIndex + 1) 終点付近のスクロール速度が \(scroll) 以下のため正常に動作しない可能性があります"
            case .bpmOrEffectInsideHost(let hostIndex):
                return "Host #\(hostIndex + 1) の始点〜終点のあいだに BPM 変化または effect があります"
            case .hostEndBeatOutOfRange(let hostIndex):
                return "Host #\(hostIndex + 1) の終点を +55〜95ms に収められなかったためスキップしました"
            case .segmentLimitExceeded(let total, let limit):
                return "展開後の中継点数が上限 (\(limit)) を超えたため (\(total) 点)、一部ホストをスキップしました"
            }
        }
    }

    struct CompileResult: Sendable {
        var chart: ChartData
        var warnings: [CompileWarning]
        /// 入力 `hosts` の各エントリに対応する出力 `chart.notes` 上の `NoteID`
        var hostOutputNoteIDs: [NoteID]
        /// 実際に合体コンパイルされたホスト数
        var compiledHostCount: Int
        /// 開幕ワイプ栓の `NoteID`（未生成時は nil）
        var openingWipeNoteID: NoteID?
        /// 自動生成した effect の識別情報
        var managedEffects: [TraceManagedEffectSig]
        /// コンパイル後の総 seg 数
        var totalCompiledSegments: Int
        /// ホスト未割り当て・重複等で未コンパイルとなったトレース本数
        var uncompiledTraceCount: Int
    }

    // MARK: - 公開コンパイル入口

    /// `baseChart`（通常ノーツ＋元のホストスライド）と `hosts` / `traceSlides` から、
    /// 本家互換のコンパイル済み `ChartData` を生成する。
    static func compile(
        baseChart: ChartData,
        hosts: [TraceHostEntry],
        traceSlides: [Note],
        maxSegments: Int = maxTotalSegments
    ) -> CompileResult {
        guard !hosts.isEmpty else {
            return CompileResult(
                chart: baseChart,
                warnings: [],
                hostOutputNoteIDs: [],
                compiledHostCount: 0,
                openingWipeNoteID: nil,
                managedEffects: [],
                totalCompiledSegments: 0,
                uncompiledTraceCount: 0
            )
        }

        // baseChart 上で各ホストに対応する配列添字を特定する
        var idToNoteIndex: [NoteID: Int] = [:]
        idToNoteIndex.reserveCapacity(baseChart.notes.count)
        for (idx, n) in baseChart.notes.enumerated() {
            idToNoteIndex[n.id] = idx
        }

        struct ResolvedHost {
            let entryOrder: Int
            let noteIndex: Int
            let note: Note
        }

        var resolvedHosts: [ResolvedHost] = []
        resolvedHosts.reserveCapacity(hosts.count)
        var hostOutputIDs = hosts.map(\.noteID)

        for (i, h) in hosts.enumerated() {
            if let idx = idToNoteIndex[h.noteID], baseChart.notes[idx].isSlide {
                resolvedHosts.append(ResolvedHost(entryOrder: i, noteIndex: idx, note: baseChart.notes[idx]))
            }
        }

        guard !resolvedHosts.isEmpty else {
            return CompileResult(
                chart: baseChart,
                warnings: [],
                hostOutputNoteIDs: hostOutputIDs,
                compiledHostCount: 0,
                openingWipeNoteID: nil,
                managedEffects: [],
                totalCompiledSegments: 0,
                uncompiledTraceCount: 0
            )
        }

        // ホストを始点拍昇順（同拍は登録順）に並べる
        resolvedHosts.sort { a, b in
            if a.note.beat != b.note.beat { return a.note.beat < b.note.beat }
            return a.entryOrder < b.entryOrder
        }

        // 本家と完全同一のタイミング計算を行うため SlideChart を構築
        guard let baseSlide = try? MalodyChart.make(from: baseChart).slide,
              let t0 = baseSlide.timing.first,
              t0.rate > 0 else {
            return CompileResult(
                chart: baseChart,
                warnings: [],
                hostOutputNoteIDs: hostOutputIDs,
                compiledHostCount: 0,
                openingWipeNoteID: nil,
                managedEffects: [],
                totalCompiledSegments: 0,
                uncompiledTraceCount: 0
            )
        }

        let timingRecs = baseSlide.timing
        func beatToMs(_ b: Beat) -> Double {
            beatToMsWithTiming(b, recs: timingRecs)
        }

        // 既存 effect の時刻・scroll 評価用
        let baseEffectMap = makeEffectMap(effects: baseChart.effects, beatToMs: beatToMs)
        let bpmMsList: [Double] = baseChart.times.map { beatToMs($0.beat) }
        let fxMsList: [Double] = baseChart.effects.map { beatToMs($0.beat) }

        // 各ホストの終点拍・終点手前拍・E ms を事前計算
        struct HostTimingPlan {
            let resolved: ResolvedHost
            let startMs: Int
            let endBeat: Beat          // 絶対拍（1/288 格子）
            let preEndBeat: Beat       // 絶対拍（1/288 格子、整数 ms <= E - 1）
            let endMs: Int             // E (整数 ms)
            let isValid: Bool
        }

        var plans: [HostTimingPlan] = []
        plans.reserveCapacity(resolvedHosts.count)
        var warnings: [CompileWarning] = []

        for (hIdx, rh) in resolvedHosts.enumerated() {
            let startMs = slideTrunc(beatToMs(rh.note.beat))
            if let found = findHostEndAndPreEnd(hostBeat: rh.note.beat, startMs: startMs, recs: timingRecs) {
                plans.append(HostTimingPlan(
                    resolved: rh,
                    startMs: startMs,
                    endBeat: found.endBeat,
                    preEndBeat: found.preEndBeat,
                    endMs: found.endMs,
                    isValid: true
                ))
            } else {
                warnings.append(.hostEndBeatOutOfRange(hostIndex: hIdx))
                plans.append(HostTimingPlan(
                    resolved: rh,
                    startMs: startMs,
                    endBeat: rh.note.beat,
                    preEndBeat: rh.note.beat,
                    endMs: startMs,
                    isValid: false
                ))
            }
        }

        // 1) 各トレーススライドを「自分の始点拍より前にある一番近いホスト」へ自動振り分け
        let validTraces = traceSlides.filter { $0.isSlide }
        var assigned: [[Note]] = Array(repeating: [], count: plans.count)
        var beforeFirstCount = 0
        var overlapHostCount = 0

        for trace in validTraces {
            // host.beat < trace.beat となる最後のホストを探す
            var chosen = -1
            for (hIdx, plan) in plans.enumerated() {
                if plan.resolved.note.beat < trace.beat {
                    chosen = hIdx
                } else {
                    break
                }
            }
            if chosen < 0 {
                // 最初のホストより手前、または最初のホストと完全同拍
                if trace.beat < plans[0].resolved.note.beat {
                    beforeFirstCount += 1
                } else {
                    overlapHostCount += 1
                }
                continue
            }
            let plan = plans[chosen]
            let traceStartMs = beatToMs(trace.beat)
            // ホスト始点〜終点 (+80ms) のあいだに始点が被るトレースは未コンパイル扱い
            let overlapCutoffMs = max(Double(plan.endMs), Double(plan.startMs) + targetHostDurationMs)
            if trace.beat <= plan.endBeat || traceStartMs <= overlapCutoffMs + 1e-6 {
                overlapHostCount += 1
                continue
            }
            assigned[chosen].append(trace)
        }

        if beforeFirstCount > 0 {
            warnings.append(.traceBeforeFirstHost(count: beforeFirstCount))
        }
        if overlapHostCount > 0 {
            warnings.append(.traceOverlapsHost(count: overlapHostCount))
        }

        // 2) 各ホストごとに shred 展開・枝分かれ結合を実行
        var outChart = baseChart
        var compiledHostCount = 0
        var totalSegments = 0
        var jumpEndMsSet = Set<Int>()
        var maxChartEndMs = Double(baseSlide.lengthMs)

        for (hIdx, plan) in plans.enumerated() {
            let tracesForHost = assigned[hIdx]
            // 割り当てトレースが 0 本のホストは元のホストスライドのまま安全に保持
            guard !tracesForHost.isEmpty, plan.isValid else { continue }

            // 安全ガード: ホスト始点〜終点のあいだに BPM 変化 / 既存 effect があるか
            let hostStartD = Double(plan.startMs)
            let hostEndGuardD = Double(plan.endMs) + 2.0
            let hasBpmInside = bpmMsList.contains { $0 > hostStartD + 1e-6 && $0 <= hostEndGuardD }
            let hasFxInside = fxMsList.contains { $0 >= hostStartD - 1e-6 && $0 <= hostEndGuardD }
            if hasBpmInside || hasFxInside {
                warnings.append(.bpmOrEffectInsideHost(hostIndex: hIdx))
            }

            // 安全ガード: ホスト終点付近の有効 scroll <= 0
            let sc = baseEffectMap.scroll(at: Double(plan.endMs) / 1000.0)
            if sc <= 0 {
                warnings.append(.nonPositiveScrollNearHost(hostIndex: hIdx, scroll: sc))
            }

            // 4) 幅 w >= 2 の自動 shred 展開（出力 w = 1 固定、はみ出し中継点は削除）
            let branches = shredTraces(tracesForHost)
            guard !branches.isEmpty else { continue }

            // 折り返し地点 maxBeat（全枝の始点・全 seg の中で最大の絶対拍）
            var maxAbsBeat = plan.preEndBeat
            for b in branches {
                if b.headBeat > maxAbsBeat { maxAbsBeat = b.headBeat }
                for s in b.segs {
                    let absB = b.headBeat + s.beat
                    if absB > maxAbsBeat { maxAbsBeat = absB }
                }
            }
            maxChartEndMs = max(maxChartEndMs, beatToMs(maxAbsBeat))

            // 必要 seg 数の見積もりチェック（300,000 seg 上限ガード）
            let estimatedSegs = estimateHostSegmentCount(branches: branches)
            if totalSegments + estimatedSegs > maxSegments {
                warnings.append(.segmentLimitExceeded(total: totalSegments + estimatedSegs, limit: maxSegments))
                continue
            }

            // 5) 枝分かれ結合＋帰り道＋終点の直角垂直落下（左右両端シンメトリー）
            let compiledSegs = buildHostSegments(
                hostBeat: plan.resolved.note.beat,
                hostX: min(255, max(0, plan.resolved.note.x)),
                preEndBeat: plan.preEndBeat,
                endBeat: plan.endBeat,
                maxAbsBeat: maxAbsBeat,
                branches: branches
            )
            if totalSegments + compiledSegs.count > maxSegments {
                warnings.append(.segmentLimitExceeded(total: totalSegments + compiledSegs.count, limit: maxSegments))
                continue
            }

            var compiledNote = plan.resolved.note
            compiledNote.x = min(255, max(0, compiledNote.x))
            compiledNote.w = 1
            compiledNote.segs = compiledSegs
            outChart.notes[plan.resolved.noteIndex] = compiledNote
            hostOutputIDs[plan.resolved.entryOrder] = compiledNote.id

            totalSegments += compiledSegs.count
            compiledHostCount += 1
            jumpEndMsSet.insert(plan.endMs)
        }

        // コンパイルされたホストが 0 本なら jump ペアも開幕ワイプ栓も生成せず返す
        guard compiledHostCount > 0 else {
            return CompileResult(
                chart: outChart,
                warnings: warnings,
                hostOutputNoteIDs: hostOutputIDs,
                compiledHostCount: 0,
                openingWipeNoteID: nil,
                managedEffects: [],
                totalCompiledSegments: 0,
                uncompiledTraceCount: beforeFirstCount + overlapHostCount
            )
        }

        var managedEffects: [TraceManagedEffectSig] = []

        // 2) 終点 jump ペア生成（同一 E を持つ同時押しホストは 1 組を共有）
        for endMs in jumpEndMsSet.sorted() {
            let minusBeat = findEffectBeatInWindow(
                targetMs: Double(endMs) + 0.95,
                minMs: Double(endMs) + 0.50,
                maxMs: Double(endMs) + 0.99,
                recs: timingRecs
            )
            let plusBeat = findEffectBeatInWindow(
                targetMs: Double(endMs) + 1.05,
                minMs: Double(endMs) + 1.01,
                maxMs: Double(endMs) + 1.50,
                recs: timingRecs
            )
            let minusFx = EffectPoint(beat: minusBeat, kind: .jump, value: -hostJumpMagnitude)
            let plusFx = EffectPoint(beat: plusBeat, kind: .jump, value: hostJumpMagnitude)
            outChart.effects.append(minusFx)
            outChart.effects.append(plusFx)
            managedEffects.append(TraceManagedEffectSig(beat: minusBeat, kind: .jump, value: -hostJumpMagnitude))
            managedEffects.append(TraceManagedEffectSig(beat: plusBeat, kind: .jump, value: hostJumpMagnitude))
        }

        // 6) 開幕ワイプ栓（曲開始前 <= -5000ms に type: 4 を 1 個、-2000ms より前で +jump / -jump 相殺）
        let (openingWipe, plugEffects) = buildOpeningWipePlug(
            baseChart: baseChart,
            timingRecs: timingRecs,
            maxChartEndMs: maxChartEndMs
        )
        outChart.notes.append(openingWipe)
        for fx in plugEffects {
            outChart.effects.append(fx)
            managedEffects.append(TraceManagedEffectSig(beat: fx.beat, kind: fx.kind, value: fx.value))
        }
        outChart.effects.sort { $0.beat < $1.beat }

        return CompileResult(
            chart: outChart,
            warnings: warnings,
            hostOutputNoteIDs: hostOutputIDs,
            compiledHostCount: compiledHostCount,
            openingWipeNoteID: openingWipe.id,
            managedEffects: managedEffects,
            totalCompiledSegments: totalSegments,
            uncompiledTraceCount: beforeFirstCount + overlapHostCount
        )
    }

    // MARK: - 幅 w >= 2 の自動 shred 展開

    private struct ShredBranch {
        var headBeat: Beat
        var headX: Int          // 絶対 X (0...255)
        var segs: [(beat: Beat, absX: Int)] // 相対拍と絶対 X (0...255)
        var order: Int
    }

    /// 幅 `w >= 2` のトレーススライドを `first = x - floor(w / 2)` で幅 1 の枝 `w` 本へ展開する。
    /// 始点が `0...255` 外の枝はスキップし、各枝で `0...255` からはみ出す中継点は削除する。
    private static func shredTraces(_ traces: [Note]) -> [ShredBranch] {
        var out: [ShredBranch] = []
        var order = 0
        for t in traces {
            guard t.isSlide else { continue }
            let w = max(1, t.w)
            let first = t.x - (w / 2)
            for k in 0..<w {
                let headX = first + k
                guard headX >= 0 && headX <= 255 else { continue }
                var validSegs: [(beat: Beat, absX: Int)] = []
                validSegs.reserveCapacity(t.segs.count)
                for s in t.segs {
                    let absX = headX + s.x
                    // はみ出してしまう中継点は削除する
                    if absX >= 0 && absX <= 255 {
                        validSegs.append((beat: s.beat, absX: absX))
                    }
                }
                guard !validSegs.isEmpty else { continue }
                out.append(ShredBranch(headBeat: t.beat, headX: headX, segs: validSegs, order: order))
                order += 1
            }
        }
        out.sort { a, b in
            if a.headBeat != b.headBeat { return a.headBeat < b.headBeat }
            return a.order < b.order
        }
        return out
    }

    private static func estimateHostSegmentCount(branches: [ShredBranch]) -> Int {
        var total = 2 // 先頭 2 点
        for b in branches {
            total += 3 + b.segs.count // 背骨移動 + 枝始点ワープ + seg群 + 背骨戻りワープ
        }
        total += 8 // 折り返し + 帰り道 + 垂直往復着地
        return total
    }

    // MARK: - 枝分かれ結合＋帰り道＋終点の直角垂直落下

    private static func buildHostSegments(
        hostBeat: Beat,
        hostX: Int,
        preEndBeat: Beat,
        endBeat: Beat,
        maxAbsBeat: Beat,
        branches: [ShredBranch]
    ) -> [Seg] {
        let leftRel = -hostX
        let rightRel = 255 - hostX
        let escapeToLeft = (hostX >= 128)

        let relPreEnd = (preEndBeat - hostBeat).reduced
        let relEnd = (endBeat - hostBeat).reduced
        let relMax = (maxAbsBeat - hostBeat).reduced

        var segs: [Seg] = []
        segs.reserveCapacity(estimateHostSegmentCount(branches: branches))

        // 1) 先頭 seg 2 点: 終点手前拍で始点位置キープ → 同じ拍で背骨側（左端 0）へ ΔP == 0 透明ワープ
        segs.append(Seg(beat: relPreEnd, x: 0))
        segs.append(Seg(beat: relPreEnd, x: leftRel))

        // 2) 全枝を始点拍昇順で背骨（左端 0）から ΔP == 0 透明ワープで出入りさせる
        var lastSpineBeat = relPreEnd
        for b in branches {
            let relHead = (b.headBeat - hostBeat).reduced
            let relHeadX = b.headX - hostX
            // 背骨を枝の始点拍へ移動
            segs.append(Seg(beat: relHead, x: leftRel))
            // 同じ拍で枝の始点 X へ ΔP == 0 透明ワープ
            segs.append(Seg(beat: relHead, x: relHeadX))

            var lastRelBeat = relHead
            for s in b.segs {
                let sb = ((b.headBeat + s.beat) - hostBeat).reduced
                segs.append(Seg(beat: sb, x: s.absX - hostX))
                lastRelBeat = sb
            }
            // 同じ拍で背骨（左端 0）へ ΔP == 0 透明ワープで戻る
            segs.append(Seg(beat: lastRelBeat, x: leftRel))
            lastSpineBeat = lastRelBeat
        }

        // 3) 折り返し地点 (maxBeat): 最後の枝が maxBeat より手前で終わった場合は左端を maxBeat まで伸ばす
        if lastSpineBeat != relMax {
            segs.append(Seg(beat: relMax, x: leftRel))
        }
        // maxBeat の左端 → 同じ maxBeat で右端 (255) へ ΔP == 0 透明ワープ
        segs.append(Seg(beat: relMax, x: rightRel))
        // 右端を真っ直ぐ降りて、終点手前拍 (E - 1 側) の右端へ
        segs.append(Seg(beat: relPreEnd, x: rightRel))

        // 4) 左右両端シンメトリーの垂直往復＋逃がし先着地（終点拍へ入る直前は必ず ΔX == 0）
        if !escapeToLeft {
            // 逃がし先が右端 (hostX < 128):
            // 終点手前拍で左端へワープ → 終点拍の左端へ垂直落下 → 終点手前拍の左端へ垂直復帰
            // → 終点手前拍で右端へワープ → 終点拍の右端へ垂直落下して着地
            segs.append(Seg(beat: relPreEnd, x: leftRel))
            segs.append(Seg(beat: relEnd, x: leftRel))
            segs.append(Seg(beat: relPreEnd, x: leftRel))
            segs.append(Seg(beat: relPreEnd, x: rightRel))
            segs.append(Seg(beat: relEnd, x: rightRel))
        } else {
            // 逃がし先が左端 (hostX >= 128):
            // 終点拍の右端へ垂直落下 → 終点手前拍の右端へ垂直復帰
            // → 終点手前拍で左端へワープ → 終点拍の左端へ垂直落下して着地
            segs.append(Seg(beat: relEnd, x: rightRel))
            segs.append(Seg(beat: relPreEnd, x: rightRel))
            segs.append(Seg(beat: relPreEnd, x: leftRel))
            segs.append(Seg(beat: relEnd, x: leftRel))
        }

        return segs
    }

    // MARK: - 開幕ワイプ栓

    /// 曲開始前 (<= -5000ms) に `type: 4` を 1 個置き、-2000ms より前で `+jump / -jump` を相殺する。
    private static func buildOpeningWipePlug(
        baseChart: ChartData,
        timingRecs: [SlideTimingRec],
        maxChartEndMs: Double
    ) -> (Note, [EffectPoint]) {
        let t0 = timingRecs[0]
        func beatToMs(_ b: Beat) -> Double {
            beatToMsWithTiming(b, recs: timingRecs)
        }
        func msToPreFirstTimingBeat(_ ms: Double) -> Double {
            t0.value + (ms - t0.ms) / t0.rate
        }

        // 既存ノーツ・既存 effect（Trace Wipe 含む）・先頭 timing の最小時刻よりさらに手前に置く
        var earliestMs = min(0.0, t0.ms)
        for e in baseChart.effects {
            earliestMs = min(earliestMs, beatToMs(e.beat))
        }
        for n in baseChart.notes {
            earliestMs = min(earliestMs, beatToMs(n.beat))
            for s in n.segs {
                earliestMs = min(earliestMs, beatToMs(n.beat + s.beat))
            }
        }

        // -2000ms より十分前かつ -5000ms 以下に収める
        let minusJumpMs = min(-4_500.0, earliestMs - 500.0)
        let wipeMs = min(openingWipeLatestMs, minusJumpMs - 500.0)
        let plusJumpMs = wipeMs - 500.0

        let plusBeat = Beat.nearest(msToPreFirstTimingBeat(plusJumpMs), den: 48).reduced
        let wipeBeat = Beat.nearest(msToPreFirstTimingBeat(wipeMs), den: 48).reduced
        let minusBeat = Beat.nearest(msToPreFirstTimingBeat(minusJumpMs), den: 48).reduced

        // 描画位置を曲末より十分奥へ固定するジャンプ量
        let neededJump = max(minOpeningWipeJumpMs, ceil((maxChartEndMs + 100_000.0) / 1000.0) * 1000.0)
        let wipe = Note(beat: wipeBeat, x: 128, w: 64, type: 4)
        let fxPlus = EffectPoint(beat: plusBeat, kind: .jump, value: neededJump)
        let fxMinus = EffectPoint(beat: minusBeat, kind: .jump, value: -neededJump)
        return (wipe, [fxPlus, fxMinus])
    }

    // MARK: - 本家互換の時刻・1/288 量子化・jump 拍逆算ヘルパー

    /// 本家 `SlideChart` と完全同一の規則で Beat → ms を計算する
    static func beatToMsWithTiming(_ b: Beat, recs: [SlideTimingRec]) -> Double {
        let t = b.jsonTriple
        let sb = SlideBeat(t.0, t.1, t.2)
        return slideBeatToMs(sb, recs: recs)
    }

    private static func slideBeatToMs(_ sb: SlideBeat, recs: [SlideTimingRec]) -> Double {
        var lo = 0
        var hi = recs.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if SlideBeat.lexLess(sb, recs[mid].beat) { hi = mid } else { lo = mid + 1 }
        }
        let r = recs[max(0, lo - 1)]
        return r.ms.addingProduct(r.rate, sb.value - r.value)
    }

    /// 本家 `SlideChart` の seg 2 段量子化 (`1/288` 拍) を通したときの整数 ms を返す
    private static func quantizedSegMs(hostBeat: Beat, relBeat: Beat, recs: [SlideTimingRec]) -> Int {
        let ht = hostBeat.jsonTriple
        let rt = relBeat.jsonTriple
        let hsb = SlideBeat(ht.0, ht.1, ht.2)
        let rsb = SlideBeat(rt.0, rt.1, rt.2)
        let sum = hsb.value + rsb.value
        var bar = slideRoundAway(sum)
        let frac = sum - Double(bar)
        var cell = slideRoundAway(frac * 288.0)
        if cell < 0 { bar -= 1; cell += 288 }
        let qb = SlideBeat(bar, cell, 288)
        let absMs = slideBeatToMs(qb, recs: recs)
        return slideTrunc(absMs)
    }

    /// ホスト始点から `1/288` 拍刻みで進め、実時間が +55〜95ms（目標 +80ms）になる終点拍と、
    /// 整数 ms が確実に `<= E - 1` になる最大の `1/288` 終点手前拍を逆算する。
    private static func findHostEndAndPreEnd(
        hostBeat: Beat,
        startMs: Int,
        recs: [SlideTimingRec]
    ) -> (endBeat: Beat, preEndBeat: Beat, endMs: Int)? {
        let baseNorm = hostBeat.normalizedBeat
        // 開始点の直近 1/288 格子から探索開始
        let startTickDouble = baseNorm.value * 288.0
        let startTick = Int(floor(startTickDouble))

        var bestTick: Int? = nil
        var bestEndMs = 0
        var bestDiff = Double.infinity

        // 十分広い範囲（最大 20 秒ぶん、または最大 12000 ステップ）を 1/288 拍ずつ探索
        for step in 1...12_000 {
            let tick = startTick + step
            let candAbs = Beat.ticks(tick, den: 288)
            if candAbs <= hostBeat { continue }
            let rel = (candAbs - hostBeat).reduced
            let ms = quantizedSegMs(hostBeat: hostBeat, relBeat: rel, recs: recs)
            let delta = ms - startMs
            if delta >= minHostDurationMs && delta <= maxHostDurationMs {
                let diff = abs(Double(delta) - targetHostDurationMs)
                if diff < bestDiff {
                    bestDiff = diff
                    bestTick = tick
                    bestEndMs = ms
                }
            } else if delta > maxHostDurationMs {
                break
            }
        }

        guard let endTick = bestTick else { return nil }
        let endBeat = Beat.ticks(endTick, den: 288).reduced

        // 終点手前拍: 整数 ms が確実に <= E - 1 になる最大の 1/288 格子点を探す
        var preTick = endTick - 1
        var preBeat: Beat? = nil
        while preTick > startTick {
            let candAbs = Beat.ticks(preTick, den: 288)
            if candAbs <= hostBeat { break }
            let rel = (candAbs - hostBeat).reduced
            let ms = quantizedSegMs(hostBeat: hostBeat, relBeat: rel, recs: recs)
            if ms <= bestEndMs - 1 {
                preBeat = candAbs.reduced
                break
            }
            preTick -= 1
        }
        guard let resolvedPreBeat = preBeat else { return nil }
        return (endBeat, resolvedPreBeat, bestEndMs)
    }

    /// `SlideBeat`（Float32 分数）経由の時刻が確実に `[minMs, maxMs]` に収まる `Beat` を生成する。
    private static func findEffectBeatInWindow(
        targetMs: Double,
        minMs: Double,
        maxMs: Double,
        recs: [SlideTimingRec]
    ) -> Beat {
        let rawBeat = msToBeatWithTiming(targetMs, recs: recs)
        let candidateDens = [10_000, 65_536, 262_144, 1_048_576]
        for den in candidateDens {
            let b = Beat.nearest(rawBeat, den: den).reduced
            let ms = beatToMsWithTiming(b, recs: recs)
            if ms >= minMs && ms <= maxMs {
                return b
            }
            // 近傍 +/- 1..4 ティックを探索して窓内に収める
            let whole = Int(floor(rawBeat))
            let baseTick = Int(((rawBeat - Double(whole)) * Double(den)).rounded())
            for offset in [1, -1, 2, -2, 3, -3, 4, -4] {
                let cb = Beat(whole, baseTick + offset, den).normalizedBeat.reduced
                let cms = beatToMsWithTiming(cb, recs: recs)
                if cms >= minMs && cms <= maxMs {
                    return cb
                }
            }
        }
        return Beat.nearest(rawBeat, den: 1_048_576).reduced
    }

    private static func msToBeatWithTiming(_ ms: Double, recs: [SlideTimingRec]) -> Double {
        var lo = 0
        var hi = recs.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if ms < recs[mid].ms { hi = mid } else { lo = mid + 1 }
        }
        let r = recs[max(0, lo - 1)]
        guard r.rate > 0 else { return r.value }
        return r.value + (ms - r.ms) / r.rate
    }

    private static func makeEffectMap(effects: [EffectPoint], beatToMs: (Beat) -> Double) -> EffectMap {
        guard !effects.isEmpty else { return .none }
        let events = effects.sorted { $0.beat < $1.beat }.map { e in
            EffectMap.Event(
                t: beatToMs(e.beat) / 1000.0,
                scroll: e.kind == .scroll ? e.value : nil,
                jumpMs: e.kind == .jump ? e.value : 0
            )
        }
        return EffectMap.make(events)
    }
}
