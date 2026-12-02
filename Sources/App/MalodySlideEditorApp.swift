import SwiftUI

@main
struct MalodySlideEditorApp: App {
    var body: some Scene {
        WindowGroup {
            // iPad のとき「iPhone表示」を選んでいれば、iPhone と同じ大きさの枠に入れる (PhonePreview.swift)。
            // 選んでいなければ、中身 (RootView) をそのまま出すだけで、何も変わらない
            PhonePreviewHost { RootView() }
                .preferredColorScheme(.dark)
                // ホームバーは自動非表示にせず半透明の遅延状態 (.all) に保ち、
                // はっきり上へ持ち上げ直すまでホームへ戻らないようにする (SystemGestureDeferral.swift)
                .rhythmGameEdgeProtection()
        }
    }
}
