// claude-usage: a menu bar progress ring that shows how close the Claude plan
// is to its usage limits, with every limit and its reset time in the menu.
//
// It reads the OAuth token that Claude Code keeps in the login keychain and
// asks the endpoint behind claude.ai's usage page. The token is read through
// /usr/bin/security because Claude Code reads it the same way, so that tool is
// already on the keychain item's access list and there is no prompt.
//
// Only Claude Code may rotate its refresh token. The menu can start Claude
// without a prompt and wait for it to publish a fresh login in the keychain.
//
// The ring fills to the higher of the session and the all-models weekly limit,
// blue, orange from 80 % and red from 90 %. Model-scoped weekly limits show in
// the menu only. A line under each row projects the pace so far to the reset:
// the usage it will reach, or in orange when the limit will run out first.
// Usage is fetched every 5 minutes and whenever the menu opens.
// There is no Quit: launchd keeps the process alive, and ./dotfiles reloads it.
//
// The last good response is cached in ~/Library/Caches/claude-usage.json.
//
// Check: `claude-usage --print` fetches once, prints every limit and exits. It
// does not touch the cache. test.sh runs it against a fixture.
import AppKit

struct Limit {
  let kind: String
  let title: String
  let percent: Double
  let resetsAt: Date?
  /// Goes before the reset time on the same line.
  var detail: String? = nil

  var note: String { [detail, resetText(resetsAt)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ") }
}

enum FetchError: Error, CustomStringConvertible {
  case noToken, expired, http(Int), badResponse

  var description: String {
    switch self {
    case .noToken: "No Claude Code login in the keychain"
    case .expired: "Token expired, run claude to refresh it"
    case .http(let status): "Usage request failed (HTTP \(status))"
    case .badResponse: "Unexpected usage response"
    }
  }
}

func log(_ message: String) {
  print("\(Date().formatted(.iso8601)) \(message)")
  fflush(stdout)
}

func accessToken() throws -> String {
  let security = Process()
  security.executableURL = URL(fileURLWithPath: "/usr/bin/security")
  security.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
  let out = Pipe()
  security.standardOutput = out
  security.standardError = FileHandle.nullDevice
  try security.run()
  let data = out.fileHandleForReading.readDataToEndOfFile()
  security.waitUntilExit()
  guard security.terminationStatus == 0,
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
        let oauth = json["claudeAiOauth"] as? [String: Any],
        let token = oauth["accessToken"] as? String
  else { throw FetchError.noToken }
  if let expiresAt = oauth["expiresAt"] as? Double, Date(timeIntervalSince1970: expiresAt / 1000) < Date() {
    throw FetchError.expired
  }
  return token
}

let usageEndpoint = "https://api.anthropic.com/api/oauth/usage"
// Tests point this at a fixture (a file:// URL works). The keychain is read and
// the token sent only for the real endpoint, so a test never sees the token.
let usageURL = ProcessInfo.processInfo.environment["CLAUDE_USAGE_URL"] ?? usageEndpoint
let cacheURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
  .appendingPathComponent("claude-usage.json")

func recoverLogin(rejected: String?) async throws -> String {
  let home = FileManager.default.homeDirectoryForCurrentUser
  let paths = [home.path + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
  guard let cli = paths.map({ $0 + "/claude" }).first(where: FileManager.default.isExecutableFile)
  else { throw FetchError.expired }

  let process = Process()
  process.executableURL = URL(fileURLWithPath: cli)
  process.currentDirectoryURL = home.appendingPathComponent(".dotfiles")
  var env = ProcessInfo.processInfo.environment
  env["PATH"] = (paths + [env["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
  env["TERM"] = "xterm-256color"
  process.environment = env
  log("Starting Claude Code to refresh login")
  guard let token = try? await waitForLogin(process: process, rejected: rejected)
  else { throw FetchError.expired }
  log("Claude Code refreshed login")
  return token
}

// Claude selects interactive startup only on a terminal. Drain its display
// without logging session contents or sending any input.
func waitForLogin(process: Process, rejected: String?, timeout: Duration = .seconds(30),
                  readToken: () throws -> String = accessToken) async throws -> String {
  var master: Int32 = -1, slave: Int32 = -1
  var size = winsize(ws_row: 30, ws_col: 100, ws_xpixel: 0, ws_ypixel: 0)
  guard openpty(&master, &slave, nil, nil, &size) == 0 else { throw FetchError.expired }
  let display = FileHandle(fileDescriptor: master, closeOnDealloc: true)
  let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
  display.readabilityHandler = { handle in
    if handle.availableData.isEmpty { handle.readabilityHandler = nil }
  }
  defer { display.readabilityHandler = nil }
  process.standardInput = terminal
  process.standardOutput = terminal
  process.standardError = terminal
  try process.run()
  try? terminal.close()

  let deadline = ContinuousClock.now + timeout
  var fresh: String?
  repeat {
    try? await Task.sleep(for: .seconds(1))
    if let token = try? readToken(), token != rejected {
      fresh = token
      break
    }
  } while process.isRunning && ContinuousClock.now < deadline && !Task.isCancelled

  if process.isRunning {
    process.terminate()
    try? await Task.sleep(for: .seconds(1))
    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
  }
  process.waitUntilExit()
  guard let fresh else { throw FetchError.expired }
  return fresh
}

/// The raw usage response, which is also what the cache keeps.
func fetchUsage(recover: Bool = false) async throws -> Data {
  guard usageURL == usageEndpoint else { return try await requestUsage(token: nil) }
  var rejected: String?
  do {
    rejected = try accessToken()
    return try await requestUsage(token: rejected)
  } catch FetchError.expired where recover {
    let fresh = try await recoverLogin(rejected: rejected)
    return try await requestUsage(token: fresh)
  }
}

func requestUsage(token: String?) async throws -> Data {
  guard let url = URL(string: usageURL) else { throw FetchError.badResponse }
  var request = URLRequest(url: url)
  if usageURL == usageEndpoint, let token {
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
  }
  request.timeoutInterval = 30
  let (data, response) = try await URLSession.shared.data(for: request)
  if let status = (response as? HTTPURLResponse)?.statusCode {
    if status == 401 { throw FetchError.expired }
    guard status == 200 else { throw FetchError.http(status) }
  }
  return data
}

func parseLimits(_ data: Data) throws -> [Limit] {
  guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
        let rows = json["limits"] as? [[String: Any]]
  else { throw FetchError.badResponse }
  return rows.compactMap { row -> Limit? in
    guard let kind = row["kind"] as? String, let percent = row["percent"] as? Double else { return nil }
    let scope = row["scope"] as? [String: Any]
    let scopeName = ["model", "surface"].lazy
      .compactMap { (scope?[$0] as? [String: Any])?["display_name"] as? String }.first
    let title = switch kind {
    case "session": "Current session"
    case "weekly_all": "This week"
    default: scopeName ?? kind
    }
    let resetsAt = (row["resets_at"] as? String).flatMap {
      try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }
    return Limit(kind: kind, title: title, percent: percent, resetsAt: resetsAt)
  } + [usageCredits(json["spend"] as? [String: Any])].compactMap { $0 }
}

/// The usage credits that pay for use past the plan limits, as a row with the
/// amount spent. Nil when credits are off or uncapped. The response has no
/// reset time; credits reset at the start of each month.
// ponytail: local midnight on the 1st; switch to a UTC calendar if claude.ai disagrees.
func usageCredits(_ spend: [String: Any]?) -> Limit? {
  func money(_ key: String) -> String? {
    guard let amount = spend?[key] as? [String: Any],
          let minor = amount["amount_minor"] as? Double,
          let currency = amount["currency"] as? String
    else { return nil }
    let value = minor / pow(10, amount["exponent"] as? Double ?? 2)
    return value.formatted(.currency(code: currency))
  }
  guard spend?["enabled"] as? Bool == true, let percent = spend?["percent"] as? Double,
        let used = money("used"), let limit = money("limit")
  else { return nil }
  let calendar = Calendar.current
  let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: Date()))
  let resetsAt = monthStart.flatMap { calendar.date(byAdding: .month, value: 1, to: $0) }
  return Limit(kind: "credits", title: "Usage credits", percent: percent, resetsAt: resetsAt,
               detail: "\(used) of \(limit) spent")
}

/// "at 2:00 PM", "tomorrow 2:00 PM", "Sunday 2:00 PM" or, from a week out, "Jan 1".
func when(_ date: Date) -> String {
  if date.timeIntervalSinceNow > 6 * 86400 { return date.formatted(.dateTime.month(.abbreviated).day()) }
  let time = date.formatted(date: .omitted, time: .shortened)
  if Calendar.current.isDateInToday(date) { return "at \(time)" }
  if Calendar.current.isDateInTomorrow(date) { return "tomorrow \(time)" }
  return "\(date.formatted(.dateTime.weekday(.wide))) \(time)"
}

func resetText(_ date: Date?) -> String {
  date.map { "Resets \(when($0))" } ?? ""
}

/// The limit's window: its start and length. The window length is not in the
/// response: sessions are 5 hours, usage credits a calendar month and every
/// other limit is weekly.
func window(_ limit: Limit) -> (start: Date, length: TimeInterval)? {
  guard let resetsAt = limit.resetsAt else { return nil }
  let start = switch limit.kind {
  case "session": resetsAt.addingTimeInterval(-5 * 3600)
  case "credits": Calendar.current.date(byAdding: .month, value: -1, to: resetsAt) ?? resetsAt
  default: resetsAt.addingTimeInterval(-7 * 86400)
  }
  return (start, resetsAt.timeIntervalSince(start))
}

/// The share of the window that has passed, 0 to 1. Nil outside the window.
func elapsedFraction(_ limit: Limit, now: Date = Date()) -> Double? {
  guard let (start, length) = window(limit) else { return nil }
  let fraction = now.timeIntervalSince(start) / length
  return fraction > 0 && fraction < 1 ? fraction : nil
}

/// Where the limit ends up if usage keeps the average pace of its window so
/// far: when it runs out (warning) or, if it lasts, the percent at the reset.
/// Nil when there is nothing to project.
// ponytail: linear average over the whole window, noisy in its first hours.
func pace(_ limit: Limit, now: Date = Date()) -> (text: String, warning: Bool)? {
  guard limit.percent < 100, let (start, length) = window(limit),
        let fraction = elapsedFraction(limit, now: now) else { return nil }
  let elapsed = fraction * length
  let atReset = limit.percent / fraction
  guard atReset >= 100 else { return ("At this pace \(Int(atReset))% used at reset", false) }
  let runsOut = start.addingTimeInterval(elapsed * 100 / limit.percent)
  return ("At this pace it runs out \(when(runsOut))", true)
}

// MARK: Menu bar

/// A progress ring filled clockwise from the top. Without a percent (no data or
/// an error) the whole ring is grey.
func levelColor(_ percent: Double?) -> NSColor {
  switch percent {
  case nil: .systemGray
  case let p? where p >= 90: .systemRed
  case let p? where p >= 80: .systemOrange
  default: .systemBlue
  }
}

func circle(_ percent: Double?) -> NSImage {
  let color = levelColor(percent)
  let lineWidth: CGFloat = 2.5
  return NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
    let center = NSPoint(x: rect.midX, y: rect.midY)
    let radius = (rect.width - lineWidth) / 2 - 0.5
    let track = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    track.lineWidth = lineWidth
    (percent == nil ? color : NSColor.tertiaryLabelColor).setStroke()
    track.stroke()
    guard let percent, percent > 0 else { return true }
    let arc = NSBezierPath()
    arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - 360 * min(percent, 100) / 100, clockwise: true)
    arc.lineWidth = lineWidth
    color.setStroke()
    arc.stroke()
    return true
  }
}

/// A capsule-shaped bar, with a tick for how much of the window has passed:
/// a fill left of the tick is ahead of an even pace. Drawn by hand because
/// NSLevelIndicator clips its top edge and squares its corners at this height.
/// The view is taller than the capsule so the tick can stand out above and below.
final class Bar: NSView {
  var percent = 0.0 { didSet { needsDisplay = true } }
  var elapsed: Double? { didSet { needsDisplay = true } }

  override func draw(_ dirtyRect: NSRect) {
    let capsule = bounds.insetBy(dx: 1, dy: (bounds.height - 6) / 2)
    let radius = capsule.height / 2
    NSColor.quaternaryLabelColor.setFill()
    NSBezierPath(roundedRect: capsule, xRadius: radius, yRadius: radius).fill()
    if percent > 0 {
      var fill = capsule
      fill.size.width = max(capsule.height, capsule.width * min(percent, 100) / 100)
      levelColor(percent).setFill()
      NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius).fill()
    }
    guard let elapsed else { return }
    NSColor.labelColor.setFill()
    NSRect(x: capsule.minX + capsule.width * elapsed - 1, y: bounds.minY, width: 2, height: bounds.height).fill()
  }
}

final class LimitRow: NSView {
  private let title = NSTextField(labelWithString: "")
  private let used = NSTextField(labelWithString: "")
  private let reset = NSTextField(labelWithString: "")
  private let bar = Bar()

  private let projection = NSTextField(labelWithString: "")

  // Top-down, so the projection line grows the row at the bottom.
  override var isFlipped: Bool { true }

  init() {
    super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
    title.font = .menuFont(ofSize: 0)
    title.frame = NSRect(x: 20, y: 5, width: 180, height: 17)
    used.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
    used.textColor = .secondaryLabelColor
    used.alignment = .right
    used.frame = NSRect(x: 180, y: 5, width: 100, height: 17)
    bar.frame = NSRect(x: 21, y: 25, width: 258, height: 12)
    reset.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
    reset.textColor = .secondaryLabelColor
    reset.frame = NSRect(x: 20, y: 40, width: 260, height: 16)
    projection.font = reset.font
    projection.frame = NSRect(x: 20, y: 56, width: 260, height: 16)
    for view in [title, used, bar, reset, projection] { addSubview(view) }
  }

  required init?(coder: NSCoder) { fatalError() }

  func show(_ limit: Limit) {
    title.stringValue = limit.title
    used.stringValue = "\(Int(limit.percent))% used"
    bar.percent = limit.percent
    bar.elapsed = elapsedFraction(limit)
    reset.stringValue = limit.note
    let projected = pace(limit)
    projection.stringValue = projected?.text ?? ""
    projection.textColor = projected?.warning == true ? .systemOrange : .secondaryLabelColor
    projection.isHidden = projected == nil
    setFrameSize(NSSize(width: 300, height: projected == nil ? 60 : 76))
  }
}

@MainActor
final class StatusController: NSObject, NSMenuDelegate {
  private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  private let menu = NSMenu()
  private let statusLine = NSMenuItem()
  private var nextRecovery = Date.distantPast
  private let refreshItem = NSMenuItem(title: "Refresh", action: #selector(refreshNow), keyEquivalent: "r")
  private var rows: [LimitRow] = []
  private var fetching = false
  private var lastRequest = Date.distantPast

  override init() {
    super.init()
    menu.delegate = self
    menu.autoenablesItems = false
    statusLine.isEnabled = false
    statusLine.title = "Loading…"
    menu.addItem(.sectionHeader(title: "Claude Limits"))
    menu.addItem(statusLine)
    menu.addItem(.separator())
    refreshItem.target = self
    menu.addItem(refreshItem)
    item.menu = menu
    item.button?.image = circle(nil)
    let timer = Timer(timeInterval: 300, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.refresh() }
    }
    timer.tolerance = 30
    RunLoop.main.add(timer, forMode: .common)
    // The cache shows the last good result at once after a restart, and its
    // age counts against the request throttle, so restarts cause no 429.
    if let data = try? Data(contentsOf: cacheURL), let limits = try? parseLimits(data),
       let saved = try? cacheURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
      show(limits, updated: saved)
      lastRequest = saved
    }
    refresh()
  }

  nonisolated func menuWillOpen(_ menu: NSMenu) {
    MainActor.assumeIsolated { refresh() }
  }

  @objc private func refreshNow() { refresh(force: true) }

  /// The endpoint answers 429 to a burst of requests, such as a menu opened
  /// several times in a row, so automatic refreshes wait 60 s after the last
  /// request. Refresh from the menu (force) does not.
  func refresh(force: Bool = false) {
    guard !fetching, force || Date().timeIntervalSince(lastRequest) >= 60 else { return }
    fetching = true
    lastRequest = Date()
    Task {
      defer { fetching = false }
      do {
        let data = try await fetchUsage(recover: Date() >= nextRecovery)
        nextRecovery = .distantPast
        show(try parseLimits(data), updated: Date())
        try? data.write(to: cacheURL, options: .atomic)
      } catch {
        // Keep polling for a manual login during the automatic startup cooldown.
        if case .expired = error as? FetchError, Date() >= nextRecovery {
          nextRecovery = Date().addingTimeInterval(30 * 60)
        }
        log("\(error)")
        if case .noToken = error as? FetchError { item.button?.image = circle(nil) }
        statusLine.title = "\(error)"
      }
    }
  }

  private func show(_ limits: [Limit], updated: Date) {
    let level = limits.filter { ["session", "weekly_all"].contains($0.kind) }.map(\.percent).max()
    item.button?.image = circle(level)
    let day: Date.FormatStyle.DateStyle = Calendar.current.isDateInToday(updated) ? .omitted : .abbreviated
    statusLine.title = "Updated \(updated.formatted(date: day, time: .shortened))"
    while rows.count < limits.count {
      let row = LimitRow()
      let rowItem = NSMenuItem()
      rowItem.view = row
      // Rows go above the separator and Refresh at the bottom.
      menu.insertItem(rowItem, at: menu.numberOfItems - 2)
      rows.append(row)
    }
    for (i, row) in rows.enumerated() {
      row.enclosingMenuItem?.isHidden = i >= limits.count
      if i < limits.count { row.show(limits[i]) }
    }
  }
}

// MARK: Main

if CommandLine.arguments.contains("--print") {
  Task {
    do {
      for limit in try parseLimits(try await fetchUsage()) {
        let projected = pace(limit).map { ". \($0.text)" } ?? ""
        print("\(limit.title): \(Int(limit.percent))% used. \(limit.note)\(projected)")
      }
      exit(0)
    } catch {
      print(error)
      exit(1)
    }
  }
  dispatchMain()
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = MainActor.assumeIsolated { StatusController() }
signal(SIGINT) { _ in exit(0) }
signal(SIGTERM) { _ in exit(0) }
app.run()
