import Foundation
import CLua

// 公式 Lua 5.4 の VM (C) を Swift から使うための入れ物。
//   ・1 つの LuaVM が 1 つの lua_State を持つ (inspect / Run / 操作型プラグインの 1 セッションごとに作る)
//   ・Editor:〇〇() は、C のトランポリン (Sources/Plugins/CLua/LuaCBridge.c) を通って PluginBridge.dispatch に届く
//   ・LuaVM は同時に 1 つのスレッドからしか使わない (Run はワーカースレッド、操作型プラグインはメインスレッド)

/// Editor に生やす関数の番号 (C のトランポリンが、この番号を Swift に渡す)
enum LuaMethod: Int32 {
    case getCurrentTime = 1
    case getSystemTime
    case getCurrentBeat
    case getCurrentDivide
    case getSelectNotes
    case getOrderNotes
    case clearOrderNotes
    case getNoteCount
    case getNoteAt
    case getNoteTime
    case getNoteBeat
    case getNoteX
    case getNoteWidth
    case getNoteType
    case getNoteSlideBodyCount
    case getNoteSlideBodyBeat
    case getNoteSlideBodyX
    case getNoteSlideBodyAll
    case getNoteFlag
    case getNoteGroup
    case getClickX
    case getClickBeat
    case getClickBeatFree
    case chartInfo
    case clearSelection
    case getTimeCount
    case getTimeAt
    case getEffectCount
    case getEffectAt
    case addTime
    case deleteTime
    case addEffect
    case deleteEffect
    case startBatch
    case finishBatch
    case addNote
    case deleteNote
    case setNoteBeat
    case setNoteX
    case setNoteWidth
    case addNoteSlideBody
    case appendNoteSlideBody
    case setNoteSlideBodyX
    case replaceNoteSlideBody
    case deleteNoteSlideBody
    case deleteNotes
    case selectNote
    case setGridLine
    case seekTo
    case addHoldsBulk
    case addWipesBulk
    case showMessage
    case showTip
    case getUserInput
    case getUserOption
    case readBytesSelect
    case showImagePreview
    case decodeImage
    case readVideoSelect
    case decodeVideoFrames
    case addSprite
    case findModule
    case removeModule

    /// Lua 側の名前 (Editor:〇〇)。MakeBeat / BeatAdd / BeatMinus は C だけで完結するので、ここには無い
    static let all: [(name: String, method: LuaMethod)] = [
        ("GetCurrentTime", .getCurrentTime),
        ("GetSystemTime", .getSystemTime),
        ("GetCurrentBeat", .getCurrentBeat),
        ("GetCurrentDivide", .getCurrentDivide),
        ("GetSelectNotes", .getSelectNotes),
        ("GetOrderNotes", .getOrderNotes),
        ("ClearOrderNotes", .clearOrderNotes),
        ("GetNoteCount", .getNoteCount),
        ("GetNoteAt", .getNoteAt),
        ("GetNoteTime", .getNoteTime),
        ("GetNoteBeat", .getNoteBeat),
        ("GetNoteX", .getNoteX),
        ("GetNoteWidth", .getNoteWidth),
        ("GetNoteType", .getNoteType),
        ("GetNoteSlideBodyCount", .getNoteSlideBodyCount),
        ("GetNoteSlideBodyBeat", .getNoteSlideBodyBeat),
        ("GetNoteSlideBodyX", .getNoteSlideBodyX),
        ("GetNoteSlideBodyAll", .getNoteSlideBodyAll),
        ("GetNoteFlag", .getNoteFlag),
        ("GetNoteGroup", .getNoteGroup),
        ("GetClickX", .getClickX),
        ("GetClickBeat", .getClickBeat),
        ("GetClickBeatFree", .getClickBeatFree),
        ("ChartInfo", .chartInfo),
        ("ClearSelection", .clearSelection),
        ("GetTimeCount", .getTimeCount),
        ("GetTimeAt", .getTimeAt),
        ("GetEffectCount", .getEffectCount),
        ("GetEffectAt", .getEffectAt),
        ("AddTime", .addTime),
        ("DeleteTime", .deleteTime),
        ("AddEffect", .addEffect),
        ("DeleteEffect", .deleteEffect),
        ("StartBatch", .startBatch),
        ("FinishBatch", .finishBatch),
        ("AddNote", .addNote),
        ("DeleteNote", .deleteNote),
        ("SetNoteBeat", .setNoteBeat),
        ("SetNoteX", .setNoteX),
        ("SetNoteWidth", .setNoteWidth),
        ("AddNoteSlideBody", .addNoteSlideBody),
        ("AppendNoteSlideBody", .appendNoteSlideBody),
        ("SetNoteSlideBodyX", .setNoteSlideBodyX),
        ("ReplaceNoteSlideBody", .replaceNoteSlideBody),
        ("DeleteNoteSlideBody", .deleteNoteSlideBody),
        ("DeleteNotes", .deleteNotes),
        ("SelectNote", .selectNote),
        ("SetGridLine", .setGridLine),
        ("SeekTo", .seekTo),
        ("AddHoldsBulk", .addHoldsBulk),
        ("AddWipesBulk", .addWipesBulk),
        ("ShowMessage", .showMessage),
        ("ShowTip", .showTip),
        ("GetUserInput", .getUserInput),
        ("GetUserOption", .getUserOption),
        ("ReadBytesSelect", .readBytesSelect),
        ("ShowImagePreview", .showImagePreview),
        ("DecodeImage", .decodeImage),
        ("ReadVideoSelect", .readVideoSelect),
        ("DecodeVideoFrames", .decodeVideoFrames),
        ("AddSprite", .addSprite),
        ("FindModule", .findModule),
        ("RemoveModule", .removeModule)
    ]

    private static let nameByMethod: [Int32: String] = {
        var d: [Int32: String] = [:]
        for e in all { d[e.method.rawValue] = e.name }
        return d
    }()

    var luaName: String {
        return LuaMethod.nameByMethod[rawValue] ?? "?"
    }

    /// 譜面のスナップショットが無くても (読み込み時の検査 inspect など) 動く関数
    var isStateless: Bool {
        switch self {
        case .getSystemTime, .getClickX, .getClickBeat, .getClickBeatFree,
             .showMessage, .showTip, .getUserInput, .getUserOption, .readBytesSelect, .showImagePreview, .decodeImage, .readVideoSelect, .decodeVideoFrames,
             .addSprite, .findModule, .removeModule, .startBatch, .finishBatch, .getNoteFlag, .getNoteGroup:
            return true
        default:
            return false
        }
    }

    /// このエディタが対応していない関数 (呼ばれても何もせず、実行後に「未対応の関数を通過」と知らせる)
    static let unsupportedBase: Int32 = 1000
    static let unsupportedNames: [String] = [
        "SetNoteFlag", "SetNoteGroup", "WriteFilePlugin", "ReadFileSelect", "ReadData", "WriteData",
        "WriteChartCustom", "CallShortcut", "GetUserSelect", "AddText", "AddSpriteUndo", "AddTextUndo", "RemoveSpriteUndo"
    ]
}

// MARK: - C から呼ばれる入口 (どれも Swift のグローバル関数。@convention(c) に自動で変換される)

private func luaDispatchTrampoline(_ ctx: UnsafeMutableRawPointer?, _ methodID: Int32, _ L: OpaquePointer?,
                                   _ errBuf: UnsafeMutablePointer<CChar>?, _ errSize: Int32) -> Int32 {
    guard let ctx = ctx, let L = L else { return -1 }
    let bridge = Unmanaged<PluginBridge>.fromOpaque(ctx).takeUnretainedValue()
    return bridge.dispatch(methodID: methodID, L: L, errBuf: errBuf, errSize: errSize)
}

private func luaLogTrampoline(_ ctx: UnsafeMutableRawPointer?, _ bytes: UnsafePointer<CChar>?, _ len: Int) {
    guard let ctx = ctx, let bytes = bytes, len > 0 else { return }
    let bridge = Unmanaged<PluginBridge>.fromOpaque(ctx).takeUnretainedValue()
    let raw = UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self)
    bridge.appendLog(String(decoding: UnsafeBufferPointer(start: raw, count: len), as: UTF8.self))
}

private func luaSpriteSetTrampoline(_ ctx: UnsafeMutableRawPointer?, _ name: UnsafePointer<CChar>?, _ key: UnsafePointer<CChar>?,
                                    _ L: OpaquePointer?, _ valueIndex: Int32) {
    guard let ctx = ctx, let name = name, let key = key, let L = L else { return }
    let bridge = Unmanaged<PluginBridge>.fromOpaque(ctx).takeUnretainedValue()
    let spriteName = String(cString: name)
    let propKey = String(cString: key)
    // Lua の値は、Lua のスレッドでしか読めない: ここで読み取ってから、メインスレッドへ渡す
    var beat: Double? = nil
    var number: Double? = nil
    var flag: Bool? = nil
    var clearBeat = false
    switch propKey {
    case "Beat", "EndBeat":
        var m = 0.0
        var n = 0.0
        var d = 1.0
        if mlua_read_beat(L, valueIndex, &m, &n, &d) {
            beat = d > 0 ? m + n / d : m
        } else if propKey == "EndBeat" {
            clearBeat = true
        }
    case "X", "Width":
        if mlua_isnumber(L, valueIndex) { number = mlua_tonumber(L, valueIndex) }
    case "Visible":
        if mlua_isboolean(L, valueIndex) {
            flag = mlua_toboolean(L, valueIndex)
        } else if mlua_isnumber(L, valueIndex) {
            flag = mlua_tonumber(L, valueIndex) != 0
        }
    default:
        return
    }
    bridge.spriteSet(name: spriteName, key: propKey, beat: beat, number: number, flag: flag, clearBeat: clearBeat)
}

private func luaBlobReleaseTrampoline(_ ctx: UnsafeMutableRawPointer?, _ handleID: UInt64) {
    guard let ctx = ctx else { return }
    let bridge = Unmanaged<PluginBridge>.fromOpaque(ctx).takeUnretainedValue()
    bridge.releaseBlob(handleID)
}

private func luaBlobAccessTrampoline(_ ctx: UnsafeMutableRawPointer?, _ handleID: UInt64,
                                     _ outLen: UnsafeMutablePointer<Int>?) -> UnsafePointer<UInt8>? {
    guard let ctx = ctx else {
        outLen?.pointee = 0
        return nil
    }
    let bridge = Unmanaged<PluginBridge>.fromOpaque(ctx).takeUnretainedValue()
    guard let buf = bridge.blobBuffer(handleID) else {
        outLen?.pointee = 0
        return nil
    }
    outLen?.pointee = buf.count
    return UnsafePointer<UInt8>(buf.ptr)
}

// MARK: - LuaVM

final class LuaVM {
    let bridge: PluginBridge
    private var L: OpaquePointer?

    init(bridge: PluginBridge) {
        self.bridge = bridge
        // VM が生きている間は bridge も生きている (self.bridge が強く持つ) ので、保持なしのポインタを C に渡してよい
        let ctx = Unmanaged.passUnretained(bridge).toOpaque()
        let state = mlua_create(ctx, bridge.cancel.cToken,
                                luaDispatchTrampoline, luaLogTrampoline, luaSpriteSetTrampoline,
                                luaBlobReleaseTrampoline, luaBlobAccessTrampoline)
        L = state
        if let s = state {
            LuaVM.registerEditor(s)
        }
    }

    /// VM 単位のメモリ上限 (バイト) を変更する (テスト用。既定は 192MB)
    func setMemoryLimit(_ maxBytes: Int) {
        if let s = L {
            mlua_set_memory_limit(s, max(0, maxBytes))
        }
    }

    deinit {
        // lua_close で、全ての MLuaBlob の __gc が走る (その後に C のコンテキストを解放する)
        if let s = L {
            mlua_destroy(s)
        }
        L = nil
    }

    private static func registerEditor(_ L: OpaquePointer) {
        let e = mlua_editor_begin(L)
        for entry in LuaMethod.all {
            mlua_register_editor_method(L, e, entry.name, entry.method.rawValue)
        }
        for (i, name) in LuaMethod.unsupportedNames.enumerated() {
            mlua_register_editor_method(L, e, name, LuaMethod.unsupportedBase + Int32(i))
        }
        mlua_editor_end(L)
    }

    // MARK: 読み込み時の検査 (PluginName などを読む。譜面には触らない)

    func inspect(source: String, chunkName: String, timeout: TimeInterval) -> PluginInfo {
        var info = PluginInfo(name: "", mode: nil, type: nil, require: "", hasRun: false,
                              hasTool: false, icon: "", error: "")
        guard let L = L else {
            info.error = "Lua を起動できませんでした"
            return info
        }
        switch loadAndExec(L, source: source, chunkName: chunkName, timeout: timeout) {
        case .ok:
            break
        case .aborted:
            info.error = "読み込みに時間が掛かりすぎたので止めました"
            return info
        case .failed(let msg):
            info.error = msg
            return info
        }
        info.name = LuaVM.globalString(L, "PluginName")
        info.mode = LuaVM.globalNumber(L, "PluginMode")
        info.type = LuaVM.globalNumber(L, "PluginType")
        info.require = LuaVM.globalString(L, "PluginRequire")
        info.icon = LuaVM.globalString(L, "PluginIcon")
        info.hasRun = LuaVM.globalIsFunction(L, "Run")
        for name in ["OnActive", "OnDeactive", "OnClick", "OnDragStart", "OnDragMove", "OnDragEnd"] {
            if LuaVM.globalIsFunction(L, name) {
                info.hasTool = true
                break
            }
        }
        return info
    }

    // MARK: 実行

    /// 読み込んで Run() を 1 回呼ぶ (時間制限なし。停止ボタンだけで止まる)
    func run(source: String, chunkName: String) -> PluginRunResult {
        guard let L = L else { return .failed("Lua を起動できませんでした") }
        let loaded = loadAndExec(L, source: source, chunkName: chunkName, timeout: 0)
        guard case .ok = loaded else { return loaded }
        var err = [CChar](repeating: 0, count: 2048)
        let cap = Int32(err.count)
        var called = false
        var aborted = false
        let rc = mlua_call_global(L, "Run", 0, &called, &aborted, &err, cap)
        if rc == MLUA_ABORTED { return .aborted }
        if rc != MLUA_OK { return .failed(LuaVM.string(from: err)) }
        if !called { return .failed(chunkName + ": Run() 関数が定義されていません") }
        return .ok
    }

    /// 操作型プラグイン (PluginType 2): 読み込んで環境を保つ。あとは callEvent で OnActive などを 1 つずつ呼ぶ
    func startSession(source: String, chunkName: String, timeout: TimeInterval) -> PluginRunResult {
        guard let L = L else { return .failed("Lua を起動できませんでした") }
        return loadAndExec(L, source: source, chunkName: chunkName, timeout: timeout)
    }

    /// グローバル関数 (OnClick など) を 1 つ呼ぶ。プラグインに無いイベントは何もしない (called = false)
    func callEvent(_ name: String, timeout: TimeInterval) -> (result: PluginRunResult, called: Bool) {
        guard let L = L else { return (.failed("Lua を起動できませんでした"), false) }
        var err = [CChar](repeating: 0, count: 2048)
        let cap = Int32(err.count)
        var called = false
        var aborted = false
        let deadline = timeout > 0 ? mlua_abs_time_now() + timeout : 0
        let rc = mlua_call_global(L, name, deadline, &called, &aborted, &err, cap)
        if rc == MLUA_OK { return (.ok, called) }
        if rc == MLUA_ABORTED { return (.aborted, called) }
        return (.failed(LuaVM.string(from: err)), called)
    }

    /// 退避しておいたコールバック (GetUserInput の非同期応答) を文字列引数 1 つで呼び出し、参照を解放する
    func callCallbackRef(_ ref: Int32, stringArg: String?, timeout: TimeInterval) -> PluginRunResult {
        guard let L = L else { return .failed("Lua を起動できませんでした") }
        guard ref >= 0 else { return .ok }
        var err = [CChar](repeating: 0, count: 2048)
        let cap = Int32(err.count)
        var aborted = false
        let deadline = timeout > 0 ? mlua_abs_time_now() + timeout : 0
        let rc: Int32
        if let arg = stringArg {
            let count = arg.utf8.count
            rc = arg.withCString { p in
                mlua_call_ref_string(L, ref, p, count, deadline, &aborted, &err, cap)
            }
        } else {
            rc = mlua_call_ref_string(L, ref, nil, 0, deadline, &aborted, &err, cap)
        }
        if rc == MLUA_OK { return .ok }
        if rc == MLUA_ABORTED { return .aborted }
        return .failed(LuaVM.string(from: err))
    }

    /// 退避しておいたコールバック参照を呼ばずに解放する (キャンセル / OnDeactive 時)
    func releaseCallbackRef(_ ref: Int32) {
        guard let L = L, ref >= 0 else { return }
        mlua_unref_value(L, ref)
    }

    // MARK: 内部

    private func loadAndExec(_ L: OpaquePointer, source: String, chunkName: String, timeout: TimeInterval) -> PluginRunResult {
        var err = [CChar](repeating: 0, count: 2048)
        let cap = Int32(err.count)
        let byteCount = source.utf8.count
        let loadResult: Int32 = source.withCString { cstr in
            return mlua_load_chunk(L, cstr, byteCount, chunkName, &err, cap)
        }
        if loadResult != MLUA_OK {
            return .failed(LuaVM.string(from: err))
        }
        var aborted = false
        let deadline = timeout > 0 ? mlua_abs_time_now() + timeout : 0
        let rc = mlua_pcall_guarded(L, 0, 0, deadline, &aborted, &err, cap)
        if rc == MLUA_OK { return .ok }
        if rc == MLUA_ABORTED { return .aborted }
        return .failed(LuaVM.string(from: err))
    }

    static func string(from buf: [CChar]) -> String {
        return buf.withUnsafeBufferPointer { p -> String in
            guard let base = p.baseAddress else { return "" }
            return String(cString: base)
        }
    }

    private static func globalString(_ L: OpaquePointer, _ name: String) -> String {
        let t = mlua_getglobal_raw(L, name)
        defer { mlua_pop(L, 1) }
        if t == MLUA_TSTRING || t == MLUA_TNUMBER {
            var len = 0
            if let p = mlua_tostring_copy(L, -1, &len) {
                let s = String(cString: p)
                mlua_free(p)
                return s
            }
        }
        return ""
    }

    private static func globalNumber(_ L: OpaquePointer, _ name: String) -> Int? {
        let t = mlua_getglobal_raw(L, name)
        defer { mlua_pop(L, 1) }
        if t == MLUA_TSTRING || t == MLUA_TNUMBER {
            var d = 0.0
            if mlua_tonumber_strict(L, -1, &d), d.isFinite {
                return Int(max(-1_000_000_000.0, min(1_000_000_000.0, d.rounded(.towardZero))))
            }
        }
        return nil
    }

    private static func globalIsFunction(_ L: OpaquePointer, _ name: String) -> Bool {
        let t = mlua_getglobal_raw(L, name)
        defer { mlua_pop(L, 1) }
        return t == MLUA_TFUNCTION
    }
}
