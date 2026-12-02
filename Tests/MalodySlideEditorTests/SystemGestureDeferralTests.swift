import XCTest
import UIKit
@testable import MalodySlideEditor

@MainActor
final class SystemGestureDeferralTests: XCTestCase {
    func testDeferralControllerDefaultsForRhythmGame() {
        let vc = SystemGestureDeferralViewController()
        vc.loadViewIfNeeded()

        XCTAssertEqual(vc.preferredScreenEdgesDeferringSystemGestures, .all)
        XCTAssertFalse(vc.prefersHomeIndicatorAutoHidden)
        XCTAssertTrue(vc.prefersStatusBarHidden)
        XCTAssertFalse(vc.view.isUserInteractionEnabled)
    }

    func testRequestSystemGestureUpdateWithParentController() {
        let parent = UIViewController()
        let child = SystemGestureDeferralViewController()
        parent.addChild(child)
        parent.view.addSubview(child.view)
        child.didMove(toParent: parent)

        child.requestSystemGestureUpdate()
        XCTAssertEqual(child.preferredScreenEdgesDeferringSystemGestures, .all)
        XCTAssertFalse(child.prefersHomeIndicatorAutoHidden)
    }

    func testInfoPlistRequiresFullScreen() {
        let bundle = Bundle(for: SystemGestureDeferralViewController.self)
        let requiresFullScreen = bundle.object(forInfoDictionaryKey: "UIRequiresFullScreen") as? Bool
        XCTAssertEqual(requiresFullScreen, true)
    }
}
