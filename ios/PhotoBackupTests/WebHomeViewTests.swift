import XCTest
@testable import PhotoBackup

final class WebHomeViewTests: XCTestCase {
    func testDefaultHomeURLIsValidAddress() throws {
        let components = try XCTUnwrap(URLComponents(string: AppSettings.builtInHomeURL))
        XCTAssertEqual(components.scheme, "http")
        XCTAssertEqual(components.host, "160.30.231.130")
        XCTAssertEqual(components.port, 34998)
        XCTAssertNotNil(WebHomeView())
    }
}
