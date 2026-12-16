import SwiftData
import SwiftUI

@main
struct ShortReelApp: App {
    @NSApplicationDelegateAdaptor(ShortReelAppDelegate.self) private var appDelegate
    private let container: ModelContainer
    @State private var deviceManager: DeviceManager

    init() {
        let container: ModelContainer
        do {
            container = try ModelContainer(for: Persona.self, SocialLink.self, TimelineEvent.self, Farm.self, Device.self, WarmUpPlan.self)
        } catch {
            fatalError("Failed to create ModelContainer: \(error)")
        }
        self.container = container
        _deviceManager = State(initialValue: DeviceManager(container: container))
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(deviceManager)
                .onAppear {
                    appDelegate.shutdown = {
                        await deviceManager.shutdown()
                    }
                    deviceManager.start()
                }
        }
        .windowToolbarStyle(.unified(showsTitle: true))
        .modelContainer(container)

        .commands {
            CommandGroup(after: .newItem) {
                Button("Connect iPhone…") {
                    NotificationCenter.default.post(name: .connectShortReelDevice, object: nil)
                }
            }
        }
    }
}

extension Notification.Name {
    static let connectShortReelDevice = Notification.Name("ShortReel.ConnectDevice")
}

@MainActor
final class ShortReelAppDelegate: NSObject, NSApplicationDelegate {
    var shutdown: (() async -> Void)?
    private var terminating = false
    private var replied = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let shutdown else { return .terminateNow }
        if !terminating {
            terminating = true
            Task {
                await shutdown()
                finishTermination(sender)
            }
            Task {
                try? await Task.sleep(for: .seconds(5))
                finishTermination(sender)
            }
        }
        return .terminateLater
    }

    private func finishTermination(_ sender: NSApplication) {
        guard !replied else { return }
        replied = true
        sender.reply(toApplicationShouldTerminate: true)
    }
}
