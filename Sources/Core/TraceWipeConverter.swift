import Foundation

/// 本家 Malody の「トレースワイプ（-2 秒より前に置いた無判定 type: 4 ワイプ + 1 組の +jump / -jump）」を
/// 編集時の見かけ位置（曲中）と保存時のマイナス側位置の間で相互変換する純粋ロジック。
enum TraceWipeConverter {
    /// 本家 Malody で -2.0 秒開始時に Miss なしで自動判定済みになる境界 (ms)
    static let autoJudgeCutoffMs: Double = -2170.0
    /// 変換後のトレースワイプを収める上限時刻 (ms)。-2170ms より十分手前に余裕を取る
    static let latestTraceNoteMs: Double = -3500.0
    /// 戻しジャンプ (-J) の基準配置時刻 (ms)。必ず -2.0 秒より前に置く
    static let defaultJumpBackMs: Double = -3000.0
    /// 開始ジャンプ (+J) と最先頭トレースワイプの間の余裕 (ms)
    static let jumpStartMarginMs: Double = 500.0

    struct ExtractResult {
        /// トレース編集用に復元された譜面（既存のトレース用 +jump/-jump は除去済み）
        var editingChart: ChartData
        /// 編集ロック対象（通常ノーツ・スライド・管理外のワイプ）の NoteID 集合
        var lockedNoteIDs: Set<NoteID>
        /// 既存のマイナス側から曲中へ復元したトレースワイプ数
        var restoredCount: Int
        /// 逆走・停止・負ジャンプ等で復元候補が複数あり、ヒント未一致のため先頭候補へ配置した件数
        var ambiguousCount: Int = 0
    }

    struct CommitResult {
        var chart: ChartData
        var hints: [TraceWipeHintEntry]
    }

    // MARK: - モード開始（既存トレースワイプの検出・一時復元）

    /// 既存譜面からマイナス側のトレースワイプと対応する +jump / -jump ペアを検出し、
    /// 曲中の見かけ位置へ一時的に戻した編集用 ChartData を返す。
    static func extractForEditing(from chart: ChartData, hints: [TraceWipeHintEntry] = []) -> ExtractResult {
        guard let fullSlide = try? MalodyChart.make(from: chart).slide,
              let t0 = fullSlide.timing.first,
              t0.rate > 0 else {
            return ExtractResult(
                editingChart: chart,
                lockedNoteIDs: Set(chart.notes.map(\.id)),
                restoredCount: 0
            )
        }

        let r0Full = Float(fullSlide.baseRate / t0.rate)
        guard r0Full > 0 else {
            return ExtractResult(
                editingChart: chart,
                lockedNoteIDs: Set(chart.notes.map(\.id)),
                restoredCount: 0
            )
        }

        // 各ノーツの時刻 (ms) を SlideChart と同じ基準で計算するヘルパー
        let timingRecs = fullSlide.timing
        func beatToMs(_ b: Beat) -> Double {
            beatToMsWithTiming(b, recs: timingRecs)
        }

        // 1) マイナス側 (-2000ms より前) にあるトレース用 +jump / -jump ペアを検出
        let pair = findTraceJumpPair(in: chart.effects, notes: chart.notes, beatToMs: beatToMs)

        // 2) ペアに挟まれた「type == 4 && seg なし && startMs < -2170ms」を管理対象トレースワイプとする
        var managedIndices = Set<Int>()
        if let pair {
            for (idx, note) in chart.notes.enumerated() {
                guard note.isWipe && !note.isSlide else { continue }
                let ms = beatToMs(note.beat)
                if ms < autoJudgeCutoffMs && ms >= pair.plusMs - 1e-3 && ms < pair.minusMs - 1e-3 {
                    managedIndices.insert(idx)
                }
            }
        }

        // 既存のトレースワイプもペアも無ければそのまま全ノーツロックで返す
        if pair == nil || managedIndices.isEmpty {
            return ExtractResult(
                editingChart: chart,
                lockedNoteIDs: Set(chart.notes.map(\.id)),
                restoredCount: 0
            )
        }

        // 3) 管理対象ワイプと +jump/-jump ペアを除いた「ベース譜面」を作成
        var baseChart = chart
        var lockedIDs = Set<NoteID>()
        var lockedNotes: [Note] = []
        lockedNotes.reserveCapacity(chart.notes.count - managedIndices.count)
        for (idx, note) in chart.notes.enumerated() {
            if !managedIndices.contains(idx) {
                lockedIDs.insert(note.id)
                lockedNotes.append(note)
            }
        }
        baseChart.notes = lockedNotes
        if let pair {
            let removeFx = Set([pair.plusIndex, pair.minusIndex])
            baseChart.effects = chart.effects.enumerated().compactMap { removeFx.contains($0.offset) ? nil : $0.element }
        }

        guard let baseSlide = try? MalodyChart.make(from: baseChart).slide,
              let baseT0 = baseSlide.timing.first,
              baseT0.rate > 0 else {
            return ExtractResult(
                editingChart: chart,
                lockedNoteIDs: Set(chart.notes.map(\.id)),
                restoredCount: 0
            )
        }
        let r0Base = Float(baseSlide.baseRate / baseT0.rate)
        let baseTimingRecs = baseSlide.timing

        // ヒント辞書（変換後シグネチャ -> 元の拍キュー）
        struct PlacedKey: Hashable {
            var beat: [Int]
            var x: Int
            var w: Int
        }
        var hintQueues: [PlacedKey: [Beat]] = [:]
        for h in hints {
            guard let origBeat = h.originalBeatValue else { continue }
            let key = PlacedKey(beat: h.placedBeat, x: h.x, w: h.w)
            hintQueues[key, default: []].append(origBeat)
        }

        // 4) 各管理対象ワイプの現在見かけ位置 u = P_full(tTrace) / r0Full を求め、
        //    ベース譜面上で同じ正規化見かけ位置になる時刻 tTarget へ逆算して復元する
        var editingChart = baseChart
        var restoredNotes = lockedNotes
        restoredNotes.reserveCapacity(chart.notes.count)

        let jumpBeatsApprox: Double = (pair != nil && t0.rate > 0) ? (pair!.jumpValue / t0.rate) : 0
        let jumpBeatsInt = jumpBeatsApprox.rounded()
        let isJumpIntegerBeats = abs(jumpBeatsApprox - jumpBeatsInt) < 1e-4
        var ambiguousCount = 0

        for idx in managedIndices.sorted() {
            var note = chart.notes[idx]
            let traceMs = beatToMs(note.beat)
            let uTarget = fullSlide.pNow(traceMs) / Double(r0Full)

            let normBeat = note.beat.normalizedBeat
            let key = PlacedKey(beat: [normBeat.m, normBeat.n, normBeat.d], x: note.x, w: note.w)
            let hintBeat: Beat?
            if var q = hintQueues[key], !q.isEmpty {
                hintBeat = q.removeFirst()
                if q.isEmpty {
                    hintQueues.removeValue(forKey: key)
                } else {
                    hintQueues[key] = q
                }
            } else {
                hintBeat = nil
            }
            let hintMs = hintBeat.map { beatToMsWithTiming($0, recs: baseTimingRecs) }

            let inv = invertNormalizedPosition(uTarget, in: baseSlide, r0: Double(r0Base), hintMs: hintMs)
            let targetMs = inv?.ms ?? uTarget
            if inv?.ambiguous == true {
                ambiguousCount += 1
            }

            if let hb = hintBeat, let hms = hintMs, abs(hms - targetMs) <= 0.5 {
                note.beat = hb
            } else {
                let rawBeat = msToBeatWithTiming(targetMs, recs: baseTimingRecs)
                // ジャンプ量がちょうど整数拍で、復元先も元の小数部と一致するなら元の分母をそのまま維持する
                if isJumpIntegerBeats {
                    let shifted = Beat(note.beat.m + Int(jumpBeatsInt), note.beat.n, note.beat.d).normalizedBeat
                    if abs(shifted.value - rawBeat) < 1e-4 {
                        note.beat = shifted
                    } else {
                        note.beat = snapBeat(rawBeat, recs: baseTimingRecs)
                    }
                } else {
                    note.beat = snapBeat(rawBeat, recs: baseTimingRecs)
                }
            }
            restoredNotes.append(note)
        }
        editingChart.notes = restoredNotes

        return ExtractResult(
            editingChart: editingChart,
            lockedNoteIDs: lockedIDs,
            restoredCount: managedIndices.count,
            ambiguousCount: ambiguousCount
        )
    }

    // MARK: - モード終了（曲中のトレースワイプをマイナス側 + 1 組の jump ペアへ変換）

    /// トレースモード終了時に、ロック対象外の type: 4 ワイプ（seg なし）を
    /// すべて -3500ms 以前のマイナス側へ自動退避し、1 組の +jump / -jump を生成する。
    static func commit(editingChart: ChartData, lockedNoteIDs: Set<NoteID>) -> ChartData {
        commitWithHints(editingChart: editingChart, lockedNoteIDs: lockedNoteIDs).chart
    }

    /// `commit` と同じ変換を行い、再編集時の逆走・停止区間復元用ヒント一覧も併せて返す。
    static func commitWithHints(editingChart: ChartData, lockedNoteIDs: Set<NoteID>) -> CommitResult {
        var baseNotes: [Note] = []
        var traceWipes: [Note] = []
        baseNotes.reserveCapacity(editingChart.notes.count)

        for note in editingChart.notes {
            if !lockedNoteIDs.contains(note.id) && note.isWipe && !note.isSlide {
                traceWipes.append(note)
            } else {
                baseNotes.append(note)
            }
        }

        // トレースワイプが 0 個なら、そのまま返す（既存の jump ペアはモード開始時に除去済み）
        if traceWipes.isEmpty {
            return CommitResult(chart: editingChart, hints: [])
        }

        // ベース譜面（通常ノーツ + モード中に作られた非ワイプノーツ）の視覚位置マップを構築
        var baseChart = editingChart
        baseChart.notes = baseNotes

        guard let baseSlide = try? MalodyChart.make(from: baseChart).slide,
              let t0 = baseSlide.timing.first,
              t0.rate > 0 else {
            return CommitResult(chart: editingChart, hints: [])
        }
        let r0Base = Float(baseSlide.baseRate / t0.rate)
        guard r0Base > 0 else { return CommitResult(chart: editingChart, hints: []) }

        let timingRecs = baseSlide.timing
        func beatToMs(_ b: Beat) -> Double {
            beatToMsWithTiming(b, recs: timingRecs)
        }

        // 1) 各トレースワイプの目標見かけ位置 u_i = P_base(targetMs_i) / r0Base (ms 単位) を算出
        let targetUs: [Double] = traceWipes.map { wipe in
            let ms = beatToMs(wipe.beat)
            return baseSlide.pNow(ms) / Double(r0Base)
        }

        guard let maxU = targetUs.max() else {
            return CommitResult(chart: editingChart, hints: [])
        }

        // 2) 戻しジャンプ (-J) の安全上限時刻を決定:
        //    -3000ms 以下、かつ先頭 timing・既存 effect・既存ノーツ（始点・seg の負拍含む）すべてより手前
        var earliestBoundaryMs = t0.ms
        for e in baseChart.effects {
            earliestBoundaryMs = min(earliestBoundaryMs, beatToMs(e.beat))
        }
        for n in baseNotes {
            earliestBoundaryMs = min(earliestBoundaryMs, beatToMs(n.beat))
            for s in n.segs {
                earliestBoundaryMs = min(earliestBoundaryMs, beatToMs(n.beat + s.beat))
            }
        }
        let safeJumpBackMs = min(defaultJumpBackMs, earliestBoundaryMs - 500.0)
        let safeLatestNoteMs = min(latestTraceNoteMs, safeJumpBackMs - 500.0)

        // 3) 必要ジャンプ量 J (ms) を決定（先頭 timing の整数拍ぶんに切り上げ、端数を 0.001ms 単位で丸める）
        let rawJ = max(1000.0, maxU - safeLatestNoteMs)
        let jBeats = max(1, Int(ceil(rawJ / t0.rate)))
        let exactJ = Double(jBeats) * t0.rate
        let jumpMs = (exactJ * 1000.0).rounded() / 1000.0

        // 4) 各トレースワイプをマイナス側の拍へ変換
        //    先頭 timing 以前の ms = t0.ms + (beat - t0.value) * t0.rate なので
        //    beat = t0.value + (ms - t0.ms) / t0.rate
        func msToPreFirstTimingBeat(_ ms: Double) -> Double {
            t0.value + (ms - t0.ms) / t0.rate
        }

        var convertedWipes: [Note] = []
        convertedWipes.reserveCapacity(traceWipes.count)
        var hints: [TraceWipeHintEntry] = []
        hints.reserveCapacity(traceWipes.count)
        var minTraceMs = Double.infinity
        var maxTraceMs = -Double.infinity

        for (i, orig) in traceWipes.enumerated() {
            var wipe = orig
            let targetMs = targetUs[i] - jumpMs
            let rawBeat = msToPreFirstTimingBeat(targetMs)

            // 元の拍からちょうど jBeats 引いた位置と一致するなら元の分母をそのまま保持する
            let shifted = Beat(orig.beat.m - jBeats, orig.beat.n, orig.beat.d).normalizedBeat
            if abs(shifted.value - rawBeat) < 1e-4 {
                wipe.beat = shifted
            } else {
                wipe.beat = snapBeat(rawBeat, recs: timingRecs)
            }
            let placedMs = beatToMs(wipe.beat)
            minTraceMs = min(minTraceMs, placedMs)
            maxTraceMs = max(maxTraceMs, placedMs)
            convertedWipes.append(wipe)
            hints.append(TraceWipeHintEntry(placedBeat: wipe.beat, x: wipe.x, w: wipe.w, originalBeat: orig.beat))
        }

        // 5) +J（最先頭トレースワイプの少し前）と -J（-3.0 秒付近または最先頭境界より手前）の拍を決定
        let rawStartMs = minTraceMs - jumpStartMarginMs
        let rawStartBeat = msToPreFirstTimingBeat(rawStartMs)
        let jumpStartBeat = floorCleanBeat(rawStartBeat, strictlyBeforeMs: minTraceMs, beatToMs: beatToMs)

        // -J は必ず maxTraceMs より後 かつ upperBoundMs より前
        let upperBoundMs = min(-2000.0, earliestBoundaryMs)
        let rawBackMs = min(safeJumpBackMs, max(maxTraceMs + 250.0, (maxTraceMs + upperBoundMs) * 0.5))
        let rawBackBeat = msToPreFirstTimingBeat(rawBackMs)
        let jumpBackBeat = pickCleanBeatBetween(
            rawBeat: rawBackBeat,
            strictlyAfterMs: maxTraceMs,
            strictlyBeforeMs: upperBoundMs,
            beatToMs: beatToMs
        )

        var result = baseChart
        result.notes = baseNotes + convertedWipes
        result.effects.append(EffectPoint(beat: jumpStartBeat, kind: .jump, value: jumpMs))
        result.effects.append(EffectPoint(beat: jumpBackBeat, kind: .jump, value: -jumpMs))
        result.effects.sort { $0.beat < $1.beat }
        return CommitResult(chart: result, hints: hints)
    }

    // MARK: - 内部ヘルパー

    private struct JumpPair {
        var plusIndex: Int
        var minusIndex: Int
        var plusMs: Double
        var minusMs: Double
        var jumpValue: Double
    }

    /// マイナス側 (-2000ms より前) にある相殺ペア (+J, -J) のうち、
    /// トレースワイプを最も多く内包するペアを返す。
    private static func findTraceJumpPair(
        in effects: [EffectPoint],
        notes: [Note],
        beatToMs: (Beat) -> Double
    ) -> JumpPair? {
        struct FxItem {
            var index: Int
            var ms: Double
            var kind: EffectPoint.Kind
            var value: Double
        }

        let items: [FxItem] = effects.enumerated().map { idx, e in
            FxItem(index: idx, ms: beatToMs(e.beat), kind: e.kind, value: e.value)
        }.sorted { a, b in
            a.ms != b.ms ? a.ms < b.ms : a.index < b.index
        }

        // 候補トレースワイプの情報一覧
        let wipeCandidates: [(ms: Double, x: Int, w: Int)] = notes.compactMap { n in
            guard n.isWipe && !n.isSlide else { return nil }
            let ms = beatToMs(n.beat)
            return ms < autoJudgeCutoffMs ? (ms: ms, x: n.x, w: n.w) : nil
        }

        var best: (pair: JumpPair, count: Int)? = nil
        for i in items.indices {
            let a = items[i]
            guard a.kind == .jump, a.value > 0, a.ms < -2000.0 else { continue }
            for j in (i + 1)..<items.count {
                let b = items[j]
                if b.ms >= -2000.0 { break }
                // 途中に scroll 変化があるペアはトレース用とみなさない
                if b.kind == .scroll { break }
                if b.kind == .jump && b.value < 0 {
                    let tol = max(1.0, abs(a.value) * 1e-4)
                    if abs(a.value + b.value) <= tol && b.ms > a.ms {
                        let enclosedWipes = wipeCandidates.filter { $0.ms >= a.ms - 1e-3 && $0.ms < b.ms - 1e-3 }
                        let enclosed = enclosedWipes.count
                        // Trace Slide Layer の開幕ワイプ栓（x=128, w=64, <= -5000ms, jump >= 999999 で曲末+100s奥へ固定）を誤認識しない
                        let isOpeningWipePlug = (
                            enclosed == 1
                            && a.value >= TraceLayerCompiler.minOpeningWipeJumpMs - 1.0
                            && enclosedWipes[0].x == 128
                            && enclosedWipes[0].w == 64
                            && enclosedWipes[0].ms <= TraceLayerCompiler.openingWipeLatestMs + 1.0
                            && (enclosedWipes[0].ms + a.value) >= 900_000.0
                        )
                        if enclosed > 0 && !isOpeningWipePlug {
                            let candidate = JumpPair(
                                plusIndex: a.index,
                                minusIndex: b.index,
                                plusMs: a.ms,
                                minusMs: b.ms,
                                jumpValue: a.value
                            )
                            if best == nil || enclosed > best!.count {
                                best = (candidate, enclosed)
                            }
                        }
                        break
                    }
                }
            }
        }
        return best?.pair
    }

    /// SlideChart と同じ規則で Beat → ms を計算する
    private static func beatToMsWithTiming(_ b: Beat, recs: [SlideTimingRec]) -> Double {
        let t = b.jsonTriple
        let sb = SlideBeat(t.0, t.1, t.2)
        var lo = 0
        var hi = recs.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if SlideBeat.lexLess(sb, recs[mid].beat) { hi = mid } else { lo = mid + 1 }
        }
        let idx = max(0, lo - 1)
        let r = recs[idx]
        return r.ms.addingProduct(r.rate, b.value - r.value)
    }

    private enum InvertCandidate {
        case point(Double)
        case interval(Double, Double)
    }

    /// 近接する点・区間候補を統合し、単純な速度変化境界が誤って「複数候補」扱いされるのを防ぐ
    private static func deduplicateCandidates(_ raw: [InvertCandidate]) -> [InvertCandidate] {
        let tol = 0.5
        var intervals: [(Double, Double)] = []
        var points: [Double] = []
        for c in raw {
            switch c {
            case .interval(let lo, let hi):
                if hi >= lo { intervals.append((lo, hi)) }
            case .point(let t):
                points.append(t)
            }
        }
        intervals.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
        var mergedIntervals: [(Double, Double)] = []
        for iv in intervals {
            if let last = mergedIntervals.last, iv.0 <= last.1 + tol {
                mergedIntervals[mergedIntervals.count - 1] = (last.0, max(last.1, iv.1))
            } else {
                mergedIntervals.append(iv)
            }
        }
        points.sort()
        var keptPoints: [Double] = []
        for p in points {
            let insideInterval = mergedIntervals.contains { p >= $0.0 - tol && p <= $0.1 + tol }
            if insideInterval { continue }
            if let last = keptPoints.last, abs(p - last) <= tol { continue }
            keptPoints.append(p)
        }
        var out: [InvertCandidate] = []
        out.reserveCapacity(mergedIntervals.count + keptPoints.count)
        for iv in mergedIntervals { out.append(.interval(iv.0, iv.1)) }
        for p in keptPoints { out.append(.point(p)) }
        out.sort { a, b in
            let ka: Double = { switch a { case .point(let t): return t; case .interval(let lo, _): return lo } }()
            let kb: Double = { switch b { case .point(let t): return t; case .interval(let lo, _): return lo } }()
            return ka < kb
        }
        return out
    }

    /// ベース譜面上で `pNow(t) / r0 == uTarget` を満たす時刻 t (ms) を逆算する。
    /// - `hintMs` がある場合: 全候補（マイナス側外挿・逆走・停止区間含む）から最も近い解を選ぶ。
    /// - `hintMs` がない場合: 曲中 (t >= 0) を優先し、なければ全マイナス側まで探索。候補が複数または停止区間なら `ambiguous = true`。
    private static func invertNormalizedPosition(
        _ uTarget: Double,
        in slide: SlideChart,
        r0: Double,
        hintMs: Double? = nil
    ) -> (ms: Double, ambiguous: Bool)? {
        guard r0 > 0, !slide.carriers.isEmpty else { return nil }
        let pTarget = uTarget * r0
        let carriers = slide.carriers

        var raw: [InvertCandidate] = []

        // 先頭キャリアより前 (外挿区間: rate = carriers[0].rate、下限なし)
        let c0 = carriers[0]
        if c0.rate != 0 {
            let t = c0.startMs + (pTarget - c0.startPos) / Double(c0.rate)
            if t.isFinite && t <= c0.startMs + 1e-3 {
                raw.append(.point(min(t, c0.startMs)))
            }
        }

        for i in carriers.indices {
            let c = carriers[i]
            let nextMs = (i + 1 < carriers.count) ? carriers[i + 1].startMs : Double.infinity
            if c.rate == 0 {
                if abs(c.startPos - pTarget) <= max(1.0, abs(r0) * 1.0) {
                    raw.append(.interval(c.startMs, nextMs))
                }
                continue
            }
            let t = c.startMs + (pTarget - c.startPos) / Double(c.rate)
            if t.isFinite && t >= c.startMs - 1e-3 && t <= nextMs + 1e-3 {
                raw.append(.point(min(max(t, c.startMs), nextMs)))
            }
        }

        let candidates = deduplicateCandidates(raw)
        guard !candidates.isEmpty else { return nil }

        if let hint = hintMs {
            var bestMs = 0.0
            var bestDist = Double.infinity
            for c in candidates {
                let picked: Double
                let dist: Double
                switch c {
                case .point(let t):
                    picked = t
                    dist = abs(t - hint)
                case .interval(let lo, let hi):
                    if hint >= lo && hint <= hi {
                        picked = hint
                        dist = 0.0
                    } else if hint < lo {
                        picked = lo
                        dist = lo - hint
                    } else {
                        picked = hi
                        dist = hint - hi
                    }
                }
                if dist < bestDist {
                    bestDist = dist
                    bestMs = picked
                }
            }
            return (bestMs, false)
        }

        // ヒントなし: まず t >= 0 の候補を優先し、無ければマイナス側候補を使う
        var nonNegativeRaw: [InvertCandidate] = []
        for c in candidates {
            switch c {
            case .point(let t):
                if t >= -1e-3 { nonNegativeRaw.append(.point(max(0.0, t))) }
            case .interval(let lo, let hi):
                if hi >= -1e-3 { nonNegativeRaw.append(.interval(max(0.0, lo), max(0.0, hi))) }
            }
        }
        let pool = nonNegativeRaw.isEmpty ? candidates : deduplicateCandidates(nonNegativeRaw)
        guard let first = pool.first else { return nil }

        let pickedMs: Double
        let isStopInterval: Bool
        switch first {
        case .point(let t):
            pickedMs = t
            isStopInterval = false
        case .interval(let lo, let hi):
            pickedMs = lo
            isStopInterval = (hi - lo) > 0.5
        }
        let ambiguous = pool.count > 1 || isStopInterval
        return (pickedMs, ambiguous)
    }

    /// SlideChart と同じ規則で ms → Beat を計算する（t0.delay != 0 にも対応）
    private static func msToBeatWithTiming(_ ms: Double, recs: [SlideTimingRec]) -> Double {
        guard let first = recs.first, first.rate > 0 else { return 0 }
        if ms <= first.ms {
            return first.value + (ms - first.ms) / first.rate
        }
        var lo = 0
        var hi = recs.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if recs[mid].ms <= ms { lo = mid + 1 } else { hi = mid }
        }
        let idx = max(0, lo - 1)
        let r = recs[idx]
        guard r.rate > 0 else { return r.value }
        return r.value + (ms - r.ms) / r.rate
    }

    /// 誤差 0.5ms 以内なら 1/192 拍、それで足りなければ 1/1920 拍で綺麗に丸める
    private static func snapBeat(_ rawBeat: Double, recs: [SlideTimingRec]) -> Beat {
        let b192 = Beat.nearest(rawBeat, den: 192).reduced
        let rawMs: Double
        if let first = recs.first {
            // rawBeat の ms を同じ timing 配列から算出
            var idx = 0
            for i in recs.indices where recs[i].value <= rawBeat { idx = i }
            let r = recs[idx]
            rawMs = r.ms.addingProduct(r.rate, rawBeat - r.value)
            _ = first
        } else {
            rawMs = 0
        }
        let errMs = abs(beatToMsWithTiming(b192, recs: recs) - rawMs)
        if errMs <= 0.5 { return b192 }
        return Beat.nearest(rawBeat, den: 1920).reduced
    }

    /// strictlyBeforeMs より手前になる綺麗な拍を返す（整数拍 → 1/4 → 1/16 → 1/192）
    private static func floorCleanBeat(_ rawBeat: Double, strictlyBeforeMs: Double, beatToMs: (Beat) -> Double) -> Beat {
        let intBeat = Beat(Int(floor(rawBeat)), 0, 1)
        if beatToMs(intBeat) < strictlyBeforeMs - 1e-3 {
            return intBeat
        }
        for den in [4, 16, 192] {
            let b = Beat.ticks(Int(floor(rawBeat * Double(den))) - 1, den: den).reduced
            if beatToMs(b) < strictlyBeforeMs - 1e-3 {
                return b
            }
        }
        return Beat.nearest(rawBeat - 0.01, den: 192).reduced
    }

    /// strictlyAfterMs と strictlyBeforeMs の間に収まる綺麗な拍を返す
    private static func pickCleanBeatBetween(
        rawBeat: Double,
        strictlyAfterMs: Double,
        strictlyBeforeMs: Double,
        beatToMs: (Beat) -> Double
    ) -> Beat {
        for den in [1, 4, 16, 192] {
            let b = Beat.nearest(rawBeat, den: den).reduced
            let ms = beatToMs(b)
            if ms > strictlyAfterMs + 1e-3 && ms < strictlyBeforeMs - 1e-3 {
                return b
            }
        }
        return Beat.nearest(rawBeat, den: 1920).reduced
    }
}
