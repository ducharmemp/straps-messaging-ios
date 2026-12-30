import SwiftUI
import UserNotifications
import BackgroundTasks

@main
struct StrapsMessagesApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            MessagesView(store: delegate.store)
                .task(id: phase) {
                    let store = delegate.store
                    store.active = phase == .active
                    if phase == .background { store.schedule() }
                    guard store.active else { return }
                    if store.locked { store.reload() }
                    while !Task.isCancelled {
                        await store.refresh()
                        do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    }
                }
        }
        .backgroundTask(.appRefresh(AppStore.refreshID)) {
            let store = await delegate.store
            if await store.locked { await store.reload() }
            await store.schedule()
            if await store.snapshot.backgroundRefresh { await store.refresh() }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    let store = AppStore()
    private var shields: [UIView] = []

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(hideContent), name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(showContent), name: UIApplication.didBecomeActiveNotification, object: nil)
        return true
    }

    @objc private func hideContent() {
        store.active = false
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows where window.isKeyWindow {
                let shield = UIView(frame: window.bounds)
                shield.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                shield.backgroundColor = .systemBackground
                window.addSubview(shield)
                shields.append(shield)
            }
        }
    }

    @objc private func showContent() {
        shields.forEach { $0.removeFromSuperview() }
        shields.removeAll()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard let pair = info["pair"] as? String, let thread = info["thread"] as? String else { return }
        await MainActor.run { store.destination = Destination(pair: pair, thread: thread) }
    }
}
