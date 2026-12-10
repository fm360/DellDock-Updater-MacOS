import Foundation

/// One of the dock's Realtek USB hubs, flashed over its Dell HID bridge interface.
public final class RtsHub {
  public enum Model: Int, CaseIterable {
    case rts0Gen1 = 0xb0a1
    case rts0Gen2 = 0xb0a2
    case rts5Gen2 = 0xb0a3

    public var name: String {
      switch self {
      case .rts0Gen1: return "RTS0 Gen 1 USB hub"
      case .rts0Gen2: return "RTS0 Gen 2 USB hub"
      case .rts5Gen2: return "RTS5 Gen 2 USB hub"
      }
    }
  }

  public let model: Model
  public private(set) var version = FirmwareVersion(hexBytes: [0, 0])
  private let hid: HidDevice
  private var supportsAuthentication = false

  /// Opens and queries the hub, or returns nil when its interface is not present.
  public init?(model: Model) throws {
    guard
      let hid = HidDevice.find(vendorID: dellVendorID, productID: model.rawValue, reportSize: 192)
    else { return nil }
    self.model = model
    self.hid = hid
    try hid.open()
    try readStatus()
  }

  /// Flashes the spare bank, has the hub authenticate it, and optionally resets the hub.
  public func write(
    _ firmware: [UInt8], resetAfterwards: Bool, log: (String) -> Void,
    progress: (Double) -> Void = { _ in }
  ) throws {
    guard supportsAuthentication else {
      throw DockError.refused("\(model.name) does not support firmware authentication")
    }
    try RtsHub.validate(firmware, for: model)
    try send(ext: 0x06, register: 1)  // high MCU clock for faster ISP
    try send(ext: 0xe8, register: 0x0100, timeoutMilliseconds: 6000)  // erase spare bank
    let blocks = firmware.chunked(128)
    for (index, block) in blocks.enumerated() {
      try send(ext: 0xc8, register: UInt32(index * 128), data: block)
      if index % 64 == 63 { log("wrote \(index + 1)/\(blocks.count) blocks") }
      progress(Double(index + 1) / Double(blocks.count))
    }
    try send(ext: 0xd9, register: 1)  // verify and stage
    sleep(milliseconds: 4000)
    let reply = try hid.getReport(length: 192, timeoutMilliseconds: 2000)
    guard reply.first == 0x01 else {
      throw DockError.verificationFailed("\(model.name) rejected the new firmware")
    }
    // fwupd only resets the RTS5 Gen 2 hub, and only when not deferring to cable unplug.
    if resetAfterwards && model == .rts5Gen2 {
      try send(ext: 0xe9, register: 0)
    }
  }

  /// Checks that a hub image is meant for this hub model.
  static func validate(_ firmware: [UInt8], for model: Model) throws {
    guard firmware.count >= 0x8000 else {
      throw DockError.invalidFirmware("hub image too small (\(firmware.count) bytes)")
    }
    // Gen 1 images carry Dell's VID and the hub PID next to the version.
    if firmware.u16be(at: 0x7fa8) == UInt16(dellVendorID) {
      let pid = Int(firmware.u16be(at: 0x7faa))
      guard pid == model.rawValue else {
        throw DockError.invalidFirmware(
          "hub image is for 413c:\(String(pid, radix: 16)), not \(model.name)")
      }
    } else if model == .rts0Gen1 {
      throw DockError.invalidFirmware("image is not a Gen 1 hub image")
    }
  }

  private func readStatus() throws {
    try send(cmd: 0xc0, ext: 0x09, register: 0, length: 12)
    let reply = try hid.getReport(length: 192, timeoutMilliseconds: 2000)
    guard reply.count > 13 else { throw DockError.protocolError("short hub status reply") }
    version = FirmwareVersion(hexBytes: [reply[10], reply[11]])
    supportsAuthentication = reply[13] & 0x02 != 0
  }

  private func send(
    cmd: UInt8 = 0x40, ext: UInt8, register: UInt32, length: Int? = nil, data: [UInt8] = [],
    timeoutMilliseconds: Int = 2000
  ) throws {
    var buffer: [UInt8] = [cmd, ext] + le32(register) + le16(UInt16(length ?? data.count))
    buffer += [UInt8](repeating: 0, count: 56)
    buffer += data.padded(to: 128)
    try hid.setReport(buffer, timeoutMilliseconds: timeoutMilliseconds)
  }
}
