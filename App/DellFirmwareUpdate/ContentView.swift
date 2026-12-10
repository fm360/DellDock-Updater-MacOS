import AppKit
import SwiftUI

/// The main window, laid out like Dell's Windows Firmware Update Utility: a blue title bar,
/// a grey dock sidebar and the update panel.
struct ContentView: View {
  @ObservedObject var model: UpdaterModel
  @State private var showingSettings = false
  @State private var showingHelp = false
  @State private var showingAbout = false

  var body: some View {
    VStack(spacing: 0) {
      HeaderBar(
        model: model, showingHelp: $showingHelp, showingSettings: $showingSettings)
      HStack(spacing: 0) {
        SidebarView(model: model, showingAbout: $showingAbout)
          .frame(width: 270)
        UpdatePanel(model: model)
      }
    }
    .ignoresSafeArea(.container, edges: .top)
    .frame(minWidth: 1040, minHeight: 680)
    .background(Clarity.background)
    .foregroundStyle(Clarity.text)
    .sheet(isPresented: $showingSettings) { CommandLineSettingsSheet(model: model) }
    .sheet(isPresented: $showingHelp) { CommandLineHelpSheet() }
    .sheet(isPresented: $showingAbout) { AboutSheet(model: model) }
    .onAppear { model.load() }
    .onChange(of: model.phase) { _, phase in
      // Like the Windows utility, the window cannot be closed while firmware is written.
      for window in NSApp.windows {
        window.standardWindowButton(.closeButton)?.isEnabled = phase != .updating
      }
    }
  }
}

/// The blue strip with the utility's name, the package version and the help/settings buttons.
private struct HeaderBar: View {
  @ObservedObject var model: UpdaterModel
  @Binding var showingHelp: Bool
  @Binding var showingSettings: Bool

  var body: some View {
    HStack(spacing: 10) {
      Image("TitleIcon")
        .resizable()
        .frame(width: 22, height: 22)
      Text("Dell Firmware Update Utility | Dell Dock")
        .font(.system(size: 14, weight: .regular))
      Spacer()
      Text(model.bundleVersion)
        .font(.system(size: 12))
        .padding(.trailing, 8)
      Button {
        showingHelp = true
      } label: {
        Text("?").font(.system(size: 16, weight: .bold))
      }
      .help("Command line help")
      Button {
        showingSettings = true
      } label: {
        Image(systemName: "gearshape.fill").font(.system(size: 15))
      }
      .help("Command Line Settings")
      .disabled(model.phase != .ready)
    }
    .buttonStyle(.plain)
    .foregroundStyle(.white)
    .padding(.leading, 84)  // clear the window's traffic-light buttons
    .padding(.trailing, 18)
    .frame(height: 42)
    .background(Clarity.header)
  }
}

/// The left column: dock picture, model name, package version, service tag and power source.
private struct SidebarView: View {
  @ObservedObject var model: UpdaterModel
  @Binding var showingAbout: Bool
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Image("DockImage")
        .resizable()
        .scaledToFit()
        // The docks are black; a soft glow keeps them visible on the dark sidebar.
        .shadow(color: colorScheme == .dark ? .white.opacity(0.25) : .clear, radius: 14)
        .padding(.top, 40)
      Text(model.modelName)
        .font(.system(size: 30, weight: .light))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
      Divider()
      detailRow("Package Version:", model.packageVersion)
      detailRow("Service Tag:", model.serviceTag)
      HStack {
        Text("Power Source:").font(.system(size: 12, weight: .semibold))
        Spacer()
        if model.onACPower {
          Image(systemName: "powerplug.fill").foregroundStyle(Clarity.blue)
        }
        if let percent = model.batteryPercent {
          Text("+").font(.system(size: 11))
          Image(systemName: batterySymbol(percent)).foregroundStyle(Clarity.blue)
          Text("(\(percent)%)").font(.system(size: 12))
        }
      }
      Button("About") { showingAbout = true }
        .buttonStyle(DellButtonStyle())
        .disabled(model.phase == .updating)
        .frame(maxWidth: .infinity)
        .padding(.top, 14)
      Spacer()
    }
    .padding(.horizontal, 28)
    .background(Clarity.sidebar)
  }

  private func detailRow(_ label: String, _ value: String) -> some View {
    HStack(alignment: .top) {
      Text(label).font(.system(size: 12, weight: .semibold))
      Spacer()
      Text(value).font(.system(size: 12))
    }
  }

  private func batterySymbol(_ percent: Int) -> String {
    switch percent {
    case ..<13: return "battery.0percent"
    case ..<38: return "battery.25percent"
    case ..<63: return "battery.50percent"
    case ..<88: return "battery.75percent"
    default: return "battery.100percent"
    }
  }
}

/// The right column: description, warnings, status banners, payload table, progress and buttons.
private struct UpdatePanel: View {
  @ObservedObject var model: UpdaterModel

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Dell Firmware Update Utility")
        .font(.system(size: 20, weight: .light))
      Text(
        "This utility allows you to update the Dell Dock Firmware. To apply the updates in the "
          + "list below, click \"Update\" button below."
      )
      .font(.system(size: 12))
      VStack(alignment: .leading, spacing: 1) {
        Text("Warning:").font(.system(size: 12, weight: .semibold))
        Text(
          "The update process may take up to 6-20 minutes and must not be interrupted. "
            + "Interruption of the Dell Dock Firmware update process will likely render your "
            + "Dock unusable."
        )
        Text("Before you continue,")
        Text("- DO NOT disconnect the dock or the power source.").padding(.leading, 48)
      }
      .font(.system(size: 12))
      ForEach(model.banners) { BannerView(banner: $0) }
      PayloadTable(model: model)
        .padding(.top, 8)
      if model.phase == .updating {
        VStack(alignment: .leading, spacing: 6) {
          Text(model.progressTitle).font(.system(size: 13))
          Text("\(Int(model.progress * 100))%").font(.system(size: 11))
          ProgressView(value: model.progress)
            .progressViewStyle(.linear)
            .tint(Clarity.blue)
        }
      }
      HStack(spacing: 12) {
        Spacer()
        if model.phase != .finished {
          Button("Update") { model.update() }
            .buttonStyle(DellButtonStyle())
            .disabled(!model.canUpdate)
        }
        Button("Exit") { NSApp.terminate(nil) }
          .buttonStyle(DellButtonStyle())
          .disabled(model.phase == .updating)
      }
    }
    .padding(.horizontal, 36)
    .padding(.vertical, 26)
  }
}

/// The Status / Payload Name / Current Version / New Version / Progress Details table.
private struct PayloadTable: View {
  @ObservedObject var model: UpdaterModel

  var body: some View {
    ZStack {
      Table(model.rows) {
        TableColumn("Status") { row in StatusIcon(status: row.status) }
          .width(60)
        TableColumn("Payload Name", value: \.name)
          .width(min: 140, ideal: 170)
        TableColumn("Current Version", value: \.currentVersion)
          .width(min: 100, ideal: 120)
        TableColumn("New Version", value: \.newVersion)
          .width(min: 100, ideal: 120)
        TableColumn("Progress Details", value: \.details)
      }
      .tableStyle(.inset(alternatesRowBackgrounds: true))
      .font(.system(size: 12))
      if model.phase == .loading {
        ProgressView("Reading the dock and checking for firmware…")
          .controlSize(.small)
      }
    }
    .frame(minHeight: 220)
  }
}

private struct StatusIcon: View {
  let status: PayloadRow.Status
  @State private var spinning = false

  var body: some View {
    switch status {
    case .pending:
      Color.clear.frame(width: 16, height: 16)
    case .updating:
      Image(systemName: "gearshape.fill")
        .foregroundStyle(Clarity.green)
        .rotationEffect(.degrees(spinning ? 360 : 0))
        .animation(.linear(duration: 2).repeatForever(autoreverses: false), value: spinning)
        .onAppear { spinning = true }
    case .done:
      Image(systemName: "checkmark").font(.system(size: 13, weight: .bold))
        .foregroundStyle(Clarity.green)
    case .failed:
      Image(systemName: "xmark").font(.system(size: 13, weight: .bold))
        .foregroundStyle(Clarity.red)
    }
  }
}

/// The note (blue), warning (yellow) and error (red) strips of the Clarity theme.
private struct BannerView: View {
  let banner: Banner

  var body: some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: symbol).font(.system(size: 16, weight: .semibold))
      Text(banner.text).font(.system(size: 12, weight: .medium))
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
    }
    .foregroundStyle(banner.kind == .warning ? Color.black : Color.white)
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
    .background(background)
  }

  private var symbol: String {
    switch banner.kind {
    case .note: return "info.circle.fill"
    case .warning: return "exclamationmark.triangle.fill"
    case .error: return "xmark.octagon.fill"
    }
  }

  private var background: Color {
    switch banner.kind {
    case .note: return Clarity.blue
    case .warning: return Clarity.yellow
    case .error: return Clarity.red
    }
  }
}
