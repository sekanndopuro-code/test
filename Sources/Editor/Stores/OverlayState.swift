import Foundation
import SwiftUI
import Observation

/// ポップアップ・右サイドパネル・ダイアログ・トースト・プラグイン UI などオーバーレイ状態を管理するストア。
@Observable
final class OverlayState {
    // MARK: 監視対象プロパティ
    var metaOpen: Bool = false
    var advOpen: Bool = false
    var popup: EditPopup = .none
    var sidePanel: SidePanel? = nil
    var showGridDialog: Bool = false
    var showTestDialog: Bool = false
    var showQuitSaveFailedAlert: Bool = false
    var showDeleteLayer2Alert: Bool = false
    var uiAdjustMode: Bool = false
    var toast: String? = nil
    var reviewNoticeTick: Int = 0
    var testLaunch: TestPlayLaunch? = nil

    // プラグイン関連 UI 状態
    var pluginRunning: Bool = false
    var pluginLog: String = ""
    var pluginDialog: PluginDialog? = nil {
        didSet {
            if oldValue !== pluginDialog { oldValue?.finish(nil) }
        }
    }
    var pluginSettingsItem: PluginItem? = nil
    var activePluginID: String? = nil
    var pluginSprites: [PluginSprite] = []

    // MARK: 内部タイマー
    @ObservationIgnored private var toastWork: DispatchWorkItem?

    deinit {
        toastWork?.cancel()
        pluginDialog?.finish(nil)
    }

    func showToast(_ s: String, seconds: Double = 2.2) {
        toast = s
        toastWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.toast = nil }
        toastWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    func showPluginNotice(_ s: String) {
        showToast(s, seconds: min(6.0, 2.2 + Double(s.count) * 0.05))
    }

    func openSidePanel(_ panel: SidePanel) {
        popup = .none
        withAnimation(SideWindow.openAnimation) { sidePanel = panel }
    }

    func closeSidePanel() {
        withAnimation(SideWindow.closeAnimation) { sidePanel = nil }
    }
}
