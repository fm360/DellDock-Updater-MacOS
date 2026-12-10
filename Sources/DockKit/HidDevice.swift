import Foundation
import IOKit
import IOKit.hid

/// One HID interface of a USB device, used for raw report I/O.
///
/// Reports go through IOHIDFamily, so no root privileges are needed for the dock's
/// vendor-defined interfaces.
public final class HidDevice {
  public let productID: Int
  public let maxOutputReportSize: Int
  private let device: IOHIDDevice
  private var isOpen = false

  private init(device: IOHIDDevice) {
    self.device = device
    productID = HidDevice.intProperty(device, kIOHIDProductIDKey) ?? 0
    maxOutputReportSize = HidDevice.intProperty(device, kIOHIDMaxOutputReportSizeKey) ?? 0
  }

  deinit {
    close()
  }

  /// Returns every HID interface matching the vendor and product IDs.
  public static func find(vendorID: Int, productID: Int) -> [HidDevice] {
    let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    IOHIDManagerSetDeviceMatching(
      manager,
      [kIOHIDVendorIDKey: vendorID, kIOHIDProductIDKey: productID] as CFDictionary)
    guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return [] }
    return devices.map(HidDevice.init(device:))
  }

  /// Returns the interface able to carry `reportSize`-byte output reports, if present.
  public static func find(vendorID: Int, productID: Int, reportSize: Int) -> HidDevice? {
    find(vendorID: vendorID, productID: productID)
      .filter { $0.maxOutputReportSize >= reportSize }
      .min { $0.maxOutputReportSize < $1.maxOutputReportSize }
  }

  public func open() throws {
    guard !isOpen else { return }
    let status = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
    guard status == kIOReturnSuccess else {
      throw DockError.io("opening HID device \(hexPID)", status)
    }
    IOHIDDeviceScheduleWithRunLoop(
      device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    isOpen = true
  }

  public func close() {
    guard isOpen else { return }
    IOHIDDeviceUnscheduleFromRunLoop(
      device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
    isOpen = false
  }

  /// Sends an output report. With a report ID, `bytes` must start with that ID.
  public func setReport(_ bytes: [UInt8], id: Int = 0, timeoutMilliseconds: Int) throws {
    let request = ReportRequest(bytes: bytes)
    let status = IOHIDDeviceSetReportWithCallback(
      device, kIOHIDReportTypeOutput, id, request.buffer, bytes.count,
      CFTimeInterval(timeoutMilliseconds), reportCallback, request.retainForCallback())
    try request.wait(
      status: status, what: "HID set report to \(hexPID)", timeout: timeoutMilliseconds)
  }

  /// Reads an input report of up to `length` bytes.
  public func getReport(length: Int, id: Int = 0, timeoutMilliseconds: Int) throws -> [UInt8] {
    let request = ReportRequest(bytes: [UInt8](repeating: 0, count: length))
    let status = IOHIDDeviceGetReportWithCallback(
      device, kIOHIDReportTypeInput, id, request.buffer, request.lengthPointer,
      CFTimeInterval(timeoutMilliseconds), reportCallback, request.retainForCallback())
    try request.wait(
      status: status, what: "HID get report from \(hexPID)", timeout: timeoutMilliseconds)
    return Array(UnsafeBufferPointer(start: request.buffer, count: min(request.length, length)))
  }

  private var hexPID: String { "413c:" + String(productID, radix: 16) }

  private static func intProperty(_ device: IOHIDDevice, _ key: String) -> Int? {
    IOHIDDeviceGetProperty(device, key as CFString) as? Int
  }
}

/// Owns the report buffers until the asynchronous callback fires.
///
/// IOHIDFamily may call back after we stop waiting, so an in-flight request keeps itself
/// alive until its callback runs; one that never completes is deliberately leaked.
private final class ReportRequest {
  let buffer: UnsafeMutablePointer<UInt8>
  let lengthPointer: UnsafeMutablePointer<CFIndex>
  var result: IOReturn?
  var length = 0

  init(bytes: [UInt8]) {
    let storage = UnsafeMutablePointer<UInt8>.allocate(capacity: max(bytes.count, 1))
    storage.initialize(repeating: 0, count: max(bytes.count, 1))
    for (index, byte) in bytes.enumerated() { storage[index] = byte }
    buffer = storage
    lengthPointer = .allocate(capacity: 1)
    lengthPointer.initialize(to: bytes.count)
  }

  deinit {
    buffer.deallocate()
    lengthPointer.deallocate()
  }

  /// Returns a context pointer that holds a reference until the callback consumes it.
  func retainForCallback() -> UnsafeMutableRawPointer {
    Unmanaged.passRetained(self).toOpaque()
  }

  func wait(status: IOReturn, what: String, timeout: Int) throws {
    guard status == kIOReturnSuccess else {
      // The request was never queued, so no callback will consume the reference.
      Unmanaged.passUnretained(self).release()
      throw DockError.io(what, status)
    }
    // Give the kernel a little longer than its own timeout before giving up on the callback.
    let deadline = Date().addingTimeInterval(Double(timeout) / 1000 + 2)
    while result == nil && Date() < deadline {
      CFRunLoopRunInMode(.defaultMode, 0.01, true)
    }
    guard let result else { throw DockError.timeout(what) }
    guard result == kIOReturnSuccess else { throw DockError.io(what, result) }
  }
}

private let reportCallback: IOHIDReportCallback = { context, result, _, _, _, _, length in
  guard let context else { return }
  let request = Unmanaged<ReportRequest>.fromOpaque(context).takeRetainedValue()
  request.length = length
  request.result = result
}
