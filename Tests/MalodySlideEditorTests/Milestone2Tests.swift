import XCTest
import SwiftUI
import Observation
@testable import MalodySlideEditor

final class Milestone2Tests: XCTestCase {

    // MARK: - Helpers

    private func makeTempMCURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("msd-m2-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("test.mc")
        try? Data("{}".utf8).write(to: url)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return url
    }

    private func makeSampleChart() -> ChartData {
        ChartData(
            root: [:],
            times: [TimePoint(beat: Beat(0, 0, 1), bpm: 120)],
            notes: [
                Note(beat: Beat(1, 0, 4), x: 100, w: 40, segs: []),
                Note(beat: Beat(2, 0, 4), x: 150, w: 40, segs: [])
            ],
            soundEntries: []
        )
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "msd.m2.test.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        addTeardownBlock {
            ud.removePersistentDomain(forName: suite)
        }
        return ud
    }

    // MARK: - 1. ChartDocument Batch Mutation & SaveState

    func testChartDocumentSingleAndNestedBatchMutation() {
        let doc = ChartDocument(chart: makeSampleChart(), mcURL: makeTempMCURL(), mcName: "test.mc")
        XCTAssertEqual(doc.revision, 0)
        XCTAssertEqual(doc.undoCount, 0)
        XCTAssertEqual(doc.saveState, .saved)
        XCTAssertFalse(doc.hasUnsavedChanges)

        // batch 内に複数の mutate をネストしてもリビジョン・Undo 記録は最外層で 1 回だけ
        doc.batch {
            let first = doc.mutate { chart in
                chart.notes.append(Note(beat: Beat(3, 0, 4), x: 80, w: 32, segs: []))
                return true
            }
            XCTAssertTrue(first)
            XCTAssertEqual(doc.revision, 0, "バッチ途中で commitChartChange が走らないこと")

            let second = doc.mutate { chart in
                chart.notes.append(Note(beat: Beat(4, 0, 4), x: 120, w: 32, segs: []))
                return true
            }
            XCTAssertTrue(second)
            XCTAssertEqual(doc.revision, 0, "ネスト途中で commitChartChange が走らないこと")
        }

        XCTAssertEqual(doc.chart.notes.count, 4)
        XCTAssertEqual(doc.revision, 1, "ネスト編集全体で 1 回のみリビジョン更新")
        XCTAssertEqual(doc.undoCount, 1, "ネスト編集全体で Undo は 1 ステップ")
        XCTAssertEqual(doc.saveState, .pending)
        XCTAssertTrue(doc.hasUnsavedChanges)

        // Undo で 2 ノートまとめて元に戻る
        XCTAssertTrue(doc.undo())
        XCTAssertEqual(doc.chart.notes.count, 2)
        XCTAssertEqual(doc.undoCount, 0)
        XCTAssertEqual(doc.redoCount, 1)

        // Redo で再び 4 ノートに戻る
        XCTAssertTrue(doc.redo())
        XCTAssertEqual(doc.chart.notes.count, 4)
        XCTAssertEqual(doc.undoCount, 1)
        XCTAssertEqual(doc.redoCount, 0)
    }

    func testChartDocumentNoOpMutationDropsUndoAndKeepsSavedState() {
        let doc = ChartDocument(chart: makeSampleChart(), mcURL: makeTempMCURL(), mcName: "test.mc")
        let changed = doc.mutate(recordUndo: true) { _ in
            false
        }
        XCTAssertFalse(changed)
        XCTAssertEqual(doc.revision, 0)
        XCTAssertEqual(doc.undoCount, 0)
        XCTAssertEqual(doc.saveState, .saved)
    }

    func testSaveStateLabelsAndUnsavedFlag() {
        XCTAssertEqual(SaveState.saved.label, "保存済み")
        XCTAssertFalse(SaveState.saved.hasUnsavedChanges)
        XCTAssertEqual(SaveState.pending.label, "未保存…")
        XCTAssertTrue(SaveState.pending.hasUnsavedChanges)
        XCTAssertEqual(SaveState.conflict.label, "外部で変更あり(上書きせず)")
        XCTAssertTrue(SaveState.conflict.hasUnsavedChanges)
        XCTAssertEqual(SaveState.localOnly.label, "元ファイルに書込不可(アプリ内に保存)")
        XCTAssertTrue(SaveState.localOnly.hasUnsavedChanges)
        XCTAssertEqual(SaveState.failed.label, "保存失敗")
        XCTAssertTrue(SaveState.failed.hasUnsavedChanges)
    }

    // MARK: - 2. @Observable Tracking Isolation

    func testObservableStoreIsolation() {
        let viewport = ViewportState()
        let overlay = OverlayState()
        let tools = ToolState()
        let doc = ChartDocument(chart: makeSampleChart(), mcURL: makeTempMCURL(), mcName: "test.mc")

        // overlay.metaOpen を追跡中に viewport.viewBeat や doc.saveState を変更しても発火しない
        var overlayInvalidated = false
        withObservationTracking {
            _ = overlay.metaOpen
        } onChange: {
            overlayInvalidated = true
        }

        viewport.viewBeat = 12.5
        viewport.zoomLevel = 10
        doc.saveState = .pending
        tools.editing = true
        XCTAssertFalse(overlayInvalidated, "無関係なストア変更で OverlayState の追跡が発火してはいけない")

        overlay.metaOpen = true
        XCTAssertTrue(overlayInvalidated, "監視対象の overlay.metaOpen 変更で発火すること")

        // document.saveState を追跡中に viewport.viewBeat や overlay.toast を変更しても発火しない
        var docInvalidated = false
        withObservationTracking {
            _ = doc.saveState
        } onChange: {
            docInvalidated = true
        }

        viewport.viewBeat = 48.0
        overlay.toast = "Hello"
        XCTAssertFalse(docInvalidated, "高頻度 viewBeat / toast 更新が ChartDocument.saveState 追跡を発火させてはいけない")

        doc.saveState = .saved
        XCTAssertTrue(docInvalidated)
    }

    // MARK: - 3. ViewportState & ToolState

    func testViewportZoomRoundTripAndClamping() {
        for z in 0...15 {
            let dz = Double(z)
            let vb = ViewportState.visibleBeats(forLevel: dz)
            let back = ViewportState.level(forVisibleBeats: vb)
            XCTAssertEqual(back, dz, accuracy: 1e-6, "level \(z) の往復が一致すること")
        }
        // レベル 16 (1/32拍) の往復とクランプ
        XCTAssertEqual(ViewportState.visibleBeats(forLevel: 16.0), 1.0 / 32.0, accuracy: 1e-9)
        XCTAssertEqual(ViewportState.level(forVisibleBeats: 1.0 / 32.0), 16.0, accuracy: 1e-6)
        XCTAssertEqual(ViewportState.visibleBeats(forLevel: -5), 16.0, accuracy: 1e-9)
        XCTAssertEqual(ViewportState.visibleBeats(forLevel: 99), 1.0 / 32.0, accuracy: 1e-9)

        let vp = ViewportState()
        XCTAssertEqual(vp.clampedBeat(-3.0, maxBeat: 100, clampToSongLength: true), 0.0)
        XCTAssertEqual(vp.clampedBeat(150.0, maxBeat: 100, clampToSongLength: true), 100.0)
        XCTAssertEqual(vp.clampedBeat(-3.0, maxBeat: 100, clampToSongLength: false), -3.0)
    }

    func testToolStateTransitionCleanup() {
        let tools = ToolState()

        // .slide 離脱で slideDraft が消える
        tools.tool = .slide
        tools.slideDraft = SlideDraft(beat: Beat(1, 0, 4), x: 100, w: 40)
        tools.tool = .note
        XCTAssertNil(tools.slideDraft)

        // .remove 突入で選択が解除される
        tools.selectedIDs = [1, 2, 3]
        tools.tool = .remove
        XCTAssertTrue(tools.selectedIDs.isEmpty)

        // .lasso 離脱で lassoPoints が消える
        tools.tool = .lasso
        tools.lassoPoints = [CGPoint(x: 10, y: 10), CGPoint(x: 50, y: 50)]
        tools.tool = .unselected
        XCTAssertTrue(tools.lassoPoints.isEmpty)

        // .selectRange 離脱で rangeStart / rangeEnd が消える
        tools.tool = .selectRange
        tools.rangeStart = Beat(1, 0, 4)
        tools.rangeEnd = Beat(4, 0, 4)
        tools.tool = .unselected
        XCTAssertNil(tools.rangeStart)
        XCTAssertNil(tools.rangeEnd)

        // .slideModify 突入で単一選択スライドが自動ターゲット化され、.addSegment 切替時は保持、離脱でクリアされる
        tools.isSlideNote = { $0 == 42 }
        tools.selectedIDs = [42]
        tools.tool = .slideModify
        XCTAssertEqual(tools.modifySlideID, 42)
        tools.modifySegIndex = 1
        tools.tool = .addSegment
        XCTAssertEqual(tools.modifySlideID, 42, ".slideModify -> .addSegment でターゲットが維持されること")
        XCTAssertNil(tools.modifySegIndex)
        tools.tool = .unselected
        XCTAssertNil(tools.modifySlideID)
        XCTAssertNil(tools.modifySegIndex)

        // .addSegment への直接突入でも単一選択スライドが自動ターゲット化される
        tools.selectedIDs = [42]
        tools.tool = .addSegment
        XCTAssertEqual(tools.modifySlideID, 42)
        tools.tool = .unselected
        XCTAssertNil(tools.modifySlideID)
    }

    // MARK: - 4. EditorSettings (Isolated UserDefaults + Migration + Debounce Flush)

    func testEditorSettingsMigrationClampingAndFlush() {
        let ud = makeIsolatedDefaults()
        // 旧キー allowNegativeSeg からの移行確認
        ud.set(true, forKey: "editor.allowNegativeSeg")

        let settings = EditorSettings(defaults: ud)
        XCTAssertTrue(settings.allowUnorderedSeg, "旧キー allowNegativeSeg から引き継がれること")
        XCTAssertFalse(settings.addSegPromoteHead, "addSegPromoteHead の初期値は false")
        settings.addSegPromoteHead = true
        let reloadedPromote = EditorSettings(defaults: ud)
        XCTAssertTrue(reloadedPromote.addSegPromoteHead, "addSegPromoteHead が UserDefaults に永続化されること")
        XCTAssertEqual(settings.musicVolume, 1.0, accuracy: 1e-9)
        XCTAssertEqual(settings.noteVolume, 0.8, accuracy: 1e-9)
        XCTAssertEqual(settings.advPanelWidth, 196, accuracy: 1e-9)

        // スライダー値のクランプとデバウンス flush
        settings.musicVolume = 1.8
        settings.noteVolume = -0.5
        settings.bgDim = 2.0
        settings.smallTextScale = 9.0
        settings.menuScale = 0.2
        settings.noteHeightScale = 5.0
        settings.advPanelWidth = 999
        settings.flushPendingSaves()

        // 新しいインスタンスで再読込してクランプ済みの永続化を検証
        let reloaded = EditorSettings(defaults: ud)
        XCTAssertEqual(reloaded.musicVolume, 1.0, accuracy: 1e-9)
        XCTAssertEqual(reloaded.noteVolume, 0.0, accuracy: 1e-9)
        XCTAssertEqual(reloaded.bgDim, 0.95, accuracy: 1e-9)
        XCTAssertEqual(reloaded.smallTextScale, EditorSettings.smallTextScaleRange.upperBound, accuracy: 1e-9)
        XCTAssertEqual(reloaded.menuScale, EditorSettings.menuScaleRange.lowerBound, accuracy: 1e-9)
        XCTAssertEqual(reloaded.noteHeightScale, EditorSettings.noteHeightScaleRange.upperBound, accuracy: 1e-9)
        XCTAssertEqual(reloaded.advPanelWidth, EditorSettings.advPanelWidthRange.upperBound, accuracy: 1e-9)
    }

    func testEditorSettingsUIPreferencesAndCatalogSearch() {
        let ud = makeIsolatedDefaults()
        let settings = EditorSettings(defaults: ud)
        XCTAssertFalse(settings.showSettingNotes, "説明文の初期値は非表示であること")
        XCTAssertTrue(settings.pinnedSettingIDs.isEmpty)

        settings.showSettingNotes = true
        settings.toggleSettingPin(SettingItemID.gridCenterAlign.rawValue)
        settings.toggleSettingPin(SettingItemID.waveform.rawValue)
        XCTAssertTrue(settings.isSettingPinned(SettingItemID.gridCenterAlign.rawValue))
        XCTAssertEqual(settings.pinnedSettingIDs, [SettingItemID.gridCenterAlign.rawValue, SettingItemID.waveform.rawValue])

        let reloaded = EditorSettings(defaults: ud)
        XCTAssertTrue(reloaded.showSettingNotes)
        XCTAssertEqual(reloaded.pinnedSettingIDs, [SettingItemID.gridCenterAlign.rawValue, SettingItemID.waveform.rawValue])

        reloaded.toggleSettingPin(SettingItemID.gridCenterAlign.rawValue)
        XCTAssertFalse(reloaded.isSettingPinned(SettingItemID.gridCenterAlign.rawValue))
        XCTAssertEqual(reloaded.pinnedSettingIDs, [SettingItemID.waveform.rawValue])

        // 全項目がいずれかのカテゴリに属し、キーワード検索がヒットすること
        let categorizedCount = SettingTab.allCases
            .filter { $0.isCategory }
            .reduce(0) { $0 + SettingItemID.items(in: $1).count }
        XCTAssertEqual(categorizedCount, SettingItemID.allCases.count)
        XCTAssertTrue(SettingItemID.allowUnorderedSeg.matches(query: "seg"))
        XCTAssertTrue(SettingItemID.resnapExistingNotes.matches(query: "スナップ"))
        XCTAssertTrue(SettingItemID.waveform.matches(query: "波形"))
        XCTAssertFalse(SettingItemID.musicVolume.matches(query: "スペクトログラム"))
    }

    // MARK: - 5. EditorLayoutMetrics Pure Function Tests

    func testEditorLayoutMetricsAcrossDevices() {
        // iPad (ホームボタンあり / 安全領域 0)
        let ipad = EditorLayoutMetrics.make(
            screenSize: CGSize(width: 1180, height: 820),
            safeAreaInsets: EdgeInsets(),
            previewDevice: .off,
            idiom: .pad
        )
        XCTAssertEqual(ipad.designScale, 1.0, accuracy: 1e-6)
        XCTAssertFalse(ipad.isCompact)
        XCTAssertFalse(ipad.isPhoneLike)
        XCTAssertNil(ipad.notchBand)
        XCTAssertEqual(ipad.cornerRadius, 0)
        XCTAssertEqual(ipad.edgeMargin, 0)

        // モダン iPad (ホームバーあり: side == 0, bottom == 20 -> 55pt ではなく 18pt)
        let modernPad = EditorLayoutMetrics.make(
            screenSize: CGSize(width: 1180, height: 820),
            safeAreaInsets: EdgeInsets(top: 0, leading: 0, bottom: 20, trailing: 0),
            previewDevice: .off,
            idiom: .pad
        )
        XCTAssertEqual(modernPad.cornerRadius, EditorLayoutMetrics.padCornerRadius, accuracy: 1e-6)
        XCTAssertEqual(modernPad.edgeMargin, 0.46 * 18, accuracy: 1e-4)

        // iPhone 16 Pro (874 x 402, Dynamic Island inset 62pt)
        let iphone16Pro = EditorLayoutMetrics.make(
            screenSize: CGSize(width: 874, height: 402),
            safeAreaInsets: EdgeInsets(top: 0, leading: 62, bottom: 21, trailing: 62),
            previewDevice: .off,
            idiom: .phone
        )
        XCTAssertEqual(iphone16Pro.designScale, 402.0 / 820.0, accuracy: 1e-6)
        XCTAssertTrue(iphone16Pro.isCompact)
        XCTAssertTrue(iphone16Pro.isPhoneLike)
        XCTAssertNotNil(iphone16Pro.notchBand)
        XCTAssertEqual(iphone16Pro.cornerRadius, 62, accuracy: 1e-6)
        XCTAssertGreaterThan(iphone16Pro.edgeMargin, 0)

        // iPhone SE (667 x 375, 直角・安全領域 0)
        let se = EditorLayoutMetrics.make(
            screenSize: CGSize(width: 667, height: 375),
            safeAreaInsets: EdgeInsets(),
            previewDevice: .off,
            idiom: .phone
        )
        XCTAssertTrue(se.isCompact)
        XCTAssertTrue(se.isPhoneLike)
        XCTAssertNil(se.notchBand)
        XCTAssertEqual(se.cornerRadius, 0)
        XCTAssertEqual(se.edgeMargin, 0)

        // iPad 上での iPhone 16 Pro プレビュー
        let preview16Pro = EditorLayoutMetrics.make(
            screenSize: CGSize(width: 874, height: 402),
            safeAreaInsets: EdgeInsets(),
            previewDevice: .iphone16Pro,
            idiom: .pad
        )
        XCTAssertTrue(preview16Pro.isCompact)
        XCTAssertTrue(preview16Pro.isPhoneLike)
        XCTAssertNotNil(preview16Pro.notchBand)
        XCTAssertEqual(preview16Pro.cornerRadius, 62, accuracy: 1e-6)
        XCTAssertEqual(preview16Pro.edgeMargin, iphone16Pro.edgeMargin, accuracy: 1e-6)
    }

    // MARK: - 6. MultiFingerTapStateMachine Tests

    func testMultiFingerTapTwoAndThreeFingers() {
        var sm = MultiFingerTapStateMachine()

        // 2 本指タップ -> .tapped(2)
        let e1 = sm.touchBegan(id: 1, location: CGPoint(x: 100, y: 100), timestamp: 1.00)
        XCTAssertEqual(e1, [.sequenceBegan])
        let e2 = sm.touchBegan(id: 2, location: CGPoint(x: 200, y: 100), timestamp: 1.05)
        XCTAssertEqual(e2, [.secondFingerLanded])
        let e3 = sm.touchesEnded(ids: [1, 2], timestamp: 1.15, cancelled: false)
        XCTAssertEqual(e3, [.tapped(2)])

        // 3 本指タップ -> .tapped(3)
        _ = sm.touchBegan(id: 10, location: CGPoint(x: 100, y: 100), timestamp: 2.00)
        _ = sm.touchBegan(id: 11, location: CGPoint(x: 200, y: 100), timestamp: 2.03)
        let eThird = sm.touchBegan(id: 12, location: CGPoint(x: 300, y: 100), timestamp: 2.06)
        XCTAssertTrue(eThird.isEmpty, "secondFingerLanded は 1 シーケンス 1 回のみ")
        let eEnd3 = sm.touchesEnded(ids: [10, 11, 12], timestamp: 2.20, cancelled: false)
        XCTAssertEqual(eEnd3, [.tapped(3)])
    }

    func testMultiFingerTapCancellations() {
        var sm = MultiFingerTapStateMachine()

        // 移動 > 20pt でキャンセル
        _ = sm.touchBegan(id: 1, location: CGPoint(x: 100, y: 100), timestamp: 1.00)
        _ = sm.touchBegan(id: 2, location: CGPoint(x: 200, y: 100), timestamp: 1.02)
        sm.touchMoved(id: 1, location: CGPoint(x: 130, y: 100))
        XCTAssertTrue(sm.touchesEnded(ids: [1, 2], timestamp: 1.10, cancelled: false).isEmpty)

        // 4 本目でキャンセル
        _ = sm.touchBegan(id: 1, location: CGPoint(x: 100, y: 100), timestamp: 2.00)
        _ = sm.touchBegan(id: 2, location: CGPoint(x: 200, y: 100), timestamp: 2.02)
        _ = sm.touchBegan(id: 3, location: CGPoint(x: 300, y: 100), timestamp: 2.04)
        _ = sm.touchBegan(id: 4, location: CGPoint(x: 400, y: 100), timestamp: 2.06)
        XCTAssertTrue(sm.touchesEnded(ids: [1, 2, 3, 4], timestamp: 2.12, cancelled: false).isEmpty)

        // 0.7 秒超えの長押しでキャンセル
        _ = sm.touchBegan(id: 1, location: CGPoint(x: 100, y: 100), timestamp: 3.00)
        _ = sm.touchBegan(id: 2, location: CGPoint(x: 200, y: 100), timestamp: 3.02)
        XCTAssertTrue(sm.touchesEnded(ids: [1, 2], timestamp: 3.85, cancelled: false).isEmpty)
    }

    // MARK: - 7. Medium Fixes Tests (M-2 Ear Clipping, M-4 Log Cap, M-7 Undo Memory Trim)

    func testConcavePolygonEarClippingMatchesPointInPolygon() {
        // U 字型の凹多角形 (重心が多角形の外に出る代表例)
        let uShape: [CGPoint] = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: 100, y: 0),
            CGPoint(x: 100, y: 100),
            CGPoint(x: 75, y: 100),
            CGPoint(x: 75, y: 25),
            CGPoint(x: 25, y: 25),
            CGPoint(x: 25, y: 100),
            CGPoint(x: 0, y: 100)
        ]
        let tris = EditorPolygonTriangulator.triangulate(uShape)
        XCTAssertEqual(tris.count, uShape.count - 2)

        var totalArea: CGFloat = 0
        for (a, b, c) in tris {
            let area = abs((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)) * 0.5
            totalArea += area
            let centroid = CGPoint(x: (a.x + b.x + c.x) / 3, y: (a.y + b.y + c.y) / 3)
            XCTAssertTrue(EditorState.pointInPolygon(centroid, uShape),
                          "分割された三角形の重心 \(centroid) が凹多角形の内部にあること")
        }
        // U 字の面積 = 100*100 - 50*75 = 6250
        XCTAssertEqual(totalArea, 6250, accuracy: 1e-3)
    }

    func testUndoHistoryTrimForMemoryWarning() {
        var hist = UndoHistory<Int>(maxCount: 20, maxBytes: 10_000, minCount: 3)
        for i in 1...10 {
            hist.push(i, estimatedBytes: 100)
        }
        _ = hist.undo(current: 11, currentBytes: 100)
        _ = hist.undo(current: 10, currentBytes: 100)
        XCTAssertEqual(hist.undoCount, 8)
        XCTAssertEqual(hist.redoCount, 2)

        hist.trimForMemoryWarning()
        XCTAssertEqual(hist.redoCount, 0)
        XCTAssertEqual(hist.redoBytes, 0)
        XCTAssertEqual(hist.undoCount, 3)
        XCTAssertEqual(hist.undoBytes, 300)
    }

    func testPluginBridgeLogCapPreventsUnboundedGrowth() {
        let bridge = PluginBridge(state: nil, pluginName: "test", assetDir: nil)
        let chunk = String(repeating: "A", count: 10_000)
        for _ in 0..<10 {
            bridge.appendLog(chunk)
        }
        let log = bridge.takeLog()
        XCTAssertTrue(log.hasPrefix("[ログが長すぎるため先頭を省略しました]\n"))
        XCTAssertLessThanOrEqual(log.count, PluginBridge.maxLogChars + 64)
    }
}
