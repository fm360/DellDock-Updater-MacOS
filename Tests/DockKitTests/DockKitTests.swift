import CryptoKit
import Foundation
import XCTest

@testable import DockKit

final class DockKitTests: XCTestCase {
  /// The 01.01.17 LVFS cabinet, by default in `../vendor/cab` next to this package; override
  /// with DELLDOCK_TEST_CAB. Tests that need it are skipped when it is missing.
  private let cabinetPath =
    ProcessInfo.processInfo.environment["DELLDOCK_TEST_CAB"]
    ?? URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent(
      "../vendor/cab/DellDockFirmwarePackage_WD19_WD22_HD22_WD25_SD25_01.01.17.cab"
    ).standardizedFileURL.path

  func testGUIDsMatchFwupd() {
    XCTAssertEqual(
      fwupdGUID("USB\\VID_413C&PID_B06E&DOCKTYPE_07&DEVTYPE_00"),
      "68486488-92bb-5509-9a4c-801c93331416")
    XCTAssertEqual(fwupdGUID("TBT-00d4b0a2"), "9eb25c88-7274-5af5-9bcc-d6298f770b35")
  }

  func testVersionOrdering() throws {
    XCTAssertLessThan(
      try XCTUnwrap(FirmwareVersion("01.00.10.01")), try XCTUnwrap(FirmwareVersion("01.00.11.01")))
    XCTAssertEqual(
      try XCTUnwrap(FirmwareVersion("9.04.003", radix: 10)),
      try XCTUnwrap(FirmwareVersion("09.04.03", radix: 10)))
    XCTAssertEqual(FirmwareVersion(hexBytes: [1, 0, 0x11, 1]).description, "01.00.11.01")
    XCTAssertNil(FirmwareVersion("1.x"))
  }

  func testEcCommandBufferLayout() {
    let buffer = KestrelEc.commandBuffer(ext: 0xd6, register: 0x02, length: 184)
    XCTAssertEqual(buffer.count, 192)
    XCTAssertEqual(Array(buffer[0..<11]), [0x40, 0xd6, 0x02, 0, 0, 0, 184, 0, 0xec, 0x01, 0x80])
  }

  func testChunkHeaderMatchesK2FwUpdater() {
    let packet = ChunkedHidWriter.packet(
      chunk: [0xaa, 0xbb], firmwareSize: 0x0001_0203, type: .pd, identifier: 1)
    XCTAssertEqual(
      packet, [0xab, 0x80, 0, 0, 0, 9, 0, 0x01, 1, 0x00, 0x01, 0x02, 0x03, 0xaa, 0xbb])
  }

  func testMstPacketChecksum() {
    let packet = SynapticsVmm9.packet(
      control: 0x01, offset: 0, data: Array("PRIUS".utf8), length: 5)
    XCTAssertEqual(packet.count, 62)
    XCTAssertEqual(Array(packet[0..<7]), [0x01, 0x00, 17, 0, 0, 0x81, 0])
    // Bytes after the report ID, through the checksum at index 20, sum to zero.
    XCTAssertEqual(packet[1...20].reduce(UInt8(0), &+), 0)
  }

  func testThunderboltImageParses() throws {
    let cabinet = try loadCabinet()
    let file = try XCTUnwrap(cabinet.component(providing: fwupdGUID("TBT-00d4b0a2"))).payload
    let payload = try ThunderboltNvm.payload(fromUpdateFile: file)
    let nvm = try ThunderboltNvm(digital: payload)
    XCTAssertEqual(nvm.deviceID, 0x5786)
    XCTAssertEqual(nvm.instanceID, "TBT-00d4b0a2")
    XCTAssertEqual(nvm.version.description, "69.81")
  }

  func testCabinetLoadsVerifiedComponents() throws {
    let cabinet = try loadCabinet()
    let ec = try XCTUnwrap(cabinet.component(providing: "68486488-92bb-5509-9a4c-801c93331416"))
    XCTAssertEqual(ec.version, "01.00.11.01")
    XCTAssertEqual(ec.priority, 8)
  }

  func testTamperedPayloadFailsSignatureCheck() throws {
    guard FileManager.default.fileExists(atPath: cabinetPath) else {
      throw XCTSkip("no test cabinet at \(cabinetPath)")
    }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = try runTool(
      "/usr/bin/bsdtar", ["-xf", cabinetPath, "-C", directory.path, "firmware.jcat", "k2_ec.bin"])
    let jcat = try JcatFile(
      data: try runTool(
        "/usr/bin/gzip", ["-dc", directory.appendingPathComponent("firmware.jcat").path]))
    var data = try Data(contentsOf: directory.appendingPathComponent("k2_ec.bin"))
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    XCTAssertNoThrow(try jcat.verify(filename: "k2_ec.bin", data: data, sha256: digest))

    data[100] ^= 0xff
    XCTAssertThrowsError(try jcat.verify(filename: "k2_ec.bin", data: data, sha256: digest))
  }

  private func loadCabinet() throws -> FirmwareCabinet {
    guard FileManager.default.fileExists(atPath: cabinetPath) else {
      throw XCTSkip("no test cabinet at \(cabinetPath)")
    }
    return try FirmwareCabinet(url: URL(fileURLWithPath: cabinetPath))
  }
}
