import CryptoKit
import Foundation

/// Finds and downloads dock firmware from the LVFS stable remote, where Dell publishes it.
public enum Lvfs {
  static let metadataURL = URL(string: "https://cdn.fwupd.org/downloads/firmware.xml.gz")!

  /// A downloadable cabinet listed in the LVFS metadata.
  public struct Release {
    public let version: FirmwareVersion
    public let location: URL
    public let sha256: String
  }

  /// Returns the newest release of the first of `guids` that LVFS lists.
  ///
  /// Pass the dock's package GUID first: a cabinet carries several components with
  /// unrelated version numbers, and the package version names the bundle.
  public static func latestRelease(providing guids: [String]) throws -> Release? {
    let compressed = try Data(contentsOf: metadataURL)
    let file = FileManager.default.temporaryDirectory
      .appendingPathComponent("delldock-\(UUID().uuidString).xml.gz")
    try compressed.write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let xml = try XMLDocument(data: try runTool("/usr/bin/gzip", ["-dc", file.path]), options: [])

    let components = try xml.nodes(forXPath: "/components/component").compactMap {
      $0 as? XMLElement
    }
    for guid in guids {
      if let release = try newestRelease(in: components, providing: guid.lowercased()) {
        return release
      }
    }
    return nil
  }

  private static func newestRelease(in components: [XMLElement], providing guid: String) throws
    -> Release?
  {
    var newest: Release?
    for component in components {
      let provided = try component.nodes(forXPath: "provides/firmware[@type='flashed']")
        .compactMap { $0.stringValue?.lowercased() }
      guard provided.contains(guid) else { continue }
      for case let release as XMLElement in try component.nodes(forXPath: "releases/release") {
        guard let versionText = release.attribute(forName: "version")?.stringValue,
          let version = FirmwareVersion(versionText),
          let locationText = try release.nodes(forXPath: "location").first?.stringValue,
          let location = URL(string: locationText),
          let sha256 = try release.nodes(
            forXPath: "checksum[@type='sha256' and @target='container']"
          ).first?.stringValue
        else { continue }
        if newest == nil || newest!.version < version {
          newest = Release(version: version, location: location, sha256: sha256.lowercased())
        }
      }
    }
    return newest
  }

  /// Downloads `release` into `directory` and checks the container checksum.
  public static func download(_ release: Release, to directory: URL) throws -> URL {
    guard release.location.scheme == "https",
      release.location.host == "fwupd.org" || release.location.host == "cdn.fwupd.org"
    else { throw DockError.refused("refusing to download from \(release.location)") }
    let data = try Data(contentsOf: release.location)
    let digest = SHA256.hash(data: data).map { hex2($0) }.joined()
    guard digest == release.sha256 else {
      throw DockError.verificationFailed("downloaded cabinet checksum mismatch")
    }
    let destination = directory.appendingPathComponent(release.location.lastPathComponent)
    try data.write(to: destination, options: .atomic)
    return destination
  }
}
