import CoreUI
import SwiftUI
import XCTest

final class AdaptiveLayoutTests: XCTestCase {

    func testColumnsFollowsDuoGeometryTable() {
        // Standard iPhone & Duo outer display (466 pt) → 2 columns
        XCTAssertEqual(AdaptiveLayout.columns(for: 393), 2)
        XCTAssertEqual(AdaptiveLayout.columns(for: 466), 2)
        XCTAssertEqual(AdaptiveLayout.columns(for: 402), 2) // 466 minus card padding

        // Duo inner display portrait (626 pt) → 3 columns
        XCTAssertEqual(AdaptiveLayout.columns(for: 626), 3)
        XCTAssertEqual(AdaptiveLayout.columns(for: 562), 3) // 626 minus card padding

        // Duo inner display landscape / tent (890 pt) → 4 columns
        XCTAssertEqual(AdaptiveLayout.columns(for: 890), 4)
        XCTAssertEqual(AdaptiveLayout.columns(for: 826), 4) // 890 minus card padding
    }

    func testColumnsClampsInvalidOrExtremeWidths() {
        XCTAssertEqual(AdaptiveLayout.columns(for: 0), 2)
        XCTAssertEqual(AdaptiveLayout.columns(for: -100), 2)
        XCTAssertEqual(AdaptiveLayout.columns(for: .nan), 2)
        XCTAssertEqual(AdaptiveLayout.columns(for: 2000), 4)
    }

    func testUsesTwoColumnsRequiresRegularWidthAndThreshold() {
        XCTAssertFalse(AdaptiveLayout.usesTwoColumns(horizontalSizeClass: .compact, width: 466))
        XCTAssertFalse(AdaptiveLayout.usesTwoColumns(horizontalSizeClass: .compact, width: 626))
        XCTAssertFalse(AdaptiveLayout.usesTwoColumns(horizontalSizeClass: .regular, width: 500))
        XCTAssertTrue(AdaptiveLayout.usesTwoColumns(horizontalSizeClass: .regular, width: 626))
        XCTAssertTrue(AdaptiveLayout.usesTwoColumns(horizontalSizeClass: .regular, width: 890))
    }

    func testDivisionGapRespectsFoldWidthAndFallback() {
        XCTAssertEqual(AdaptiveLayout.divisionGap(divisionWidths: [], fallback: 16), 16)
        XCTAssertEqual(AdaptiveLayout.divisionGap(divisionWidths: [0], fallback: 16), 16)
        XCTAssertEqual(AdaptiveLayout.divisionGap(divisionWidths: [20], fallback: 16, margin: 12), 44)
        XCTAssertEqual(AdaptiveLayout.divisionGap(divisionWidths: [4], fallback: 30, margin: 8), 30)
    }
}
