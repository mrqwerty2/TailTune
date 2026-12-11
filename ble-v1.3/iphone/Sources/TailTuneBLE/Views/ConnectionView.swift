import SwiftUI

struct ConnectionView: View {
  @EnvironmentObject private var model: AppModel
  @State private var refreshingStatus = false

  private var disconnectLabel: String {
    if model.ble.connectionState.isReady { return "Disconnect and forget" }
    if model.ble.canForgetRememberedDevice { return "Forget saved Samsung" }
    return model.ble.hasRememberedDevice ? "Cancel and forget saved Samsung" : "Cancel connection"
  }

  var body: some View {
    List {
      Section("Status") {
        Label(
          model.ble.connectionState.title,
          systemImage: model.ble.connectionState.isReady
            ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right")
        if let error = model.ble.lastTransportError {
          Text(error).font(.caption).foregroundStyle(.secondary)
        }
      }

      Section("Samsung status") {
        SamsungBatteryView()
        if model.ble.connectionState.isReady {
          Button("Refresh device status") {
            refreshingStatus = true
            Task {
              defer { refreshingStatus = false }
              await model.refreshSnapshot()
            }
          }
          .disabled(refreshingStatus)
        }
      }

      if model.ble.canDisconnect || model.ble.canForgetRememberedDevice {
        Section {
          Button(disconnectLabel, role: .destructive) { model.ble.disconnect() }
        }
      }

      if !model.ble.canDisconnect && model.ble.connectionState != .disconnecting {
        Section("Nearby TailTune devices") {
          if model.ble.candidates.isEmpty {
            Text("No TailTune Samsung found yet.")
              .foregroundStyle(.secondary)
          }
          ForEach(model.ble.candidates) { candidate in
            Button {
              model.ble.connect(to: candidate)
            } label: {
              HStack {
                VStack(alignment: .leading) {
                  Text(candidate.name).foregroundStyle(.primary)
                  Text("Signal \(candidate.rssi) dBm").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
              }
            }
          }
        }

        Section {
          Button {
            model.ble.scan()
          } label: {
            Label("Scan again", systemImage: "arrow.clockwise")
          }
        }
      }

      Section("How it works") {
        Text(
          "The iPhone is the BLE central. Your Samsung advertises the TailTune service and remains the actual music player. Audio never streams through Bluetooth; only control, library, queue and playback-state data do."
        )
        .font(.footnote)
        .foregroundStyle(.secondary)
      }
    }
    .navigationTitle("Bluetooth")
  }
}
