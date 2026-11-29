import Foundation
import CoreGraphics
import ImageIO

// Lua プラグイン (別スレッドで動く) から、メインスレッドの EditorState を触るための橋渡し。
// ・Lua 側の Editor:〇〇() は、JavaScript 側で native("コマンド名", 引数…) に変換されて、ここの handle に届く
// ・譜面を書き換えるコマンドは、メインスレッドで実行する (DispatchQueue.main.sync)
// ・1回の Run() = Undo 1回分。最初に書き換えたときに pushUndo し、Run() が終わる (または画面にダイアログを出す) ときに chartChanged を1回だけ呼ぶ
// ・ShowMessage / GetUserInput / GetUserOption / ReadBytesSelect は、画面にダイアログ (ファイル選択) を出して、答えが返るまで Lua 側を待たせる

/// 実行の中断 (停止ボタン) を、別スレッドから安全に読み書きするための旗
final class PluginCancel {
    private let lock = NSLock()
    private var flag = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    func cancel() {
        lock.lock()
        flag = true
        lock.unlock()
    }
}

/// プラグインが出した ShowMessage / GetUserInput の画面表示 (1つ出ている間、Lua は待っている)
final class PluginDialog: Identifiable {
    enum Kind {
        case message
        case input
        case choice // GetUserOption: 選択肢の一覧から1つ選ばせる (答えは、選んだ番号を文字列にしたもの)
        case imagePreview // ShowImagePreview: 画像のプレビューを見ながら 長さ / 分割数 / しきい値 / 反転 を決めさせる (答えは "長さ 分割数 しきい値 反転(0/1)")
    }

    let id = UUID()
    let kind: Kind
    let title: String
    let message: String
    let defaultText: String
    let options: [String]
    let imageData: Data? // imagePreview のとき: プレビューする画像の元のデータ
    let imageParams: PluginImageParams? // imagePreview のとき: 最初の設定
    private var completion: ((String?) -> Void)?

    init(kind: Kind, title: String, message: String, defaultText: String = "", options: [String] = [],
         imageData: Data? = nil, imageParams: PluginImageParams? = nil,
         completion: ((String?) -> Void)? = nil) {
        self.kind = kind
        self.title = title
        self.message = message
        self.defaultText = defaultText
        self.options = options
        self.imageData = imageData
        self.imageParams = imageParams
        self.completion = completion
    }

    /// 答えを返して、待っている Lua を再開させる。2回呼んでも、2回目は何もしない
    func finish(_ text: String?) {
        let c = completion
        completion = nil
        c?(text)
    }

    deinit {
        finish(nil)
    }
}

final class PluginBridge {
    private weak var state: EditorState?
    let pluginName: String
    let assetDir: URL? // スプライトの画像を探すフォルダ (プラグインのファイルがあるフォルダ)
    let cancel = PluginCancel()

    // メインスレッドだけで触る
    private var undoPushed = false
    private var dirty = false
    private var indexMap: [NoteID: Int] = [:]
    private var sortedCache: [NoteID]? = nil
    private var pendingSlides = Set<NoteID>() // AddNote(2048) で作った、まだ seg を持たないスライド

    // 複数のスレッドから触る
    private let lock = NSLock()
    private var logText = ""
    private var unsupportedList: [String] = []
    private var notified = false // プラグイン自身が ShowMessage / ShowTip で知らせたか (終了時の「実行しました」で上書きしないため)
    private var clickXValue: Double = 127 // 操作型プラグインに渡す、いま触れているレーン上の位置
    private var clickBeatSnapped = Beat.zero
    private var clickBeatFreeValue: Double = 0
    private var deadline: Date? = nil // この時刻を過ぎたら、実行を止める (操作型の1イベントの時間制限)
    private let nullJSON = "[null]"

    /// img2hold 用の合図 (このエディタ独自)。GetUserInput の見出しがこれで始まるときは、ダイアログを出さずに、ホールドを一括で置く。
    /// LuaEngineSource.swift (自動生成) に新しい関数を足さなくても、Lua から一括の入口を呼べるようにするための通り道
    static let bulkHoldsTag = "@@BM_ADD_HOLDS@@"

    /// quad_InOut / quad_OutIn 用の合図 (このエディタ独自)。bulkHoldsTag と同じ通り道で、見出しがこれで始まる GetUserInput は、
    /// ダイアログを出さずに、ウィップを全部まとめて置く (1個ずつ AddNote / SetNoteBeat / SetNoteX / SetNoteWidth を呼ぶと、
    /// ノーツ 1個につき 4回もメインスレッドとやり取りして、そのたびに画面が描き直されるので、何分も掛かる)
    static let bulkWipesTag = "@@MSE_ADD_WIPES@@"

    init(state: EditorState?, pluginName: String, assetDir: URL? = nil) {
        self.state = state
        self.pluginName = pluginName
        self.assetDir = assetDir
    }

    /// 触れている位置を、プラグインに渡す値として覚える (GetClickX / GetClickBeat / GetClickBeatFree)
    func setClick(x: Double, snapped: Beat, free: Double) {
        lock.lock()
        clickXValue = x
        clickBeatSnapped = snapped
        clickBeatFreeValue = free
        lock.unlock()
    }

    func setDeadline(_ d: Date?) {
        lock.lock()
        deadline = d
        lock.unlock()
    }

    /// 新しい操作 (ドラッグなど) の始まり。この操作の最初の書き換えで、Undo を1つ積む
    func beginGesture() {
        undoPushed = false
    }

    // MARK: - Lua スレッドから呼ばれる入口

    func handle(_ name: String, _ argsJSON: String) -> String {
        switch name {
        case "poll":
            if cancel.isCancelled { return "[true]" }
            lock.lock()
            let limit = deadline
            lock.unlock()
            if let d = limit, Date() > d { return "[true]" }
            return "[false]"
        case "log":
            let a = parseArgs(argsJSON)
            lock.lock()
            logText += text(a, 0)
            lock.unlock()
            return nullJSON
        case "unsupported":
            let a = parseArgs(argsJSON)
            let n = text(a, 0)
            lock.lock()
            if !unsupportedList.contains(n) { unsupportedList.append(n) }
            lock.unlock()
            return nullJSON
        case "clickX":
            lock.lock()
            let v = clickXValue
            lock.unlock()
            return json(v)
        case "clickBeat":
            lock.lock()
            let b = clickBeatSnapped
            lock.unlock()
            return json(beatArr(b))
        case "clickBeatFree":
            lock.lock()
            let f = clickBeatFreeValue
            lock.unlock()
            return json(beatArr(Beat.nearest(f, den: 1_048_576)))
        case "message":
            // ShowMessage: OK を押させて止めると、作譜の邪魔になる。答えは要らないので、画面の下に出すだけで、すぐ続ける
            // (長い文章は、Adv. メニューの「出力」欄にも残す)
            let s = text(parseArgs(argsJSON), 0)
            if s.isEmpty { return nullJSON }
            lock.lock()
            logText += "[メッセージ] " + s + "\n"
            notified = true
            lock.unlock()
            notice(s)
            return nullJSON
        case "input":
            let inputArgs = parseArgs(argsJSON)
            // このエディタ独自 (img2hold 用): 見出しが bulkHoldsTag で始まるときは、ダイアログを出さずに、ホールドを一括で置く
            if text(inputArgs, 0).hasPrefix(PluginBridge.bulkHoldsTag) { return bulkHolds(inputArgs) }
            // このエディタ独自 (quad_InOut / quad_OutIn 用): 見出しが bulkWipesTag で始まるときは、ダイアログを出さずに、ウィップを一括で置く
            if text(inputArgs, 0).hasPrefix(PluginBridge.bulkWipesTag) { return bulkWipes(inputArgs) }
            // 操作型プラグインはメインスレッドで動くので、答えを待てない: 表示だけして、すぐ続ける (入力は nil になる)
            if Thread.isMainThread { return dialogOnMain(inputArgs) }
            return dialogCall(name, inputArgs)
        case "option":
            // GetUserOption: 一覧から選ばせる。答えが返るまで Lua 側を待たせる (操作型プラグインはメインスレッドで動くので、待てない: nil)
            if Thread.isMainThread { return nullJSON }
            return choiceCall(parseArgs(argsJSON))
        case "readBytes":
            // ReadBytesSelect: 「ファイル」アプリ (既定) か「写真」アプリ (source = "photo") で1つ選ばせる。答えが返るまで Lua 側を待たせる
            if Thread.isMainThread { return nullJSON }
            return readBytesCall(source: text(parseArgs(argsJSON), 1))
        case "imagePreview":
            // ShowImagePreview: 画像のプレビュー画面を出して、設定 (長さ・分割数・しきい値・反転) を答えさせる。答えが返るまで Lua 側を待たせる
            if Thread.isMainThread { return nullJSON }
            return imagePreviewCall(parseArgs(argsJSON))
        case "decodeImage":
            // DecodeImage: 画像を 幅 x 高さ の白黒にする。時間がかかるので、メインスレッドには移さず、Lua のスレッドで行う
            return decodeImage(parseArgs(argsJSON))
        case "tip":
            let a = parseArgs(argsJSON)
            let s = text(a, 0)
            if s.isEmpty { return nullJSON }
            lock.lock()
            notified = true
            lock.unlock()
            notice(s)
            return nullJSON
        default:
            if state == nil { return nullJSON }
            let a = parseArgs(argsJSON)
            if Thread.isMainThread { return handleMain(name, a) }
            var out = nullJSON
            DispatchQueue.main.sync {
                out = self.handleMain(name, a)
            }
            return out
        }
    }

    func takeLog() -> String {
        lock.lock()
        defer { lock.unlock() }
        return logText
    }

    func takeUnsupported() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return unsupportedList
    }

    /// 実行中に、プラグイン自身が ShowMessage / ShowTip で知らせたか
    func wasNotified() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return notified
    }

    /// 画面の下に、止まらない知らせを出す (どのスレッドからでも呼べる)
    private func notice(_ s: String) {
        if Thread.isMainThread {
            state?.showPluginNotice(s)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.state?.showPluginNotice(s)
            }
        }
    }

    // MARK: - メインスレッドから呼ぶ

    /// 溜まっている変更を画面・保存に反映する (Run() が終わったとき / ダイアログを出す前)
    func flushMain() {
        guard dirty, let st = state else { return }
        dirty = false
        st.chartChanged()
    }

    // MARK: - ダイアログ

    /// メインスレッドで動く操作型プラグイン用。表示だけして、答えは待たない
    private func dialogOnMain(_ a: [Any]) -> String {
        guard let st = state else { return nullJSON }
        flushMain()
        st.pluginDialog = PluginDialog(kind: .message, title: pluginName, message: text(a, 0))
        return nullJSON
    }

    // Lua スレッドで答えが返るまで待つ
    private func dialogCall(_ name: String, _ a: [Any]) -> String {
        if state == nil { return nullJSON }
        let sem = DispatchSemaphore(value: 0)
        var answer: String? = nil
        let isInput = (name == "input")
        let msg = text(a, 0)
        let dflt = text(a, 1)
        DispatchQueue.main.async { [weak self] in
            guard let me = self, let st = me.state else {
                sem.signal()
                return
            }
            me.flushMain()
            let d = PluginDialog(kind: isInput ? .input : .message,
                                 title: me.pluginName,
                                 message: msg,
                                 defaultText: dflt) { r in
                answer = r
                sem.signal()
            }
            st.pluginDialog = d
        }
        sem.wait()
        if isInput, let s = answer { return json(s) }
        return nullJSON
    }

    /// GetUserOption: 選択肢の一覧を出して、選んだ番号 (0 始まり) を返す。キャンセルは nil
    private func choiceCall(_ a: [Any]) -> String {
        if state == nil { return nullJSON }
        let title = text(a, 0)
        let opts: [String] = ((arg(a, 1) as? [Any]) ?? []).map { ($0 as? String) ?? "" }
        if opts.isEmpty { return nullJSON }
        let sem = DispatchSemaphore(value: 0)
        var answer: String? = nil
        DispatchQueue.main.async { [weak self] in
            guard let me = self, let st = me.state else {
                sem.signal()
                return
            }
            me.flushMain()
            let d = PluginDialog(kind: .choice,
                                 title: me.pluginName,
                                 message: title,
                                 options: opts) { r in
                answer = r
                sem.signal()
            }
            st.pluginDialog = d
        }
        sem.wait()
        if let s = answer, let i = Int(s) { return json(i) }
        return nullJSON
    }

    /// ReadBytesSelect: ファイルを1つ選ばせて、中身を base64 の文字列で返す (キャンセル・読めないときは nil)。
    /// source = "photo" / "photos": 「写真」アプリ (フォトライブラリ。画像だけ)。それ以外 (既定): 「ファイル」アプリ
    /// JavaScript 側が、これを「1文字 = 1バイトの文字列」にして Lua に渡す
    private func readBytesCall(source: String) -> String {
        if state == nil { return nullJSON }
        let fromPhotos = (source == "photo" || source == "photos")
        let sem = DispatchSemaphore(value: 0)
        var picked: Data? = nil
        DispatchQueue.main.async { [weak self] in
            guard let me = self, me.state != nil else {
                sem.signal()
                return
            }
            me.flushMain()
            if fromPhotos {
                PluginPhotoPicker.present { data in
                    picked = data
                    sem.signal()
                }
            } else {
                PluginFilePicker.present(multiple: false, cancelled: {
                    sem.signal()
                }, completion: { urls in
                    if let u = urls.first {
                        let scoped = u.startAccessingSecurityScopedResource()
                        picked = try? Data(contentsOf: u)
                        if scoped { u.stopAccessingSecurityScopedResource() }
                    }
                    sem.signal()
                })
            }
        }
        sem.wait()
        guard let d = picked, d.count > 0, d.count <= 64 * 1024 * 1024 else { return nullJSON }
        return json(d.base64EncodedString())
    }

    /// ShowImagePreview: 画像 (base64) のプレビュー画面を出して、答え ("長さ 分割数 しきい値 反転(0/1)") を返す。キャンセルは nil
    /// 引数: 題, 画像 (base64), 長さ (拍), 分割数, しきい値, 反転 (0/1)
    private func imagePreviewCall(_ a: [Any]) -> String {
        if state == nil { return nullJSON }
        guard let b64 = arg(a, 1) as? String,
              let data = Data(base64Encoded: b64, options: [.ignoreUnknownCharacters]),
              data.count > 0 else { return nullJSON }
        let title = text(a, 0)
        let sem = DispatchSemaphore(value: 0)
        var answer: String? = nil
        DispatchQueue.main.async { [weak self] in
            guard let me = self, let st = me.state else {
                sem.signal()
                return
            }
            me.flushMain()
            // レーンの比率でプレビューするための、1拍の高さ ÷ レーンの幅 (現在のズーム。設計画面 高さ 820pt・レーンの幅 837.6pt が基準)
            let vb = st.visibleBeats
            let aspect = (vb.isFinite && vb > 0) ? (820.0 / vb) / 837.6 : 0.85
            let params = PluginImageParams(length: me.num(a, 2),
                                           ticks: me.intv(a, 3),
                                           threshold: me.intv(a, 4),
                                           invert: me.intv(a, 5) != 0,
                                           beatAspect: aspect)
            let d = PluginDialog(kind: .imagePreview,
                                 title: me.pluginName,
                                 message: title,
                                 imageData: data,
                                 imageParams: params) { r in
                answer = r
                sem.signal()
            }
            st.pluginDialog = d
        }
        sem.wait()
        if let s = answer { return json(s) }
        return nullJSON
    }

    /// DecodeImage: 画像 (base64) を 幅 w x 高さ h に引き伸ばして、白黒 (0 = 黒 〜 255 = 白) の 1ピクセル 1バイトにして、base64 で返す。
    /// 上の行から順に並ぶ。透明な所は白になる。写真の向き (EXIF) は直して読む。読めない画像は nil
    private func decodeImage(_ a: [Any]) -> String {
        guard let b64 = arg(a, 0) as? String,
              let data = Data(base64Encoded: b64, options: [.ignoreUnknownCharacters]) else { return nullJSON }
        let w = intv(a, 1)
        let h = intv(a, 2)
        if w < 1 || h < 1 || w > 4096 || h > 65536 || w * h > 64_000_000 { return nullJSON }
        // 読み込みと白黒化は、プレビュー画面 (PluginImagePreview.swift) と同じ関数。プレビューと結果がずれないようにしてある
        guard let img = PluginImageTools.load(data),
              let buf = PluginImageTools.gray(img, w: w, h: h) else { return nullJSON }
        return json(Data(buf).base64EncodedString())
    }

    /// ホールド (幅 1 のスライド) を一括で置く。img2hold が、1個ずつ AddNote / SetNoteBeat / … を呼ぶと、
    /// 呼ぶたびに画面が描き直されて何分も掛かるので、全部を 1 回の往復で置く。
    /// 呼び方 (Lua): Editor:GetUserInput(bulkHoldsTag .. " " .. ompu, "頭tick,x,長さtick,頭tick,x,長さtick,…", function(s) … end)
    ///   ompu = 1拍あたりの tick 数 / 頭 = 絶対位置 (1/ompu 拍単位) / x = 0〜255 / 長さ = tick (1 以上)
    /// 答え: "ok <置いた数>"。読めない入力は nil (Lua 側は、1個ずつ置く方法に切り替える)
    private func bulkHolds(_ a: [Any]) -> String {
        if state == nil { return nullJSON }
        let parts = text(a, 0).split(separator: " ")
        guard parts.count >= 2, let den = Int(parts[1]), den >= 1, den <= 1_048_576 else { return nullJSON }
        let nums = text(a, 1).split(separator: ",").map { Int($0) ?? 0 }
        if nums.count < 3 { return json("ok 0") }
        var made = 0
        if Thread.isMainThread {
            made = addHoldsMain(nums, den)
        } else {
            DispatchQueue.main.sync {
                made = self.addHoldsMain(nums, den)
            }
        }
        return json("ok \(made)")
    }

    /// ウィップを一括で置く。quad_InOut / quad_OutIn が、置くウィップを全部決めてから、1 回の往復で渡す。
    /// 呼び方 (Lua): Editor:GetUserInput(bulkWipesTag, "整数部,分子,分母,x,幅, 整数部,分子,分母,x,幅, …")
    ///   (1個ぶん = 5つの数。beat は [整数部, 分子, 分母]。x は 0〜255 / 幅は 1〜255 に収める。beat が負なら 0 拍にする)
    /// 答え: "ok <置いた数>"。5つずつに割り切れないなど、読めない入力は、何も置かずに nil (Lua 側は、1個ずつ置く方法に切り替える)
    private func bulkWipes(_ a: [Any]) -> String {
        if state == nil { return nullJSON }
        let nums = text(a, 1).split(separator: ",").map { Double(String($0)) ?? 0 }
        if nums.count < 5 { return json("ok 0") }
        if nums.count % 5 != 0 { return nullJSON }
        var made = 0
        if Thread.isMainThread {
            made = addWipesMain(nums)
        } else {
            DispatchQueue.main.sync {
                made = self.addWipesMain(nums)
            }
        }
        return json("ok \(made)")
    }

    // MARK: - 引数・戻り値の変換

    private func parseArgs(_ s: String) -> [Any] {
        guard let data = s.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let arr = obj as? [Any] else { return [] }
        return arr
    }

    private func arg(_ a: [Any], _ i: Int) -> Any? {
        return i >= 0 && i < a.count ? a[i] : nil
    }

    private func num(_ a: [Any], _ i: Int) -> Double {
        return (arg(a, i) as? NSNumber)?.doubleValue ?? 0
    }

    private func intv(_ a: [Any], _ i: Int) -> Int {
        let d = num(a, i)
        if !d.isFinite { return 0 }
        return Int(max(-1_000_000_000.0, min(1_000_000_000.0, d.rounded(.towardZero))))
    }

    private func text(_ a: [Any], _ i: Int) -> String {
        return (arg(a, i) as? String) ?? ""
    }

    private func flag(_ a: [Any], _ i: Int) -> Bool {
        return (arg(a, i) as? NSNumber)?.boolValue ?? false
    }

    /// 戻り値は常に [値] の形の JSON (JavaScript 側が [0] を取り出す)
    private func json(_ v: Any) -> String {
        guard JSONSerialization.isValidJSONObject([v]),
              let data = try? JSONSerialization.data(withJSONObject: [v], options: []),
              let s = String(data: data, encoding: .utf8) else { return nullJSON }
        return s
    }

    private func beatArr(_ b: Beat) -> [Int] {
        return [b.m, b.n, b.d]
    }

    private func clampInt(_ v: Double, _ lo: Int, _ hi: Int) -> Int {
        if !v.isFinite { return lo }
        return Int(max(Double(lo), min(Double(hi), v.rounded())))
    }

    /// プラグインから来た [整数部, 分子, 分母] を Beat にする。
    /// 約分して分母を小さく保つ。極端に大きい値は 1/1048576 拍に丸める (Beat の計算で桁あふれしないように)
    static func makeBeat(_ m: Double, _ n: Double, _ d: Double) -> Beat {
        guard m.isFinite, n.isFinite, d.isFinite, d >= 1 else { return Beat.zero }
        if d > 4_194_304 || abs(m) > 100_000 || abs(n) > 4_000_000_000 {
            let v = max(-100_000.0, min(100_000.0, m + n / d))
            return reduced(Int((v * 1_048_576.0).rounded()), 1_048_576)
        }
        let mi = Int(m.rounded(.towardZero))
        let ni = Int(n.rounded(.towardZero))
        let di = Int(d.rounded(.towardZero))
        return reduced(mi * di + ni, di)
    }

    private static func reduced(_ t: Int, _ d: Int) -> Beat {
        let g = gcdInt(t, d)
        return Beat.ticks(t / g, den: d / g)
    }

    // MARK: - ノーツの探索

    private func noteIndex(_ st: EditorState, _ idText: String) -> Int? {
        guard let u = Int(idText) else { return nil } // プラグインへは、ノーツ ID を文字列にして渡している
        if let i = indexMap[u], i < st.chart.notes.count, st.chart.notes[i].id == u { return i }
        indexMap.removeAll(keepingCapacity: true)
        for (i, n) in st.chart.notes.enumerated() {
            indexMap[n.id] = i
        }
        return indexMap[u]
    }

    private func sortedIDs(_ st: EditorState) -> [NoteID] {
        if let c = sortedCache { return c }
        let ids = st.chart.notes
            .sorted { x, y in x.beat == y.beat ? x.x < y.x : x.beat < y.beat }
            .map { $0.id }
        sortedCache = ids
        return ids
    }

    /// ノーツの終点の拍 (スライドなら、始点 + 最後の seg の相対 beat)
    private func tailBeat(_ n: Note) -> Beat {
        if let last = n.segs.last { return n.beat + last.beat }
        return n.beat
    }

    private func typeCode(_ n: Note) -> Int {
        if n.isSlide || pendingSlides.contains(n.id) { return 2048 }
        return n.isWipe ? 1024 : 1
    }

    /// 譜面を書き換える前に呼ぶ (最初の1回だけ Undo を積む)
    private func touch(_ st: EditorState) {
        if !undoPushed {
            st.pushUndo()
            undoPushed = true
        }
        dirty = true
        sortedCache = nil
    }

    /// ホールドを一括で置く (メインスレッド)。v = [頭tick, x, 長さtick] を並べた配列。
    /// ノーツを手元で全部作ってから、譜面へ 1 回で足す (1個ずつ足すと、そのたびに画面が描き直される)。
    /// 1個ぶんの中身は、AddNote(2048) + SetNoteBeat + SetNoteX + SetNoteWidth(1) + AddNoteSlideBody(長さ) と同じ
    private func addHoldsMain(_ v: [Int], _ den: Int) -> Int {
        guard let st = state else { return 0 }
        let n = v.count / 3
        if n == 0 { return 0 }
        touch(st)
        var made: [Note] = []
        made.reserveCapacity(n)
        for k in 0..<n {
            let head = max(0, v[k * 3])
            let x = max(0, min(255, v[k * 3 + 1]))
            let dur = max(1, v[k * 3 + 2])
            let headBeat = PluginBridge.makeBeat(Double(head / den), Double(head % den), Double(den))
            let durBeat = PluginBridge.makeBeat(Double(dur / den), Double(dur % den), Double(den))
            var note = Note(beat: headBeat, x: x, w: 1, type: nil)
            note.segs = [Seg(beat: durBeat, x: 0)]
            made.append(note)
        }
        let first = st.chart.notes.count
        st.chart.notes.append(contentsOf: made)
        for (k, note) in made.enumerated() {
            indexMap[note.id] = first + k
        }
        return n
    }

    /// ウィップを一括で置く (メインスレッド)。v = [整数部, 分子, 分母, x, 幅] を並べた配列。
    /// ノーツを手元で全部作ってから、譜面へ 1 回で足す (1個ずつ足すと、そのたびに画面が描き直される)。
    /// 1個ぶんの中身は、AddNote(1024) + SetNoteBeat + SetNoteX + SetNoteWidth と同じ (beat の丸め方・x と幅の範囲も同じ)
    private func addWipesMain(_ v: [Double]) -> Int {
        guard let st = state else { return 0 }
        let n = v.count / 5
        if n == 0 { return 0 }
        touch(st)
        var made: [Note] = []
        made.reserveCapacity(n)
        for k in 0..<n {
            var b = PluginBridge.makeBeat(v[k * 5], v[k * 5 + 1], v[k * 5 + 2])
            if b.value < 0 { b = Beat.zero }
            made.append(Note(beat: b, x: clampInt(v[k * 5 + 3], 0, 255), w: clampInt(v[k * 5 + 4], 1, 255), type: 4))
        }
        let first = st.chart.notes.count
        st.chart.notes.append(contentsOf: made)
        for (k, note) in made.enumerated() {
            indexMap[note.id] = first + k
        }
        return n
    }

    // MARK: - コマンド (メインスレッド)

    private func handleMain(_ name: String, _ a: [Any]) -> String {
        guard let st = state else { return nullJSON }
        switch name {
        // ---- 情報の取得 ----
        case "currentTimeMs":
            return json(st.currentSec() * 1000.0)
        case "currentBeat":
            return json(beatArr(st.snapBeat(st.currentBeat())))
        case "divide":
            return json(st.snapDen)
        case "ordered":
            // 「順番に選択」(Order ボタン) で選んだスライド。タップした順。消えたものは含めない
            var ids: [String] = []
            for id in st.orderIDs where noteIndex(st, String(id)) != nil {
                ids.append(String(id))
            }
            return json(ids)
        case "clearOrder":
            if !st.orderIDs.isEmpty { st.orderIDs = [] }
            return nullJSON
        case "selected":
            let ids = st.chart.notes
                .filter { st.selectedIDs.contains($0.id) }
                .sorted { x, y in x.beat == y.beat ? x.x < y.x : x.beat < y.beat }
                .map { String($0.id) }
            return json(ids)
        case "noteCount":
            return json(st.chart.notes.count)
        case "chartInfo":
            // ChartInfo(キー): 譜面の meta の値 (mode / version / creator …)。無ければ meta.song の中 (title / artist …) も探す。無ければ nil
            let key = text(a, 0)
            let meta = st.chart.root["meta"]?.objectValue ?? [:]
            guard let v = meta[key] ?? meta["song"]?.objectValue?[key] else { return nullJSON }
            switch v {
            case .string(let s): return json(s)
            case .int(let i): return json(i)
            case .double(let d): return json(d)
            case .bool(let b): return json(b)
            default: return nullJSON
            }
        case "clearSelect":
            if !st.selectedIDs.isEmpty { st.selectedIDs.removeAll() }
            return nullJSON
        case "noteAt":
            let ids = sortedIDs(st)
            let i = intv(a, 0)
            if i >= 0 && i < ids.count { return json(String(ids[i])) }
            return nullJSON
        case "noteTime":
            guard let i = noteIndex(st, text(a, 0)) else { return json(0.0) }
            let n = st.chart.notes[i]
            let b = flag(a, 1) ? n.beat : tailBeat(n) // 2つ目の引数: true = 始点 / false = 終点
            return json(st.timeMap.sec(atBeat: b.value) * 1000.0)
        case "noteBeat":
            guard let i = noteIndex(st, text(a, 0)) else { return nullJSON }
            let n = st.chart.notes[i]
            return json(beatArr(flag(a, 1) ? n.beat : tailBeat(n)))
        case "noteX":
            guard let i = noteIndex(st, text(a, 0)) else { return json(0) }
            return json(st.chart.notes[i].x)
        case "noteW":
            guard let i = noteIndex(st, text(a, 0)) else { return json(0) }
            return json(st.chart.notes[i].w)
        case "noteType":
            guard let i = noteIndex(st, text(a, 0)) else { return json(1) }
            return json(typeCode(st.chart.notes[i]))
        case "segCount":
            guard let i = noteIndex(st, text(a, 0)) else { return json(0) }
            return json(st.chart.notes[i].segs.count)
        case "segBeat":
            guard let i = noteIndex(st, text(a, 0)) else { return nullJSON }
            let j = intv(a, 1)
            if j < 0 || j >= st.chart.notes[i].segs.count { return nullJSON }
            return json(beatArr(st.chart.notes[i].segs[j].beat))
        case "segX":
            guard let i = noteIndex(st, text(a, 0)) else { return json(0) }
            let j = intv(a, 1)
            if j < 0 || j >= st.chart.notes[i].segs.count { return json(0) }
            return json(st.chart.notes[i].segs[j].x)
        case "segAll":
            // このエディタ独自: スライドの seg を全部、[整数部, 分子, 分母, x] を並べた平らな配列で返す。
            // seg が何万個もあるとき、1個ずつ読むと往復の回数が多すぎて遅いので、1回の往復で済ませるための入口
            guard let i = noteIndex(st, text(a, 0)) else { return nullJSON }
            let segs = st.chart.notes[i].segs
            var flat: [Int] = []
            flat.reserveCapacity(segs.count * 4)
            for g in segs {
                flat.append(g.beat.m)
                flat.append(g.beat.n)
                flat.append(g.beat.d)
                flat.append(g.x)
            }
            return json(flat)
        case "timeCount":
            return json(st.chart.times.count)
        case "timeAt":
            let i = intv(a, 0)
            if i < 0 || i >= st.chart.times.count { return nullJSON }
            let t = st.chart.times[i]
            let arr: [Any] = [t.beat.m, t.beat.n, t.beat.d, t.bpm]
            return json(arr)
        case "effectCount":
            return json(st.chart.effects.count)
        case "effectAt":
            let i = intv(a, 0)
            if i < 0 || i >= st.chart.effects.count { return nullJSON }
            let e = st.chart.effects[i]
            let arr: [Any] = [e.beat.m, e.beat.n, e.beat.d, e.kind.rawValue, e.value]
            return json(arr)

        // ---- ノーツの編集 ----
        case "addNote":
            touch(st)
            let t = intv(a, 0)
            let note = Note(beat: st.snapBeat(st.currentBeat()), x: 127, w: max(1, st.widthUnits), type: t == 1024 ? 4 : nil)
            st.chart.notes.append(note)
            indexMap[note.id] = st.chart.notes.count - 1
            if t == 2048 { pendingSlides.insert(note.id) }
            return json(String(note.id))
        case "deleteNote":
            guard let i = noteIndex(st, text(a, 0)) else { return nullJSON }
            touch(st)
            let id = st.chart.notes[i].id
            st.chart.notes.remove(at: i)
            indexMap.removeAll(keepingCapacity: true)
            pendingSlides.remove(id)
            st.selectedIDs.remove(id)
            return nullJSON
        case "setNoteBeat":
            guard let i = noteIndex(st, text(a, 0)) else { return nullJSON }
            touch(st)
            var b = PluginBridge.makeBeat(num(a, 1), num(a, 2), num(a, 3))
            if b.value < 0 { b = Beat.zero }
            st.chart.notes[i].beat = b
            return nullJSON
        case "setNoteX":
            guard let i = noteIndex(st, text(a, 0)) else { return nullJSON }
            touch(st)
            st.chart.notes[i].x = clampInt(num(a, 1), 0, 255)
            return nullJSON
        case "setNoteW":
            guard let i = noteIndex(st, text(a, 0)) else { return nullJSON }
            touch(st)
            st.chart.notes[i].w = clampInt(num(a, 1), 1, 255)
            return nullJSON
        case "addSeg":
            // 本物の Malody と同じく、beat の順になる位置に挿入する (同じ beat なら、あとから足したほうが後ろ)。入れた位置 (0 始まり) を返す
            guard let i = noteIndex(st, text(a, 0)) else { return nullJSON }
            touch(st)
            let b = PluginBridge.makeBeat(num(a, 1), num(a, 2), num(a, 3))
            var pos = st.chart.notes[i].segs.count
            while pos > 0 && st.chart.notes[i].segs[pos - 1].beat > b { pos -= 1 }
            st.chart.notes[i].segs.insert(Seg(beat: b, x: 0), at: pos)
            pendingSlides.remove(st.chart.notes[i].id)
            return json(pos)
        case "appendSeg":
            // このエディタ独自: 並べ替えず、足した順のまま末尾に足す (beat が行ったり来たりする「バグスライド」用)
            guard let i = noteIndex(st, text(a, 0)) else { return nullJSON }
            touch(st)
            let b = PluginBridge.makeBeat(num(a, 1), num(a, 2), num(a, 3))
            st.chart.notes[i].segs.append(Seg(beat: b, x: 0))
            pendingSlides.remove(st.chart.notes[i].id)
            return json(st.chart.notes[i].segs.count - 1)
        case "setSegX":
            guard let i = noteIndex(st, text(a, 0)) else { return nullJSON }
            let j = intv(a, 1)
            if j < 0 || j >= st.chart.notes[i].segs.count { return nullJSON }
            touch(st)
            st.chart.notes[i].segs[j].x = clampInt(num(a, 2), -100_000, 100_000)
            return nullJSON
        case "delSeg":
            guard let i = noteIndex(st, text(a, 0)) else { return nullJSON }
            touch(st)
            let wasSlide = !st.chart.notes[i].segs.isEmpty
            if let j = (arg(a, 1) as? NSNumber)?.intValue {
                if j >= 0 && j < st.chart.notes[i].segs.count { st.chart.notes[i].segs.remove(at: j) }
            } else {
                st.chart.notes[i].segs.removeAll()
            }
            if wasSlide && st.chart.notes[i].segs.isEmpty { pendingSlides.insert(st.chart.notes[i].id) }
            return nullJSON
        case "setSegs":
            // このエディタ独自: スライドの seg を、[整数部, 分子, 分母, x] を並べた平らな配列で丸ごと置き換える (並べ替えない)。
            // seg が何万個もあるとき、1個ずつ足すと往復の回数が多すぎて遅いので、1回の往復で済ませるための入口。
            // beat の丸め方・x の範囲は、appendSeg + setSegX と同じ
            guard let i = noteIndex(st, text(a, 0)) else { return nullJSON }
            guard let arr = arg(a, 1) as? [Any] else { return nullJSON }
            touch(st)
            var segs: [Seg] = []
            segs.reserveCapacity(arr.count / 4)
            var k = 0
            while k + 3 < arr.count {
                let m = (arr[k] as? NSNumber)?.doubleValue ?? 0
                let n = (arr[k + 1] as? NSNumber)?.doubleValue ?? 0
                let d = (arr[k + 2] as? NSNumber)?.doubleValue ?? 1
                let xv = (arr[k + 3] as? NSNumber)?.doubleValue ?? 0
                segs.append(Seg(beat: PluginBridge.makeBeat(m, n, d), x: clampInt(xv, -100_000, 100_000)))
                k += 4
            }
            let noteID = st.chart.notes[i].id
            st.chart.notes[i].segs = segs
            if segs.isEmpty {
                pendingSlides.insert(noteID)
            } else {
                pendingSlides.remove(noteID)
            }
            return nullJSON
        case "deleteNotes":
            // このエディタ独自: ノーツをまとめて消す。1個ずつ消すと、そのたびに全ノーツの検索表を作り直すので遅い
            guard let list = arg(a, 0) as? [Any] else { return nullJSON }
            var doomed = Set<NoteID>()
            for v in list {
                if let t = v as? String, let u = Int(t), noteIndex(st, t) != nil { doomed.insert(u) }
            }
            if doomed.isEmpty { return nullJSON }
            touch(st)
            st.chart.notes.removeAll { doomed.contains($0.id) }
            indexMap.removeAll(keepingCapacity: true)
            for id in doomed {
                pendingSlides.remove(id)
                st.selectedIDs.remove(id)
            }
            return nullJSON
        case "select":
            guard let i = noteIndex(st, text(a, 0)) else { return nullJSON }
            let id = st.chart.notes[i].id
            if flag(a, 1) {
                st.selectedIDs.insert(id)
            } else {
                st.selectedIDs.remove(id)
            }
            return nullJSON

        // ---- BPM・エフェクト ----
        case "addTime":
            let b = PluginBridge.makeBeat(num(a, 0), num(a, 1), num(a, 2))
            if b.value < 0 { return nullJSON }
            touch(st)
            let bpm = max(10.0, min(3000.0, num(a, 3)))
            if let idx = st.chart.times.firstIndex(where: { $0.beat == b }) {
                st.chart.times[idx].bpm = bpm
            } else {
                st.chart.times.append(TimePoint(beat: b, bpm: bpm))
            }
            st.chart.times.sort { $0.beat < $1.beat }
            return nullJSON
        case "delTime":
            let idx = intv(a, 0)
            if idx <= 0 || idx >= st.chart.times.count { return nullJSON }
            touch(st)
            st.chart.times.remove(at: idx)
            return nullJSON
        case "addEffect":
            let b = PluginBridge.makeBeat(num(a, 0), num(a, 1), num(a, 2))
            let value = num(a, 4)
            guard b.value >= 0, value.isFinite, let kind = EffectPoint.Kind(rawValue: text(a, 3)) else { return nullJSON }
            touch(st)
            if let idx = st.chart.effects.firstIndex(where: { $0.beat == b && $0.kind == kind }) {
                st.chart.effects[idx].value = value
            } else {
                st.chart.effects.append(EffectPoint(beat: b, kind: kind, value: value))
            }
            st.chart.effects.sort { $0.beat < $1.beat }
            return nullJSON
        case "delEffect":
            let idx = intv(a, 0)
            if idx < 0 || idx >= st.chart.effects.count { return nullJSON }
            touch(st)
            st.chart.effects.remove(at: idx)
            return nullJSON

        // ---- スプライト (レーンの上に重ねる画像) ----
        case "spriteAdd":
            let spriteName = text(a, 0)
            let image = text(a, 1)
            if let idx = st.pluginSprites.firstIndex(where: { $0.id == spriteName }) {
                st.pluginSprites[idx].image = image
            } else {
                st.pluginSprites.append(PluginSprite(id: spriteName, image: image, dir: assetDir))
            }
            return nullJSON
        case "spriteSet":
            let spriteName = text(a, 0)
            guard let idx = st.pluginSprites.firstIndex(where: { $0.id == spriteName }) else { return nullJSON }
            let value = arg(a, 2)
            switch text(a, 1) {
            case "Beat":
                if let arr = value as? [Any], arr.count >= 3 {
                    let m = (arr[0] as? NSNumber)?.doubleValue ?? 0
                    let n = (arr[1] as? NSNumber)?.doubleValue ?? 0
                    let d = (arr[2] as? NSNumber)?.doubleValue ?? 1
                    st.pluginSprites[idx].beat = d > 0 ? m + n / d : m
                }
            case "EndBeat":
                // 範囲の反対側の端。拍の表なら画像を Beat〜EndBeat に引き伸ばす / nil (拍ではない値) なら解除して、画像の縦横比のままに戻す
                if let arr = value as? [Any], arr.count >= 3 {
                    let m = (arr[0] as? NSNumber)?.doubleValue ?? 0
                    let n = (arr[1] as? NSNumber)?.doubleValue ?? 0
                    let d = (arr[2] as? NSNumber)?.doubleValue ?? 1
                    st.pluginSprites[idx].endBeat = d > 0 ? m + n / d : m
                } else {
                    st.pluginSprites[idx].endBeat = nil
                }
            case "X":
                if let d = (value as? NSNumber)?.doubleValue { st.pluginSprites[idx].x = d }
            case "Width":
                if let d = (value as? NSNumber)?.doubleValue { st.pluginSprites[idx].width = d }
            case "Visible":
                if let b = (value as? NSNumber)?.boolValue { st.pluginSprites[idx].visible = b }
            default:
                break
            }
            return nullJSON
        case "spriteRemove":
            let spriteName = text(a, 0)
            st.pluginSprites.removeAll { $0.id == spriteName }
            return nullJSON

        // ---- 画面 ----
        case "setGrid":
            st.gridLines = max(1, min(255, intv(a, 0)))
            return nullJSON
        case "seekTo":
            let b = PluginBridge.makeBeat(num(a, 0), num(a, 1), num(a, 2))
            st.setViewBeat(b.value)
            return nullJSON
        case "batch":
            return nullJSON
        default:
            return nullJSON
        }
    }
}
