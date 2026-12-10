import Foundation

/// The identity fields of an Intel Thunderbolt NVM digital section.
public struct ThunderboltNvm: Equatable {
  public let deviceID: UInt16
  public let versionRaw: UInt16
  public let vendorID: UInt16
  public let modelID: UInt16

  /// The NVM version as fwupd prints it (BCD, e.g. "69.81").
  public var version: FirmwareVersion {
    let major = Int(versionRaw >> 8)
    let minor = Int(versionRaw & 0xff)
    return FirmwareVersion(
      fields: [major, minor], description: String(format: "%x.%02x", major, minor))
  }

  public var instanceID: String { String(format: "TBT-%04x%04x", vendorID, modelID) }

  /// Parses a digital section, which must include the DROM vendor/model fields.
  init(digital bytes: [UInt8]) throws {
    guard bytes.count >= 288 else { throw DockError.invalidFirmware("NVM too short") }
    deviceID = UInt16(truncatingIfNeeded: bytes.u32le(at: 0x05))
    versionRaw = bytes.u16le(at: 0x09)
    let drom = Int(bytes.u32le(at: 0x10e))
    guard drom > 0, drom + 20 <= bytes.count else {
      throw DockError.invalidFirmware("NVM DROM section out of range")
    }
    vendorID = bytes.u16le(at: drom + 16)
    modelID = bytes.u16le(at: drom + 18)
  }

  /// Returns the part of an update file that is written to the NVM, starting at the
  /// digital section the FARB pointer names.
  static func payload(fromUpdateFile file: [UInt8]) throws -> [UInt8] {
    for farbOffset in [0, 0x1000] where farbOffset + 3 <= file.count {
      let pointer = Int(file.u24le(at: farbOffset))
      if pointer != 0 && pointer != 0xff_ffff && pointer < file.count {
        let payload = Array(file[pointer...])
        guard payload.count >= 64 && payload.count % 64 == 0 else {
          throw DockError.invalidFirmware("Thunderbolt payload is not 64-byte aligned")
        }
        return payload
      }
    }
    throw DockError.invalidFirmware("no valid FARB pointer in Thunderbolt image")
  }
}

/// The dock's Intel Barlow Ridge Thunderbolt 5 controller, reached through the mailbox of
/// its integrated USB 3 hub (USB 8087:5787), as fwupd's intel-usb4 plugin does.
public final class IntelUsb4Hub {
  public static let vendorID = 0x8087
  public static let productID = 0x5787

  public let nvm: ThunderboltNvm
  private let usb: UsbDevice

  private enum Opcode: UInt16 {
    case nvmWrite = 0x20
    case nvmAuthWrite = 0x21
    case nvmRead = 0x22
    case nvmSetOffset = 0x23
  }

  private static let metadataRegister: UInt16 = 16
  private static let opcodeRegister: UInt16 = 17

  /// Opens the hub and reads the active NVM's identity.
  public init() throws {
    usb = try UsbDevice(vendorID: IntelUsb4Hub.vendorID, productID: IntelUsb4Hub.productID)
    var header: [UInt8] = []
    for address in stride(from: 0, to: 0x224, by: 64) {
      header += try IntelUsb4Hub.readBlock(usb, address: address, length: min(64, 0x224 - address))
    }
    nvm = try ThunderboltNvm(digital: header)
  }

  /// Writes an update file to the inactive NVM bank. Activation happens through
  /// `authenticate()` or, with a passive update, when the dock cable is unplugged.
  public func write(
    updateFile: [UInt8], log: (String) -> Void, progress: (Double) -> Void = { _ in }
  ) throws {
    let payload = try ThunderboltNvm.payload(fromUpdateFile: updateFile)
    let image = try ThunderboltNvm(digital: payload)
    guard image.vendorID == nvm.vendorID, image.modelID == nvm.modelID else {
      throw DockError.invalidFirmware(
        "Thunderbolt image \(image.instanceID) does not match dock \(nvm.instanceID)")
    }
    try IntelUsb4Hub.operation(usb, .nvmSetOffset, metadata: le32(0))
    let blocks = payload.chunked(64)
    for (index, block) in blocks.enumerated() {
      for (register, word) in block.chunked(4).enumerated() {
        try IntelUsb4Hub.setRegister(usb, UInt16(register), word)
      }
      try IntelUsb4Hub.operation(usb, .nvmWrite)
      if index % 1024 == 1023 { log("wrote \(index + 1)/\(blocks.count) blocks") }
      progress(Double(index + 1) / Double(blocks.count))
    }
  }

  /// Asks the controller to authenticate and boot the staged image; the dock re-enumerates.
  public func authenticate() throws {
    try IntelUsb4Hub.operation(usb, .nvmAuthWrite)
  }

  private static func readBlock(_ usb: UsbDevice, address: Int, length: Int) throws -> [UInt8] {
    // Address in dwords at bits 23:2; length in dwords at bits 27:24, where 0 means 16.
    let metadata = UInt32((address / 4) & 0x3f_ffff) << 2 | UInt32((length / 4) & 0xf) << 24
    try operation(usb, .nvmRead, metadata: le32(metadata))
    var block: [UInt8] = []
    for register in 0..<(length + 3) / 4 {
      var word = [UInt8](repeating: 0, count: 4)
      try usb.vendorRequest(
        deviceToHost: true, request: 64, value: 1 << 10, index: UInt16(register), data: &word)
      block += word
    }
    return Array(block.prefix(length))
  }

  private static func setRegister(_ usb: UsbDevice, _ register: UInt16, _ bytes: [UInt8]) throws {
    var data = bytes
    try usb.vendorRequest(
      deviceToHost: false, request: 65, value: 1 << 10, index: register, data: &data)
  }

  /// Runs a mailbox operation and waits for the controller to clear its "valid" bit.
  private static func operation(_ usb: UsbDevice, _ opcode: Opcode, metadata: [UInt8]? = nil)
    throws
  {
    if let metadata { try setRegister(usb, metadataRegister, metadata) }
    try setRegister(usb, opcodeRegister, le16(opcode.rawValue) + [0x00, 0x80])
    // A successful authentication resets the controller, so there is nothing to poll.
    if opcode == .nvmAuthWrite { return }
    for _ in 0...100 {
      var status = [UInt8](repeating: 0, count: 4)
      try usb.vendorRequest(
        deviceToHost: true, request: 64, value: 1 << 10, index: opcodeRegister, data: &status)
      if status[3] & 0x40 != 0 {
        throw DockError.protocolError(
          "Thunderbolt mailbox opcode 0x\(String(opcode.rawValue, radix: 16)) reported an error")
      }
      if status[3] & 0x80 == 0 { return }
      sleep(milliseconds: 10)
    }
    throw DockError.timeout("Thunderbolt mailbox opcode 0x\(String(opcode.rawValue, radix: 16))")
  }
}
