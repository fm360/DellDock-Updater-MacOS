import Foundation

/// The dock's Synaptics VMM9 DisplayPort MST hub (USB 413c:b0a5), driven over HID with the
/// "remote control" (RC) protocol used by fwupd and K2FwUpdater.
public final class SynapticsVmm9 {
  public static let productID = 0xb0a5
  static let reportSize = 62
  static let firmwareSize = 0x7f000

  public private(set) var version = FirmwareVersion(fields: [0, 0, 0], description: "0.00.000")
  public private(set) var boardID: UInt8 = 0
  public private(set) var customerID: UInt8 = 0
  private let hid: HidDevice

  private enum Control: UInt8 {
    case enableRc = 0x01
    case disableRc = 0x02
    case getID = 0x03
    case eraseFlash = 0x14
    case activateFirmware = 0x18
    case writeFlashData = 0x20
    case memoryRead = 0x31
  }

  /// Opens the hub, enables RC mode and reads its identity, or returns nil when absent.
  public init?() throws {
    guard
      let hid = HidDevice.find(
        vendorID: dellVendorID, productID: SynapticsVmm9.productID, reportSize: 61)
    else { return nil }
    self.hid = hid
    try hid.open()
    try command(.disableRc, expectReply: false)
    sleep(milliseconds: 10)
    try command(.enableRc, data: Array("PRIUS".utf8))
    let ids = try command(.getID, length: 4)
    customerID = ids[2]
    boardID = ids[3]
    let raw = try command(.memoryRead, offset: 0x2020_a038, length: 4).u32be(at: 0)
    let major = Int(raw >> 16 & 0xff)
    let minor = Int(raw >> 24 & 0xff)
    let micro = Int(raw >> 8 & 0xff)
    version = FirmwareVersion(
      fields: [major, minor, micro],
      description: String(format: "%u.%02u.%03u", major, minor, micro))
  }

  deinit {
    _ = try? command(.disableRc)
  }

  /// Instance IDs fwupd generates for this hub, used to match cabinet GUIDs.
  public var instanceIDs: [String] {
    let base = "USB\\VID_413C&PID_B0A5"
    let bid = String(format: "%02X", boardID)
    let cid = String(format: "%02X", customerID)
    return [base, "\(base)&BID_\(bid)", "\(base)&BID_\(bid)&CID_\(cid)"]
  }

  /// Erases, writes and activates new firmware. The hub restarts when the dock does.
  public func write(
    _ firmware: [UInt8], log: (String) -> Void, progress: (Double) -> Void = { _ in }
  ) throws {
    let image = try validate(firmware)
    try command(.eraseFlash, data: [0xff, 0xff])
    sleep(milliseconds: 3000)  // let the SPI flash become ready for writes
    let blocks = image.chunked(32)
    for (index, block) in blocks.enumerated() {
      try command(.writeFlashData, offset: UInt32(index * 32), data: block)
      if index % 2048 == 2047 { log("wrote \(index + 1)/\(blocks.count) blocks") }
      progress(Double(index + 1) / Double(blocks.count))
    }
    sleep(milliseconds: 10)
    try command(.activateFirmware)
  }

  /// Returns the part of `firmware` to flash after checking it targets this board.
  func validate(_ firmware: [UInt8]) throws -> [UInt8] {
    guard firmware.count >= SynapticsVmm9.firmwareSize, firmware.starts(with: Array("CARRERA".utf8))
    else { throw DockError.invalidFirmware("not a VMM9 image") }
    guard firmware[0x620f] == boardID, firmware[0x620e] == customerID else {
      throw DockError.invalidFirmware(
        "MST image is for board \(firmware[0x620f])/customer \(firmware[0x620e]), "
          + "hub is board \(boardID)/customer \(customerID)")
    }
    return Array(firmware.prefix(SynapticsVmm9.firmwareSize))
  }

  /// Builds an RC request report: ID 1, size, the busy-flagged control code, offset, length,
  /// data and a two's-complement checksum of everything after the ID, padded to 62 bytes.
  static func packet(control: UInt8, offset: UInt32, data: [UInt8], length: Int) -> [UInt8] {
    var packet: [UInt8] = [0x01, 0x00, UInt8(12 + length), 0, 0, control | 0x80, 0]
    packet += le32(offset) + le32(UInt32(length)) + data.padded(to: length)
    packet.append(0 &- packet.dropFirst().reduce(UInt8(0), &+))
    return packet.padded(to: reportSize)
  }

  /// Sends one RC command and polls until the hub finishes it, returning the reply FIFO.
  @discardableResult
  private func command(
    _ control: Control, offset: UInt32 = 0, data: [UInt8] = [], length: Int? = nil,
    expectReply: Bool = true
  ) throws -> [UInt8] {
    let packet = SynapticsVmm9.packet(
      control: control.rawValue, offset: offset, data: data, length: length ?? data.count)
    try hid.setReport(packet, id: 1, timeoutMilliseconds: 5000)
    guard expectReply else { return [] }
    if control == .eraseFlash { sleep(milliseconds: 100) }

    let deadline = Date().addingTimeInterval(5)
    while true {
      var reply = try hid.getReport(
        length: SynapticsVmm9.reportSize, id: 1, timeoutMilliseconds: 5000)
      if reply.first != 0x01 { reply.insert(0x01, at: 0) }  // tolerate a stripped report ID
      guard reply.count >= 47 else { throw DockError.protocolError("short MST reply") }
      let replyControl = reply[5]
      let status = reply[6]
      if replyControl & 0x80 != 0 {
        guard Date() < deadline else { throw DockError.timeout("MST command") }
        sleep(milliseconds: 10)
        continue
      }
      if status == 0 { return Array(reply[15..<47]) }
      if status == 1 && replyControl == Control.enableRc.rawValue { return [] }  // already enabled
      throw DockError.protocolError(
        "MST command 0x\(String(control.rawValue, radix: 16)) failed with status \(status)")
    }
  }
}
