import SwiftUI

/// The gear button's dialog, where the Windows utility accepts its command line switches.
struct CommandLineSettingsSheet: View {
  @ObservedObject var model: UpdaterModel
  @Environment(\.dismiss) private var dismiss
  @State private var text = ""
  @State private var error: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("Command Line Settings").font(.system(size: 13, weight: .semibold))
      TextField("", text: $text, prompt: Text("/uod"))
        .textFieldStyle(.roundedBorder)
        .frame(width: 320)
        .onSubmit(apply)
      if let error {
        Text(error).font(.system(size: 11)).foregroundStyle(Clarity.red)
      }
      HStack(spacing: 24) {
        Spacer()
        Button("Ok", action: apply).buttonStyle(DellButtonStyle())
        Button("Cancel") { dismiss() }.buttonStyle(DellButtonStyle())
        Spacer()
      }
    }
    .padding(24)
    .onAppear { text = model.options.text }
  }

  private func apply() {
    do {
      model.apply(try CommandLineOptions(text))
      dismiss()
    } catch {
      self.error = "\(error)"
    }
  }
}

/// The "?" button's list of supported switches.
struct CommandLineHelpSheet: View {
  @Environment(\.dismiss) private var dismiss

  private let switches = [
    (
      "/uod",
      "Complete the update when the dock's Type-C cable is unplugged from the system. "
        + "Without it, the dock restarts its devices as soon as the update finishes."
    ),
    ("/f", "Force the update: reinstall current versions and allow older firmware."),
  ]

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("Command Line Help").font(.system(size: 16, weight: .light))
      Text("Enter these switches in Command Line Settings (the gear button).")
        .font(.system(size: 12))
      Grid(alignment: .topLeading, horizontalSpacing: 18, verticalSpacing: 10) {
        ForEach(switches, id: \.0) { option, meaning in
          GridRow {
            Text(option).font(.system(size: 12, design: .monospaced))
            Text(meaning).font(.system(size: 12)).frame(width: 380, alignment: .leading)
          }
        }
      }
      HStack {
        Spacer()
        Button("Ok") { dismiss() }.buttonStyle(DellButtonStyle())
      }
    }
    .padding(24)
  }
}

/// The sidebar's About dialog: dock details and component versions.
struct AboutSheet: View {
  @ObservedObject var model: UpdaterModel
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 12) {
        Image("TitleIcon").resizable().frame(width: 40, height: 40)
        VStack(alignment: .leading) {
          Text("Dell Firmware Update Utility").font(.system(size: 16, weight: .light))
          Text(
            "Native macOS edition. Firmware comes from LVFS (fwupd.org), where Dell publishes it."
          )
          .font(.system(size: 11))
        }
      }
      Divider()
      Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
        ForEach(model.details.indices, id: \.self) { index in
          GridRow {
            Text(model.details[index].0).font(.system(size: 12, weight: .semibold))
            Text(model.details[index].1).font(.system(size: 12)).textSelection(.enabled)
          }
        }
      }
      Text("Log: ~/Library/Logs/DellFirmwareUpdateUtility.log").font(.system(size: 11))
      HStack {
        Spacer()
        Button("Ok") { dismiss() }.buttonStyle(DellButtonStyle())
      }
    }
    .padding(24)
    .frame(minWidth: 460)
  }
}
