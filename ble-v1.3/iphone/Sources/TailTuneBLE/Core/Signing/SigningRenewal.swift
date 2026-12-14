import Combine
import Foundation
import UserNotifications

@MainActor
final class SigningRenewal: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
  static let shared = SigningRenewal()

  @Published private(set) var expiration: Date?
  @Published private(set) var enabled = UserDefaults.standard.bool(forKey: "signingRenewalReminders")
  @Published private(set) var authorization: UNAuthorizationStatus?
  @Published private(set) var message: String?
  @Published private(set) var requestingPermission = false

  private let center = UNUserNotificationCenter.current()
  private var refreshRequested = false
  private var refreshing = false

  private override init() {
    super.init()
    center.delegate = self
  }

  func refresh() {
    refreshRequested = true
    guard !refreshing else { return }
    refreshing = true
    Task {
      while refreshRequested {
        refreshRequested = false
        await reconcile()
      }
      refreshing = false
    }
  }

  func setEnabled(_ enabled: Bool) async {
    self.enabled = enabled
    UserDefaults.standard.set(enabled, forKey: "signingRenewalReminders")
    message = nil
    if enabled { await requestPermissionIfNeeded() }
    refresh()
  }

  func sendTest() async {
    defer { refresh() }
    message = nil
    await requestPermissionIfNeeded()
    guard canNotify else {
      message = "Allow notifications in iPhone Settings to send a test."
      return
    }
    center.removeDeliveredNotifications(withIdentifiers: [SigningRenewalPlan.testID])
    do {
      try await center.add(UNNotificationRequest(
        identifier: SigningRenewalPlan.testID,
        content: content(),
        trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
      ))
      message = "Test notification scheduled."
    } catch {
      message = "Could not schedule the test notification."
    }
  }

  private func requestPermissionIfNeeded() async {
    guard !requestingPermission else { return }
    requestingPermission = true
    defer { requestingPermission = false }
    authorization = await center.notificationSettings().authorizationStatus
    guard authorization == .notDetermined else { return }
    do {
      _ = try await center.requestAuthorization(options: [.alert, .sound])
    } catch {
      message = "Could not request notification permission."
    }
    authorization = await center.notificationSettings().authorizationStatus
  }

  private var canNotify: Bool {
    authorization == .authorized || authorization == .provisional || authorization == .ephemeral
  }

  private func reconcile() async {
    expiration = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
      .flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }
      .flatMap(EmbeddedProvisioningProfile.expiration(in:))
    let pending = await center.pendingNotificationRequests().map(\.identifier)
    let delivered = await center.deliveredNotifications().map(\.request.identifier)
    authorization = await center.notificationSettings().authorizationStatus
    let plan = SigningRenewalPlan(
      expiry: expiration, now: Date(), enabled: enabled && canNotify,
      pending: pending, delivered: delivered
    )
    center.removePendingNotificationRequests(withIdentifiers: plan.removePending)
    center.removeDeliveredNotifications(withIdentifiers: plan.removeDelivered)
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    for reminder in plan.add where reminder.date > Date() {
      guard enabled, !refreshRequested else { break }
      let components = calendar.dateComponents(
        [.calendar, .timeZone, .year, .month, .day, .hour, .minute, .second], from: reminder.date
      )
      do {
        try await center.add(UNNotificationRequest(
          identifier: reminder.id, content: content(),
          trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        ))
      } catch {
        message = "Could not schedule a renewal reminder."
      }
    }
  }

  private func content() -> UNNotificationContent {
    let content = UNMutableNotificationContent()
    content.title = "TailTune needs renewal"
    content.body = "Connect your iPhone to your laptop and run xtool dev to keep TailTune working."
    content.sound = .default
    return content
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification
  ) async -> UNNotificationPresentationOptions {
    let id = notification.request.identifier
    guard id == SigningRenewalPlan.testID || id.hasPrefix(SigningRenewalPlan.prefix) else { return [] }
    return [.banner, .list, .sound]
  }
}
