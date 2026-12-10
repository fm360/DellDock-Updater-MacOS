import Foundation

/// Device types addressed by the K2 ("Kestrel") dock EC.
public enum EcDeviceType: UInt8 {
  case mainEc = 0x00
  case pd = 0x01
  case usbHub = 0x02
  case mst = 0x03
  case tbt = 0x04
  case qi = 0x05
  case dpMux = 0x06
  case lan = 0x07
  case fan = 0x08
  case rmm = 0x09
  case wtpd = 0x0a
}

/// One row of the EC's GET_DOCK_INFO device table.
public struct DockInfoEntry {
  public let location: UInt8
  public let deviceType: UInt8
  public let subtype: UInt8
  public let arg: UInt8
  public let instance: UInt8
  public let version: UInt32
}

/// The GET_DOCK_DATA fields the updater uses.
public struct DockData {
  static let size = 191

  public let dockType: UInt8
  public let boardID: UInt16
  public let packageVersion: UInt32
  public let moduleSerial: UInt64
  public let serviceTag: String
  public let marketingName: String
  public let chunkSupport: UInt8
  public let dockStatus: UInt32

  init(bytes: [UInt8]) {
    dockType = bytes[1]
    boardID = bytes.u16le(at: 6)
    packageVersion = bytes.u32be(at: 12)
    moduleSerial = bytes.u64le(at: 16)
    serviceTag = bytes.cString(at: 32, length: 7)
    marketingName = bytes.cString(at: 39, length: 32)
    chunkSupport = bytes[83]
    dockStatus = bytes.u32le(at: 84)
  }

  /// Set while staged firmware waits for the cable to be unplugged.
  public var hasPendingUpdate: Bool { dockStatus & 0x100 != 0 }
}

/// Dock hardware SKU, as fwupd derives it from the Thunderbolt entry in the dock info.
public enum DockSku: UInt8 {
  case dpAlt = 0x01
  case thunderbolt4 = 0x02
  case thunderbolt5 = 0x03
}

/// The K2 dock's embedded controller (USB 413c:b06e).
///
/// Besides itself, the EC flashes the PD controllers, the retimer, the LAN NIC and the
/// wireless-charging PD, and it records the package version and coordinates activation.
public final class KestrelEc {
  public static let productID = 0xb06e
  static let kestrelDockType: UInt8 = 0x07
  static let reportSize = 192

  let hid: HidDevice
  public private(set) var dockData: DockData
  public private(set) var dockInfo: [DockInfoEntry]

  /// Finds and queries the EC. Throws if the dock is absent or not a K2 dock.
  public init() throws {
    guard
      let hid = HidDevice.find(
        vendorID: dellVendorID, productID: KestrelEc.productID, reportSize: KestrelEc.reportSize)
    else {
      throw DockError.deviceNotFound(
        "dock EC (413c:b06e); is the dock's USB 2.0 side connected?")
    }
    self.hid = hid
    try hid.open()
    let type = try KestrelEc.read(hid, command: 0x05, length: 1)[0]
    guard type == KestrelEc.kestrelDockType else {
      throw DockError.refused("unsupported dock type 0x\(String(type, radix: 16)); not a K2 dock")
    }
    dockData = DockData(bytes: try KestrelEc.read(hid, command: 0x03, length: DockData.size))
    dockInfo = KestrelEc.parseDockInfo(try KestrelEc.read(hid, command: 0x02, length: 183))
  }

  /// Re-reads dock data and the device table.
  public func refresh() throws {
    dockData = DockData(bytes: try KestrelEc.read(hid, command: 0x03, length: DockData.size))
    dockInfo = KestrelEc.parseDockInfo(try KestrelEc.read(hid, command: 0x02, length: 183))
  }

  /// Returns the device-table entry the way fwupd matches it: subtype 0 matches any subtype,
  /// and PD entries also match on instance.
  public func entry(_ type: EcDeviceType, subtype: UInt8 = 0, instance: UInt8 = 0)
    -> DockInfoEntry?
  {
    dockInfo.first {
      $0.deviceType == type.rawValue && (subtype == 0 || $0.subtype == subtype)
        && (type != .pd || $0.instance == instance)
    }
  }

  public var sku: DockSku {
    if entry(.tbt, subtype: 2) != nil { return .thunderbolt5 }
    if entry(.tbt, subtype: 1) != nil { return .thunderbolt4 }
    return .dpAlt
  }

  public var version: FirmwareVersion {
    FirmwareVersion(hexBytes: be32(entry(.mainEc)?.version ?? 0))
  }

  /// Takes (`locked == true`) or releases ownership of the dock for an update session.
  public func setOwnership(locked: Bool) throws {
    let current = version
    let newCommand =
      current >= FirmwareVersion(hexBytes: [1, 0, 0, 0])
      ? current >= FirmwareVersion(hexBytes: [1, 0, 5, 2])
      : current >= FirmwareVersion(hexBytes: [0, 0, 0x34, 0])
    let mask: UInt16 = locked ? (newCommand ? 0x10cc : 0xffff) : (newCommand ? 0xc001 : 0x0000)
    sleep(milliseconds: 1000)
    // A release can restart the dock before the transfer is acknowledged, and every resend
    // restarts it again, so only the lock is retried.
    try write(command: 0x0a, data: le16(mask), retry: locked)
  }

  /// Asks the EC to activate staged firmware when the Type-C cable is unplugged.
  public func registerPassiveUpdate() throws {
    // Bit 2 lets the EC authenticate a staged Thunderbolt image; fwupd always sends 0x07.
    for _ in 0..<2 {
      try write(command: 0x0d, data: [0x07])
      sleep(milliseconds: 100)
    }
  }

  /// Records the 64-byte package-version table from the cabinet in the EC.
  public func commitPackage(_ table: [UInt8]) throws {
    guard table.count == 64 else {
      throw DockError.invalidFirmware("package table is \(table.count) bytes, expected 64")
    }
    try write(command: 0x01, data: table)
  }

  /// Flashes a device the EC proxies (EC, PD, retimer, LAN, WT PD).
  public func writeFirmware(
    _ firmware: [UInt8], to type: EcDeviceType, identifier: UInt8 = 0,
    log: (String) -> Void, progress: (Double) -> Void = { _ in }
  ) throws {
    let chunkSize: Int?
    if type == .pd {
      chunkSize = dockData.chunkSupport & 0x02 != 0 ? 120_000 : nil
    } else {
      chunkSize = 120_000
    }
    try ChunkedHidWriter(hid: hid).write(
      firmware, type: type, identifier: identifier, chunkSize: chunkSize, log: log,
      progress: progress)
  }

  private func write(command: UInt8, data: [UInt8], retry: Bool = true) throws {
    let databytes = ([command, UInt8(data.count)] + data).padded(to: 128)
    let buffer = KestrelEc.commandBuffer(ext: 0xc6, register: 0, length: 128, data: databytes)
    try retrying(attempts: retry ? 5 : 1) { try hid.setReport(buffer, timeoutMilliseconds: 3000) }
  }

  private static func read(_ hid: HidDevice, command: UInt8, length: Int) throws -> [UInt8] {
    let buffer = commandBuffer(ext: 0xd6, register: UInt32(command), length: length + 1)
    try retrying { try hid.setReport(buffer, timeoutMilliseconds: 3000) }
    sleep(milliseconds: 100)
    let reply = try retrying(delayMilliseconds: 2000) {
      try hid.getReport(length: reportSize, timeoutMilliseconds: 3000)
    }
    guard reply.count > length else {
      throw DockError.protocolError("EC reply to 0x\(String(command, radix: 16)) too short")
    }
    return Array(reply[1...length])
  }

  /// Builds the 192-byte HID-to-I2C bridge command addressed to the EC (I2C 0xec).
  static func commandBuffer(ext: UInt8, register: UInt32, length: Int, data: [UInt8] = [])
    -> [UInt8]
  {
    var buffer: [UInt8] = [0x40, ext] + le32(register) + le16(UInt16(length))
    buffer += [0xec, 0x01, 0x80]  // I2C address, register-address length, speed
    buffer += [UInt8](repeating: 0, count: 53)
    return buffer + data.padded(to: 128)
  }

  static func parseDockInfo(_ bytes: [UInt8]) -> [DockInfoEntry] {
    let total = min(Int(bytes[0]), 20)
    return (0..<total).map { index in
      let base = 3 + index * 9
      return DockInfoEntry(
        location: bytes[base], deviceType: bytes[base + 1], subtype: bytes[base + 2],
        arg: bytes[base + 3], instance: bytes[base + 4], version: bytes.u32be(at: base + 5))
    }
  }
}

/// Writes firmware through the chunked HID protocol of the EC (also spoken by the RMM).
///
/// Each chunk gets a 13-byte header and is sent as 192-byte pages; the device answers once
/// per chunk with "send next", "complete" or "failed". Matches K2FwUpdater's
/// UpdateFirmwareByEC and fwupd's dell-kestrel plugin.
struct ChunkedHidWriter {
  let hid: HidDevice

  func write(
    _ firmware: [UInt8], type: EcDeviceType, identifier: UInt8, chunkSize: Int?,
    firstPageDelayMilliseconds: Int = 0, log: (String) -> Void,
    progress: (Double) -> Void = { _ in }
  ) throws {
    let chunks = firmware.chunked(chunkSize ?? firmware.count)
    // Each chunk gains a 13-byte header before it is split into 192-byte pages.
    let totalPages = chunks.reduce(0) { $0 + ($1.count + 13 + 191) / 192 }
    var pagesSent = 0
    for (index, chunk) in chunks.enumerated() {
      let packet = ChunkedHidWriter.packet(
        chunk: chunk, firmwareSize: firmware.count, type: type, identifier: identifier)
      let pages = packet.chunked(192)
      log("chunk \(index + 1)/\(chunks.count): \(pages.count) pages")
      for (pageIndex, page) in pages.enumerated() {
        try writePage(
          page, type: type, isFirst: pageIndex == 0, isLast: pageIndex == pages.count - 1)
        // Older RMM firmware needs time after the first page before it accepts more.
        if pageIndex == 0 && firstPageDelayMilliseconds > 0 {
          sleep(milliseconds: firstPageDelayMilliseconds)
        }
        pagesSent += 1
        progress(Double(pagesSent) / Double(totalPages))
      }
      sleep(milliseconds: settleMilliseconds(type))
      let reply = try hid.getReport(length: 192, timeoutMilliseconds: 3000)
      switch reply.count > 1 ? reply[1] : 0 {
      case 1:
        log("device reports update complete")
        return
      case 2:
        continue
      case 3:
        let code = reply.count > 3 ? reply[3] : 0
        throw DockError.protocolError("chunk \(index + 1) rejected by dock (error \(code))")
      default:
        throw DockError.protocolError("unexpected reply to chunk \(index + 1)")
      }
    }
  }

  /// Prefixes a chunk with the update header: command 0xab/0x80, the big-endian length of
  /// the rest, sub-command 0, device type, identifier and the big-endian image size.
  static func packet(chunk: [UInt8], firmwareSize: Int, type: EcDeviceType, identifier: UInt8)
    -> [UInt8]
  {
    [0xab, 0x80] + be32(UInt32(7 + chunk.count)) + [0x00, type.rawValue, identifier]
      + be32(UInt32(firmwareSize)) + chunk
  }

  private func writePage(_ page: [UInt8], type: EcDeviceType, isFirst: Bool, isLast: Bool) throws {
    // The RMM takes a long time to acknowledge its first page.
    let timeout = type == .rmm && isFirst ? 75_000 : 3000
    do {
      try hid.setReport(page.padded(to: 192), timeoutMilliseconds: timeout)
    } catch {
      // The LAN NIC is known to drop the acknowledgement of its final page; fwupd waives it.
      guard type == .lan && isLast else { throw error }
    }
  }

  private func settleMilliseconds(_ type: EcDeviceType) -> Int {
    switch type {
    case .mainEc: return 3000
    case .pd: return 15_000
    case .rmm: return 60_000
    case .lan: return 70_000
    default: return 30_000
    }
  }
}

let dellVendorID = 0x413c

/// Retries `body` a few times; dock HID transfers fail transiently while it is busy.
func retrying<T>(attempts: Int = 5, delayMilliseconds: Int = 0, _ body: () throws -> T) throws
  -> T
{
  var lastError: Error?
  for attempt in 0..<attempts {
    do {
      return try body()
    } catch {
      lastError = error
      if attempt + 1 < attempts && delayMilliseconds > 0 { sleep(milliseconds: delayMilliseconds) }
    }
  }
  // lastError is always set here because attempts > 0 and every iteration failed.
  throw lastError!
}
