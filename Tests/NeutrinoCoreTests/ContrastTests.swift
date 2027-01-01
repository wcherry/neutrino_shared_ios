import XCTest
@testable import NeutrinoCore

final class ContrastTests: XCTestCase {

    private let green = ContrastColor(red: 0.204, green: 0.780, blue: 0.349)

    func testTheRatioIsWCAGs() {
        XCTAssertEqual(ContrastColor.black.contrast(with: .white), 21, accuracy: 0.01)
        XCTAssertEqual(green.contrast(with: .white), 2.22, accuracy: 0.05)
    }

    func testAColourIsChangedOnlyAsFarAsItHasTo() {
        let dark = green.readable(on: .white)
        XCTAssertGreaterThanOrEqual(dark.contrast(with: .white), 5)
        XCTAssertLessThan(dark.contrast(with: .white), 5.3)
        XCTAssertGreaterThan(dark.green, dark.red, "it is still green")
        XCTAssertEqual(green.readable(on: .black), green)
        XCTAssertGreaterThanOrEqual(ContrastColor(red: 0.2, green: 0.2, blue: 0.8).readable(on: .black).contrast(with: .black), 5)
    }
}
