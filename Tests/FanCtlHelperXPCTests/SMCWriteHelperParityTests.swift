import FanCtlSMCWrite
import XCTest

final class SMCWriteHelperParityTests: XCTestCase {
    func testSessionCannotBeBorrowedByAnotherPidOrReusedPid() {
        XCTAssertTrue(fctl_same_session_owner(1, 42, 100, 1, 42, 100))
        XCTAssertTrue(fctl_same_session_owner(1, 42, 100, 2, 42, 100))
        XCTAssertFalse(fctl_same_session_owner(1, 42, 100, 2, 43, 100))
        XCTAssertFalse(fctl_same_session_owner(1, 42, 100, 2, 42, 101))
        XCTAssertFalse(fctl_same_session_owner(1, 42, 0, 2, 42, 0))
        XCTAssertFalse(fctl_same_session_owner(0, 42, 100, 2, 42, 100))
    }
    func testWireHexAcceptsFullByteRangeAndRejectsMalformedOrOversizedPayloads() {
        var bytes = [UInt8](repeating: 0, count: 32), size: UInt32 = 0
        XCTAssertTrue(fctl_decode_hex("00aAff80", &bytes, &size))
        XCTAssertEqual(size, 4)
        XCTAssertEqual(Array(bytes.prefix(4)), [0, 170, 255, 128])
        for bad in ["", "0", "gg", "01 02", String(repeating: "00", count: 33)] {
            XCTAssertFalse(fctl_decode_hex(bad, &bytes, &size))
        }
        XCTAssertTrue(fctl_decode_hex(String(repeating: "ff", count: 32), &bytes, &size))
        XCTAssertEqual(size, 32)
    }
    func testWriteReturnsKernelStatusEvenWhenFirmwareResultIsNonzero() {
        XCTAssertEqual(fctl_mfc_write_status(0, 0x82), 0)
        XCTAssertEqual(fctl_mfc_write_status(0, 0x85), 0)
        XCTAssertEqual(fctl_mfc_write_status(-1, 0), -1)
    }
}
