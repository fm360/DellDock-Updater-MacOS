import AppKit
import DockKit
import Foundation
import IOKit.ps

/// One row of the payload table.
struct PayloadRow: Identifiable {
  enum Status {
    case pending
    case updating
    case done
    case failed
  }

  let id: ComponentKind
  let name: String
  let currentVersion: String
  let newVersion: String
  var status = Status.pending
  var details = ""
}

/// A colored message strip shown above the payload table.
struct Banner: Identifiable {
  enum Kind {
    case note
    case warning
    case error
  }

  let id = UUID()
  let kind: Kind
  let text: String
}

/// Options entered in Command Line Settings, using the Windows utility's switches.
struct CommandLineOptions: Equatable {
  /// `/uod`: activate when the dock's Type-C cable is unplugged instead of right away.
  var updateOnDisconnect = false
  /// `/f`: reinstall current versions and allow downgrades.
  var force = false

  init() {}

  init(_ text: String) throws {
    for token in text.split(whereSeparator: \.isWhitespace) {
      switch token.lowercased() {
      case "/uod": updateOnDisconnect = true
      case "/f": force = true
      default: throw DockError.refused("Unrecognized command line option <\(token)>.")
      }
    }
  }

  var text: String {
    [updateOnDisconnect ? "/uod" : nil, force ? "/f" : nil].compactMap { $0 }
      .joined(separator: " ")
  }
}

/// Drives the update flow of Dell's Windows Firmware Update Utility.
///
/// All DockKit calls run on one dedicated thread; published state changes on the main queue.
final class UpdaterModel: ObservableObject {
  enum Phase {
    case loading
    case ready
    case updating
    case finished
  }

  @Published private(set) var phase = Phase.loading
  @Published private(set) var rows: [PayloadRow] = []
  @Published private(set) var banners: [Banner] = []
  @Published private(set) var modelName = "Dell Dock"
  @Published private(set) var packageVersion = ""
  @Published private(set) var serviceTag = "N/A"
  @Published private(set) var bundleVersion = ""
  @Published private(set) var progressTitle = ""
  @Published private(set) var progress = 0.0
  @Published private(set) var onACPower = true
  @Published private(set) var batteryPercent: Int?
  @Published private(set) var options = CommandLineOptions()
  @Published private(set) var details: [(String, String)] = []

  private let dockThread = DockThread()
  private var dock: Dock?
  private var cabinet: FirmwareCabinet?
  private var plan: [PlanItem] = []
  private var activity: NSObjectProtocol?
  private var loadStarted = false

  init() {
    dockThread.start()
    refreshPower()
  }

  var canUpdate: Bool { phase == .ready && plan.contains(where: \.selected) }

  /// Reads the dock and fetches the newest firmware package from LVFS, once.
  func load() {
    guard !loadStarted else { return }
    loadStarted = true
    dockThread.perform {
      let dock = Dock()
      var cabinet: FirmwareCabinet?
      var failure: String?
      if dock.ec == nil {
        failure = "Error: No dock attached. Connect the Dell dock and open the utility again."
      } else {
        do {
          cabinet = try UpdaterModel.latestCabinet(for: dock)
        } catch {
          failure = "Error: Could not get the firmware package from LVFS (\(error))."
        }
      }
      UpdaterModel.log("loaded dock; problems: \(dock.problems)")
      DispatchQueue.main.async {
        self.finishLoading(dock: dock, cabinet: cabinet, failure: failure)
      }
    }
  }

  /// Applies new Command Line Settings and recomputes which payloads will be flashed.
  func apply(_ newOptions: CommandLineOptions) {
    options = newOptions
    if phase == .ready { rebuildPlan() }
  }

  /// Flashes every payload that has newer firmware.
  func update() {
    guard canUpdate, let dock else { return }
    let plan = self.plan
    let activateNow = !options.updateOnDisconnect
    phase = .updating
    banners = []
    let selected = Set(plan.filter(\.selected).map(\.component.kind))
    for index in rows.indices where !selected.contains(rows[index].id) {
      rows[index].status = .done
      rows[index].details = "Up To Date"
    }
    activity = ProcessInfo.processInfo.beginActivity(
      options: [.userInitiated, .idleSystemSleepDisabled], reason: "Updating dock firmware")

    dockThread.perform {
      var lastPercent: [ComponentKind: Int] = [:]
      var failure: Error?
      do {
        try applyPlan(
          plan, dock: dock, activateNow: activateNow, log: UpdaterModel.log,
          progress: { component, fraction in
            // Writers report every page or block; forward only whole-percent changes.
            let percent = Int(fraction * 100)
            guard lastPercent[component.kind] != percent else { return }
            lastPercent[component.kind] = percent
            DispatchQueue.main.async { self.report(component.kind, fraction) }
          })
      } catch {
        failure = error
        UpdaterModel.log("update failed: \(error)")
      }
      DispatchQueue.main.async { self.finishUpdate(failure: failure) }
    }
  }

  func refreshPower() {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return }
    let providing = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
    onACPower = providing == kIOPSACPowerValue
    let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] ?? []
    batteryPercent =
      sources.lazy.compactMap { source in
        (IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any])?[
          kIOPSCurrentCapacityKey] as? Int
      }.first
  }

  private func finishLoading(dock: Dock, cabinet: FirmwareCabinet?, failure: String?) {
    self.dock = dock
    self.cabinet = cabinet
    if let ec = dock.ec {
      let data = ec.dockData
      modelName = data.marketingName.isEmpty ? "Dell Dock" : data.marketingName
      serviceTag = data.serviceTag.isEmpty ? "N/A" : data.serviceTag
      packageVersion =
        dock.components.first { $0.kind == .package }?.version.description ?? "N/A"
      details =
        [
          ("Dock", modelName),
          ("Service Tag", serviceTag),
          ("Serial Number", String(data.moduleSerial)),
          ("Dock SKU", "\(ec.sku)"),
          ("Package Version", packageVersion),
        ] + dock.components.map { ($0.name, $0.version.description) }
    }
    if let package = cabinet.flatMap({ cabinet in
      dock.components.first { $0.kind == .package }.flatMap { component in
        component.guids.lazy.compactMap { cabinet.component(providing: $0) }.first
      }
    }) {
      bundleVersion = package.version
    }
    refreshPower()
    if let failure {
      banners = [Banner(kind: .error, text: failure)]
      phase = .finished
      return
    }
    phase = .ready
    rebuildPlan()
  }

  private func rebuildPlan() {
    guard let dock, let cabinet else { return }
    plan = makePlan(dock: dock, cabinet: cabinet, force: options.force)
    let thunderboltName = dock.ec?.sku == .thunderbolt4 ? "Dock NVM TBT4" : "Dock NVM TBT5"
    rows = plan.filter { $0.component.kind != .package }.map { item in
      PayloadRow(
        id: item.component.kind,
        name: item.component.kind == .thunderbolt
          ? thunderboltName : UpdaterModel.dellName(item.component.kind, item.component.name),
        currentVersion: item.component.version.description,
        newVersion: item.target.description)
    }
    banners =
      plan.contains(where: \.selected)
      ? [] : [Banner(kind: .note, text: "Note: The dock firmware is up to date.")]
  }

  private func report(_ kind: ComponentKind, _ fraction: Double) {
    guard let index = rows.firstIndex(where: { $0.id == kind }) else { return }
    if fraction <= 0 {
      rows[index].status = .updating
      rows[index].details = "Updating Firmware"
      progressTitle = "Updating \(rows[index].name) Firmware"
    }
    progress = fraction
    if fraction >= 1 {
      rows[index].status = .done
      rows[index].details = "Updated."
    }
  }

  private func finishUpdate(failure: Error?) {
    if let activity { ProcessInfo.processInfo.endActivity(activity) }
    activity = nil
    phase = .finished
    progressTitle = ""
    if let failure {
      for index in rows.indices where rows[index].status == .updating {
        rows[index].status = .failed
        rows[index].details = "Failed"
      }
      banners = [Banner(kind: .error, text: "Error: Firmware update failed. \(failure)")]
    } else if options.updateOnDisconnect {
      banners = [
        Banner(
          kind: .warning,
          text: "Warning: Update(s) will complete when the dock Type C cable is unplugged from "
            + "the system. The dock will be unavailable for approximately 1 minute."),
        Banner(kind: .note, text: "Note: Firmware update was successful."),
      ]
    } else {
      banners = [
        Banner(
          kind: .note,
          text: "Note: Firmware update was successful. The dock is restarting its devices, "
            + "which can take a few minutes.")
      ]
    }
  }

  /// Payload names as Dell's Windows utility shows them.
  private static func dellName(_ kind: ComponentKind, _ fallback: String) -> String {
    switch kind {
    case .ec: return "Dell Dock Ec"
    case .pdUp5: return "Dell Dock PD"
    case .pdUp15: return "Dell Dock PD UP15"
    case .pdUp17: return "Dell Dock PD UP17"
    case .retimer: return "Dell Dock Retimer"
    case .lan: return "Dell Dock LAN"
    case .rmm: return "Dell Dock RMM"
    case .mst: return "MST"
    case .hubRts5Gen2: return "Gen2 Hub2"
    case .hubRts0Gen2: return "Gen2 Hub1"
    case .hubRts0Gen1: return "Gen1 Hub"
    case .wirelessChargingPd: return "Dell Dock WT PD"
    case .package, .thunderbolt: return fallback
    }
  }

  private static func latestCabinet(for dock: Dock) throws -> FirmwareCabinet {
    let preferred: [ComponentKind] = [.package, .ec]
    let guids = preferred.flatMap { kind in
      dock.components.filter { $0.kind == kind }.flatMap(\.guids)
    }
    guard let release = try Lvfs.latestRelease(providing: guids) else {
      throw DockError.refused("LVFS has no firmware for this dock")
    }
    log("LVFS release \(release.version): \(release.location)")
    let url = try Lvfs.download(release, to: FileManager.default.temporaryDirectory)
    defer { try? FileManager.default.removeItem(at: url) }
    return try FirmwareCabinet(url: url)
  }

  /// Appends a line to ~/Library/Logs/DellFirmwareUpdateUtility.log, like the Windows log file.
  static func log(_ line: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Logs/DellFirmwareUpdateUtility.log")
    let entry = Data("\(ISO8601DateFormatter().string(from: Date())) \(line)\n".utf8)
    if let handle = try? FileHandle(forWritingTo: url) {
      handle.seekToEndOfFile()
      handle.write(entry)
      try? handle.close()
    } else {
      try? entry.write(to: url)
    }
  }
}

/// Runs closures one at a time on a single long-lived thread. DockKit needs this: HID
/// devices are scheduled on the run loop of the thread that opened them.
final class DockThread: Thread {
  private let condition = NSCondition()
  private var tasks: [() -> Void] = []

  func perform(_ task: @escaping () -> Void) {
    condition.lock()
    tasks.append(task)
    condition.signal()
    condition.unlock()
  }

  override func main() {
    while true {
      condition.lock()
      while tasks.isEmpty { condition.wait() }
      let task = tasks.removeFirst()
      condition.unlock()
      task()
    }
  }
}
