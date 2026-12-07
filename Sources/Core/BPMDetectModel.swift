import Foundation
import CryptoKit

// MARK: - BPM特定モード コアモデル・計算・ローカル永続化

/// 2つの測定マーカー間の「拍数」表現のパーサおよび正確な Beat 加算ヘルパー。
/// 整数 ("4")、小数 ("0.5", "1.25")、分数 ("1/2", "3/4", "1/3" など 0 < x <= 1 を含む)、
/// 帯分数 ("1:1/2", "2:3/4") に対応する。
enum BPMBeatSpan {
    /// 拍数・基準 Beat 入力の安全な上限（小数パースの既存上限と統一）
    static let maxBeatCount = 1_000_000

    /// 拍数文字列を正の Double として解釈する (不正または 0 以下なら nil)
    static func parse(_ text: String) -> Double? {
        guard let r = parseRational(text) else { return nil }
        let v = Double(r.m) + Double(r.n) / Double(r.d)
        return (v.isFinite && v > 0) ? v : nil
    }

    /// 拍数文字列を正確な帯分数 (m + n/d, 0 <= n < d, d >= 1, 合計 > 0) として解釈する
    static func parseRational(_ text: String) -> (m: Int, n: Int, d: Int)? {
        let s = normalize(text)
        guard !s.isEmpty else { return nil }

        // 1) 帯分数 "m:n/d"
        if let colon = s.firstIndex(of: ":") {
            let mPart = String(s[..<colon]).trimmingCharacters(in: .whitespaces)
            let fracPart = String(s[s.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard let m = Int(mPart), m >= 0,
                  let slash = fracPart.firstIndex(of: "/") else { return nil }
            let nPart = String(fracPart[..<slash]).trimmingCharacters(in: .whitespaces)
            let dPart = String(fracPart[fracPart.index(after: slash)...]).trimmingCharacters(in: .whitespaces)
            guard let n = Int(nPart), let d = Int(dPart),
                  m <= Self.maxBeatCount, n >= 0, d > 0, d <= Beat.maxSafeDenominator else { return nil }
            return normalizePositive(m: m, n: n, d: d)
        }

        // 2) 分数 "n/d" (0 < n/d <= 1 も n/d > 1 も両方対応)
        if let slash = s.firstIndex(of: "/") {
            let nPart = String(s[..<slash]).trimmingCharacters(in: .whitespaces)
            let dPart = String(s[s.index(after: slash)...]).trimmingCharacters(in: .whitespaces)
            guard let n = Int(nPart), let d = Int(dPart),
                  n > 0, d > 0, d <= Beat.maxSafeDenominator else { return nil }
            return normalizePositive(m: 0, n: n, d: d)
        }

        // 3) 整数
        if let intVal = Int(s) {
            guard intVal > 0, intVal <= Self.maxBeatCount else { return nil }
            return (intVal, 0, 1)
        }

        // 4) 小数 ("0.5", "0.25", "1.5" 等)
        guard let dbl = Double(s), dbl.isFinite, dbl > 0, dbl < 1_000_000 else { return nil }
        // 10進小数を最大 6 桁の有理数に変換して約分 (0.125 -> 1/8, 0.25 -> 1/4 等)
        let whole = Int(floor(dbl))
        let frac = dbl - Double(whole)
        if frac < 1e-9 {
            return whole > 0 ? (whole, 0, 1) : nil
        }
        // 小数点以下の桁数に応じて 10^k で正確に変換を試み、大きすぎる場合は 1024 分割に丸める
        if let dot = s.firstIndex(of: ".") {
            let decStr = String(s[s.index(after: dot)...])
            if decStr.count <= 6, let decInt = Int(decStr), decInt >= 0 {
                var pow10 = 1
                for _ in 0..<decStr.count { pow10 *= 10 }
                if let r = normalizePositive(m: whole, n: decInt, d: pow10) {
                    return r
                }
            }
        }
        let den = 1024
        let num = Int((frac * Double(den)).rounded())
        return normalizePositive(m: whole, n: num, d: den)
    }

    /// `base` に `spanText` の拍数を正確に加算して約分済みの `Beat` を返す
    static func add(_ spanText: String, to base: Beat) -> Beat? {
        guard let addR = parseRational(spanText) else { return nil }
        let b = base.reduced
        // b = b.m + b.n/b.d, addR = addR.m + addR.n/addR.d
        let g = gcdInt(b.d, addR.d)
        let lcmD = (b.d / g).multipliedReportingOverflow(by: addR.d)
        if !lcmD.overflow && lcmD.partialValue <= Beat.maxSafeDenominator {
            let d = lcmD.partialValue
            let mul1 = d / b.d
            let mul2 = d / addR.d
            let n1 = b.n.multipliedReportingOverflow(by: mul1)
            let n2 = addR.n.multipliedReportingOverflow(by: mul2)
            if !n1.overflow && !n2.overflow {
                let sumN = n1.partialValue.addingReportingOverflow(n2.partialValue)
                if !sumN.overflow {
                    let sumM = b.m.addingReportingOverflow(addR.m)
                    if !sumM.overflow {
                        return Beat(sumM.partialValue, sumN.partialValue, d).reduced
                    }
                }
            }
        }
        // 分母が大きすぎる場合は 1024 分割へフォールバック
        let total = b.value + Double(addR.m) + Double(addR.n) / Double(addR.d)
        guard total.isFinite, abs(total) <= 1e9 else { return nil }
        let ticks = Int((total * 1024.0).rounded())
        return Beat.ticks(ticks, den: 1024).reduced
    }

    /// 基準 Beat 文字列を解釈する（0 を許容: "0", "32", "16:1/2", "1/2" および全角文字対応）
    static func parseAnchorBeat(_ text: String) -> Beat? {
        let s = normalize(text)
        guard !s.isEmpty else { return nil }
        if s == "0" { return .zero }

        // 1) 帯分数 "m:n/d"
        if let colon = s.firstIndex(of: ":") {
            let mPart = String(s[..<colon]).trimmingCharacters(in: .whitespaces)
            let fracPart = String(s[s.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard let m = Int(mPart), m >= 0,
                  let slash = fracPart.firstIndex(of: "/") else { return nil }
            let nPart = String(fracPart[..<slash]).trimmingCharacters(in: .whitespaces)
            let dPart = String(fracPart[fracPart.index(after: slash)...]).trimmingCharacters(in: .whitespaces)
            guard let n = Int(nPart), let d = Int(dPart),
                  m <= Self.maxBeatCount, n >= 0, d > 0, d <= Beat.maxSafeDenominator else { return nil }
            let (q, _) = n.quotientAndRemainder(dividingBy: d)
            let sumM = m.addingReportingOverflow(q)
            guard !sumM.overflow, sumM.partialValue <= Self.maxBeatCount else { return nil }
            return Beat(m, n, d).reduced
        }

        // 2) 分数 "n/d"
        if let slash = s.firstIndex(of: "/") {
            let nPart = String(s[..<slash]).trimmingCharacters(in: .whitespaces)
            let dPart = String(s[s.index(after: slash)...]).trimmingCharacters(in: .whitespaces)
            guard let n = Int(nPart), let d = Int(dPart),
                  n >= 0, d > 0, d <= Beat.maxSafeDenominator,
                  n / d <= Self.maxBeatCount else { return nil }
            return Beat(0, n, d).reduced
        }

        // 3) 非負整数
        if let m = Int(s), m >= 0, m <= Self.maxBeatCount {
            return Beat(m, 0, 1)
        }

        return nil
    }

    /// 全角数字・記号を半角へ正規化する（時刻 ms 入力などでも共用可能）
    static func normalize(_ text: String) -> String {
        var out = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let map: [(String, String)] = [
            ("０", "0"), ("１", "1"), ("２", "2"), ("３", "3"), ("４", "4"),
            ("５", "5"), ("６", "6"), ("７", "7"), ("８", "8"), ("９", "9"),
            ("／", "/"), ("：", ":"), ("．", "."), ("。", "."), ("　", " ")
        ]
        for (k, v) in map {
            out = out.replacingOccurrences(of: k, with: v)
        }
        return out
    }

    private static func normalizePositive(m: Int, n: Int, d: Int) -> (m: Int, n: Int, d: Int)? {
        guard m >= 0, n >= 0, d > 0 else { return nil }
        let q = n / d
        let r = n % d
        let sumM = m.addingReportingOverflow(q)
        guard !sumM.overflow, sumM.partialValue <= Self.maxBeatCount else { return nil }
        let mm = sumM.partialValue
        if mm == 0 && r == 0 { return nil }
        if r == 0 { return (mm, 0, 1) }
        let g = gcdInt(r, d)
        return (mm, r / g, d / g)
    }
}

/// BPM特定モードで配置する測定用タップノーツ（実時間 ms ベース）。
/// 譜面本体 (.mc) とは分離して管理・ローカル保存される。
struct BPMDetectMarker: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    /// 譜面時刻 (ms)。再生・波形・SEと同一の chartTime 基準 (= sec * 1000)
    var timeMs: Double
    /// レーン横位置 (0...255)
    var x: Int
    /// ノーツ幅 (1...255)
    var w: Int
    /// 1つ前のマーカーからの拍数文字列 (例: "4", "1", "1/2", "3/4", "1:1/4")。先頭マーカーでは未使用
    var beatsFromPrev: String

    init(id: UUID = UUID(), timeMs: Double, x: Int, w: Int, beatsFromPrev: String = "4") {
        self.id = id
        self.timeMs = timeMs
        self.x = x
        self.w = w
        self.beatsFromPrev = beatsFromPrev
    }

    var timeSec: Double { timeMs / 1000.0 }
}

/// 1ノーツ目（最も早いマーカー）が紐づく基準 Beat。
struct BPMDetectAnchor: Codable, Equatable, Sendable {
    var m: Int
    var n: Int
    var d: Int

    init(_ beat: Beat) {
        let r = beat.reduced
        self.m = r.m
        self.n = r.n
        self.d = r.d
    }

    var beat: Beat { Beat(m, n, d).reduced }
}

/// 隣り合う2つの測定マーカー間の計算結果。
struct BPMDetectSegment: Equatable, Identifiable, Sendable {
    var id: UUID { toID }
    let index: Int
    let fromID: UUID
    let toID: UUID
    let fromBeat: Beat
    let toBeat: Beat
    let fromMs: Double
    let toMs: Double
    let spanBeats: Double
    let spanText: String
    /// 算出BPM (`60_000 * spanBeats / (toMs - fromMs)`)。不正値なら nil
    let bpm: Double?

    /// 仮グリッド／仮クリック用の拍時刻（秒）を生成する。
    /// `fromSec` を原点として `60 / bpm` 秒間隔で `range` 内の時刻を返す。
    /// - Parameters:
    ///   - range: 生成する秒範囲 `[lo, hi]`
    ///   - maxCount: 安全上限（デフォルト 512）。`allowStride` が true の場合は上限超過時に間引いて描画を維持し、
    ///               false の場合は上限で打ち切る（長区間や高BPMで無表示・無音にならないよう保護）。
    ///   - allowStride: 描画用の間引き許可フラグ（SE用途では false を指定）
    func previewBeatTimes(
        clampedTo range: ClosedRange<Double>,
        maxCount: Int = 512,
        allowStride: Bool = true
    ) -> [Double] {
        guard let bpm = bpm, bpm.isFinite, bpm >= 10, bpm <= 3000 else { return [] }
        let spb = 60.0 / bpm
        guard spb > 1e-4 else { return [] }
        let origin = fromMs / 1000.0
        let lo = max(range.lowerBound, 0.0)
        let hi = range.upperBound
        guard origin.isFinite, lo.isFinite, hi.isFinite, hi >= lo else { return [] }

        let rawStart = ceil((lo - origin) / spb - 1e-9)
        let rawEnd = floor((hi - origin) / spb + 1e-9)
        guard rawStart.isFinite, rawEnd.isFinite,
              abs(rawStart) < 1e15, abs(rawEnd) < 1e15 else { return [] }
        let kStart = Int(rawStart)
        let kEnd = Int(rawEnd)
        guard kEnd >= kStart else { return [] }

        let span = kEnd - kStart
        guard span < Int.max else { return [] }
        let totalCount = span + 1
        let limit = max(1, maxCount)
        let step: Int
        let effectiveEnd: Int
        if totalCount <= limit {
            step = 1
            effectiveEnd = kEnd
        } else if allowStride {
            // 画面描画で上限を超える高BPM/広ズーム時は等間隔に間引いて視認性を維持する
            step = max(2, Int(ceil(Double(totalCount) / Double(limit))))
            effectiveEnd = kEnd
        } else {
            step = 1
            effectiveEnd = kStart + limit - 1
        }

        var out: [Double] = []
        out.reserveCapacity(min(totalCount, limit))
        var k = kStart
        while k <= effectiveEnd {
            let t = origin + Double(k) * spb
            if t >= lo - 1e-6 && t <= hi + 1e-6 {
                out.append(t)
            }
            k += step
        }
        return out
    }
}

/// 算出BPMに対する整数 / 0.5刻みの丸め候補。
struct BPMRoundedCandidate: Equatable, Sendable {
    let value: Double
    let label: String
}

/// BPM特定モードの純粋な計算ロジック。
enum BPMDetectCalculator {
    /// マーカーを時刻昇順にソートして返す（同一時刻は ID 順で安定化）
    static func sortedMarkers(_ markers: [BPMDetectMarker]) -> [BPMDetectMarker] {
        markers.sorted {
            if abs($0.timeMs - $1.timeMs) > 1e-6 { return $0.timeMs < $1.timeMs }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    /// 1ノーツ目を既存の `TimeMap`（既存BPM＋オフセット）上の最寄りの拍（`snapDen` 分割）へピタッと揃える。
    static func snapFirstMarker(timeSec: Double, timeMap: TimeMap, snapDen: Int) -> (beat: Beat, timeMs: Double) {
        let den = max(1, snapDen)
        let rawBeat = max(0.0, timeMap.beat(atSec: max(0.0, timeSec)))
        let ticks = Int((rawBeat * Double(den)).rounded())
        let snapped = Beat.ticks(max(0, ticks), den: den).reduced
        let snappedSec = max(0.0, timeMap.sec(atBeat: snapped.value))
        return (snapped, snappedSec * 1000.0)
    }

    /// 全マーカーの紐づき Beat と、隣り合うマーカー間の区間BPMを算出する。
    static func compute(markers: [BPMDetectMarker], anchor: Beat) -> (
        ordered: [BPMDetectMarker],
        beatsByID: [UUID: Beat],
        segments: [BPMDetectSegment]
    ) {
        let ordered = sortedMarkers(markers)
        guard !ordered.isEmpty else { return ([], [:], []) }

        var beatsByID: [UUID: Beat] = [:]
        var segments: [BPMDetectSegment] = []

        var curBeat = anchor.reduced
        beatsByID[ordered[0].id] = curBeat

        for i in 1..<ordered.count {
            let prev = ordered[i - 1]
            let cur = ordered[i]
            let spanText = cur.beatsFromPrev
            let spanVal = BPMBeatSpan.parse(spanText) ?? 0
            let nextBeat = BPMBeatSpan.add(spanText, to: curBeat) ?? curBeat
            beatsByID[cur.id] = nextBeat

            let dtMs = cur.timeMs - prev.timeMs
            let bpm: Double?
            if dtMs > 1e-3, spanVal > 0 {
                let raw = 60_000.0 * spanVal / dtMs
                bpm = (raw.isFinite && raw >= 10 && raw <= 3000) ? raw : nil
            } else {
                bpm = nil
            }

            segments.append(BPMDetectSegment(
                index: i - 1,
                fromID: prev.id,
                toID: cur.id,
                fromBeat: curBeat,
                toBeat: nextBeat,
                fromMs: prev.timeMs,
                toMs: cur.timeMs,
                spanBeats: spanVal,
                spanText: spanText,
                bpm: bpm
            ))
            curBeat = nextBeat
        }

        return (ordered, beatsByID, segments)
    }

    /// 人間の合わせ誤差による端数が出ているとき、最寄りの整数 (±0.45) または 0.5 刻み (±0.25) の丸め候補を返す。
    static func roundedCandidate(_ bpm: Double) -> BPMRoundedCandidate? {
        guard bpm.isFinite, bpm >= 10, bpm <= 3000 else { return nil }
        let nearestInt = bpm.rounded()
        if abs(bpm - nearestInt) > 0.001 && abs(bpm - nearestInt) <= 0.45 {
            return BPMRoundedCandidate(value: nearestInt, label: String(Int(nearestInt)))
        }
        let nearestHalf = (bpm * 2.0).rounded() / 2.0
        if abs(bpm - nearestHalf) > 0.001 && abs(bpm - nearestHalf) <= 0.25 {
            return BPMRoundedCandidate(value: nearestHalf, label: String(format: "%.1f", nearestHalf))
        }
        return nil
    }
}

/// 譜面ごとのローカル補助データ（JSON 保存用）。
struct BPMDetectStoreData: Codable, Equatable, Sendable {
    /// マーカー時刻 (ms) の安全な上限（24時間）
    static let maxMarkerTimeMs: Double = 86_400_000.0

    var version: Int = 1
    var anchor: BPMDetectAnchor
    var markers: [BPMDetectMarker]
    var previewClick: Bool = false
    /// 1個目のノーツを既存BPM＋オフセットへ自動スナップするかどうか（デフォルト OFF）
    var snapFirstMarker: Bool = false

    enum CodingKeys: String, CodingKey {
        case version, anchor, markers, previewClick, snapFirstMarker
    }

    init(anchor: BPMDetectAnchor = BPMDetectAnchor(.zero),
         markers: [BPMDetectMarker] = [],
         previewClick: Bool = false,
         snapFirstMarker: Bool = false) {
        self.version = 1
        self.anchor = anchor
        self.markers = markers
        self.previewClick = previewClick
        self.snapFirstMarker = snapFirstMarker
    }

    /// 既存バージョンの JSON（`snapFirstMarker` キー無し）も壊さずに読み込める後方互換デコーダ。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        self.anchor = try c.decodeIfPresent(BPMDetectAnchor.self, forKey: .anchor) ?? BPMDetectAnchor(.zero)
        let rawMarkers = try c.decodeIfPresent([BPMDetectMarker].self, forKey: .markers) ?? []
        self.markers = rawMarkers.compactMap { m in
            guard m.timeMs.isFinite else { return nil }
            return BPMDetectMarker(
                id: m.id,
                timeMs: min(max(0.0, m.timeMs), Self.maxMarkerTimeMs),
                x: m.x,
                w: max(1, m.w),
                beatsFromPrev: m.beatsFromPrev.isEmpty ? "4" : m.beatsFromPrev
            )
        }
        self.previewClick = try c.decodeIfPresent(Bool.self, forKey: .previewClick) ?? false
        self.snapFirstMarker = try c.decodeIfPresent(Bool.self, forKey: .snapFirstMarker) ?? false
    }
}

/// `.mc` 本体を汚さず、アプリ内のローカル領域へ譜面ごとに BPM特定データを保存・復元する。
enum BPMDetectPersistence {
    static func defaultDirectory() -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        return base.appendingPathComponent("MalodySlideEditor/BPMDetect", isDirectory: true)
    }

    static func fileURL(for chartURL: URL, directory: URL? = nil) -> URL {
        let dir = directory ?? defaultDirectory()
        let key = chartURL.standardizedFileURL.path
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent("\(hex).json")
    }

    static func load(for chartURL: URL, directory: URL? = nil) -> BPMDetectStoreData? {
        let url = fileURL(for: chartURL, directory: directory)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(BPMDetectStoreData.self, from: data)
    }

    @discardableResult
    static func save(_ store: BPMDetectStoreData, for chartURL: URL, directory: URL? = nil) -> Bool {
        let dir = directory ?? defaultDirectory()
        let url = fileURL(for: chartURL, directory: dir)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(store)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
