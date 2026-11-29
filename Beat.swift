import Foundation

func gcdInt(_ a: Int, _ b: Int) -> Int {
    var x = abs(a)
    var y = abs(b)
    while y != 0 {
        let t = x % y
        x = y
        y = t
    }
    return x == 0 ? 1 : x
}

/// Malody の beat 表記 [整数部, 分子, 分母] (= 整数部 + 分子/分母)。
/// 表示も保存も mc ファイルと同じ「0拍始まり」。
struct Beat: Comparable, Hashable {
    var m: Int
    var n: Int
    var d: Int

    init(_ m: Int, _ n: Int, _ d: Int) {
        self.m = m
        self.n = n
        self.d = max(1, d)
    }

    static let zero = Beat(0, 0, 1)

    var numerator: Int { m * d + n }
    var value: Double { Double(m) + Double(n) / Double(d) }

    /// m + n/d を「0 <= n < d」の形に正規化する。
    /// m * d を計算しないので、分母が 4294967296 (2^32) など大きくても桁あふれしない。
    /// 負の n も floor で整数部へ繰り下げる (例: [0, -2, 4] → (-1, 2, 4))
    var normalized: (m: Int, n: Int, d: Int) {
        let dd = max(1, d)
        if n >= 0 && n < dd { return (m, n, dd) }
        let (q0, r0) = n.quotientAndRemainder(dividingBy: dd)
        if r0 < 0 {
            return (m + q0 - 1, r0 + dd, dd)
        }
        return (m + q0, r0, dd)
    }

    var normalizedBeat: Beat {
        let t = normalized
        return Beat(t.m, t.n, t.d)
    }

    /// 保存用の [整数部, 分子, 分母]。
    /// 負の拍は「整数部にマイナスをつけ、分子は 0 以上」にする (例: -11.5 拍 → [-12, 2, 4])。
    /// [0, -2, 4] のように分子にマイナスをつける書き方だと、本家 Malody で不具合になるため、保存のときに直す
    var json: [Int] {
        let t = jsonTriple
        return [t.0, t.1, t.2]
    }
    var label: String { "\(m):\(n)/\(d)" }

    /// 保存用の [整数部, 分子, 分母] (json と同じ値。配列を作らずに取り出す)
    var jsonTriple: (Int, Int, Int) {
        if n < 0 {
            return normalized
        }
        return (m, n, d)
    }

    var jsonValue: JSONValue {
        let t = jsonTriple
        return .array([.int(t.0), .int(t.1), .int(t.2)])
    }

    /// mc に書く形 [整数部,分子,分母] を、そのまま out へ足す
    func write(into out: inout [UInt8]) {
        let t = jsonTriple
        out.append(0x5B)
        JSONValue.writeInt(t.0, into: &out)
        out.append(0x2C)
        JSONValue.writeInt(t.1, into: &out)
        out.append(0x2C)
        JSONValue.writeInt(t.2, into: &out)
        out.append(0x5D)
    }

    init?(json: Any?) {
        guard let arr = json as? [NSNumber], arr.count >= 3 else { return nil }
        self.init(arr[0].intValue, arr[1].intValue, arr[2].intValue)
    }

    /// JSONValue から読む。要素が全部数で、3 個以上あるときだけ (以前の `[NSNumber]` と同じ条件)
    init?(json: JSONValue?) {
        guard let arr = json?.arrayOfInts, arr.count >= 3 else { return nil }
        self.init(arr[0], arr[1], arr[2])
    }

    /// t/den 拍 (負数も整数除算の floor で正確に分解)
    static func ticks(_ t: Int, den: Int) -> Beat {
        let dd = max(1, den)
        let (q0, r0) = t.quotientAndRemainder(dividingBy: dd)
        if r0 < 0 {
            return Beat(q0 - 1, r0 + dd, dd)
        }
        return Beat(q0, r0, dd)
    }

    /// 1/den 拍に最も近い Beat
    static func nearest(_ v: Double, den: Int) -> Beat {
        let dd = max(1, den)
        let whole = floor(v)
        let fracTicks = Int(((v - whole) * Double(dd)).rounded())
        return Beat(Int(whole), fracTicks, dd).normalizedBeat
    }

    // 比較: 正規化 (0 <= n < d) のうえで整数部を先に比べ、小数部どうしは 128 bit 乗算で厳密に比べる。
    // 分母が 4294967296 (2^32) どうしでも桁あふれせず、Double への丸め落ちも起きない
    static func == (a: Beat, b: Beat) -> Bool {
        let na = a.normalized
        let nb = b.normalized
        if na.m != nb.m { return false }
        if na.d == nb.d { return na.n == nb.n }
        let l = UInt(na.n).multipliedFullWidth(by: UInt(nb.d))
        let r = UInt(nb.n).multipliedFullWidth(by: UInt(na.d))
        return l.high == r.high && l.low == r.low
    }

    static func < (a: Beat, b: Beat) -> Bool {
        let na = a.normalized
        let nb = b.normalized
        if na.m != nb.m { return na.m < nb.m }
        if na.d == nb.d { return na.n < nb.n }
        let l = UInt(na.n).multipliedFullWidth(by: UInt(nb.d))
        let r = UInt(nb.n).multipliedFullWidth(by: UInt(na.d))
        return l.high != r.high ? l.high < r.high : l.low < r.low
    }

    func hash(into h: inout Hasher) {
        let t = normalized
        h.combine(t.m)
        if t.n == 0 {
            h.combine(0)
            h.combine(1)
        } else {
            let g = gcdInt(t.n, t.d)
            h.combine(t.n / g)
            h.combine(t.d / g)
        }
    }

    /// 2つの分母の最小公倍数。大きくなりすぎる (2^40 超) ときは nil
    private static func commonDen(_ da: Int, _ db: Int) -> Int? {
        let q = (da / gcdInt(da, db)).multipliedReportingOverflow(by: db)
        if q.overflow || q.partialValue > (1 << 40) { return nil }
        return q.partialValue
    }

    static func + (a: Beat, b: Beat) -> Beat {
        let na = a.normalized
        let nb = b.normalized
        guard let l = commonDen(na.d, nb.d) else { return nearest(a.value + b.value, den: 1_048_576) }
        let sumN = na.n * (l / na.d) + nb.n * (l / nb.d)
        return Beat(na.m + nb.m, sumN, l).normalizedBeat
    }

    static func - (a: Beat, b: Beat) -> Beat {
        let na = a.normalized
        let nb = b.normalized
        guard let l = commonDen(na.d, nb.d) else { return nearest(a.value - b.value, den: 1_048_576) }
        let diffN = na.n * (l / na.d) - nb.n * (l / nb.d)
        return Beat(na.m - nb.m, diffN, l).normalizedBeat
    }
}
