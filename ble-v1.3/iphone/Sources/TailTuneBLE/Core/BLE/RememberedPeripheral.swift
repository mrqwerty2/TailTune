import Foundation

struct RememberedPeripheral {
  // Preserve the key used by earlier versions of TailTune.
  private static let key = "TailTuneBLE.savedPeripheralID"
  let defaults: UserDefaults

  var id: UUID? {
    defaults.string(forKey: Self.key).flatMap(UUID.init(uuidString:))
  }

  func save(_ id: UUID) {
    defaults.set(id.uuidString, forKey: Self.key)
  }

  func forget() {
    defaults.removeObject(forKey: Self.key)
  }
}
