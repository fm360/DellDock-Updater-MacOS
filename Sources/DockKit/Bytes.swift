import Foundation

extension Array where Element == UInt8 {
  func u16le(at offset: Int) -> UInt16 {
    UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
  }

  func u16be(at offset: Int) -> UInt16 {
    UInt16(self[offset]) << 8 | UInt16(self[offset + 1])
  }

  func u24le(at offset: Int) -> UInt32 {
    UInt32(self[offset]) | UInt32(self[offset + 1]) << 8 | UInt32(self[offset + 2]) << 16
  }

  func u32le(at offset: Int) -> UInt32 {
    UInt32(u16le(at: offset)) | UInt32(u16le(at: offset + 2)) << 16
  }

  func u32be(at offset: Int) -> UInt32 {
    UInt32(u16be(at: offset)) << 16 | UInt32(u16be(at: offset + 2))
  }

  func u64le(at offset: Int) -> UInt64 {
    UInt64(u32le(at: offset)) | UInt64(u32le(at: offset + 4)) << 32
  }

  /// Returns the bytes as a string up to the first NUL.
  func cString(at offset: Int, length: Int) -> String {
    let slice = self[offset..<offset + length].prefix { $0 != 0 }
    return String(decoding: slice, as: UTF8.self).trimmingCharacters(in: .whitespaces)
  }

  /// Returns a copy padded with `fill` (or truncated) to exactly `count` bytes.
  func padded(to count: Int, with fill: UInt8 = 0) -> [UInt8] {
    self.count >= count
      ? Array(prefix(count)) : self + [UInt8](repeating: fill, count: count - self.count)
  }

  /// Splits the bytes into consecutive slices of at most `size` bytes.
  func chunked(_ size: Int) -> [[UInt8]] {
    stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
  }
}

func le16(_ value: UInt16) -> [UInt8] {
  [UInt8(value & 0xff), UInt8(value >> 8)]
}

func le32(_ value: UInt32) -> [UInt8] {
  le16(UInt16(value & 0xffff)) + le16(UInt16(value >> 16))
}

func be32(_ value: UInt32) -> [UInt8] {
  le32(value).reversed()
}

/// Blocks the calling thread; the dock protocols rely on fixed settle times.
func sleep(milliseconds: Int) {
  Thread.sleep(forTimeInterval: Double(milliseconds) / 1000)
}
