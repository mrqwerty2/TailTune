import SwiftUI

struct SamsungBatteryView: View {
  @EnvironmentObject private var model: AppModel
  var showsChargingStatus = true

  var body: some View {
    // Redraw the freshness indicator locally. Status updates come from Samsung.
    TimelineView(.periodic(from: .now, by: 15)) { _ in
      switch model.batteryStatus() {
      case .unavailable:
        Label("Battery unavailable", systemImage: "battery.0percent")
          .foregroundStyle(.secondary)
      case .current(let values):
        reading(values, stale: false)
      case .stale(let values):
        reading(values, stale: true)
      }
    }
  }

  private func reading(_ values: BatteryReading.Values, stale: Bool) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Label(
        values.percent.map { stale ? "Last battery reading \($0)%" : "Battery \($0)%" }
          ?? (stale ? "Previous battery status" : "Battery percentage unavailable"),
        systemImage: stale ? "clock" :
          (values.isLow ? "battery.25percent" :
            (values.charging == .charging ? "battery.100percent.bolt" : "battery.100percent"))
      )
      if !stale, values.isLow {
        Text("Low battery").font(.caption).foregroundStyle(.orange)
      }
      if showsChargingStatus {
        Text(chargeLabel(values.charging, stale: stale))
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
  }

  private func chargeLabel(
    _ charging: BatteryReading.Values.Charging?, stale: Bool
  ) -> LocalizedStringKey {
    switch charging {
    case .charging: stale ? "Was charging" : "Charging"
    case .full: stale ? "Was fully charged" : "Fully charged"
    case .notCharging: stale ? "Was not charging" : "Not charging"
    case nil: "Charging status unavailable"
    }
  }
}
