/// A firmware version as an ordered list of numeric fields.
///
/// Dell encodes most versions as bytes printed in hex ("01.00.11.01"), so fields are parsed
/// with radix 16 unless a component says otherwise.
public struct FirmwareVersion: Comparable, CustomStringConvertible, Sendable {
  public let fields: [Int]
  public let description: String

  public init(fields: [Int], description: String) {
    self.fields = fields
    self.description = description
  }

  /// Parses a dotted version string, reading each field in `radix`.
  public init?(_ text: String, radix: Int = 16) {
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    var fields: [Int] = []
    for part in parts {
      guard let value = Int(part, radix: radix) else { return nil }
      fields.append(value)
    }
    guard !fields.isEmpty else { return nil }
    self.init(fields: fields, description: text)
  }

  /// Formats raw bytes as "%02x" fields, the way Dell and fwupd print them.
  public init(hexBytes: [UInt8]) {
    self.init(
      fields: hexBytes.map(Int.init),
      description: hexBytes.map { hex2($0) }.joined(separator: "."))
  }

  public static func == (lhs: FirmwareVersion, rhs: FirmwareVersion) -> Bool {
    compare(lhs, rhs) == 0
  }

  public static func < (lhs: FirmwareVersion, rhs: FirmwareVersion) -> Bool {
    compare(lhs, rhs) < 0
  }

  private static func compare(_ lhs: FirmwareVersion, _ rhs: FirmwareVersion) -> Int {
    for index in 0..<max(lhs.fields.count, rhs.fields.count) {
      let left = index < lhs.fields.count ? lhs.fields[index] : 0
      let right = index < rhs.fields.count ? rhs.fields[index] : 0
      if left != right { return left < right ? -1 : 1 }
    }
    return 0
  }
}

/// Formats a byte as two lowercase hex digits.
func hex2(_ byte: UInt8) -> String {
  let digits = String(byte, radix: 16)
  return digits.count == 1 ? "0" + digits : digits
}
