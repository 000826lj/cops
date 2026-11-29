import XCTest
@testable import PhotoBackup

final class WebHomeViewTests: XCTestCase {
    func testDefaultHomeURLIsValidHTTPSAddress() throws {
        let components = try XCTUnwrap(URLComponents(string: AppSettings.builtInHomeURL))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "www.baidu.com")
        XCTAssertNotNil(WebHomeView())
    }
}
