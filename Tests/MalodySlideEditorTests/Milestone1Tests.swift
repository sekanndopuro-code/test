import XCTest
import SwiftUI
@testable import MalodySlideEditor

final class Milestone1BundleAndAssetTests: XCTestCase {
    func testSlideSkinBundleLoadsAll64ImagesAndEvictsCache() {
        let skin = SlideSkin()
        let names = skin.allImageNames()
        XCTAssertEqual(names.count, 64, "Skins/ に 64 枚の PNG が同梱されていること")

        for name in names {
            let img = skin.image(name)
            XCTAssertNotNil(img, "スキン画像 \(name).png を読み込めること")
            if let img = img {
                XCTAssertGreaterThan(img.width, 0)
                XCTAssertGreaterThan(img.height, 0)
            }
        }
        // 数字グリフ (GPU 着色用の白 PNG) が読み込めること
        XCTAssertNotNil(skin.image("num0"))
        XCTAssertNotNil(skin.image("num10"))

        // メモリ警告相当のキャッシュクリア後も再読込できること
        skin.clearCache()
        XCTAssertNotNil(skin.image("note0"))
        XCTAssertNotNil(skin.image("light0"))
        XCTAssertNotNil(skin.image("light2_0"))
    }

    func testKeySoundBundleLoadsAll4WAVs() {
        let expectedChannels: [NoteSoundKind: Int] = [
            .hit: 1,
            .hit1: 2,
            .hit2: 2,
            .sampleNormal: 1,
        ]
        for kind in NoteSoundKind.allCases {
            XCTAssertNotNil(KeySound.resourceURL(for: kind), "\(kind.rawValue).wav がバンドルにあること")
            guard let wave = KeySound.loadWave(for: kind) else {
                XCTFail("\(kind.rawValue).wav を AVAudioFile で読み込めませんでした")
                continue
            }
            XCTAssertEqual(wave.sampleRate, 44100, accuracy: 0.5)
            XCTAssertEqual(wave.channels, expectedChannels[kind])
            XCTAssertGreaterThan(wave.left.count, 1000)
            XCTAssertEqual(wave.left.count, wave.right.count)
        }
    }

    func testBuiltinPluginsBundleLoadsAll9AndPassesLuaInspect() {
        let entries = BuiltinPlugins.loadAll()
        XCTAssertEqual(entries.map(\.fileName), BuiltinPlugins.orderedFileNames)
        XCTAssertEqual(entries.count, 10)

        for entry in entries {
            XCTAssertFalse(entry.source.isEmpty, "\(entry.fileName) のソースが空でないこと")
            XCTAssertFalse(entry.source.contains("@include"), "\(entry.fileName) の @include が展開済みであること")
        }

        let exp = expectation(description: "LuaEngine.inspect completes for all 9 built-in plugins")
        let inputs = entries.map {
            LuaEngine.InspectInput(id: "builtin/" + $0.fileName, name: $0.fileName, source: $0.source)
        }
        var inspected: [String: PluginInfo] = [:]
        LuaEngine.inspect(inputs) { map in
            inspected = map
            exp.fulfill()
        }
        wait(for: [exp], timeout: 15)

        XCTAssertEqual(inspected.count, 10)
        for entry in entries {
            let key = "builtin/" + entry.fileName
            guard let info = inspected[key] else {
                XCTFail("検査結果が見つかりません: \(key)")
                continue
            }
            XCTAssertTrue(info.error.isEmpty, "\(entry.fileName) にエラーがある: \(info.error)")
            XCTAssertFalse(info.name.isEmpty, "\(entry.fileName) の PluginName が取得できること")
            XCTAssertTrue(info.hasRun || info.hasTool, "\(entry.fileName) が実行可能であること")
            XCTAssertEqual(entry.info, info, "\(entry.fileName) の静的 PluginInfo が Lua 5.4 inspect 結果と一致すること")
        }
    }

    func testCachedVectorIconPathsAndArcOrientation() {
        let panelPaths: [Path] = [
            PanelIconData.pencilPath,
            PanelIconData.metronomePath,
            PanelIconData.clapperPath,
            PanelIconData.listPath,
            PanelIconData.gearPath,
            PanelIconData.backPath,
            PanelIconData.notePath,
            PanelIconData.wipePath,
            PanelIconData.slidePath,
            PanelIconData.trashPath,
            PanelIconData.morePath,
            PanelIconData.speedPath,
            PanelIconData.dividePath,
        ]
        for p in panelPaths {
            XCTAssertFalse(p.isEmpty)
        }

        let morePaths: [Path] = [
            MoreMenuIconData.copyPath,
            MoreMenuIconData.pastePath,
            MoreMenuIconData.flipPath,
            MoreMenuIconData.gridPath,
            MoreMenuIconData.slideModifyPath,
            MoreMenuIconData.slideToWipePath,
            MoreMenuIconData.wipeToSlidePath,
        ]
        for p in morePaths {
            XCTAssertFalse(p.isEmpty)
        }

        // PowerIcon: 輪の中心 (0, 2), 半径 12.5 → 下端は y ≒ +14.5 まで伸びていること (addArc の向き検証)
        let powerBounds = PowerIcon.iconPath.boundingRect
        XCTAssertGreaterThan(powerBounds.maxY, 13.5, "PowerIcon の円弧が下側 (+Y) を通ること")
        XCTAssertLessThan(powerBounds.minY, -13.0, "PowerIcon の縦棒が上側 (-Y) にあること")

        // OrderIcon: 「1」と「2」が別々の Path に分離され、中央 (x=0) をまたがないこと
        XCTAssertFalse(OrderIcon.boxesPath.isEmpty)
        XCTAssertFalse(OrderIcon.digit1Path.isEmpty)
        XCTAssertFalse(OrderIcon.digit2Path.isEmpty)
        let d1Bounds = OrderIcon.digit1Path.boundingRect
        let d2Bounds = OrderIcon.digit2Path.boundingRect
        XCTAssertLessThan(d1Bounds.maxX, 0, "「1」のパスが右枠側へはみ出さないこと")
        XCTAssertGreaterThan(d2Bounds.minX, 0, "「2」のパスが左枠側へはみ出さないこと")
        XCTAssertLessThan(d2Bounds.minY, -7.0)
        XCTAssertGreaterThan(d2Bounds.maxY, 7.0)
    }
}

final class Milestone1DataAndIOTests: XCTestCase {
    func testJSONValueZeroCopyParseAndStackWriteInt() throws {
        // 空データはエラー
        XCTAssertThrowsError(try JSONValue.parse(Data()))

        // UTF-8 BOM 付きパース
        let bomData = Data([0xEF, 0xBB, 0xBF]) + Data("{\"a\":123,\"b\":[-5,0,65536]}".utf8)
        let parsed = try JSONValue.parse(bomData)
        XCTAssertEqual(parsed.objectValue?["a"]?.intValue, 123)
        XCTAssertEqual(parsed.objectValue?["b"]?.arrayOfInts, [-5, 0, 65536])

        // writeInt 境界値テスト (0, 1桁, 2桁, 負数, Int.max, Int.min)
        let values: [Int] = [0, 1, 9, 10, -1, -9, -10, 65536, 1_048_576, Int.max, Int.min]
        for v in values {
            var out: [UInt8] = []
            JSONValue.writeInt(v, into: &out)
            XCTAssertEqual(String(bytes: out, encoding: .utf8), String(v))
        }

        // writeDouble 整数値と小数値
        var dOut: [UInt8] = []
        try JSONValue.writeDouble(120.0, into: &dOut)
        XCTAssertEqual(String(bytes: dOut, encoding: .utf8), "120")

        var fOut: [UInt8] = []
        try JSONValue.writeDouble(128.5, into: &fOut)
        XCTAssertEqual(String(bytes: fOut, encoding: .utf8), "128.5")
    }

    func testDiskBaselineSHA256ConflictDetection() {
        let base = DiskBaseline()
        let original = Data("{\"time\":[{\"beat\":[0,0,1],\"bpm\":120}]}".utf8)
        let modified = Data("{\"time\":[{\"beat\":[0,0,1],\"bpm\":121}]}".utf8)

        // 未設定時は競合なし
        XCTAssertFalse(base.hasConflict(with: original))

        base.set(data: original)
        XCTAssertNotNil(base.get())
        XCTAssertFalse(base.hasConflict(with: original))
        XCTAssertTrue(base.hasConflict(with: modified))

        // 更新後は新しいデータと一致する
        base.set(data: modified)
        XCTAssertFalse(base.hasConflict(with: modified))
        XCTAssertTrue(base.hasConflict(with: original))
    }

    func testUndoHistoryMemoryBudgetAndMinSteps() {
        // 1. 通常サイズ: 最大 maxCount (60) 件を保持
        var normal = UndoHistory<Int>(maxCount: 60, maxBytes: 48 * 1024 * 1024, minCount: 3)
        for i in 0..<75 {
            normal.push(i, estimatedBytes: 1024)
        }
        XCTAssertEqual(normal.undoCount, 60)
        XCTAssertEqual(normal.redoCount, 0)

        // 2. メモリ上限超過: 古い履歴から破棄されつつ minCount (3) は必ず維持
        var budgeted = UndoHistory<Int>(maxCount: 60, maxBytes: 1000, minCount: 3)
        // 各 400 bytes → 2件 (800B) OK、3件目 (1200B) でも minCount=3 のため 3件維持、4件目 (1600B) で古い1件破棄され 3件維持
        for i in 1...5 {
            budgeted.push(i, estimatedBytes: 400)
        }
        XCTAssertEqual(budgeted.undoCount, 3)
        XCTAssertEqual(budgeted.undoBytes, 1200)

        // Undo / Redo 往復で最新の 3 件 (5, 4, 3) が戻ること
        XCTAssertEqual(budgeted.undo(current: 6, currentBytes: 400), 5)
        XCTAssertEqual(budgeted.undo(current: 5, currentBytes: 400), 4)
        XCTAssertEqual(budgeted.undo(current: 4, currentBytes: 400), 3)
        XCTAssertNil(budgeted.undo(current: 3, currentBytes: 400))
        XCTAssertEqual(budgeted.redoCount, 3)

        XCTAssertEqual(budgeted.redo(current: 3, currentBytes: 400), 4)
        XCTAssertEqual(budgeted.undoCount, 1)
        XCTAssertEqual(budgeted.redoCount, 2)

        // 新規 push で Redo はクリアされること
        budgeted.push(99, estimatedBytes: 100)
        XCTAssertEqual(budgeted.redoCount, 0)
        XCTAssertEqual(budgeted.redoBytes, 0)
    }

    func testBuildPackageFromDiskURLsAndMediaStaging() throws {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("m1_pkg_test_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        let mcBytes = Data("{\"meta\":{\"song\":{\"title\":\"Test Song\"}},\"time\":[],\"note\":[]}".utf8)
        let oggBytes = Data("OggS_dummy_audio_payload".utf8)
        let bgBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])

        let srcOgg = workDir.appendingPathComponent("song.ogg")
        let srcBg = workDir.appendingPathComponent("bg.jpg")
        try oggBytes.write(to: srcOgg)
        try bgBytes.write(to: srcBg)

        // MediaStaging のコピー・判定・削除が正常に動作すること
        let stagedOgg = try MediaStaging.stageCopy(from: srcOgg)
        defer { MediaStaging.removeIfStaged(stagedOgg) }
        XCTAssertTrue(MediaStaging.isStagedURL(stagedOgg))
        XCTAssertFalse(MediaStaging.isStagedURL(srcOgg))
        XCTAssertEqual(stagedOgg.pathExtension, "ogg")
        XCTAssertEqual(try Data(contentsOf: stagedOgg), oggBytes)

        // ディスク URL から .mcz を構築して ZipReader で全 3 ファイルが完全一致で戻ること
        let mczURL = try EditorState.buildPackage(
            mcData: mcBytes,
            mcName: "01.mc",
            oggURL: stagedOgg,
            oggFileName: "song.ogg",
            bgURL: srcBg,
            bgFileName: "bg.jpg",
            chartTitle: "Test:Song/1",
            outputDirectory: workDir
        )
        XCTAssertEqual(mczURL.lastPathComponent, "Test_Song_1.mcz")

        let reader = try ZipReader(data: try Data(contentsOf: mczURL))
        var byName: [String: Data] = [:]
        for entry in reader.entries {
            byName[entry.name] = try reader.extract(entry)
        }
        XCTAssertEqual(byName["01/01.mc"], mcBytes)
        XCTAssertEqual(byName["01/song.ogg"], oggBytes)
        XCTAssertEqual(byName["01/bg.jpg"], bgBytes)

        // removeIfStaged はステージ済みのみ削除し、外部ファイルは消さないこと
        MediaStaging.removeIfStaged(srcBg)
        XCTAssertTrue(fm.fileExists(atPath: srcBg.path))
        MediaStaging.removeIfStaged(stagedOgg)
        XCTAssertFalse(fm.fileExists(atPath: stagedOgg.path))
    }
}
