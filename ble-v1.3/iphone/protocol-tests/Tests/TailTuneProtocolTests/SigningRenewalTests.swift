import Foundation
import XCTest
@testable import TailTuneProtocol

final class SigningRenewalTests: XCTestCase {
  private let now = Date(timeIntervalSince1970: 2_000_000_000)
  private let hour: TimeInterval = 3_600

  func testReadsTheDateInTheSignedPayloadInsteadOfPrefixOrFileMetadata() throws {
    let expiry = now.addingTimeInterval(93 * hour)
    for format in [PropertyListSerialization.PropertyListFormat.xml, .binary] {
      let profile = try makeProfile(["ExpirationDate": expiry], format: format)
      XCTAssertEqual(EmbeddedProvisioningProfile.expiration(in: profile), expiry)
    }
  }

  func testReadsAnIndefiniteCMSWithChunkedPayloadAndRejectsMissingTerminator() throws {
    let profile = try makeProfile(["ExpirationDate": now], streaming: true)
    XCTAssertEqual(EmbeddedProvisioningProfile.expiration(in: profile), now)
    XCTAssertNil(EmbeddedProvisioningProfile.expiration(in: Data(profile.dropLast(2))))
  }

  func testMissingAndMalformedProfilesReturnUnknown() throws {
    let profile = try makeProfile(["ExpirationDate": now])
    XCTAssertNil(EmbeddedProvisioningProfile.expiration(in: Data()))
    XCTAssertNil(EmbeddedProvisioningProfile.expiration(in: Data(profile.dropLast())))
    XCTAssertNil(EmbeddedProvisioningProfile.expiration(in: try makeProfile(["OtherDate": now])))
    XCTAssertNil(EmbeddedProvisioningProfile.expiration(in: try makeProfile(["ExpirationDate": "tomorrow"])))
    XCTAssertNil(EmbeddedProvisioningProfile.expiration(in: try makeProfile(
      ["ExpirationDate": Date(timeIntervalSince1970: 1e30)], format: .binary
    )))
    XCTAssertNil(EmbeddedProvisioningProfile.expiration(in: try makeProfile(
      ["ExpirationDate": now], payloadTag: 0x05
    )))
    XCTAssertNil(EmbeddedProvisioningProfile.expiration(in: try PropertyListSerialization.data(
      fromPropertyList: ["ExpirationDate": now], format: .xml, options: 0
    )))
  }

  func testSchedulesOnlyFutureOffsetsFromActualExpiry() {
    let expiry = now.addingTimeInterval(56 * hour)
    let plan = SigningRenewalPlan(expiry: expiry, now: now, enabled: true, pending: [], delivered: [])
    XCTAssertEqual(plan.add.map(\.date), [48, 24, 6].map { expiry.addingTimeInterval(-Double($0) * hour) })
    let late = SigningRenewalPlan(
      expiry: expiry, now: now.addingTimeInterval(32 * hour), enabled: true, pending: [], delivered: []
    )
    XCTAssertEqual(late.add.map(\.date), [expiry.addingTimeInterval(-6 * hour)])
  }

  func testReopeningDoesNotDuplicateOrRescheduleDeliveredReminders() {
    let expiry = now.addingTimeInterval(52 * hour)
    let first = SigningRenewalPlan(expiry: expiry, now: now, enabled: true, pending: [], delivered: [])
    let ids = first.add.map(\.id)
    let reopening = SigningRenewalPlan(
      expiry: expiry, now: now.addingTimeInterval(hour), enabled: true,
      pending: Array(ids.dropFirst()), delivered: [ids[0]]
    )
    XCTAssertTrue(reopening.add.isEmpty)
    XCTAssertTrue(reopening.removePending.isEmpty)
    XCTAssertTrue(reopening.removeDelivered.isEmpty)
  }

  func testRenewalReplacesOldRemindersAndLeavesUnrelatedNotificationsAlone() {
    let oldExpiry = now.addingTimeInterval(12 * hour)
    let old = SigningRenewalPlan(
      expiry: oldExpiry, now: now, enabled: true, pending: [], delivered: []
    ).add.map(\.id)
    let renewed = SigningRenewalPlan(
      expiry: now.addingTimeInterval(80 * hour), now: now, enabled: true,
      pending: old + ["other"], delivered: old + [SigningRenewalPlan.testID]
    )
    XCTAssertEqual(renewed.add.count, 3)
    XCTAssertTrue(Set(renewed.add.map(\.id)).isDisjoint(with: old))
    XCTAssertEqual(renewed.removePending, old)
    XCTAssertEqual(renewed.removeDelivered, old)
  }

  func testOptOutUnknownOrExpiredDoesNotSchedule() {
    let old = SigningRenewalPlan.prefix + "old"
    for (expiry, enabled) in [(now, true), (nil, true), (now.addingTimeInterval(99 * hour), false)] {
      let plan = SigningRenewalPlan(
        expiry: expiry, now: now, enabled: enabled, pending: [old], delivered: [old]
      )
      XCTAssertTrue(plan.add.isEmpty)
      XCTAssertEqual(plan.removePending, [old])
      XCTAssertEqual(plan.removeDelivered, [old])
    }
  }

  private func makeProfile(
    _ fields: [String: Any], format: PropertyListSerialization.PropertyListFormat = .xml,
    payloadTag: UInt8 = 0x04, streaming: Bool = false
  ) throws -> Data {
    let payload = try PropertyListSerialization.data(fromPropertyList: fields, format: format, options: 0)
    let pkcs7: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x07]
    func container(_ tag: UInt8, _ value: Data) -> Data {
      streaming ? Data([tag, 0x80]) + value + Data([0, 0]) : tlv(tag, value)
    }
    let octets = streaming
      ? container(0x24, tlv(0x04, Data(payload.prefix(32))) + tlv(0x04, Data(payload.dropFirst(32))))
      : tlv(payloadTag, payload)
    let content = tlv(0x06, Data(pkcs7 + [1])) + container(0xa0, octets)
    let signed = tlv(0x02, Data([1])) + tlv(0x31, Data()) + container(0x30, content)
      + tlv(0xa0, tlv(0x30, Data())) + tlv(0x31, Data())
    return container(0x30, tlv(0x06, Data(pkcs7 + [2])) + container(0xa0, container(0x30, signed)))
  }

  private func tlv(_ tag: UInt8, _ bytes: Data) -> Data {
    let count = bytes.count
    if count < 128 { return Data([tag, UInt8(count)]) + bytes }
    if count < 256 { return Data([tag, 0x81, UInt8(count)]) + bytes }
    return Data([tag, 0x82, UInt8(count >> 8), UInt8(count & 255)]) + bytes
  }
}
