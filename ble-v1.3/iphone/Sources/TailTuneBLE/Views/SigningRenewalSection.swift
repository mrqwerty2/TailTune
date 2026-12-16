import SwiftUI
import UIKit
import UserNotifications

struct SigningRenewalSection: View {
  @ObservedObject private var renewal = SigningRenewal.shared
  @Environment(\.openURL) private var openURL
  @State private var copiedCommand = false

  var body: some View {
    Section("Signing & Renewal") {
      TimelineView(.periodic(from: .now, by: 60)) { context in
        signingDetails(now: context.date)
      }
      Toggle("Renewal reminders", isOn: Binding(
        get: { renewal.enabled },
        set: { enabled in Task { await renewal.setEnabled(enabled) } }
      ))
      .disabled(renewal.requestingPermission)

      LabeledContent("Notifications", value: permissionLabel)
      if renewal.authorization == .denied,
         let settings = URL(string: UIApplication.openSettingsURLString) {
        Button("Open Notification Settings") { openURL(settings) }
      }

      Button("Send test notification") { Task { await renewal.sendTest() } }
        .disabled(renewal.requestingPermission)
      Button(copiedCommand ? "Renewal command copied" : "Copy renewal command") {
        UIPasteboard.general.string = "xtool dev"
        copiedCommand = true
      }
      if let message = renewal.message {
        Text(message).font(.footnote).foregroundStyle(.secondary)
      }
    }
  }

  private var permissionLabel: String {
    switch renewal.authorization {
    case .authorized, .ephemeral: return "Allowed"
    case .provisional: return "Delivered quietly"
    case .denied: return "Denied"
    case .notDetermined: return "Not requested"
    default: return "Unknown"
    }
  }

  @ViewBuilder
  private func signingDetails(now: Date) -> some View {
    if let expiry = renewal.expiration {
      let seconds = expiry.timeIntervalSince(now)
      let hours = Int(max(0, seconds) / 3_600)
      let status = seconds <= 0 ? "Expired" : seconds <= 48 * 3_600 ? "Renew soon" : "Current"
      let color: Color = seconds <= 0 ? .red : seconds <= 48 * 3_600 ? .orange : .green
      LabeledContent("Signing status") { Text(status).foregroundStyle(color) }
      LabeledContent("Provisioning expiry") {
        Text(expiry.formatted(date: .abbreviated, time: .shortened))
      }
      LabeledContent("Time remaining") {
        if seconds > 0 && hours == 0 {
          Text("Less than an hour")
        } else {
          Text(Duration.seconds(hours * 3_600).formatted(
            .units(allowed: [.days, .hours], width: .wide, zeroValueUnits: .show(length: 1))
          ))
        }
      }
    } else {
      LabeledContent("Signing status") { Text("Unknown").foregroundStyle(.secondary) }
      LabeledContent("Provisioning expiry", value: "Unknown")
      LabeledContent("Time remaining", value: "Unknown")
    }
  }
}
