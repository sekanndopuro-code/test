import Foundation
import CLua

// Lua の Editor:〇〇() の本体。C のトランポリン (LuaCBridge.c) から、LuaVM.swift の入口を通って呼ばれる。
//
// ・引数の位置: arg 1 = self (Editor) / arg 2 = 第 1 引数 / arg 3 = 第 2 引数 …
// ・戻り値: 0 以上 = Lua に返す値の個数 (値は、この中で Lua のスタックに積む) / -1 = 通常のエラー / -2 = 中断 (停止ボタン)
// ・エラーは Swift の throw で表し、dispatch が文字列にして C へ返す。C 側が、Swift のフレームを抜けたあとで luaL_error する
//   (Swift のフレームの上で Lua のエラー (longjmp) を投げると、ARC の解放が飛んでメモリが漏れる / 壊れるため)

/// 引数のエラー (Lua のエラーメッセージになる)
struct LuaArgError: Error {
    let message: String
}

/// 1 回の Editor:〇〇() 呼び出しの引数を読む道具
struct LuaArgs {
    let L: OpaquePointer
    let fname: String

    func fail(_ idx: Int32, _ expected: String) -> LuaArgError {
        let got = String(cString: mlua_typename_at(L, idx))
        return LuaArgError(message: "bad argument #\(idx - 1) to '\(fname)' (\(expected) expected, got \(got))")
    }

    func isNil(_ idx: Int32) -> Bool {
        return mlua_isnil(L, idx)
    }

    func flag(_ idx: Int32) -> Bool {
        return mlua_toboolean(L, idx)
    }

    func num(_ idx: Int32) throws -> Double {
        var v = 0.0
        if mlua_tonumber_strict(L, idx, &v) { return v }
        throw fail(idx, "number")
    }

    func optNum(_ idx: Int32, _ dflt: Double) throws -> Double {
        if isNil(idx) { return dflt }
        return try num(idx)
    }

    func int(_ idx: Int32) throws -> Int {
        var v: Int64 = 0
        if mlua_toint_trunc(L, idx, &v) { return Int(v) }
        throw fail(idx, "number")
    }

    func optInt(_ idx: Int32, _ dflt: Int) throws -> Int {
        if isNil(idx) { return dflt }
        return try int(idx)
    }

    func optIntOrNil(_ idx: Int32) throws -> Int? {
        if isNil(idx) { return nil }
        return try int(idx)
    }

    /// 文字列 (数・真偽・nil も文字列にする。Lua の tostring と同じ見た目)
    func str(_ idx: Int32) -> String {
        var len = 0
        guard let p = mlua_tostring_copy(L, idx, &len) else { return "" }
        let s = String(cString: p)
        mlua_free(p)
        return s
    }

    /// {beat=, numor=, denom=} の表を Beat にする
    func beat(_ idx: Int32) throws -> Beat {
        var m = 0.0
        var n = 0.0
        var d = 1.0
        if !mlua_read_beat(L, idx, &m, &n, &d) { throw fail(idx, "beat table") }
        return PluginBridge.makeBeat(m, n, d)
    }

    /// ノーツのハンドル (整数) を、ノーツの ID にする
    func note(_ idx: Int32, _ bridge: PluginBridge) throws -> NoteID {
        var h: Int64 = 0
        if mlua_tohandle(L, idx, &h), let id = bridge.noteID(forHandle: h) { return id }
        throw fail(idx, "note")
    }
}

private func clampTrunc(_ d: Double) -> Int {
    if !d.isFinite { return 0 }
    return Int(max(-1_000_000_000.0, min(1_000_000_000.0, d.rounded(.towardZero))))
}

private func copyLuaError(_ msg: String, _ buf: UnsafeMutablePointer<CChar>?, _ size: Int32) {
    guard let buf = buf, size > 0 else { return }
    let bytes = Array(msg.utf8CString)   // 末尾の NUL を含む
    let n = min(bytes.count, Int(size))
    for i in 0..<n {
        buf[i] = bytes[i]
    }
    buf[n - 1] = 0
}

private func pushString(_ L: OpaquePointer, _ s: String) {
    let count = s.utf8.count
    s.withCString { p in
        mlua_pushlstring(L, p, count)
    }
}

private func pushBeat(_ L: OpaquePointer, _ b: Beat) {
    mlua_push_beat(L, Int64(b.m), Int64(b.n), Int64(b.d))
}

extension PluginBridge {

    // MARK: - 入口

    func dispatch(methodID: Int32, L: OpaquePointer, errBuf: UnsafeMutablePointer<CChar>?, errSize: Int32) -> Int32 {
        if methodID >= LuaMethod.unsupportedBase {
            let i = Int(methodID - LuaMethod.unsupportedBase)
            if i >= 0 && i < LuaMethod.unsupportedNames.count {
                recordUnsupported(LuaMethod.unsupportedNames[i])
            }
            return 0
        }
        guard let method = LuaMethod(rawValue: methodID) else {
            copyLuaError("unknown Editor method", errBuf, errSize)
            return -1
        }
        let args = LuaArgs(L: L, fname: method.luaName)
        do {
            return try execute(method, args)
        } catch let e as LuaArgError {
            copyLuaError(e.message, errBuf, errSize)
            return -1
        } catch {
            copyLuaError("Editor API error", errBuf, errSize)
            return -1
        }
    }

    // MARK: - 補助

    private func pushNoteList(_ L: OpaquePointer, _ ids: [NoteID]) {
        mlua_createtable(L, Int32(ids.count), 1)
        let t = mlua_gettop(L)
        for (i, id) in ids.enumerated() {
            mlua_pushinteger(L, noteHandle(for: id))
            mlua_rawseti(L, t, Int64(i))      // 0 始まり (Malody と同じ)
        }
        mlua_pushinteger(L, Int64(ids.count))
        mlua_setfield_raw(L, t, "Length")
    }

    /// Lua のコールバックを呼ぶ。中断されたら true (呼び出し元は -2 を返す)。エラーは throw (呼び出し元の Lua のエラーになる)
    private func invokeCallback(_ L: OpaquePointer, fnIdx: Int32, nargs: Int32) throws -> Bool {
        var aborted = false
        var err = [CChar](repeating: 0, count: 2048)
        let cap = Int32(err.count)
        let rc = mlua_pcall_callback(L, fnIdx, nargs, &aborted, &err, cap)
        if rc == MLUA_OK { return false }
        if rc == MLUA_ABORTED { return true }
        throw LuaArgError(message: LuaVM.string(from: err))
    }

    /// 画像データ: MLuaBlob または (1 文字 = 1 バイトの) 文字列
    private func imageData(_ L: OpaquePointer, _ idx: Int32) -> Data? {
        var id: UInt64 = 0
        var n = 0
        if mlua_to_blob(L, idx, &id, &n) {
            if let buf = blobBuffer(id) { return buf.toData() }
            return nil
        }
        if mlua_isstring(L, idx) || mlua_isnumber(L, idx) {
            var len = 0
            if let p = mlua_tolstring(L, idx, &len) {
                return Data(bytes: p, count: len)
            }
        }
        return nil
    }

    /// 1 始まりの数の配列 (表) を、Double の配列にする。数でない要素は NaN
    private func readNumbers(_ L: OpaquePointer, _ idx: Int32) throws -> [Double] {
        let rawLen = mlua_rawlen(L, idx)
        let maxCount: UInt64 = 1_000_000
        if rawLen > maxCount {
            throw LuaArgError(message: "配列サイズが大きすぎます (上限 \(maxCount))")
        }
        let total = Int(rawLen)
        if total == 0 { return [] }
        var buf = [Double](repeating: Double.nan, count: total)
        let got = Int(mlua_read_number_array(L, idx, &buf, total))
        if got < total { buf.removeLast(total - got) }
        return buf
    }

    private func handleID(fromNumber v: Double) -> NoteID? {
        if !v.isFinite || v.rounded(.down) != v || abs(v) > 9e15 { return nil }
        return noteID(forHandle: Int64(v))
    }

    /// GetUserInput の合図つき見出し: ダイアログを出さずに、ホールド / ウィップを一括で置く。答えは "ok <置いた数>"。読めない入力は nil
    private func bulkAnswer(title: String, text: String) -> String? {
        if snap == nil { return nil }
        if title.hasPrefix(PluginBridge.bulkHoldsTag) {
            let parts = title.split(separator: " ")
            guard parts.count >= 2, let den = Int(parts[1]), den >= 1, den <= 1_048_576 else { return nil }
            let nums = text.split(separator: ",").map { Int($0) ?? 0 }
            if nums.count < 3 { return "ok 0" }
            return "ok \(addHolds(nums, den))"
        }
        // ウィップ: 1個ぶん = 5つの数 (整数部, 分子, 分母, x, 幅)
        let nums = text.split(separator: ",").map { Double(String($0)) ?? 0 }
        if nums.count < 5 { return "ok 0" }
        if nums.count % 5 != 0 { return nil }
        return "ok \(addWipes(nums))"
    }

    // MARK: - 本体

    private func execute(_ method: LuaMethod, _ a: LuaArgs) throws -> Int32 {
        let L = a.L
        if !method.isStateless && snap == nil {
            // 読み込み時の検査 (inspect) など、譜面が無いとき: 何もせずに nil を返す
            mlua_pushnil(L)
            return 1
        }

        switch method {

        // ---- 情報の取得 ----
        case .getCurrentTime:
            mlua_pushnumber(L, (snap?.currentSec ?? 0) * 1000.0)
            return 1
        case .getSystemTime:
            mlua_pushnumber(L, Date().timeIntervalSince1970 * 1000.0)
            return 1
        case .getCurrentBeat:
            pushBeat(L, snap?.currentBeatSnapped ?? Beat.zero)
            return 1
        case .getCurrentDivide:
            mlua_pushinteger(L, Int64(snap?.snapDen ?? 4))
            return 1
        case .getSelectNotes:
            let sel = snap?.selectedIDs ?? []
            let notes = snap?.chart.notes ?? []
            let ids = notes
                .filter { sel.contains($0.id) }
                .sorted { x, y in x.beat == y.beat ? x.x < y.x : x.beat < y.beat }
                .map { $0.id }
            pushNoteList(L, ids)
            return 1
        case .getOrderNotes:
            // 「順番に選択」(Order ボタン) で選んだスライド。タップした順。消えたものは含めない
            var ids: [NoteID] = []
            let order = snap?.orderIDs ?? []
            for id in order where noteIndex(id: id) != nil {
                ids.append(id)
            }
            pushNoteList(L, ids)
            return 1
        case .clearOrderNotes:
            if snap?.orderIDs.isEmpty == false {
                snap?.orderIDs = []
                snap?.orderDirty = true
            }
            return 0
        case .getNoteCount:
            mlua_pushinteger(L, Int64(snap?.chart.notes.count ?? 0))
            return 1
        case .getNoteAt:
            let i = try a.int(2)
            let ids = sortedIDs()
            if i >= 0 && i < ids.count {
                mlua_pushinteger(L, noteHandle(for: ids[i]))
            } else {
                mlua_pushnil(L)
            }
            return 1
        case .getNoteTime:
            let id = try a.note(2, self)
            let head = a.isNil(3) ? true : a.flag(3)   // 2つ目の引数: true (省略時) = 始点 / false = 終点
            guard let i = noteIndex(id: id), let tm = currentTimeMap(), let n = snap?.chart.notes[i] else {
                mlua_pushnumber(L, 0)
                return 1
            }
            let b = head ? n.beat : tailBeat(n)
            mlua_pushnumber(L, tm.sec(atBeat: b.value) * 1000.0)
            return 1
        case .getNoteBeat:
            let id = try a.note(2, self)
            let head = a.isNil(3) ? true : a.flag(3)
            guard let i = noteIndex(id: id), let n = snap?.chart.notes[i] else {
                throw LuaArgError(message: "GetNoteBeat: invalid note")
            }
            pushBeat(L, head ? n.beat : tailBeat(n))
            return 1
        case .getNoteX:
            let id = try a.note(2, self)
            if let i = noteIndex(id: id), let n = snap?.chart.notes[i] {
                mlua_pushinteger(L, Int64(n.x))
            } else {
                mlua_pushinteger(L, 0)
            }
            return 1
        case .getNoteWidth:
            let id = try a.note(2, self)
            if let i = noteIndex(id: id), let n = snap?.chart.notes[i] {
                mlua_pushinteger(L, Int64(n.w))
            } else {
                mlua_pushinteger(L, 0)
            }
            return 1
        case .getNoteType:
            let id = try a.note(2, self)
            if let i = noteIndex(id: id), let n = snap?.chart.notes[i] {
                mlua_pushinteger(L, Int64(typeCode(n)))
            } else {
                mlua_pushinteger(L, 1)
            }
            return 1
        case .getNoteSlideBodyCount:
            let id = try a.note(2, self)
            if let i = noteIndex(id: id), let c = snap?.chart.notes[i].segs.count {
                mlua_pushinteger(L, Int64(c))
            } else {
                mlua_pushinteger(L, 0)
            }
            return 1
        case .getNoteSlideBodyBeat:
            let id = try a.note(2, self)
            let j = try a.int(3)
            guard let i = noteIndex(id: id), let segs = snap?.chart.notes[i].segs, j >= 0, j < segs.count else {
                throw LuaArgError(message: "GetNoteSlideBodyBeat: index out of range")
            }
            pushBeat(L, segs[j].beat)
            return 1
        case .getNoteSlideBodyX:
            let id = try a.note(2, self)
            let j = try a.int(3)
            if let i = noteIndex(id: id), let segs = snap?.chart.notes[i].segs, j >= 0, j < segs.count {
                mlua_pushinteger(L, Int64(segs[j].x))
            } else {
                mlua_pushinteger(L, 0)
            }
            return 1
        case .getNoteSlideBodyAll:
            // このエディタ独自: スライドの seg を全部、[整数部, 分子, 分母, x] を seg の数だけ並べた 1 始まりの平らな配列 (+ .Length = seg の数) で返す
            let id = try a.note(2, self)
            var flat: [Int64] = []
            var count = 0
            if let i = noteIndex(id: id), let segs = snap?.chart.notes[i].segs {
                count = segs.count
                flat.reserveCapacity(count * 4)
                for g in segs {
                    flat.append(Int64(g.beat.m))
                    flat.append(Int64(g.beat.n))
                    flat.append(Int64(g.beat.d))
                    flat.append(Int64(g.x))
                }
            }
            flat.withUnsafeBufferPointer { p in
                mlua_push_flat_table(L, p.baseAddress, p.count, Int64(count))
            }
            return 1
        case .getNoteFlag, .getNoteGroup:
            mlua_pushinteger(L, 0)
            return 1
        case .getClickX:
            mlua_pushnumber(L, clickValues().x)
            return 1
        case .getClickBeat:
            pushBeat(L, clickValues().snapped)
            return 1
        case .getClickBeatFree:
            pushBeat(L, Beat.nearest(clickValues().free, den: 1_048_576))
            return 1
        case .chartInfo:
            // ChartInfo(キー): 譜面の meta の値 (mode / version / creator …)。無ければ meta.song の中 (title / artist …) も探す。無ければ nil
            let key = a.isNil(2) ? "" : a.str(2)
            let meta = snap?.chart.root["meta"]?.objectValue ?? [:]
            guard let v = meta[key] ?? meta["song"]?.objectValue?[key] else {
                mlua_pushnil(L)
                return 1
            }
            switch v {
            case .string(let s): pushString(L, s)
            case .int(let i): mlua_pushinteger(L, Int64(i))
            case .double(let d): mlua_pushnumber(L, d)
            case .bool(let b): mlua_pushboolean(L, b)
            default: mlua_pushnil(L)
            }
            return 1
        case .clearSelection:
            if snap?.selectedIDs.isEmpty == false {
                snap?.selectedIDs.removeAll()
                snap?.selectionDirty = true
            }
            return 0

        // ---- BPM・エフェクト ----
        case .getTimeCount:
            mlua_pushinteger(L, Int64(snap?.chart.times.count ?? 0))
            return 1
        case .getTimeAt:
            let i = try a.int(2)
            guard let times = snap?.chart.times, i >= 0, i < times.count else {
                mlua_pushnil(L)
                return 1
            }
            let t = times[i]
            mlua_createtable(L, 0, 2)
            let tb = mlua_gettop(L)
            pushBeat(L, t.beat)
            mlua_setfield_raw(L, tb, "beat")
            mlua_pushnumber(L, t.bpm)
            mlua_setfield_raw(L, tb, "bpm")
            return 1
        case .getEffectCount:
            mlua_pushinteger(L, Int64(snap?.chart.effects.count ?? 0))
            return 1
        case .getEffectAt:
            let i = try a.int(2)
            guard let effects = snap?.chart.effects, i >= 0, i < effects.count else {
                mlua_pushnil(L)
                return 1
            }
            let e = effects[i]
            mlua_createtable(L, 0, 4)
            let tb = mlua_gettop(L)
            pushBeat(L, e.beat)
            mlua_setfield_raw(L, tb, "beat")
            pushString(L, e.kind.rawValue)
            mlua_setfield_raw(L, tb, "kind")
            mlua_pushnumber(L, e.value)
            mlua_setfield_raw(L, tb, "value")
            mlua_pushnumber(L, e.value)
            mlua_setfield_raw(L, tb, e.kind.rawValue)
            return 1
        case .addTime:
            if snap?.traceWipeMode == true || snap?.traceLayerActive == true { return 0 }
            let b = try a.beat(2)
            let bpm = try a.num(3)
            if b.value < 0 { return 0 }
            touch()
            let clamped = max(10.0, min(3000.0, bpm))
            if let idx = snap?.chart.times.firstIndex(where: { $0.beat == b }) {
                snap?.chart.times[idx].bpm = clamped
            } else {
                snap?.chart.times.append(TimePoint(beat: b, bpm: clamped))
            }
            snap?.chart.times.sort { $0.beat < $1.beat }
            snap?.timeMapDirty = true
            return 0
        case .deleteTime:
            if snap?.traceWipeMode == true || snap?.traceLayerActive == true { return 0 }
            let idx = try a.int(2)
            let count = snap?.chart.times.count ?? 0
            if idx <= 0 || idx >= count { return 0 }   // 先頭の BPM は消せない
            touch()
            snap?.chart.times.remove(at: idx)
            snap?.timeMapDirty = true
            return 0
        case .addEffect:
            if snap?.traceWipeMode == true || snap?.traceLayerActive == true { return 0 }
            // AddEffect(beat, 種類, 値) と AddEffect(beat, 値, 種類) のどちらも受け付ける
            var kind = "scroll"
            var value = 1.0
            if mlua_isstring(L, 3) {
                kind = a.str(3)
                if !a.isNil(4) { value = try a.num(4) }
            } else if !a.isNil(3) {
                value = try a.num(3)
                if mlua_isstring(L, 4) { kind = a.str(4) }
            }
            // このエディタの effect は scroll / jump だけ (hs など Taiko 用は通過)
            if kind != "scroll" && kind != "jump" {
                recordUnsupported("AddEffect(" + kind + ")")
                return 0
            }
            let b = try a.beat(2)
            guard b.value.isFinite, value.isFinite, let k = EffectPoint.Kind(rawValue: kind) else { return 0 }
            touch()
            if let idx = snap?.chart.effects.firstIndex(where: { $0.beat == b && $0.kind == k }) {
                snap?.chart.effects[idx].value = value
            } else {
                snap?.chart.effects.append(EffectPoint(beat: b, kind: k, value: value))
            }
            snap?.chart.effects.sort { $0.beat < $1.beat }
            return 0
        case .deleteEffect:
            if snap?.traceWipeMode == true || snap?.traceLayerActive == true { return 0 }
            let idx = try a.int(2)
            let count = snap?.chart.effects.count ?? 0
            if idx < 0 || idx >= count { return 0 }
            touch()
            snap?.chart.effects.remove(at: idx)
            return 0

        // ---- ノーツの編集 ----
        case .startBatch, .finishBatch:
            return 0
        case .addNote:
            let t = try a.optInt(2, 1)
            let isTrace = snap?.traceWipeMode == true
            touch()
            let note = Note(beat: snap?.currentBeatSnapped ?? Beat.zero,
                            x: 127,
                            w: max(1, snap?.widthUnits ?? 1),
                            type: (isTrace || t == 1024) ? 4 : nil)
            snap?.chart.notes.append(note)
            indexMap[note.id] = (snap?.chart.notes.count ?? 1) - 1
            if !isTrace && t == 2048 { pendingSlides.insert(note.id) }
            mlua_pushinteger(L, noteHandle(for: note.id))
            return 1
        case .deleteNote:
            let id = try a.note(2, self)
            guard let i = noteIndex(id: id) else { return 0 }
            touch()
            snap?.chart.notes.remove(at: i)
            indexMap.removeAll(keepingCapacity: true)
            pendingSlides.remove(id)
            if snap?.selectedIDs.remove(id) != nil { snap?.selectionDirty = true }
            return 0
        case .setNoteBeat:
            let id = try a.note(2, self)
            var b = try a.beat(3)
            guard let i = noteIndex(id: id) else { return 0 }
            touch()
            if b.value < 0 { b = Beat.zero }
            snap?.chart.notes[i].beat = b
            return 0
        case .setNoteX:
            let id = try a.note(2, self)
            let v = try a.num(3)
            guard let i = noteIndex(id: id) else { return 0 }
            touch()
            snap?.chart.notes[i].x = clampInt(v, 0, 255)
            return 0
        case .setNoteWidth:
            let id = try a.note(2, self)
            let v = try a.num(3)
            guard let i = noteIndex(id: id) else { return 0 }
            touch()
            snap?.chart.notes[i].w = clampInt(v, 1, 255)
            return 0
        case .addNoteSlideBody:
            // 本物の Malody と同じく、beat の順になる位置に挿入する (同じ beat なら、あとから足したほうが後ろ)。入れた位置 (0 始まり) を返す
            if snap?.traceWipeMode == true {
                mlua_pushnil(L)
                return 1
            }
            let id = try a.note(2, self)
            let b = try a.beat(3)
            guard let i = noteIndex(id: id) else {
                mlua_pushnil(L)
                return 1
            }
            touch()
            var pos = snap?.chart.notes[i].segs.count ?? 0
            // 普通は末尾より後ろに足すので、ここは 1 回の比較で終わる
            while pos > 0, let prev = snap?.chart.notes[i].segs[pos - 1].beat, prev > b {
                pos -= 1
            }
            snap?.chart.notes[i].segs.insert(Seg(beat: b, x: 0), at: pos)
            pendingSlides.remove(id)
            mlua_pushinteger(L, Int64(pos))
            return 1
        case .appendNoteSlideBody:
            // このエディタ独自: 並べ替えず、足した順のまま末尾に足す (beat が行ったり来たりする「バグスライド」用)
            if snap?.traceWipeMode == true {
                mlua_pushnil(L)
                return 1
            }
            let id = try a.note(2, self)
            let b = try a.beat(3)
            guard let i = noteIndex(id: id) else {
                mlua_pushnil(L)
                return 1
            }
            touch()
            snap?.chart.notes[i].segs.append(Seg(beat: b, x: 0))
            pendingSlides.remove(id)
            mlua_pushinteger(L, Int64((snap?.chart.notes[i].segs.count ?? 1) - 1))
            return 1
        case .setNoteSlideBodyX:
            let id = try a.note(2, self)
            let j = try a.int(3)
            let v = try a.num(4)
            guard let i = noteIndex(id: id), let c = snap?.chart.notes[i].segs.count, j >= 0, j < c else { return 0 }
            touch()
            snap?.chart.notes[i].segs[j].x = clampInt(v, -100_000, 100_000)
            return 0
        case .replaceNoteSlideBody:
            // このエディタ独自: スライドの seg を、[整数部, 分子, 分母, x] を並べた 1 始まりの平らな配列で丸ごと置き換える (並べ替えない)。
            // seg が何万個もあるとき、1個ずつ足すと遅いので、1回で済ませるための入口。beat の丸め方・x の範囲は、AppendNoteSlideBody + SetNoteSlideBodyX と同じ
            if snap?.traceWipeMode == true { return 0 }
            let id = try a.note(2, self)
            if !mlua_istable(L, 3) { throw a.fail(3, "table") }
            guard let i = noteIndex(id: id) else { return 0 }
            let arr = try readNumbers(L, 3)
            touch()
            var segs: [Seg] = []
            segs.reserveCapacity(arr.count / 4)
            var k = 0
            while k + 3 < arr.count {
                let m = arr[k].isNaN ? 0 : arr[k]
                let n = arr[k + 1].isNaN ? 0 : arr[k + 1]
                let d = arr[k + 2].isNaN ? 1 : arr[k + 2]
                let xv = arr[k + 3].isNaN ? 0 : arr[k + 3]
                segs.append(Seg(beat: PluginBridge.makeBeat(m, n, d), x: clampInt(xv, -100_000, 100_000)))
                k += 4
            }
            snap?.chart.notes[i].segs = segs
            if segs.isEmpty {
                pendingSlides.insert(id)
            } else {
                pendingSlides.remove(id)
            }
            return 0
        case .deleteNoteSlideBody:
            let id = try a.note(2, self)
            let jOpt = try a.optIntOrNil(3)
            guard let i = noteIndex(id: id) else { return 0 }
            touch()
            let wasSlide = !(snap?.chart.notes[i].segs.isEmpty ?? true)
            if let j = jOpt {
                if let c = snap?.chart.notes[i].segs.count, j >= 0, j < c { snap?.chart.notes[i].segs.remove(at: j) }
            } else {
                snap?.chart.notes[i].segs.removeAll()
            }
            if wasSlide && (snap?.chart.notes[i].segs.isEmpty ?? false) { pendingSlides.insert(id) }
            return 0
        case .deleteNotes:
            // このエディタ独自: ノーツをまとめて消す。1個ずつ消すと、そのたびに全ノーツの検索表を作り直すので遅い
            if !mlua_istable(L, 2) { throw a.fail(2, "table") }
            var doomed = Set<NoteID>()
            for v in try readNumbers(L, 2) {
                guard let id = handleID(fromNumber: v) else { throw a.fail(2, "note") }
                if noteIndex(id: id) != nil { doomed.insert(id) }
            }
            if doomed.isEmpty { return 0 }
            touch()
            snap?.chart.notes.removeAll { doomed.contains($0.id) }
            indexMap.removeAll(keepingCapacity: true)
            for id in doomed {
                pendingSlides.remove(id)
                if snap?.selectedIDs.remove(id) != nil { snap?.selectionDirty = true }
            }
            return 0
        case .selectNote:
            let id = try a.note(2, self)
            let on = a.isNil(3) ? true : a.flag(3)
            guard noteIndex(id: id) != nil else { return 0 }
            if on {
                snap?.selectedIDs.insert(id)
            } else {
                snap?.selectedIDs.remove(id)
            }
            snap?.selectionDirty = true
            return 0
        case .setGridLine:
            let n = try a.int(2)
            snap?.gridLinesPending = max(1, min(255, n))
            return 0
        case .seekTo:
            let b = try a.beat(2)
            snap?.seekBeatPending = b.value
            return 0

        // ---- 一括追加 (このエディタ独自) ----
        case .addHoldsBulk:
            // AddHoldsBulk(1拍あたりの tick 数, { 頭tick, x, 長さtick, 頭tick, x, 長さtick, … })。置いた数を返す
            let den = try a.int(2)
            if den < 1 || den > 1_048_576 { throw LuaArgError(message: "bad argument #1 to 'AddHoldsBulk' (ticks per beat out of range)") }
            if !mlua_istable(L, 3) { throw a.fail(3, "table") }
            let nums = try readNumbers(L, 3).map { v -> Int in
                if v.isNaN { return 0 }
                return Int(max(-1_000_000_000_000.0, min(1_000_000_000_000.0, v.rounded(.towardZero))))
            }
            mlua_pushinteger(L, Int64(addHolds(nums, den)))
            return 1
        case .addWipesBulk:
            // AddWipesBulk({ 整数部, 分子, 分母, x, 幅, … })。5つずつに割り切れないときは何も置かずに nil。置いた数を返す
            if !mlua_istable(L, 2) { throw a.fail(2, "table") }
            let nums = try readNumbers(L, 2).map { $0.isNaN ? 0.0 : $0 }
            if nums.count % 5 != 0 {
                mlua_pushnil(L)
                return 1
            }
            mlua_pushinteger(L, Int64(addWipes(nums)))
            return 1

        // ---- 画面表示・入力 ----
        case .showMessage:
            // ShowMessage: OK を押させて止めると、作譜の邪魔になる。答えは要らないので、画面の下に出すだけで、すぐ続ける
            // (長い文章は、Adv. メニューの「出力」欄にも残す)
            let s = a.str(2)
            if s.isEmpty { return 0 }
            appendLog("[メッセージ] " + s + "\n")
            markNotified()
            notice(s)
            return 0
        case .showTip:
            let s = a.str(2)
            if s.isEmpty { return 0 }
            markNotified()
            notice(s)
            return 0
        case .getUserInput:
            // GetUserInput(題, 初期値, コールバック) / (題, コールバック)。OK を押したときだけコールバックを呼ぶ。戻り値でも答えを受け取れる
            var cbIdx: Int32 = 4
            var initial = ""
            if mlua_isfunction(L, 3) {
                cbIdx = 3
            } else if !a.isNil(3) {
                initial = a.str(3)
            }
            let title = a.isNil(2) ? "" : a.str(2)
            var answer: String? = nil
            let isScrollInput = title.hasPrefix(PluginBridge.scrollInputTag)
            let displayTitle = isScrollInput
                ? String(title.dropFirst(PluginBridge.scrollInputTag.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                : title
            let dialogKind: PluginDialog.Kind = isScrollInput ? .scrollInput : .input
            if title.hasPrefix(PluginBridge.bulkHoldsTag) || title.hasPrefix(PluginBridge.bulkWipesTag) {
                answer = bulkAnswer(title: title, text: initial)
            } else if state != nil {
                if Thread.isMainThread {
                    if mlua_isfunction(L, cbIdx), let handler = onMainInputRequest {
                        // 操作型プラグイン (メインスレッド): コールバックを退避して入力ダイアログを非同期表示する
                        let cbRef = mlua_ref_value(L, cbIdx)
                        if cbRef >= 0 {
                            handler(dialogKind, displayTitle, initial, cbRef)
                        }
                    } else {
                        // コールバック無しの場合は表示だけしてすぐ続ける
                        dialogOnMain(message: displayTitle)
                    }
                } else {
                    answer = askInput(kind: dialogKind, message: displayTitle, defaultText: initial)
                    if cancel.isCancelled { return -2 }
                }
            }
            guard let ans = answer else {
                mlua_pushnil(L)
                return 1
            }
            if mlua_isfunction(L, cbIdx) {
                pushString(L, ans)
                if try invokeCallback(L, fnIdx: cbIdx, nargs: 1) { return -2 }
            }
            pushString(L, ans)
            return 1
        case .getUserOption:
            // GetUserOption(題, 選択肢の表, コールバック): 一覧から 1 つ選ばせて、選んだ番号 (0 始まり) を返す
            if !mlua_istable(L, 3) { throw a.fail(3, "table") }
            var opts: [String] = []
            let rawCount = mlua_rawlen(L, 3)
            if rawCount > 1_000 { throw LuaArgError(message: "選択肢が多すぎます (上限 1000)") }
            let count = Int(rawCount)
            if count > 0 {
                for k in 1...count {
                    _ = mlua_rawgeti(L, 3, Int64(k))
                    opts.append(a.str(-1))
                    mlua_pop(L, 1)
                }
            }
            if opts.isEmpty {
                mlua_pushnil(L)
                return 1
            }
            let title = a.isNil(2) ? "" : a.str(2)
            // 操作型プラグインはメインスレッドで動くので、待てない: nil
            guard state != nil, !Thread.isMainThread else {
                mlua_pushnil(L)
                return 1
            }
            let picked = askChoice(title: title, options: opts)
            if cancel.isCancelled { return -2 }
            guard let idx = picked else {
                mlua_pushnil(L)
                return 1
            }
            if mlua_isfunction(L, 4) {
                mlua_pushinteger(L, Int64(idx))
                if try invokeCallback(L, fnIdx: 4, nargs: 1) { return -2 }
            }
            mlua_pushinteger(L, Int64(idx))
            return 1
        case .readBytesSelect:
            // ReadBytesSelect(題, コールバック, 取り込み元): 「ファイル」アプリ (既定) か「写真」アプリ ('photo') で 1 つ選ばせる。
            // 選んだ中身は MLuaBlob (画像データの不透明ハンドル) で返す。キャンセル・読み込み失敗のときは nil を渡す
            var fnIdx: Int32 = 0
            if mlua_isfunction(L, 2) {
                fnIdx = 2
            } else if mlua_isfunction(L, 3) {
                fnIdx = 3
            }
            let source = mlua_isstring(L, 4) ? a.str(4) : ""
            let fromPhotos = (source == "photo" || source == "photos")
            var data: Data? = nil
            if state != nil && !Thread.isMainThread {
                data = pickBytes(fromPhotos: fromPhotos)
                if cancel.isCancelled { return -2 }   // 停止ボタンは、中断として扱う
            }
            if let d = data {
                let id = storeBlob(d)
                mlua_push_blob(L, id, d.count)
            } else {
                mlua_pushnil(L)
            }
            if fnIdx > 0 {
                mlua_pushvalue(L, -1)
                if try invokeCallback(L, fnIdx: fnIdx, nargs: 1) { return -2 }
            }
            return 1
        case .showImagePreview:
            // ShowImagePreview(題, 画像, 長さ, 分割数, しきい値, 反転, コールバック): 「ホールドを作成」を押したときだけ、
            // コールバックを (長さ, 分割数, しきい値, 反転) で呼ぶ。戻り値は 長さ
            guard let data = imageData(L, 3) else { throw a.fail(3, "string") }
            let title = a.isNil(2) ? "" : a.str(2)
            let len = try a.optNum(4, 4)
            let ompu = try a.optNum(5, 32)
            let shiki = try a.optNum(6, 128)
            let inv = a.isNil(7) ? false : a.flag(7)
            guard state != nil, !Thread.isMainThread else {
                mlua_pushnil(L)
                return 1
            }
            let ans = askImagePreview(title: title, data: data, length: len,
                                      ticks: clampTrunc(ompu), threshold: clampTrunc(shiki), invert: inv)
            if cancel.isCancelled { return -2 }
            guard let s = ans else {
                mlua_pushnil(L)
                return 1
            }
            let p = s.split(separator: " ").map { String($0) }
            let outLen = (p.count > 0 ? Double(p[0]) : nil) ?? 0
            let outOmpu = (p.count > 1 ? Int(p[1]) : nil) ?? 0
            let outShiki = (p.count > 2 ? Int(p[2]) : nil) ?? 0
            let outInv = p.count > 3 && p[3] == "1"
            mlua_pushnumber(L, outLen)
            if mlua_isfunction(L, 8) {
                mlua_pushnumber(L, outLen)
                mlua_pushinteger(L, Int64(outOmpu))
                mlua_pushinteger(L, Int64(outShiki))
                mlua_pushboolean(L, outInv)
                if try invokeCallback(L, fnIdx: 8, nargs: 4) { return -2 }
            }
            return 1
        case .decodeImage:
            // DecodeImage(画像, 幅, 高さ): 画像を 幅 x 高さ に引き伸ばして、白黒 (0=黒〜255=白) の 1ピクセル 1バイトにした文字列を返す。読めない画像は nil
            guard let data = imageData(L, 2) else { throw a.fail(2, "string") }
            let w = try a.int(3)
            let h = try a.int(4)
            guard let buf = decodeImage(data, w: w, h: h) else {
                mlua_pushnil(L)
                return 1
            }
            buf.withUnsafeBufferPointer { p in
                if let base = p.baseAddress {
                    base.withMemoryRebound(to: CChar.self, capacity: p.count) { cp in
                        mlua_pushlstring(L, cp, p.count)
                    }
                } else {
                    mlua_pushlstring(L, "", 0)
                }
            }
            return 1
        case .readVideoSelect:
            // ReadVideoSelect(題, コールバック, 取り込み元): 「ファイル」アプリ (既定) か「写真」アプリ ('photo') で動画を 1 本選ばせる。
            // 戻り値とコールバック引数: { id, duration, width, height, fps } (キャンセル・失敗時は nil)
            var fnIdx: Int32 = 0
            if mlua_isfunction(L, 2) {
                fnIdx = 2
            } else if mlua_isfunction(L, 3) {
                fnIdx = 3
            }
            let source = mlua_isstring(L, 4) ? a.str(4) : ""
            let fromPhotos = (source == "photo" || source == "photos")
            var picked: (id: UInt64, info: PluginVideoInfo)? = nil
            if state != nil && !Thread.isMainThread {
                picked = pickVideo(fromPhotos: fromPhotos)
                if cancel.isCancelled { return -2 }
            }
            if let p = picked {
                mlua_createtable(L, 0, 5)
                let tb = mlua_gettop(L)
                mlua_pushinteger(L, Int64(p.id))
                mlua_setfield_raw(L, tb, "id")
                mlua_pushnumber(L, p.info.duration)
                mlua_setfield_raw(L, tb, "duration")
                mlua_pushinteger(L, Int64(p.info.width))
                mlua_setfield_raw(L, tb, "width")
                mlua_pushinteger(L, Int64(p.info.height))
                mlua_setfield_raw(L, tb, "height")
                mlua_pushnumber(L, p.info.fps)
                mlua_setfield_raw(L, tb, "fps")
            } else {
                mlua_pushnil(L)
            }
            if fnIdx > 0 {
                mlua_pushvalue(L, -1)
                if try invokeCallback(L, fnIdx: fnIdx, nargs: 1) { return -2 }
            }
            return 1
        case .decodeVideoFrames:
            // DecodeVideoFrames(videoOrId, 幅, 高さ, fps [, startSec [, durationSec]])
            // 戻り値: 1 始まりのフレーム配列 { grayBytes1, grayBytes2, ... } (各要素は 幅*高さ バイトの文字列)
            var vidInt: Int = 0
            if mlua_istable(L, 2) {
                _ = mlua_getfield_raw(L, 2, "id")
                var v: Int64 = 0
                let ok = mlua_toint_trunc(L, -1, &v)
                mlua_pop(L, 1)
                if !ok || v <= 0 { throw a.fail(2, "video info table") }
                vidInt = Int(v)
            } else {
                vidInt = try a.int(2)
                if vidInt <= 0 { throw a.fail(2, "video id") }
            }
            let vid = UInt64(vidInt)
            let w = try a.int(3)
            let h = try a.int(4)
            let fps = try a.optNum(5, 10.0)
            let startSec = try a.optNum(6, 0.0)
            let defaultDur: Double = {
                if let info = videoInfo(for: vid) {
                    return min(30.0, max(0.05, info.duration - max(0.0, startSec)))
                }
                return 10.0
            }()
            let durationSec = try a.optNum(7, defaultDur)
            guard let frames = decodeVideoFrames(id: vid, w: w, h: h, fps: fps, startSec: startSec, durationSec: durationSec) else {
                if cancel.isCancelled { return -2 }
                mlua_pushnil(L)
                return 1
            }
            mlua_createtable(L, Int32(frames.count), 0)
            let arrIdx = mlua_gettop(L)
            for (idx, buf) in frames.enumerated() {
                buf.withUnsafeBufferPointer { p in
                    if let base = p.baseAddress {
                        base.withMemoryRebound(to: CChar.self, capacity: p.count) { cp in
                            mlua_pushlstring(L, cp, p.count)
                        }
                    } else {
                        mlua_pushlstring(L, "", 0)
                    }
                }
                mlua_rawseti(L, arrIdx, Int64(idx + 1))
            }
            return 1

        // ---- スプライト (レーンの上に画像を重ねる) ----
        case .addSprite:
            let name = a.str(2)
            let image = a.str(3)
            spriteAdd(name: name, image: image)
            mlua_sprite_module_get(L, name)
            return 1
        case .findModule:
            mlua_sprite_module_find(L, a.str(2))
            return 1
        case .removeModule:
            let name = a.str(2)
            spriteRemove(name: name)
            mlua_sprite_module_remove(L, name)
            return 0
        }
    }
}
