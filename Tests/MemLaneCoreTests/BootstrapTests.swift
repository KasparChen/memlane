import XCTest
@testable import MemLaneCore

final class MemLaneBootstrapTests: XCTestCase {
    func testDefaultConfigAndByteFormatter() {
        let config = MemLaneConfig()
        XCTAssertEqual(config.mode, .dailyBalanced)
        XCTAssertEqual(config.effectiveCeilingPercent, 80.0)
        XCTAssertEqual(ByteFormatter.format(1_073_741_824), "1.00 GB")
    }
}
