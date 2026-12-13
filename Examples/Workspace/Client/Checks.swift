import CoreKit
import LayerKit
import XCTest

final class WorkspaceChecks: XCTestCase {
    func testLinkedBehavior() {
        XCTAssertEqual(SignalRecipe().calibratedValue, 20)
        XCTAssertEqual(CoreKit.adjustSample("ok"), "ok!")
        XCTAssertEqual(LayerKit.adjustSample(SignalPipeline().produceReading()), 42)
        XCTAssertEqual(CoreKit.sharedCalibration(), LayerKit.sharedCalibration())
        let display: any DisplayContract = StableDisplay()
        XCTAssertEqual(display.visibleReading(), "ready")
    }
}
