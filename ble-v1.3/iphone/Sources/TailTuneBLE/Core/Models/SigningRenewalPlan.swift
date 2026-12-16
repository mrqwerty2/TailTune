import Foundation

enum EmbeddedProvisioningProfile {
  static func expiration(in data: Data) -> Date? {
    // Embedded profiles wrap a plist in CMS SignedData.
    // The app only reads metadata from its own bundle. iOS validates the signature.
    guard !data.isEmpty, data.count <= 8 * 1024 * 1024 else { return nil }
    var document = ASN1Reader(data[...])
    guard var info = document.read(0x30), document.isEmpty,
          info.read(0x06)?.bytes == signedDataOID,
          var signedContent = info.read(0xa0), info.isEmpty,
          var signedData = signedContent.read(0x30), signedContent.isEmpty,
          signedData.read(0x02) != nil, signedData.read(0x31) != nil,
          var content = signedData.read(0x30),
          content.read(0x06)?.bytes == dataOID,
          var wrapped = content.read(0xa0), content.isEmpty,
          let payload = wrapped.readOctets(), wrapped.isEmpty else { return nil }

    // Skip optional certificates and revocation lists, then require signer infos.
    if signedData.bytes.first == 0xa0, signedData.read(0xa0) == nil { return nil }
    if signedData.bytes.first == 0xa1, signedData.read(0xa1) == nil { return nil }
    guard signedData.read(0x31) != nil, signedData.isEmpty,
          let plist = try? PropertyListSerialization.propertyList(
            from: payload, options: [], format: nil
          ) as? [String: Any],
          let expiry = plist["ExpirationDate"] as? Date,
          expiry.timeIntervalSince1970.isFinite, expiry >= .distantPast, expiry <= lastCalendarDate else { return nil }
    return expiry
  }

  // Calendar notifications need a representable year through 9999.
  private static let lastCalendarDate = Date(timeIntervalSince1970: 253_402_300_799)

  private static let signedDataOID = Data([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x07, 0x02])
  private static let dataOID = Data([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x07, 0x01])

  private struct ASN1Reader {
    private(set) var bytes: Data.SubSequence
    var isEmpty: Bool { bytes.isEmpty }

    init(_ bytes: Data.SubSequence) { self.bytes = bytes }

    mutating func readOctets(depth: Int = 0) -> Data? {
      guard depth < 16 else { return nil }
      if bytes.first == 0x04 { return read(0x04).map { Data($0.bytes) } }
      guard var parts = read(0x24) else { return nil }
      var joined = Data()
      while !parts.isEmpty {
        guard let part = parts.readOctets(depth: depth + 1) else { return nil }
        joined.append(part)
      }
      return joined
    }

    mutating func read(_ tag: UInt8, depth: Int = 0) -> ASN1Reader? {
      guard depth < 16, bytes.first == tag, bytes.count >= 2 else { return nil }
      let firstLength = bytes[bytes.startIndex + 1]
      bytes = bytes.dropFirst(2)
      if firstLength == 0x80 {
        guard tag & 0x20 != 0 else { return nil }
        let start = bytes
        while let child = bytes.first {
          if child == 0, bytes.dropFirst().first == 0 {
            let value = start[..<bytes.startIndex]
            bytes = bytes.dropFirst(2)
            return ASN1Reader(value)
          }
          guard child != 0, child & 0x1f != 0x1f,
                read(child, depth: depth + 1) != nil else { return nil }
        }
        return nil
      }
      var length = Int(firstLength)
      if firstLength > 0x80 {
        let count = Int(firstLength & 0x7f)
        guard (1...4).contains(count), bytes.count >= count, bytes.first != 0 else { return nil }
        length = bytes.prefix(count).reduce(0) { ($0 << 8) | Int($1) }
        bytes = bytes.dropFirst(count)
      }
      guard length <= bytes.count else { return nil }
      let value = bytes.prefix(length)
      bytes = bytes.dropFirst(length)
      return ASN1Reader(value)
    }
  }
}

struct SigningRenewalPlan {
  static let prefix = "tailtune.signing.renewal."
  static let testID = "tailtune.signing.test"

  struct Reminder: Equatable {
    let id: String
    let date: Date
  }

  let add: [Reminder]
  let removePending: [String]
  let removeDelivered: [String]

  init(expiry: Date?, now: Date, enabled: Bool, pending: [String], delivered: [String]) {
    let reminders: [Reminder]
    if enabled, let expiry {
      let seconds = floor(expiry.timeIntervalSince1970)
      reminders = [48, 24, 6].map { hours in
        Reminder(
          id: "\(Self.prefix)\(seconds).\(hours)",
          date: Date(timeIntervalSince1970: seconds - Double(hours) * 3_600)
        )
      }
    } else {
      reminders = []
    }
    let currentIDs = Set(reminders.map(\.id))
    let future = reminders.filter { $0.date > now }
    let futureIDs = Set(future.map(\.id))
    let existing = Set(pending + delivered)
    add = future.filter { !existing.contains($0.id) }
    removePending = pending.filter { $0.hasPrefix(Self.prefix) && !futureIDs.contains($0) }
    removeDelivered = delivered.filter { $0.hasPrefix(Self.prefix) && !currentIDs.contains($0) }
  }
}
