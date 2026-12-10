import Foundation

/// Errors raised while talking to the dock or handling firmware.
public enum DockError: Error, CustomStringConvertible {
  case deviceNotFound(String)
  case io(String, Int32)
  case timeout(String)
  case protocolError(String)
  case invalidFirmware(String)
  case verificationFailed(String)
  case refused(String)

  public var description: String {
    switch self {
    case .deviceNotFound(let what):
      return "device not found: \(what)"
    case .io(let what, let status):
      return "\(what) failed (IOReturn 0x\(String(UInt32(bitPattern: status), radix: 16)))"
    case .timeout(let what):
      return "\(what) timed out"
    case .protocolError(let message):
      return "protocol error: \(message)"
    case .invalidFirmware(let message):
      return "invalid firmware: \(message)"
    case .verificationFailed(let message):
      return "verification failed: \(message)"
    case .refused(let message):
      return message
    }
  }
}
