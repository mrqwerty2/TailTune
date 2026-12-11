import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct DiagnosticsView: View {
  @EnvironmentObject private var model: AppModel
  @State private var copied = false

  private func report() -> ConnectionDiagnosticReport {
    let now = ContinuousClock.now
    return model.ble.diagnosticReport(
      battery: model.batteryStatus(now: now), device: model.snapshot?.device,
      iphoneVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
      now: now
    )
  }

  var body: some View {
    // Read actual queue counts here without publishing each request to the whole app.
    TimelineView(.periodic(from: .now, by: 1)) { _ in
      let current = report()
      List {
        Section("This app session") {
          ForEach(current.rows) { row in
            LabeledContent(row.id, value: row.value)
          }
        }
        Section("Recent connection errors") {
          if current.recentErrors.isEmpty {
            Text("None recorded").foregroundStyle(.secondary)
          } else {
            ForEach(current.recentErrors.indices, id: \.self) { index in
              Text(current.recentErrors[index])
            }
          }
        }
        Section {
          Button {
            UIPasteboard.general.setItems(
              [[UTType.utf8PlainText.identifier: report().copyText]],
              options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)]
            )
            copied = true
          } label: {
            Label("Copy Diagnostics", systemImage: "doc.on.doc")
          }
          if copied {
            Text("Diagnostics copied").font(.caption).foregroundStyle(.secondary)
          }
        }
      }
    }
    .navigationTitle("Diagnostics")
  }
}
