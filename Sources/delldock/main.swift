import DockKit
import Foundation

let componentNames = ComponentKind.allCases.map(\.rawValue).joined(separator: ", ")

let usage = """
  usage: delldock <command> [options]

  Native firmware updater for Dell K2 docks (WD25TB5, WD25TB4, WD25, SD25 family).

  commands:
    status                      show every component and its firmware version
    check [--cab FILE] [--notify]
                                compare the dock with a cabinet (default: newest on LVFS);
                                exits 2 when updates are available
    download [--dir DIR]        save the newest LVFS cabinet for this dock
    update [--cab FILE] [--only KIND,...] [--force] [--now] [--yes]
                                flash every component that has newer firmware
    release                     release the dock after an interrupted update; activates
                                firmware staged by `update --now`
    install-agent               check daily and post a notification when updates appear

  update options:
    --only KIND,...   limit to these components:
                      \(componentNames)
    --force           reinstall current versions and allow downgrades
    --now             activate immediately (dock devices restart) instead of when the
                      Type-C cable is unplugged
    --yes             do not ask for confirmation
  """

/// Parsed command line.
struct Options {
  var command = ""
  var cab: URL?
  var directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
  var only: Set<ComponentKind>?
  var force = false
  var now = false
  var yes = false
  var notify = false

  init(_ arguments: [String]) throws {
    var rest = arguments[...]
    guard let command = rest.popFirst() else { throw DockError.refused(usage) }
    self.command = command
    while let argument = rest.popFirst() {
      switch argument {
      case "--cab": cab = URL(fileURLWithPath: try value(for: argument, from: &rest))
      case "--dir": directory = URL(fileURLWithPath: try value(for: argument, from: &rest))
      case "--only":
        let names = try value(for: argument, from: &rest).split(separator: ",")
        only = Set(
          try names.map { name in
            guard let kind = ComponentKind(rawValue: String(name)) else {
              throw DockError.refused("unknown component '\(name)'")
            }
            return kind
          })
      case "--force": force = true
      case "--now": now = true
      case "--yes": yes = true
      case "--notify": notify = true
      default: throw DockError.refused("unknown option '\(argument)'\n\n\(usage)")
      }
    }
  }

  private func value(for option: String, from rest: inout ArraySlice<String>) throws -> String {
    guard let value = rest.popFirst() else { throw DockError.refused("\(option) needs a value") }
    return value
  }
}

func printStatus(_ dock: Dock) {
  if let ec = dock.ec {
    let data = ec.dockData
    print("\(data.marketingName)  service tag \(data.serviceTag)  SKU \(ec.sku)")
    let status = "0x" + String(data.dockStatus, radix: 16)
    print("  dock status \(status)\(data.hasPendingUpdate ? " (staged update pending)" : "")")
  }
  for component in dock.components {
    let padded = component.name.padding(toLength: 26, withPad: " ", startingAt: 0)
    print("  \(padded) \(component.version)")
  }
  for problem in dock.problems {
    print("  ! \(problem)")
  }
}

/// Loads `--cab`, or downloads the newest LVFS cabinet for this dock.
func loadCabinet(_ options: Options, dock: Dock) throws -> FirmwareCabinet {
  if let cab = options.cab { return try FirmwareCabinet(url: cab) }
  let url = try downloadLatest(dock: dock, to: FileManager.default.temporaryDirectory)
  defer { try? FileManager.default.removeItem(at: url) }
  return try FirmwareCabinet(url: url)
}

func downloadLatest(dock: Dock, to directory: URL) throws -> URL {
  let preferred: [ComponentKind] = [.package, .ec]
  let guids = preferred.flatMap { kind in
    dock.components.filter { $0.kind == kind }.flatMap(\.guids)
  }
  guard !guids.isEmpty else { throw DockError.deviceNotFound("dock EC (needed to identify it)") }
  guard let release = try Lvfs.latestRelease(providing: guids) else {
    throw DockError.refused("LVFS has no firmware for this dock")
  }
  print("LVFS: \(release.location.lastPathComponent) (\(release.version))")
  return try Lvfs.download(release, to: directory)
}

func printPlan(_ plan: [PlanItem]) {
  for item in plan {
    let name = item.component.name.padding(toLength: 26, withPad: " ", startingAt: 0)
    let mark = item.selected ? "*" : " "
    print("\(mark) \(name) \(item.component.version) -> \(item.target)  (\(item.action.rawValue))")
  }
}

func notify(_ message: String) {
  let script = "display notification \"\(message)\" with title \"Dell dock firmware\""
  _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/osascript"), arguments: ["-e", script])
}

func confirm(_ prompt: String) -> Bool {
  print(prompt, terminator: " ")
  return readLine()?.lowercased() == "update"
}

func installAgent() throws {
  let label = "local.delldock.check"
  let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
  let plist: [String: Any] = [
    "Label": label,
    "ProgramArguments": [executable, "check", "--notify"],
    "StartCalendarInterval": ["Hour": 10, "Minute": 7],
    "RunAtLoad": false,
  ]
  let agents = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/LaunchAgents")
  try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
  let file = agents.appendingPathComponent("\(label).plist")
  try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    .write(to: file)
  let domain = "gui/\(getuid())"
  _ = try? Process.run(
    URL(fileURLWithPath: "/bin/launchctl"), arguments: ["bootout", domain, file.path])
  let process = try Process.run(
    URL(fileURLWithPath: "/bin/launchctl"), arguments: ["bootstrap", domain, file.path])
  process.waitUntilExit()
  print("installed \(file.path); runs `\(executable) check --notify` daily at 10:07")
}

func run() throws -> Int32 {
  let options = try Options(Array(CommandLine.arguments.dropFirst()))
  switch options.command {
  case "status":
    printStatus(Dock())
    return 0
  case "check":
    let dock = Dock()
    let plan = makePlan(dock: dock, cabinet: try loadCabinet(options, dock: dock))
    printPlan(plan)
    let updates = plan.filter(\.selected).count
    print(updates == 0 ? "dock firmware is up to date" : "\(updates) component(s) can be updated")
    if updates > 0 && options.notify {
      notify("\(updates) dock component(s) have new firmware. Run: delldock update")
    }
    return updates == 0 ? 0 : 2
  case "download":
    print("saved \(try downloadLatest(dock: Dock(), to: options.directory).path)")
    return 0
  case "update":
    let dock = Dock()
    for problem in dock.problems { print("! \(problem)") }
    let plan = makePlan(
      dock: dock, cabinet: try loadCabinet(options, dock: dock), only: options.only,
      force: options.force)
    printPlan(plan)
    guard plan.contains(where: \.selected) else {
      print("nothing to update")
      return 0
    }
    print(
      "\nKeep the dock's power adapter connected and do not unplug anything until told to.")
    guard options.yes || confirm("Type 'update' to flash the components marked *:") else {
      print("cancelled")
      return 1
    }
    try applyPlan(plan, dock: dock, activateNow: options.now) { print($0) }
    if options.now {
      print("\nDone. The dock restarts its devices now; this can take a few minutes.")
    } else {
      print(
        """

        Firmware is staged. To activate it, unplug the dock's Type-C cable from the Mac
        (keep the dock powered), wait until the power LED blinks three times (about a
        minute), then plug it back in.
        """)
    }
    return 0
  case "release":
    try releaseDock(log: { print($0) })
    print("Released. The dock restarts its devices if it had staged firmware.")
    return 0
  case "install-agent":
    try installAgent()
    return 0
  default:
    throw DockError.refused(usage)
  }
}

do {
  exit(try run())
} catch {
  FileHandle.standardError.write(Data("delldock: \(error)\n".utf8))
  exit(1)
}
