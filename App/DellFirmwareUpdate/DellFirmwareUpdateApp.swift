import AppKit
import SwiftUI

@main
struct DellFirmwareUpdateApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

  var body: some Scene {
    Window("Dell Firmware Update Utility | Dell Dock", id: "main") {
      ContentView(model: delegate.model)
    }
    .windowStyle(.hiddenTitleBar)
    .windowBackgroundDragBehavior(.enabled)
    .defaultSize(width: 1100, height: 720)
    .commands {
      CommandGroup(replacing: .newItem) {}
    }
  }
}

/// Owns the model so quitting can be refused while firmware is being written.
final class AppDelegate: NSObject, NSApplicationDelegate {
  let model = UpdaterModel()

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    model.phase == .updating ? .terminateCancel : .terminateNow
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    true
  }
}
