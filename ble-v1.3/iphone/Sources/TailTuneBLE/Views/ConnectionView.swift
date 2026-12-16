import SwiftUI

struct ConnectionView: View {
  @EnvironmentObject private var model: AppModel
  @State private var refreshingStatus = false
  @State private var pinFrame = CGRect.null
  @FocusState private var pinFocused: Bool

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
        if let failure = model.ble.latestFailure {
          Text(failure.rawValue).font(.caption).foregroundStyle(.secondary)
        }
      }

      Section("Samsung status") {
        SamsungBatteryView()
        networkStatus(model.snapshot?.device)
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

      Section {
        NavigationLink("Diagnostics") { DiagnosticsView() }
      }

      MetadataStorageSection(pinFocused: $pinFocused, pinFrame: $pinFrame)

      SigningRenewalSection()

      Section("How it works") {
        Text(
          "The iPhone is the BLE central. Your Samsung advertises the TailTune service and remains the actual music player. Audio never streams through Bluetooth; only control, library, queue and playback-state data do."
        )
        .font(.footnote)
        .foregroundStyle(.secondary)
      }
    }
    .scrollDismissesKeyboard(.interactively)
    .simultaneousGesture(SpatialTapGesture(coordinateSpace: .global).onEnded { tap in
      if pinFocused && !pinFrame.contains(tap.location) { pinFocused = false }
    })
    .toolbar {
      ToolbarItemGroup(placement: .keyboard) {
        if pinFocused {
          Spacer()
          Button("Done") { pinFocused = false }
        }
      }
    }
    .navigationTitle("Bluetooth")
  }
  @ViewBuilder
  private func networkStatus(_ device: DeviceInfo?) -> some View {
    switch device?.networkAvailability {
    case .some(.validated):
      networkDetails("Validated internet", device: device)
    case .some(.local):
      networkDetails("Local network, internet unverified", device: device)
    case .some(.noNetwork):
      Label("No network connection", systemImage: "wifi.slash")
    case nil:
      Label("Network status unavailable", systemImage: "network")
        .foregroundStyle(.secondary)
    }
  }

  private func networkDetails(_ title: LocalizedStringKey, device: DeviceInfo?) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Label(title, systemImage: device?.networkWifi == true ? "wifi" : "network")
      if let wifi = device?.networkWifi {
        Text(wifi ? "Wi-Fi" : "Other connection").font(.caption).foregroundStyle(.secondary)
      }
      if let metered = device?.networkMetered {
        Text(metered ? "Metered" : "Unmetered").font(.caption).foregroundStyle(.secondary)
      }
    }
  }

}
