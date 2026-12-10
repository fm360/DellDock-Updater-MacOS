import Foundation
import IOKit
import IOKit.usb

/// Sends control requests to a USB device through the legacy IOUSBDeviceInterface.
///
/// The device is never opened: macOS lets user space issue control requests to a device a
/// kernel driver owns, which is how this reaches the dock's Intel hub without root.
final class UsbDevice {
  private let interface: UnsafeMutablePointer<UnsafeMutablePointer<IOUSBDeviceInterface>>

  /// Opens the first device matching the vendor and product IDs.
  init(vendorID: Int, productID: Int) throws {
    let what = String(format: "USB %04x:%04x", vendorID, productID)
    let matching = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary
    matching["idVendor"] = vendorID
    matching["idProduct"] = productID
    let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
    guard service != 0 else { throw DockError.deviceNotFound(what) }
    defer { IOObjectRelease(service) }

    var plugin: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
    var score: Int32 = 0
    let status = IOCreatePlugInInterfaceForService(
      service, usbDeviceUserClientTypeID, cfPlugInInterfaceID, &plugin, &score)
    guard status == KERN_SUCCESS, let plugin, let pluginTable = plugin.pointee else {
      throw DockError.io("creating plug-in for \(what)", status)
    }
    defer { _ = pluginTable.pointee.Release(plugin) }

    var raw: UnsafeMutableRawPointer?
    let result = withUnsafeMutablePointer(to: &raw) {
      pluginTable.pointee.QueryInterface(
        plugin, CFUUIDGetUUIDBytes(usbDeviceInterfaceID), UnsafeMutablePointer($0))
    }
    guard result == S_OK, let raw else {
      throw DockError.io("querying device interface for \(what)", result)
    }
    interface = raw.assumingMemoryBound(to: UnsafeMutablePointer<IOUSBDeviceInterface>.self)
  }

  deinit {
    _ = interface.pointee.pointee.Release(interface)
  }

  /// Performs a vendor request to the device. IN requests fill `data`.
  func vendorRequest(
    deviceToHost: Bool, request: UInt8, value: UInt16, index: UInt16, data: inout [UInt8]
  ) throws {
    let type = UInt8(deviceToHost ? 0xc0 : 0x40)
    let status = data.withUnsafeMutableBytes { bytes in
      var setup = IOUSBDevRequest(
        bmRequestType: type, bRequest: request, wValue: value, wIndex: index,
        wLength: UInt16(bytes.count), pData: bytes.baseAddress, wLenDone: 0)
      return interface.pointee.pointee.DeviceRequest(interface, &setup)
    }
    guard status == kIOReturnSuccess else {
      throw DockError.io("USB vendor request 0x\(String(request, radix: 16))", status)
    }
  }
}

// The IOUSBLib UUID macros are not imported into Swift.
private let usbDeviceUserClientTypeID = CFUUIDGetConstantUUIDWithBytes(
  nil, 0x9d, 0xc7, 0xb7, 0x80, 0x9e, 0xc0, 0x11, 0xd4, 0xa5, 0x4f, 0x00, 0x0a, 0x27, 0x05, 0x28,
  0x61)
private let cfPlugInInterfaceID = CFUUIDGetConstantUUIDWithBytes(
  nil, 0xc2, 0x44, 0xe8, 0x58, 0x10, 0x9c, 0x11, 0xd4, 0x91, 0xd4, 0x00, 0x50, 0xe4, 0xc6, 0x42,
  0x6f)
private let usbDeviceInterfaceID = CFUUIDGetConstantUUIDWithBytes(
  nil, 0x5c, 0x81, 0x87, 0xd0, 0x9e, 0xf3, 0x11, 0xd4, 0x8b, 0x45, 0x00, 0x0a, 0x27, 0x05, 0x28,
  0x61)
