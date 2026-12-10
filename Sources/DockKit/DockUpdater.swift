import Foundation
import IOKit.ps

/// An updatable part of the dock, listed in install-tie-break order.
public enum ComponentKind: String, CaseIterable {
  case package, rmm, ec, retimer, thunderbolt, mst, lan
  case hubRts5Gen2, hubRts0Gen1, hubRts0Gen2
  case pdUp5, pdUp15, pdUp17, wirelessChargingPd
}

/// One firmware component of the connected dock.
public struct DockComponent {
  public let kind: ComponentKind
  public let name: String
  public let version: FirmwareVersion
  /// fwupd instance IDs; their GUIDs select the matching cabinet payload.
  public let instanceIDs: [String]
  /// Radix of the cabinet's version string for this component (the MST uses decimal).
  let versionRadix: Int

  init(
    _ kind: ComponentKind, _ name: String, _ version: FirmwareVersion, _ instanceIDs: [String],
    versionRadix: Int = 16
  ) {
    self.kind = kind
    self.name = name
    self.version = version
    self.instanceIDs = instanceIDs
    self.versionRadix = versionRadix
  }

  public var guids: [String] { instanceIDs.map(fwupdGUID) }
}

/// The connected dock: every reachable controller and its components.
public final class Dock {
  public let ec: KestrelEc?
  public let hubs: [RtsHub]
  public let mst: SynapticsVmm9?
  public let thunderbolt: IntelUsb4Hub?
  let rmm: HidDevice?
  public private(set) var components: [DockComponent] = []
  /// Parts that could not be reached, with the reason.
  public private(set) var problems: [String] = []

  /// Probes every controller; unreachable ones are reported in `problems`.
  public init() {
    var problems: [String] = []
    func probe<T>(_ what: String, _ body: () throws -> T?) -> T? {
      do {
        return try body()
      } catch {
        problems.append("\(what): \(error)")
        return nil
      }
    }
    ec = probe("EC") { try KestrelEc() }
    hubs = RtsHub.Model.allCases.compactMap { model in
      probe(model.name) { try RtsHub(model: model) }
    }
    mst = probe("MST hub") { try SynapticsVmm9() }
    thunderbolt = probe("Thunderbolt controller") { try IntelUsb4Hub() }
    rmm = HidDevice.find(vendorID: dellVendorID, productID: 0xb0a4, reportSize: 192)
    self.problems = problems
    components = buildComponents()
  }

  private func buildComponents() -> [DockComponent] {
    var list: [DockComponent] = []
    if let ec {
      let sku = String(format: "%02X", ec.sku.rawValue)
      let skuPrefix = "EC\\DOCKTYPE_07&DOCKSKU_\(sku)"
      func quad(_ value: UInt32) -> FirmwareVersion { FirmwareVersion(hexBytes: be32(value)) }
      list.append(
        DockComponent(
          .package, "Package", quad(ec.dockData.packageVersion), ["\(skuPrefix)&DEVTYPE_PACKAGE"]))
      list.append(
        DockComponent(.ec, "EC", ec.version, ["USB\\VID_413C&PID_B06E&DOCKTYPE_07&DEVTYPE_00"]))
      let pdKinds: [ComponentKind] = [.pdUp5, .pdUp15, .pdUp17]
      for (instance, kind) in pdKinds.enumerated() {
        guard let entry = ec.entry(.pd, instance: UInt8(instance)) else { continue }
        let name = ["PD UP5", "PD UP15", "PD UP17"][instance]
        list.append(
          DockComponent(
            kind, name, quad(entry.version),
            [String(format: "%@&DEVTYPE_01&INST_%02X", skuPrefix, instance)]))
      }
      if let entry = ec.entry(.dpMux) {
        list.append(
          DockComponent(.retimer, "Retimer", quad(entry.version), ["\(skuPrefix)&DEVTYPE_06"]))
      }
      if let entry = ec.entry(.wtpd) {
        list.append(
          DockComponent(
            .wirelessChargingPd, "WT PD", quad(entry.version), ["\(skuPrefix)&DEVTYPE_0A"]))
      }
      if let entry = ec.entry(.lan) {
        let raw = UInt16(truncatingIfNeeded: entry.version)
        list.append(
          DockComponent(
            .lan, "LAN", FirmwareVersion(hexBytes: [UInt8(raw >> 8), UInt8(raw & 0xff)]),
            ["EC\\DOCKTYPE_07&DEVTYPE_07"]))
      }
      if rmm != nil, let entry = ec.entry(.rmm) {
        list.append(DockComponent(.rmm, "RMM", quad(entry.version), ["USB\\VID_413C&PID_B0A4"]))
      }
    }
    for hub in hubs {
      let kind: ComponentKind
      switch hub.model {
      case .rts0Gen1: kind = .hubRts0Gen1
      case .rts0Gen2: kind = .hubRts0Gen2
      case .rts5Gen2: kind = .hubRts5Gen2
      }
      let instanceID = String(format: "USB\\VID_413C&PID_%04X&DOCKTYPE_07", hub.model.rawValue)
      list.append(DockComponent(kind, hub.model.name, hub.version, [instanceID]))
    }
    if let mst {
      list.append(DockComponent(.mst, "MST hub", mst.version, mst.instanceIDs, versionRadix: 10))
    }
    if let thunderbolt {
      list.append(
        DockComponent(
          .thunderbolt, "Thunderbolt 5 controller", thunderbolt.nvm.version,
          [thunderbolt.nvm.instanceID]))
    }
    return list
  }
}

/// What the updater will do with one component.
public enum PlanAction: String {
  case update = "update"
  case upToDate = "up to date"
  case downgrade = "newer than cabinet"
}

/// One component matched to a cabinet payload.
public struct PlanItem {
  public let component: DockComponent
  public let firmware: CabinetComponent
  public let target: FirmwareVersion
  public let action: PlanAction
  /// True when the item will be flashed.
  public let selected: Bool
}

/// Matches dock components to cabinet payloads, in install order (cabinet priority first).
///
/// - Parameters:
///   - only: limits flashing to these kinds; nil means all.
///   - force: reinstalls current versions and allows downgrades.
public func makePlan(
  dock: Dock, cabinet: FirmwareCabinet, only: Set<ComponentKind>? = nil, force: Bool = false
) -> [PlanItem] {
  let order = Dictionary(uniqueKeysWithValues: ComponentKind.allCases.enumerated().map { ($1, $0) })
  var items: [PlanItem] = []
  for component in dock.components {
    guard
      let firmware = component.guids.lazy.compactMap({ cabinet.component(providing: $0) }).first,
      var target = FirmwareVersion(firmware.version, radix: component.versionRadix)
    else { continue }
    if component.kind == .mst && target.fields.count == 3 {
      // Print the cabinet's "09.04.03" the way the hub reports its own version.
      let fields = target.fields
      target = FirmwareVersion(
        fields: fields, description: String(format: "%u.%02u.%03u", fields[0], fields[1], fields[2])
      )
    }
    let action: PlanAction =
      target > component.version ? .update : target == component.version ? .upToDate : .downgrade
    let wanted = only.map { $0.contains(component.kind) } ?? true
    items.append(
      PlanItem(
        component: component, firmware: firmware, target: target, action: action,
        selected: wanted && (action == .update || force)))
  }
  return items.sorted {
    $0.firmware.priority != $1.firmware.priority
      ? $0.firmware.priority > $1.firmware.priority
      : order[$0.component.kind]! < order[$1.component.kind]!
  }
}

/// Flashes the selected plan items.
///
/// The dock stages everything; by default it activates the new firmware when the Type-C
/// cable is unplugged (the dock must stay powered). With `activateNow`, the dock restarts
/// its devices as soon as it is released, like fwupd's "update on connect" mode.
/// `progress` receives 0 when a component starts, its write fraction, and 1 when done.
public func applyPlan(
  _ plan: [PlanItem], dock: Dock, activateNow: Bool, log: (String) -> Void,
  progress: (DockComponent, Double) -> Void = { _, _ in }
) throws {
  let items = plan.filter(\.selected)
  guard !items.isEmpty else { return }
  guard let ec = dock.ec else {
    throw DockError.refused("the dock EC is required to coordinate an update")
  }
  try checkPower()
  try ec.refresh()
  guard !ec.dockData.hasPendingUpdate else {
    throw DockError.refused(
      "the dock already has staged firmware; unplug its Type-C cable for a minute first")
  }

  log("taking ownership of the dock")
  try ec.setOwnership(locked: true)
  var thunderboltStaged = false
  do {
    if !activateNow { try ec.registerPassiveUpdate() }
    for item in items {
      let name = item.component.name
      log("\(name): \(item.component.version) -> \(item.target)")
      progress(item.component, 0)
      try install(
        item, dock: dock, ec: ec, activateNow: activateNow, log: { log("  \(name): \($0)") },
        progress: { progress(item.component, $0) })
      progress(item.component, 1)
      if item.component.kind == .thunderbolt { thunderboltStaged = true }
    }
    if activateNow && thunderboltStaged, let thunderbolt = dock.thunderbolt {
      log("authenticating the Thunderbolt image")
      try thunderbolt.authenticate()
    }
  } catch {
    try? releaseDock(ec, log: log)
    throw error
  }
  log("releasing the dock")
  try releaseDock(ec, log: log)
}

/// Releases ownership of the dock, which activates staged firmware when no passive
/// update was registered. The release is sent exactly once.
///
/// Authenticating the Thunderbolt image re-enumerates the dock and leaves a stale EC
/// handle; requests on it never leave the Mac, so the EC is reopened and the release sent
/// on the new handle. Any other failure is reported rather than retried, because the dock
/// may restart before acknowledging the release and each resend restarts it again.
public func releaseDock(_ ec: KestrelEc? = nil, log: (String) -> Void) throws {
  var handle = ec
  let deadline = Date().addingTimeInterval(120)
  while true {
    let live: KestrelEc
    if let handle {
      live = handle
    } else {
      do {
        live = try KestrelEc()
      } catch {
        guard Date() < deadline else { throw error }
        log("waiting for the dock EC to reconnect")
        sleep(milliseconds: 3000)
        continue
      }
    }
    do {
      try live.setOwnership(locked: false)
    } catch DockError.io(_, let status) where status == machSendInvalidDest {
      handle = nil
      continue
    } catch {
      log("the dock dropped off while being released (\(error)); it is probably restarting")
    }
    return
  }
}

/// IOKit's status for a request on a handle whose device was re-enumerated.
private let machSendInvalidDest = Int32(bitPattern: 0x1000_0003)

private func install(
  _ item: PlanItem, dock: Dock, ec: KestrelEc, activateNow: Bool, log: (String) -> Void,
  progress: (Double) -> Void
) throws {
  let payload = item.firmware.payload
  switch item.component.kind {
  case .package:
    try ec.commitPackage(payload)
  case .ec:
    try ec.writeFirmware(payload, to: .mainEc, log: log, progress: progress)
  case .pdUp5, .pdUp15, .pdUp17:
    // fwupd addresses each PD as instance + 1; K2FwUpdater sends 0 for the unified image.
    let instance = UInt8(
      [ComponentKind.pdUp5, .pdUp15, .pdUp17].firstIndex(of: item.component.kind)!)
    try ec.writeFirmware(
      payload, to: .pd, identifier: instance + 1, log: log, progress: progress)
  case .retimer:
    try ec.writeFirmware(payload, to: .dpMux, log: log, progress: progress)
  case .wirelessChargingPd:
    try ec.writeFirmware(payload, to: .wtpd, log: log, progress: progress)
  case .lan:
    let limit = ec.dockData.boardID < 4 ? 2 << 20 : 1 << 20
    guard payload.count <= limit else {
      throw DockError.invalidFirmware("LAN image exceeds \(limit) bytes")
    }
    try ec.writeFirmware(payload, to: .lan, log: log, progress: progress)
  case .rmm:
    guard let rmm = dock.rmm else { throw DockError.deviceNotFound("RMM (413c:b0a4)") }
    try rmm.open()
    let slowFirstPage = item.component.version < FirmwareVersion(hexBytes: [1, 8, 6, 0])
    try ChunkedHidWriter(hid: rmm).write(
      payload, type: .rmm, identifier: 0, chunkSize: nil,
      firstPageDelayMilliseconds: slowFirstPage ? 75_000 : 0, log: log, progress: progress)
  case .hubRts0Gen1, .hubRts0Gen2, .hubRts5Gen2:
    let model: RtsHub.Model =
      item.component.kind == .hubRts0Gen1
      ? .rts0Gen1 : item.component.kind == .hubRts0Gen2 ? .rts0Gen2 : .rts5Gen2
    guard let hub = dock.hubs.first(where: { $0.model == model }) else {
      throw DockError.deviceNotFound(model.name)
    }
    try hub.write(payload, resetAfterwards: activateNow, log: log, progress: progress)
  case .mst:
    guard let mst = dock.mst else { throw DockError.deviceNotFound("MST hub") }
    try mst.write(payload, log: log, progress: progress)
  case .thunderbolt:
    guard let thunderbolt = dock.thunderbolt else {
      throw DockError.deviceNotFound("Thunderbolt controller")
    }
    try thunderbolt.write(updateFile: payload, log: log, progress: progress)
  }
}

/// Refuses to start on a nearly flat battery, like Dell's Windows updater.
func checkPower() throws {
  guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return }
  if let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?,
    source == kIOPSACPowerValue
  {
    return
  }
  let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] ?? []
  for source in sources {
    guard
      let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue()
        as? [String: Any],
      let capacity = description[kIOPSCurrentCapacityKey] as? Int
    else { continue }
    if capacity < 30 {
      throw DockError.refused("battery at \(capacity)%; connect power before updating")
    }
  }
}
