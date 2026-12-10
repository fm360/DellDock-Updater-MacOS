import CryptoKit
import Foundation
import Security

/// One firmware component described by a cabinet's metainfo.
public struct CabinetComponent {
  public let name: String
  public let guids: [String]
  public let version: String
  public let priority: Int
  public let filename: String
  public let payload: [UInt8]
}

/// An LVFS firmware cabinet whose payloads have been checked against the LVFS signatures.
public struct FirmwareCabinet {
  public let components: [CabinetComponent]

  /// Extracts and verifies `url`. Every payload must match its metainfo checksum and carry
  /// a valid LVFS PKCS#7 signature in `firmware.jcat`.
  public init(url: URL) throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("delldock-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    // bsdtar rejects absolute paths and ".." members by default.
    _ = try runTool("/usr/bin/bsdtar", ["-xf", url.path, "-C", directory.path])

    let jcatURL = directory.appendingPathComponent("firmware.jcat")
    guard FileManager.default.fileExists(atPath: jcatURL.path) else {
      throw DockError.verificationFailed("cabinet has no firmware.jcat signature file")
    }
    let signatures = try JcatFile(data: try runTool("/usr/bin/gzip", ["-dc", jcatURL.path]))

    var components: [CabinetComponent] = []
    let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    for metainfo in files.filter({ $0.hasSuffix(".metainfo.xml") }).sorted() {
      let xml = try XMLDocument(
        contentsOf: directory.appendingPathComponent(metainfo), options: [])
      for entry in try MetainfoEntry.parse(xml) {
        guard entry.filename == URL(fileURLWithPath: entry.filename).lastPathComponent else {
          throw DockError.invalidFirmware("unsafe payload name \(entry.filename)")
        }
        let data = try Data(contentsOf: directory.appendingPathComponent(entry.filename))
        let digest = SHA256.hash(data: data).map { hex2($0) }.joined()
        guard digest == entry.sha256 else {
          throw DockError.verificationFailed("\(entry.filename) does not match its checksum")
        }
        try signatures.verify(filename: entry.filename, data: data, sha256: digest)
        components.append(
          CabinetComponent(
            name: entry.name, guids: entry.guids, version: entry.version,
            priority: entry.priority, filename: entry.filename, payload: [UInt8](data)))
      }
    }
    guard !components.isEmpty else { throw DockError.invalidFirmware("cabinet has no firmware") }
    self.components = components
  }

  /// Returns the component that provides `guid`.
  public func component(providing guid: String) -> CabinetComponent? {
    components.first { $0.guids.contains(guid.lowercased()) }
  }
}

/// The parts of one metainfo `<component>` the updater needs.
private struct MetainfoEntry {
  let name: String
  let guids: [String]
  let version: String
  let priority: Int
  let filename: String
  let sha256: String

  static func parse(_ xml: XMLDocument) throws -> [MetainfoEntry] {
    try xml.nodes(forXPath: "/component").compactMap { node in
      guard let component = node as? XMLElement,
        let release = try component.nodes(forXPath: "releases/release").first as? XMLElement,
        let version = release.attribute(forName: "version")?.stringValue,
        let filename = try release.nodes(forXPath: "artifacts/artifact/filename").first?
          .stringValue,
        let sha256 = try release.nodes(
          forXPath: "checksum[@type='sha256' and @target='content']"
        ).first?.stringValue
      else { return nil }
      let guids = try component.nodes(forXPath: "provides/firmware[@type='flashed']")
        .compactMap { $0.stringValue?.lowercased() }
      let priority =
        Int(release.attribute(forName: "priority")?.stringValue ?? "")
        ?? Int(component.attribute(forName: "priority")?.stringValue ?? "") ?? 0
      let name = try component.nodes(forXPath: "name").first?.stringValue ?? filename
      return MetainfoEntry(
        name: name, guids: guids, version: version, priority: priority, filename: filename,
        sha256: sha256.lowercased())
    }
  }
}

/// A decompressed `firmware.jcat`: per-file checksums and detached signatures.
struct JcatFile {
  private struct Blob: Decodable {
    let kind: Int
    let data: String

    enum CodingKeys: String, CodingKey {
      case kind = "Kind"
      case data = "Data"
    }
  }

  private struct Item: Decodable {
    let id: String
    let blobs: [Blob]

    enum CodingKeys: String, CodingKey {
      case id = "Id"
      case blobs = "Blobs"
    }
  }

  private struct Root: Decodable {
    let items: [Item]

    enum CodingKeys: String, CodingKey {
      case items = "Items"
    }
  }

  private static let sha256Kind = 1
  private static let pkcs7Kind = 3

  private let items: [String: [Blob]]

  init(data: Data) throws {
    let root = try JSONDecoder().decode(Root.self, from: data)
    items = Dictionary(
      root.items.map { ($0.id, $0.blobs) }, uniquingKeysWith: { first, _ in first })
  }

  /// Requires a matching SHA-256 entry and at least one PKCS#7 signature chaining to the
  /// LVFS CA. LVFS also adds a post-quantum signature Security.framework cannot check.
  func verify(filename: String, data: Data, sha256: String) throws {
    guard let blobs = items[filename] else {
      throw DockError.verificationFailed("\(filename) is not signed")
    }
    guard
      blobs.contains(where: { $0.kind == JcatFile.sha256Kind && $0.data.lowercased() == sha256 })
    else { throw DockError.verificationFailed("\(filename) checksum is not in firmware.jcat") }
    let anchor = try lvfsCertificate()
    for blob in blobs where blob.kind == JcatFile.pkcs7Kind {
      if (try? verifyPkcs7(pem: blob.data, content: data, anchor: anchor)) != nil { return }
    }
    throw DockError.verificationFailed("\(filename) has no valid LVFS signature")
  }
}

/// Verifies a detached PEM PKCS#7 signature over `content` against `anchor` only.
func verifyPkcs7(pem: String, content: Data, anchor: SecCertificate) throws {
  guard let der = derFromPEM(pem) else { throw DockError.verificationFailed("bad PKCS#7 PEM") }
  var decoderOut: CMSDecoder?
  guard CMSDecoderCreate(&decoderOut) == errSecSuccess, let decoder = decoderOut else {
    throw DockError.verificationFailed("cannot create CMS decoder")
  }
  let fed = der.withUnsafeBytes { CMSDecoderUpdateMessage(decoder, $0.baseAddress!, der.count) }
  guard fed == errSecSuccess,
    CMSDecoderSetDetachedContent(decoder, content as CFData) == errSecSuccess,
    CMSDecoderFinalizeMessage(decoder) == errSecSuccess
  else { throw DockError.verificationFailed("cannot decode PKCS#7 signature") }

  var signers = 0
  CMSDecoderGetNumSigners(decoder, &signers)
  for index in 0..<signers {
    var status = CMSSignerStatus.unsigned
    var trust: SecTrust?
    var certificateStatus: OSStatus = 0
    let result = CMSDecoderCopySignerStatus(
      decoder, index, SecPolicyCreateBasicX509(), false, &status, &trust, &certificateStatus)
    guard result == errSecSuccess, status == .valid, let trust else { continue }
    SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
    SecTrustSetAnchorCertificatesOnly(trust, true)
    if SecTrustEvaluateWithError(trust, nil) { return }
  }
  throw DockError.verificationFailed("PKCS#7 signature is not from LVFS")
}

func derFromPEM(_ pem: String) -> Data? {
  let body = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
  return Data(base64Encoded: body)
}

func lvfsCertificate() throws -> SecCertificate {
  guard let der = derFromPEM(lvfsCertificatePEM),
    let certificate = SecCertificateCreateWithData(nil, der as CFData)
  else { throw DockError.verificationFailed("embedded LVFS CA is unreadable") }
  return certificate
}

/// Runs a system tool and returns its standard output.
func runTool(_ path: String, _ arguments: [String]) throws -> Data {
  let process = Process()
  process.executableURL = URL(fileURLWithPath: path)
  process.arguments = arguments
  let output = Pipe()
  process.standardOutput = output
  process.standardError = FileHandle.nullDevice
  try process.run()
  let data = output.fileHandleForReading.readDataToEndOfFile()
  process.waitUntilExit()
  guard process.terminationStatus == 0 else {
    throw DockError.refused("\(path) exited with status \(process.terminationStatus)")
  }
  return data
}

/// Returns the fwupd GUID for an instance ID (UUIDv5 in the DNS namespace).
public func fwupdGUID(_ instanceID: String) -> String {
  let namespace: [UInt8] = [
    0x6b, 0xa7, 0xb8, 0x10, 0x9d, 0xad, 0x11, 0xd1, 0x80, 0xb4, 0x00, 0xc0, 0x4f, 0xd4, 0x30, 0xc8,
  ]
  var hash = Array(Insecure.SHA1.hash(data: namespace + Array(instanceID.utf8)).prefix(16))
  hash[6] = hash[6] & 0x0f | 0x50
  hash[8] = hash[8] & 0x3f | 0x80
  let hex = hash.map { hex2($0) }.joined()
  let parts = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { range in
    String(
      hex[
        hex.index(
          hex.startIndex, offsetBy: range.lowerBound)..<hex.index(
            hex.startIndex, offsetBy: range.upperBound)])
  }
  return parts.joined(separator: "-")
}
