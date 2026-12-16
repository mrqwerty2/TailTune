import XCTest
@testable import TailTuneProtocol

final class MetadataPairingStateTests: XCTestCase {
  func testFourToSixDigitPINEnablesPairAndKeepsLeadingZeros() {
    let state = MetadataPairingState()
    for pin in ["0042", "00042", "000042"] {
      XCTAssertNil(state.unavailableReason(pin: pin, bluetooth: .ready))
      XCTAssertTrue(MetadataPairingID.validPIN(pin))
    }
    for pin in ["", "042", "0000042", " 0042", "００４２"] {
      XCTAssertNotNil(state.unavailableReason(pin: pin, bluetooth: .ready))
    }
  }

  func testBluetoothReadinessExplainsExactlyWhyPairingCannotStart() {
    let state = MetadataPairingState()
    XCTAssertEqual(state.unavailableReason(pin: "0042", bluetooth: .disconnected),
                   "Connect to Samsung over Bluetooth first.")
    XCTAssertEqual(state.unavailableReason(pin: "0042", bluetooth: .unsupported),
                   "Update TailTune on Samsung to enable PIN pairing.")
    XCTAssertNotNil(state.unavailableReason(pin: "0042", bluetooth: .awaitingPreviousRead))
  }

  func testPairingCanPreemptAnOrdinaryCheckAndBlocksDuplicateAttempts() {
    var state = MetadataPairingState()
    state.requestReplacement()
    state.verifyRememberedCredential()
    XCTAssertTrue(state.showsForm(hasCredential: true))
    XCTAssertNil(state.unavailableReason(pin: "0042", bluetooth: .ready))
    state.awaitCheck()
    XCTAssertTrue(state.isPairing)
    XCTAssertEqual(state.unavailableReason(pin: "0042", bluetooth: .ready), "Stopping the previous Wi-Fi check…")
    state.start()
    XCTAssertEqual(state.unavailableReason(pin: "0042", bluetooth: .ready), "Pairing with Samsung…")
    state.finish()
    XCTAssertNil(state.unavailableReason(pin: "0042", bluetooth: .ready))
    XCTAssertTrue(state.showsForm(hasCredential: true))
  }

  func testSavedCredentialsHideFormUntilRejectedOrExplicitlyReplaced() {
    var state = MetadataPairingState()
    XCTAssertFalse(state.showsForm(hasCredential: true))
    XCTAssertTrue(state.showsForm(hasCredential: false))
    state.rejectCredential()
    state.awaitCheck()
    XCTAssertTrue(state.showsForm(hasCredential: true))
    state.finish()
    XCTAssertTrue(state.showsForm(hasCredential: true))
    state.acceptCredential()
    XCTAssertFalse(state.showsForm(hasCredential: true))
  }
}
