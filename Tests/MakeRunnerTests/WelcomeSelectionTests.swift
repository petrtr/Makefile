import Foundation
import XCTest
@testable import MakeRunner

final class WelcomeSelectionTests: XCTestCase {
    func testArrowRequestsScrollingEvenWhenClickedRowIsAlreadyAtBoundary() {
        let first = URL(fileURLWithPath: "/a/Makefile")
        let last = URL(fileURLWithPath: "/b/Makefile")
        let files = [first, last]
        var selection = RecentFileSelection()

        for (row, offset) in [(last, 1), (first, -1)] {
            selection.select(row)
            XCTAssertEqual(selection.selected(in: files), row)
            let previousRequest = selection.scrollRequest
            selection.move(by: offset, in: files)
            XCTAssertNotEqual(selection.scrollRequest, previousRequest)
            XCTAssertEqual(selection.selected(in: files), row)
        }
    }
}
