import XCTest
import AVFoundation
import CoreVideo
@testable import MalodySlideEditor

/// 公式 Lua 5.4 への換装 (C 層・LuaVM・PluginBridge のスナップショット実行) の検証
final class Lua54EngineTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempMCURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("msd-lua54-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("test.mc")
        try? Data("{}".utf8).write(to: url)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return url
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "msd.lua54.test.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        addTeardownBlock {
            ud.removePersistentDomain(forName: suite)
        }
        return ud
    }

    private func makeEditorState(notes: [Note]) -> EditorState {
        let chart = ChartData(
            root: [:],
            times: [TimePoint(beat: Beat(0, 0, 1), bpm: 120)],
            notes: notes,
            soundEntries: []
        )
        return EditorState(
            chart: chart,
            mcURL: makeTempMCURL(),
            mcName: "test.mc",
            song: nil,
            oggURL: nil,
            oggFileName: "",
            bgURL: nil,
            bgFileName: "",
            defaults: makeIsolatedDefaults()
        )
    }

    private func makeSlide(startBeat: Int, x: Int, segCount: Int) -> Note {
        var n = Note(beat: Beat(startBeat, 0, 1), x: x, w: 1, type: nil)
        var segs: [Seg] = []
        segs.reserveCapacity(segCount)
        for i in 1...segCount {
            segs.append(Seg(beat: Beat.ticks(i, den: 4), x: (i * 7) % 200 - 100))
        }
        n.segs = segs
        return n
    }

    /// Run() を持つ小さなプラグインを、このスレッドで実行する (VM は閉じるので、ログは bridge から取る)
    private func runLua(_ body: String, state: EditorState? = nil) -> (result: PluginRunResult, log: String, bridge: PluginBridge) {
        let bridge = PluginBridge(state: state, pluginName: "test")
        bridge.captureSnapshot()
        let vm = LuaVM(bridge: bridge)
        let r = vm.run(source: "function Run()\n" + body + "\nend", chunkName: "t.lua")
        return (r, bridge.takeLog(), bridge)
    }

    private func printed(_ expr: String) -> String {
        let r = runLua("print(" + expr + ")")
        if case .ok = r.result {} else { return "FAILED: \(r.result)" }
        return r.log.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Phase 1: C 層・標準ライブラリ

    func testStandardLibraryCompatibility() {
        XCTAssertEqual(printed("7 // 2"), "3")
        XCTAssertEqual(printed("bit32.band(0xFF, 0x0F)"), "15")
        XCTAssertEqual(printed("bit32.lshift(1, 31)"), "2147483648")
        XCTAssertEqual(printed("bit32.arshift(0x80000000, 4)"), "4160749568")
        XCTAssertEqual(printed("bit32.bnot(0)"), "4294967295")
        XCTAssertEqual(printed("unpack({1, 2, 3})"), "1\t2\t3")
        XCTAssertEqual(printed("loadstring('return 5')()"), "5")
        XCTAssertEqual(printed("math.pow(2, 10)"), "1024.0")
        XCTAssertEqual(printed("math.log10(1000)"), "3.0")
        XCTAssertEqual(printed("table.getn({1, 2, 3})"), "3")
        XCTAssertEqual(printed("os.date('!%Y-%m-%d', 86400)"), "1970-01-02")
        XCTAssertEqual(printed("os.difftime(10, 4)"), "6.0")
        XCTAssertEqual(printed("type(os.time()) .. ' ' .. type(os.clock())"), "number number")
    }

    func testSandboxRemovesDangerousAPIs() {
        XCTAssertEqual(printed("os.execute == nil and io.open == nil and loadfile == nil and os.getenv('HOME') == nil"), "true")
        let dofileResult = printed("pcall(dofile, 'x')")
        XCTAssertTrue(dofileResult.hasPrefix("false") && dofileResult.contains("dofile is not supported"), dofileResult)
        XCTAssertEqual(printed("(load(string.dump(function() end)))"), "nil")
        XCTAssertEqual(printed("select(2, load(string.dump(function() end)))"), "binary chunks are not allowed")
        XCTAssertEqual(printed("load('return 1 + 1', 'x', 'b')()"), "2")
    }

    func testBeatNativeFunctions() {
        XCTAssertEqual(printed("Editor:MakeBeat(0.5).denom"), "2")
        XCTAssertEqual(printed("Editor:MakeBeat(1, 6, 4).beat .. '/' .. Editor:MakeBeat(1, 6, 4).numor .. '/' .. Editor:MakeBeat(1, 6, 4).denom"), "2/1/2")
        XCTAssertEqual(printed("Editor:MakeBeat(-0.25).beat .. '/' .. Editor:MakeBeat(-0.25).numor .. '/' .. Editor:MakeBeat(-0.25).denom"), "-1/3/4")
        let sum = "Editor:BeatAdd(Editor:MakeBeat(1, 1, 3), Editor:MakeBeat(0, 1, 6))"
        XCTAssertEqual(printed(sum + ".numor .. '/' .. " + sum + ".denom"), "1/2")
        XCTAssertEqual(printed("math.type(Editor:MakeBeat(2).beat)"), "integer")
    }

    func testAllEditorFunctionsAreRegistered() {
        var names = LuaMethod.all.map { $0.name } + LuaMethod.unsupportedNames
        names += ["MakeBeat", "BeatAdd", "BeatMinus"]
        let checks = names.map { "if Editor." + $0 + " == nil then print('missing " + $0 + "') end" }.joined(separator: "\n")
        let r = runLua(checks + "\nprint('done')")
        XCTAssertEqual(r.log.trimmingCharacters(in: .whitespacesAndNewlines), "done")
        XCTAssertEqual(LuaMethod.all.count, 63)
        XCTAssertEqual(LuaMethod.unsupportedNames.count, 13)
    }

    func testUnsupportedFunctionsAreRecordedAndPassThrough() {
        let r = runLua("Editor:SetNoteFlag(1, 2)\nEditor:AddText('x')")
        if case .ok = r.result {} else { XCTFail("unexpected: \(r.result)") }
        XCTAssertEqual(r.bridge.takeUnsupported(), ["SetNoteFlag", "AddText"])
    }

    // MARK: - 中断

    func testInfiniteLoopIsAbortedByCancel() {
        let bridge = PluginBridge(state: nil, pluginName: "test")
        let vm = LuaVM(bridge: bridge)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
            bridge.cancel.cancel()
        }
        let t0 = Date()
        let r = vm.run(source: "function Run() while true do end end", chunkName: "loop.lua")
        if case .aborted = r {} else { XCTFail("expected aborted, got \(r)") }
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.0)
    }

    func testPcallCannotSwallowAbort() {
        let bridge = PluginBridge(state: nil, pluginName: "test")
        let vm = LuaVM(bridge: bridge)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
            bridge.cancel.cancel()
        }
        let src = "function Run() pcall(function() pcall(function() while true do end end) end); while true do end end"
        let t0 = Date()
        let r = vm.run(source: src, chunkName: "loop2.lua")
        if case .aborted = r {} else { XCTFail("expected aborted, got \(r)") }
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.0)
    }

    func testSessionEventTimesOut() {
        let bridge = PluginBridge(state: nil, pluginName: "test")
        let vm = LuaVM(bridge: bridge)
        let r = vm.startSession(source: "function OnClick() while true do end end", chunkName: "s.lua", timeout: 3.0)
        if case .ok = r {} else { XCTFail("start failed: \(r)") }
        let t0 = Date()
        let ev = vm.callEvent("OnClick", timeout: 0.2)
        if case .aborted = ev.result {} else { XCTFail("expected aborted, got \(ev.result)") }
        XCTAssertTrue(ev.called)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.0)
        // 中断のあとも、同じ VM で次のイベントが動く
        let missing = vm.callEvent("OnDragMove", timeout: 1.0)
        XCTAssertFalse(missing.called)
    }

    // MARK: - エラー

    func testErrorsAreReported() {
        let bridge = PluginBridge(state: nil, pluginName: "test")
        let vm = LuaVM(bridge: bridge)
        if case .failed(let msg) = vm.run(source: "local x = nil\nx.y = 1", chunkName: "e.lua") {
            XCTAssertTrue(msg.contains("e.lua:2:"), msg)
        } else { XCTFail("runtime error expected") }

        let vm2 = LuaVM(bridge: bridge)
        if case .failed(let msg) = vm2.run(source: "this is not lua", chunkName: "syn.lua") {
            XCTAssertTrue(msg.contains("syn.lua:1:"), msg)
        } else { XCTFail("syntax error expected") }

        let vm3 = LuaVM(bridge: bridge)
        if case .failed(let msg) = vm3.run(source: "x = 1", chunkName: "norun.lua") {
            XCTAssertTrue(msg.contains("Run()"), msg)
        } else { XCTFail("missing Run expected") }
    }

    func testInspectReadsMetadata() {
        let bridge = PluginBridge(state: nil, pluginName: "")
        let vm = LuaVM(bridge: bridge)
        let info = vm.inspect(source: "PluginName = 'X'\nPluginMode = 7\nPluginRequire = '6.4.2'\nfunction Run() end", chunkName: "m.lua", timeout: 5)
        XCTAssertEqual(info.name, "X")
        XCTAssertEqual(info.mode, 7)
        XCTAssertEqual(info.require, "6.4.2")
        XCTAssertTrue(info.hasRun)
        XCTAssertFalse(info.hasTool)
        XCTAssertEqual(info.error, "")
    }

    // MARK: - スナップショット実行 (Phase 2)

    func testEditsApplyOnlyAfterFlushAndUndoIsOneStep() {
        let state = makeEditorState(notes: [makeSlide(startBeat: 0, x: 100, segCount: 4)])
        let before = state.chart.notes.count
        let r = runLua("""
        local h = Editor:AddNote(1024)
        Editor:SetNoteBeat(h, Editor:MakeBeat(2, 0, 1))
        Editor:SetNoteX(h, 300)
        Editor:SetNoteWidth(h, 10)
        local h2 = Editor:AddNote(1)
        print(Editor:GetNoteCount(), Editor:GetNoteX(h), Editor:GetNoteType(h), Editor:GetNoteType(h2))
        """, state: state)
        if case .ok = r.result {} else { return XCTFail("run failed: \(r.result)") }
        XCTAssertEqual(r.log.trimmingCharacters(in: .whitespacesAndNewlines), "3\t255\t1024\t1")
        XCTAssertEqual(state.chart.notes.count, before, "書き戻すまで、譜面は変わらない")
        r.bridge.flushMain()
        XCTAssertEqual(state.chart.notes.count, before + 2)
        state.undo()
        XCTAssertEqual(state.chart.notes.count, before, "Undo 1 回で、Run() 全体が元に戻る")
    }

    func testFailedRunDiscardsSnapshot() {
        let state = makeEditorState(notes: [makeSlide(startBeat: 0, x: 100, segCount: 4)])
        let r = runLua("Editor:AddNote(1)\nerror('boom')", state: state)
        if case .failed = r.result {} else { XCTFail("expected failure") }
        r.bridge.discardSnapshot()
        XCTAssertEqual(state.chart.notes.count, 1)
    }

    func testSlideBodyApis() {
        let state = makeEditorState(notes: [makeSlide(startBeat: 1, x: 100, segCount: 3)])
        let r = runLua("""
        local h = Editor:GetNoteAt(0)
        print(Editor:GetNoteSlideBodyCount(h), Editor:GetNoteType(h))
        local all = Editor:GetNoteSlideBodyAll(h)
        print(all.Length, #all)
        local pos = Editor:AddNoteSlideBody(h, Editor:MakeBeat(0, 1, 8))
        print(pos, Editor:GetNoteSlideBodyCount(h))
        Editor:DeleteNoteSlideBody(h)
        print(Editor:GetNoteSlideBodyCount(h), Editor:GetNoteType(h))
        Editor:ReplaceNoteSlideBody(h, { 0, 1, 4, 10, 0, 2, 4, 20 })
        print(Editor:GetNoteSlideBodyCount(h), Editor:GetNoteSlideBodyX(h, 1))
        local tail = Editor:GetNoteBeat(h, false)
        print(tail.beat, tail.numor, tail.denom)
        """, state: state)
        if case .ok = r.result {} else { return XCTFail("run failed: \(r.result)") }
        let lines = r.log.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines, ["3\t2048", "3\t12", "0\t4", "0\t2048", "2\t20", "1\t1\t2"])
    }

    func testInvalidHandleIsAnError() {
        let state = makeEditorState(notes: [])
        let r = runLua("Editor:GetNoteBeat(12345)", state: state)
        if case .failed(let msg) = r.result {
            XCTAssertTrue(msg.contains("note expected"), msg)
        } else { XCTFail("expected failure") }
    }

    func testBulkWipesAndHolds() {
        let state = makeEditorState(notes: [])
        let r = runLua("""
        print(Editor:AddWipesBulk({ 1, 0, 1, 10, 20, 2, 1, 2, 300, 0 }))
        print(Editor:AddHoldsBulk(4, { 0, 50, 2, 8, 60, 4 }))
        print(Editor:GetNoteCount())
        """, state: state)
        if case .ok = r.result {} else { return XCTFail("run failed: \(r.result)") }
        XCTAssertEqual(r.log.split(separator: "\n").map(String.init), ["2", "2", "4"])
        r.bridge.flushMain()
        XCTAssertEqual(state.chart.notes.filter { $0.isWipe }.count, 2)
        XCTAssertEqual(state.chart.notes.filter { $0.isSlide }.count, 2)
    }

    // MARK: - 7 万 seg の結合 (Phase 5 の性能ゲート)

    func testBuiltinJoinPluginsHandle70kSegsQuickly() throws {
        let entries = BuiltinPlugins.loadAll()
        for fileName in ["fold_join.lua", "join_end_to_start.lua", "branch_join.lua"] {
            guard let entry = entries.first(where: { $0.fileName == fileName }) else {
                XCTFail("\(fileName) が見つからない")
                continue
            }
            let a = makeSlide(startBeat: 0, x: 100, segCount: 35_000)
            let b = makeSlide(startBeat: 10, x: 140, segCount: 35_000)
            let state = makeEditorState(notes: [a, b])
            state.orderIDs = [a.id, b.id]
            state.selectedIDs = [a.id, b.id]

            let bridge = PluginBridge(state: state, pluginName: fileName)
            let exp = expectation(description: fileName)
            var result: PluginRunResult = .aborted
            let t0 = Date()
            LuaEngine.run(source: entry.source, name: fileName, bridge: bridge) { r in
                result = r
                exp.fulfill()
            }
            wait(for: [exp], timeout: 30)
            let elapsed = Date().timeIntervalSince(t0)
            if case .ok = result {} else {
                XCTFail("\(fileName): \(result)")
                continue
            }
            bridge.flushMain()
            XCTAssertEqual(state.chart.notes.count, 1, "\(fileName): 1 本に結合される")
            XCTAssertGreaterThanOrEqual(state.chart.notes[0].segs.count, 70_000, fileName)
            XCTAssertLessThan(elapsed, 5.0, "\(fileName): \(elapsed) 秒")
            state.undo()
            XCTAssertEqual(state.chart.notes.count, 2, "\(fileName): Undo 1 回で元に戻る")
        }
    }

    // MARK: - ユーザープラグインの検査結果キャッシュ (Phase 5)

    func testMetaCacheRoundTripAndInvalidation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("msd-metacache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("cache.json")

        let info = PluginInfo(name: "X", mode: 7, type: 0, require: "1.0", hasRun: true, hasTool: false, icon: "", error: "")
        let src = Data("function Run() end".utf8)
        let stored = CachedPluginMeta(byteCount: src.count, mtimeInterval: 1234.5,
                                      sha256Hex: PluginMetaCache.sha256Hex(of: src), info: info)
        PluginMetaCache.save(["a/b.lua": stored], to: file)
        let loaded = PluginMetaCache.load(from: file)
        XCTAssertEqual(loaded["a/b.lua"], stored)

        // 大きさと更新日時が同じ → ヒット
        XCTAssertEqual(PluginMetaCache.lookup(loaded, relPath: "a/b.lua", byteCount: src.count, mtime: 1234.5, data: src), info)
        // 更新日時が変わっても、中身が同じならヒット
        XCTAssertEqual(PluginMetaCache.lookup(loaded, relPath: "a/b.lua", byteCount: src.count, mtime: 9999, data: src), info)
        // 中身が変われば、ミス (検査し直し)
        let changed = Data("function Run() end".utf8.reversed())
        XCTAssertNil(PluginMetaCache.lookup(loaded, relPath: "a/b.lua", byteCount: changed.count, mtime: 9999, data: changed))
        // 別のファイルは、ミス
        XCTAssertNil(PluginMetaCache.lookup(loaded, relPath: "c.lua", byteCount: src.count, mtime: 1234.5, data: src))
    }

    func testBuiltinStaticInfoCoversAllNineAndIsInstantlyRunnable() {
        let entries = BuiltinPlugins.loadAll()
        XCTAssertEqual(entries.count, 10)
        for e in entries {
            XCTAssertTrue(e.info.hasRun || e.info.hasTool, e.fileName)
            XCTAssertEqual(e.info.error, "", e.fileName)
        }
    }

    // MARK: - C-2: VM メモリ上限と Swift 境界 longjmp 安全テスト

    func testMemoryLimitStopsRunawayScriptCleanly() {
        let bridge = PluginBridge(state: nil, pluginName: "oom_test")
        let vm = LuaVM(bridge: bridge)
        vm.setMemoryLimit(2 * 1024 * 1024) // 2MB
        let src = """
        function Run()
            local s = "abcdefgh"
            for i = 1, 30 do
                s = s .. s
            end
        end
        """
        let result = vm.run(source: src, chunkName: "oom.lua")
        if case .failed(let msg) = result {
            XCTAssertTrue(msg.contains("メモリ上限"), "unexpected error: \(msg)")
        } else {
            XCTFail("expected .failed on OOM, got \(result)")
        }
    }

    func testMemoryLimitDuringSwiftBridgePushDoesNotCrash() {
        let state = makeEditorState(notes: [makeSlide(startBeat: 0, x: 100, segCount: 15_000)])
        let bridge = PluginBridge(state: state, pluginName: "oom_bridge_test")
        bridge.captureSnapshot()
        let vm = LuaVM(bridge: bridge)
        vm.setMemoryLimit(512 * 1024) // 512KB: GetNoteSlideBodyAll の巨大テーブル確保で確実に OOM する
        let src = """
        function Run()
            local h = Editor:GetNoteAt(0)
            local body = Editor:GetNoteSlideBodyAll(h)
            print(body and body.Length or 0)
        end
        """
        let result = vm.run(source: src, chunkName: "oom_bridge.lua")
        if case .failed(let msg) = result {
            XCTAssertTrue(msg.contains("メモリ上限"), "unexpected error: \(msg)")
        } else {
            XCTFail("expected .failed on bridge OOM, got \(result)")
        }
    }

    // MARK: - 内蔵プラグイン設定 (quad_InOut / quad_OutIn)

    func testQuadEaseSettingsParsingAndPersistence() {
        XCTAssertEqual(QuadEaseSettings.parseBeatDenom("192"), 192)
        XCTAssertEqual(QuadEaseSettings.parseBeatDenom(" １０４８５７６ "), 1_048_576)
        XCTAssertNil(QuadEaseSettings.parseBeatDenom("0"))
        XCTAssertNil(QuadEaseSettings.parseBeatDenom("-10"))
        XCTAssertNil(QuadEaseSettings.parseBeatDenom("abc"))

        let frac = QuadEaseSettings.parseMinInterval(" １／１２８ ")
        XCTAssertNotNil(frac)
        XCTAssertEqual(frac?.normalizedText, "1/128")
        XCTAssertEqual(frac!.value, 1.0 / 128.0, accuracy: 1e-12)

        let zero = QuadEaseSettings.parseMinInterval("0")
        XCTAssertEqual(zero?.value, 0)
        XCTAssertEqual(zero?.normalizedText, "0")

        let dec = QuadEaseSettings.parseMinInterval("0.05")
        XCTAssertEqual(dec?.value ?? -1, 0.05, accuracy: 1e-12)

        XCTAssertNil(QuadEaseSettings.parseMinInterval("1/0"))
        XCTAssertNil(QuadEaseSettings.parseMinInterval("-1/48"))
        XCTAssertNil(QuadEaseSettings.parseMinInterval("1/2/3"))

        let ud = makeIsolatedDefaults()
        let store1 = PluginSettingsStore(defaults: ud)
        let id = "builtin/quad_InOut.lua"
        XCTAssertTrue(PluginSettingsStore.supportsSettings(pluginID: id))
        XCTAssertTrue(PluginSettingsStore.supportsSettings(pluginID: "builtin/quad_OutIn.lua"))
        XCTAssertFalse(PluginSettingsStore.supportsSettings(pluginID: "builtin/fold_join.lua"))
        XCTAssertFalse(store1.isCustomized(pluginID: id))

        let custom = QuadEaseSettings(beatDenom: 192, minIntervalText: "1/128")
        store1.setQuadEaseSettings(custom, for: id)
        XCTAssertTrue(store1.isCustomized(pluginID: id))

        let store2 = PluginSettingsStore(defaults: ud)
        XCTAssertEqual(store2.quadEaseSettings(for: id), custom)
        XCTAssertEqual(store2.quadEaseSettings(for: "builtin/quad_OutIn.lua"), .default)

        store2.resetQuadEaseSettings(for: id)
        XCTAssertFalse(store2.isCustomized(pluginID: id))
        XCTAssertEqual(store2.quadEaseSettings(for: id), .default)
    }

    func testQuadEaseCustomSettingsAffectLuaExecution() throws {
        let entries = BuiltinPlugins.loadAll()
        let ud = makeIsolatedDefaults()
        let store = PluginSettingsStore(defaults: ud)

        for fileName in ["quad_InOut.lua", "quad_OutIn.lua"] {
            guard let entry = entries.first(where: { $0.fileName == fileName }) else {
                XCTFail("\(fileName) が見つからない")
                continue
            }
            let pluginID = "builtin/" + fileName

            // 1) MIN_INTERVAL = 1/4, BEAT_DENOM = 192 で大きく間引かれることを確認
            store.setQuadEaseSettings(QuadEaseSettings(beatDenom: 192, minIntervalText: "1/4"), for: pluginID)
            let w1 = Note(beat: Beat(0, 0, 1), x: 40, w: 32, type: 4)
            let w2 = Note(beat: Beat(2, 0, 1), x: 160, w: 32, type: 4)
            let stateCoarse = makeEditorState(notes: [w1, w2])
            stateCoarse.selectedIDs = [w1.id, w2.id]
            let srcCoarse = store.applyingOverrides(to: entry.source, for: pluginID)
            let bridgeCoarse = PluginBridge(state: stateCoarse, pluginName: fileName)
            bridgeCoarse.captureSnapshot()
            let resCoarse = LuaVM(bridge: bridgeCoarse).run(source: srcCoarse, chunkName: fileName)
            if case .ok = resCoarse {} else {
                XCTFail("\(fileName) coarse failed: \(resCoarse)")
                continue
            }
            bridgeCoarse.flushMain()
            let coarseCount = stateCoarse.chart.notes.count
            XCTAssertGreaterThan(coarseCount, 2, "\(fileName): should generate wipes")
            XCTAssertTrue(bridgeCoarse.takeLog().contains("間隔1/4未満"), "\(fileName): log should report custom MIN_INTERVAL label")
            for n in stateCoarse.chart.notes {
                XCTAssertEqual(192 % n.beat.d, 0, "\(fileName): denom should divide 192, got \(n.beat.d)")
            }

            // 2) MIN_INTERVAL = 0 (間引きなし) でより多くのワイプが生成されることを確認
            store.setQuadEaseSettings(QuadEaseSettings(beatDenom: 192, minIntervalText: "0"), for: pluginID)
            let w3 = Note(beat: Beat(0, 0, 1), x: 40, w: 32, type: 4)
            let w4 = Note(beat: Beat(2, 0, 1), x: 160, w: 32, type: 4)
            let stateFine = makeEditorState(notes: [w3, w4])
            stateFine.selectedIDs = [w3.id, w4.id]
            let srcFine = store.applyingOverrides(to: entry.source, for: pluginID)
            let bridgeFine = PluginBridge(state: stateFine, pluginName: fileName)
            bridgeFine.captureSnapshot()
            let resFine = LuaVM(bridge: bridgeFine).run(source: srcFine, chunkName: fileName)
            if case .ok = resFine {} else {
                XCTFail("\(fileName) fine failed: \(resFine)")
                continue
            }
            bridgeFine.flushMain()
            let fineCount = stateFine.chart.notes.count
            XCTAssertGreaterThan(fineCount, coarseCount, "\(fileName): MIN_INTERVAL=0 should generate more wipes than 1/4")
        }
    }

    func testInteractivePluginAsyncGetUserInputWithScroll3Dialog() {
        let state = makeEditorState(notes: [])
        let src = """
        PluginName = 'AddScrollTest'
        PluginMode = 7
        PluginType = 2
        local startB = nil
        function OnActive() end
        function OnClick()
            local b = Editor:GetClickBeat()
            if startB == nil then
                startB = b
                return
            end
            local s = startB
            local e = b
            startB = nil
            Editor:GetUserInput('[scroll3]範囲 0:0/1 〜 1:0/1', '1, 0.5, 5', function(ans)
                local a, bVal, c = ans:match('^%s*([^,]+),%s*([^,]+),%s*([^,]+)%s*$')
                local sv, ev, cnt = tonumber(a), tonumber(bVal), tonumber(c)
                Editor:StartBatch()
                for i = 0, cnt - 1 do
                    local ratio = i / (cnt - 1)
                    local beat = { beat = 0, numor = i, denom = cnt - 1 }
                    Editor:AddEffect(beat, 'scroll', sv + ratio * (ev - sv))
                end
                Editor:FinishBatch()
            end)
        end
        """
        let item = PluginItem(
            id: "test/add_scroll_test",
            fileName: "AddScrollTest.lua",
            source: src,
            isBuiltin: false,
            baseDir: nil,
            relPath: "",
            info: PluginInfo(name: "AddScrollTest", mode: 7, type: 2, require: "5.2.6", hasRun: false, hasTool: true, icon: "", error: "")
        )
        let session = PluginSession(item: item, state: state)
        XCTAssertTrue(session.start())

        // 1回目タップ: 始点 (0:0/1)
        session.bridge.setClick(x: 127, snapped: Beat(0, 0, 1), free: 0)
        session.call("OnClick")
        XCTAssertNil(state.pluginDialog)

        // 2回目タップ: 終点 (1:0/1) -> [scroll3] 専用ダイアログが開く
        session.bridge.setClick(x: 127, snapped: Beat(1, 0, 1), free: 1)
        session.call("OnClick")
        guard let dialog = state.pluginDialog else {
            XCTFail("Expected scrollInput dialog on 2nd click")
            return
        }
        XCTAssertEqual(dialog.kind, PluginDialog.Kind.scrollInput)
        XCTAssertEqual(dialog.message, "範囲 0:0/1 〜 1:0/1")
        XCTAssertEqual(dialog.defaultText, "1, 0.5, 5")

        // OK 押下 -> Lua コールバックが実行されて 5 個の scroll effect が配置される
        state.resolvePluginDialog("2, 0, 5")
        XCTAssertNil(state.pluginDialog)
        XCTAssertEqual(state.chart.effects.count, 5)
        XCTAssertEqual(state.chart.effects[0].beat, Beat(0, 0, 1))
        XCTAssertEqual(state.chart.effects[0].value, 2.0, accuracy: 1e-9)
        XCTAssertEqual(state.chart.effects[2].beat, Beat(0, 1, 2))
        XCTAssertEqual(state.chart.effects[2].value, 1.0, accuracy: 1e-9)
        XCTAssertEqual(state.chart.effects[4].beat, Beat(1, 0, 1))
        XCTAssertEqual(state.chart.effects[4].value, 0.0, accuracy: 1e-9)

        // キャンセル時はコールバックを呼ばず参照だけ解放される
        session.bridge.setClick(x: 127, snapped: Beat(2, 0, 1), free: 2)
        session.call("OnClick")
        session.bridge.setClick(x: 127, snapped: Beat(3, 0, 1), free: 3)
        session.call("OnClick")
        XCTAssertNotNil(state.pluginDialog)
        state.resolvePluginDialog(nil)
        XCTAssertEqual(state.chart.effects.count, 5)

        session.stop()
    }

    func testNegativeBeatAddWipesBulkAndAddEffect() {
        let state = makeEditorState(notes: [])
        let src = """
        function Run()
            Editor:AddEffect({ beat = -10, numor = 0, denom = 1 }, 'jump', 5000)
            Editor:AddEffect({ beat = -6, numor = 0, denom = 1 }, 'jump', -5000)
            local placed = Editor:AddWipesBulk({ -8, 1, 2, 128, 16 })
            print('placed=' .. tostring(placed))
        end
        """
        let bridge = PluginBridge(state: state, pluginName: "NegTraceTest")
        bridge.captureSnapshot()
        let vm = LuaVM(bridge: bridge)
        let res = vm.run(source: src, chunkName: "neg_trace.lua")
        if case .ok = res {} else { XCTFail("Expected .ok, got \(res)") }
        bridge.flushMain()

        XCTAssertEqual(state.chart.effects.count, 2)
        XCTAssertEqual(state.chart.effects[0].beat, Beat(-10, 0, 1))
        XCTAssertEqual(state.chart.effects[0].kind, .jump)
        XCTAssertEqual(state.chart.effects[0].value, 5000.0, accuracy: 1e-9)
        XCTAssertEqual(state.chart.effects[1].beat, Beat(-6, 0, 1))
        XCTAssertEqual(state.chart.effects[1].value, -5000.0, accuracy: 1e-9)

        XCTAssertEqual(state.chart.notes.count, 1)
        XCTAssertEqual(state.chart.notes[0].beat, Beat(-8, 1, 2))
        XCTAssertEqual(state.chart.notes[0].x, 128)
        XCTAssertEqual(state.chart.notes[0].w, 16)
        XCTAssertEqual(state.chart.notes[0].type, 4)
    }

    func testDecodeVideoFramesFromLua() throws {
        // 32x32 の合成動画 (0.0s: 黒, 0.5s: 白, 1.0s 長) を生成して DecodeVideoFrames を検証
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mse_test_video_\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 32,
            AVVideoHeightKey: 32,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 32,
            kCVPixelBufferHeightKey as String: 32,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attrs)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        func makeBuffer(gray: UInt8) -> CVPixelBuffer {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA, nil, &pb)
            let buf = pb!
            CVPixelBufferLockBaseAddress(buf, [])
            if let base = CVPixelBufferGetBaseAddress(buf) {
                let bpr = CVPixelBufferGetBytesPerRow(buf)
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                for y in 0..<32 {
                    for x in 0..<32 {
                        let o = y * bpr + x * 4
                        ptr[o] = gray
                        ptr[o + 1] = gray
                        ptr[o + 2] = gray
                        ptr[o + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buf, [])
            return buf
        }

        while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
        XCTAssertTrue(adaptor.append(makeBuffer(gray: 10), withPresentationTime: CMTime(seconds: 0.0, preferredTimescale: 600)))
        while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
        XCTAssertTrue(adaptor.append(makeBuffer(gray: 245), withPresentationTime: CMTime(seconds: 0.5, preferredTimescale: 600)))
        while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
        XCTAssertTrue(adaptor.append(makeBuffer(gray: 245), withPresentationTime: CMTime(seconds: 1.0, preferredTimescale: 600)))
        input.markAsFinished()

        let fin = expectation(description: "AVAssetWriter finishWriting")
        writer.finishWriting { fin.fulfill() }
        wait(for: [fin], timeout: 10)
        XCTAssertEqual(writer.status, .completed)

        let bridge = PluginBridge(state: nil, pluginName: "VideoDecodeTest")
        guard let reg = bridge.registerVideoURL(url, ownsFile: false) else {
            XCTFail("registerVideoURL returned nil")
            return
        }
        XCTAssertGreaterThan(reg.info.duration, 0.5)
        XCTAssertEqual(reg.info.width, 32)
        XCTAssertEqual(reg.info.height, 32)

        let src = """
        function Run()
            local frames = Editor:DecodeVideoFrames(\(reg.id), 8, 4, 2, 0, 1.0)
            if not frames then print('nil') return end
            local f1 = frames[1]
            local f2 = frames[2]
            print(string.format('n=%d len1=%d p1=%d p2=%d', #frames, #f1, string.byte(f1, 1), string.byte(f2, 1)))
        end
        """
        let vm = LuaVM(bridge: bridge)
        let res = vm.run(source: src, chunkName: "video_decode.lua")
        if case .ok = res {} else { XCTFail("Expected .ok, got \(res)") }
        let log = bridge.takeLog().trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(log.contains("n=2 len1=32"), "Unexpected log: \(log)")
        // 1フレーム目は暗く、2フレーム目は明るいこと
        if let r1 = log.range(of: "p1="), let r2 = log.range(of: " p2=") {
            let p1 = Int(log[r1.upperBound..<r2.lowerBound]) ?? 999
            let p2 = Int(log[r2.upperBound...]) ?? 0
            XCTAssertLessThan(p1, 60, "Frame 1 should be dark, got \(p1)")
            XCTAssertGreaterThan(p2, 190, "Frame 2 should be bright, got \(p2)")
        } else {
            XCTFail("Could not parse p1/p2 from log: \(log)")
        }
    }
}
