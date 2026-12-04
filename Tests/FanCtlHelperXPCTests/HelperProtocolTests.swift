import FanCtlHelperXPC
import XCTest

final class HelperProtocolTests: XCTestCase {
    func testApplicationAndWriterUseTheMFCDomain() {
        XCTAssertEqual(FanCtlHelperConstants.appName, "MFC")
        XCTAssertEqual(FanCtlHelperConstants.appExecutableName, "MFC")
        XCTAssertEqual(FanCtlHelperConstants.releaseArtifactName, "MFC")
        XCTAssertEqual(FanCtlHelperConstants.appBundleIdentifier, "in.anseoj.MFC")
        XCTAssertEqual(FanCtlHelperConstants.helperBundleIdentifier, "in.anseoj.MFC.Helper")
        XCTAssertEqual(FanCtlHelperConstants.helperExecutableName, FanCtlHelperConstants.machServiceName)
        XCTAssertGreaterThan(FanCtlHelperConstants.minimumRPM, 0)
        XCTAssertGreaterThan(FanCtlHelperConstants.maximumEncodedRPM, FanCtlHelperConstants.minimumRPM)
    }
}
