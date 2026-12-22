// ai-usage: menu bar progress rings that show how close the Claude and Codex
// plans are to their usage limits, with every limit and its reset time in the
// menu. There is one ring for each tool that is logged in, Claude left of
// Codex, and one grey ring when neither is.
//
// Claude:
// It reads the OAuth token that Claude Code keeps in the login keychain and
// asks the endpoint behind claude.ai's usage page. The token is read through
// /usr/bin/security because Claude Code reads it the same way, so that tool is
// already on the keychain item's access list and there is no prompt.
//
// Only Claude Code may rotate its refresh token. The menu can start Claude
// without a prompt and wait for it to publish a fresh login in the keychain.
//
// Codex: asks `codex app-server` for account/rateLimits/read over JSON-RPC on
// stdio. Codex reads and refreshes its own login, so this app never holds the
// Codex token.
//
// Each ring fills to the higher of the tool's session and weekly limit, blue,
// orange from 80 % and red from 90 %. Model-scoped limits show in the menu only. A line under each row projects the pace so far to the reset:
// the usage it will reach, or in orange when the limit will run out first.
// Usage is fetched every 5 minutes and whenever the menu opens.
// There is no Quit: launchd keeps the process alive, and ./dotfiles reloads it.
//
// The last good response of each tool is cached in
// ~/Library/Caches/ai-usage-<tool>.json.
//
// Check: `ai-usage --print [claude|codex]` fetches once, prints every limit and
// exits. It does not touch the cache. test.sh runs it against fixtures.
import AppKit

struct Limit {
  let kind: String
  let title: String
  let percent: Double
  let resetsAt: Date?
  /// Goes before the reset time on the same line.
  var detail: String? = nil
  /// The window length, when the response gives one.
  var length: TimeInterval? = nil
  /// False for a row that is only text, such as a credit balance.
  var hasBar = true

  var note: String { [detail, resetText(resetsAt)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ") }
}

enum FetchError: Error, CustomStringConvertible {
  case noToken, expired, http(Int), badResponse, rpc(String)

  var description: String {
    switch self {
    case .noToken: "Not logged in"
    case .expired: "Token expired, run claude to refresh it"
    case .http(let status): "Usage request failed (HTTP \(status))"
    case .badResponse: "Unexpected usage response"
    case .rpc(let message): message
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

// launchd starts the agent with a minimal PATH, so look where the CLIs install.
let home = FileManager.default.homeDirectoryForCurrentUser
let cliPaths = [home.path + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]

func findCLI(_ name: String) -> String? {
  cliPaths.map { $0 + "/" + name }.first(where: FileManager.default.isExecutableFile)
}

func cliEnvironment() -> [String: String] {
  var env = ProcessInfo.processInfo.environment
  env["PATH"] = (cliPaths + [env["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
  return env
}

func recoverLogin(rejected: String?) async throws -> String {
  guard let cli = findCLI("claude") else { throw FetchError.expired }

  let process = Process()
  process.executableURL = URL(fileURLWithPath: cli)
  process.currentDirectoryURL = home.appendingPathComponent(".dotfiles")
  var env = cliEnvironment()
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
func fetchClaudeUsage(recover: Bool = false) async throws -> Data {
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

func parseClaudeLimits(_ data: Data) throws -> [Limit] {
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

// Tests point this at a fixture of the account/rateLimits/read result.
let codexUsageURL = ProcessInfo.processInfo.environment["CODEX_USAGE_URL"].flatMap(URL.init(string:))

/// The account/rateLimits/read result, which is also what the cache keeps.
func fetchCodexUsage() async throws -> Data {
  if let codexUsageURL { return try Data(contentsOf: codexUsageURL) }
  guard let cli = findCLI("codex") else { throw FetchError.noToken }
  let process = Process()
  process.executableURL = URL(fileURLWithPath: cli)
  process.arguments = ["app-server"]
  process.environment = cliEnvironment()
  let input = Pipe(), output = Pipe()
  process.standardInput = input
  process.standardOutput = output
  process.standardError = FileHandle.nullDevice
  try process.run()
  // A hung server would end the line stream only when it is stopped.
  let watchdog = Task { try? await Task.sleep(for: .seconds(30)); process.terminate() }
  defer {
    watchdog.cancel()
    if process.isRunning { process.terminate() }
    try? input.fileHandleForWriting.close()
  }
  func send(_ lines: String...) throws {
    try input.fileHandleForWriting.write(contentsOf: Data(lines.map { $0 + "\n" }.joined().utf8))
  }
  // A logged-out account fails the rate limit request too, so ask for the
  // limits only once account/read has shown a login.
  try send(#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"ai-usage","version":"1"}}}"#,
           #"{"method":"initialized"}"#,
           #"{"id":2,"method":"account/read","params":{"refreshToken":false}}"#)
  for try await line in output.fileHandleForReading.bytes.lines {
    guard let message = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
          let id = message["id"] as? Int
    else { continue }
    if let error = message["error"] as? [String: Any] {
      throw FetchError.rpc(error["message"] as? String ?? "Codex request failed")
    }
    let result = message["result"] as? [String: Any]
    if id == 2 {
      guard result?["account"] is [String: Any] else { throw FetchError.noToken }
      try send(#"{"id":3,"method":"account/rateLimits/read"}"#)
    }
    if id == 3, let result { return try JSONSerialization.data(withJSONObject: result) }
  }
  throw FetchError.badResponse
}

/// Each Codex limit has up to two windows (primary, secondary), each a row.
/// The plan-wide limit "codex" comes first, then model-scoped limits by id.
func parseCodexLimits(_ data: Data) throws -> [Limit] {
  guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
        let byID = json["rateLimitsByLimitId"] as? [String: [String: Any]]
          ?? (json["rateLimits"] as? [String: Any]).map({ ["codex": $0] })
  else { throw FetchError.badResponse }
  let ids = byID.keys.sorted { ($0 == "codex" ? "" : $0) < ($1 == "codex" ? "" : $1) }
  return ids.flatMap { id in
    let snapshot = byID[id] ?? [:]
    return ["primary", "secondary"].compactMap { key -> Limit? in
      guard let window = snapshot[key] as? [String: Any], let percent = window["usedPercent"] as? Double
      else { return nil }
      let minutes = window["windowDurationMins"] as? Double
      let span = switch minutes {
      case 300?: "Current session"
      case 10080?: "This week"
      case let minutes?: "\(Int(minutes / 60))-hour window"
      case nil: "Limit"
      }
      return Limit(kind: id == "codex" ? "codex" : "codex_scoped",
                   title: id == "codex" ? span : "\(snapshot["limitName"] as? String ?? id) · \(span)",
                   percent: percent,
                   resetsAt: (window["resetsAt"] as? Double).map(Date.init(timeIntervalSince1970:)),
                   length: minutes.map { $0 * 60 })
    } + [codexCredits(snapshot["credits"] as? [String: Any])].compactMap { $0 }
  }
}

/// The credits that pay for Codex use past the plan limits, as a text row.
/// Nil when the account has none. The balance has no limit, so no bar.
func codexCredits(_ credits: [String: Any]?) -> Limit? {
  let unlimited = credits?["unlimited"] as? Bool == true
  guard unlimited || credits?["hasCredits"] as? Bool == true else { return nil }
  let balance = credits?["balance"] as? String ?? "0"
  let amount = Double(balance).map { $0.formatted() } ?? balance
  return Limit(kind: "codex_credits", title: "Credits", percent: 0, resetsAt: nil,
               detail: unlimited ? "Unlimited" : "\(amount) credits", hasBar: false)
}

struct Provider {
  let name: String
  let fetch: (_ recover: Bool) async throws -> Data
  let parse: (Data) throws -> [Limit]
  /// The limit kinds whose highest percent fills the ring.
  let ringKinds: Set<String>

  var cacheURL: URL {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("ai-usage-\(name.lowercased()).json")
  }
}

let providers = [
  Provider(name: "Claude", fetch: { try await fetchClaudeUsage(recover: $0) }, parse: parseClaudeLimits,
           ringKinds: ["session", "weekly_all"]),
  Provider(name: "Codex", fetch: { _ in try await fetchCodexUsage() }, parse: parseCodexLimits,
           ringKinds: ["codex"]),
]

/// "at 2:00 PM", "tomorrow 2:00 PM", "Sunday 2:00 PM" or, past a week out, "Jan 1".
/// A weekly window that started today resets on today's weekday, so a full week
/// still gets the weekday form.
func when(_ date: Date) -> String {
  if date.timeIntervalSinceNow > 7 * 86400 { return date.formatted(.dateTime.month(.abbreviated).day()) }
  let time = date.formatted(date: .omitted, time: .shortened)
  if Calendar.current.isDateInToday(date) { return "at \(time)" }
  if Calendar.current.isDateInTomorrow(date) { return "tomorrow \(time)" }
  return "\(date.formatted(.dateTime.weekday(.wide))) \(time)"
}

func resetText(_ date: Date?) -> String {
  date.map { "Resets \(when($0))" } ?? ""
}

/// The limit's window: its start and length. Claude's response has no window
/// length: sessions are 5 hours, usage credits a calendar month and every other
/// limit is weekly.
func window(_ limit: Limit) -> (start: Date, length: TimeInterval)? {
  guard let resetsAt = limit.resetsAt else { return nil }
  let start = if let length = limit.length { resetsAt.addingTimeInterval(-length) } else {
    switch limit.kind {
  case "session": resetsAt.addingTimeInterval(-5 * 3600)
  case "credits": Calendar.current.date(byAdding: .month, value: -1, to: resetsAt) ?? resetsAt
  default: resetsAt.addingTimeInterval(-7 * 86400)
    }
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
/// runsOut is the share of the window, 0 to 1, at which it runs out.
/// Nil when there is nothing to project.
// ponytail: linear average over the whole window, noisy in its first hours.
func pace(_ limit: Limit, now: Date = Date()) -> (text: String, warning: Bool, runsOut: Double?)? {
  guard limit.percent < 100, let (start, length) = window(limit),
        let fraction = elapsedFraction(limit, now: now) else { return nil }
  let atReset = limit.percent / fraction
  guard atReset >= 100 else { return ("At this pace \(Int(atReset))% used at reset", false, nil) }
  let runsOutFraction = fraction * 100 / limit.percent
  let runsOut = start.addingTimeInterval(runsOutFraction * length)
  return ("At this pace it runs out \(when(runsOut))", true, runsOutFraction)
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

func drawRing(_ percent: Double?, in rect: NSRect) {
  let color = levelColor(percent)
  let lineWidth: CGFloat = 2.5
  let center = NSPoint(x: rect.midX, y: rect.midY)
  let radius = (rect.width - lineWidth) / 2 - 0.5
  let track = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
  track.lineWidth = lineWidth
  (percent == nil ? color : NSColor.tertiaryLabelColor).setStroke()
  track.stroke()
  guard let percent, percent > 0 else { return }
  let arc = NSBezierPath()
  arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - 360 * min(percent, 100) / 100, clockwise: true)
  arc.lineWidth = lineWidth
  color.setStroke()
  arc.stroke()
}

/// One 16 pt ring for each level, left to right.
func rings(_ levels: [Double?]) -> NSImage {
  let size: CGFloat = 16, gap: CGFloat = 4
  let width = size * CGFloat(levels.count) + gap * CGFloat(max(levels.count - 1, 0))
  return NSImage(size: NSSize(width: width, height: size), flipped: false) { _ in
    for (i, level) in levels.enumerated() {
      drawRing(level, in: NSRect(x: CGFloat(i) * (size + gap), y: 0, width: size, height: size))
    }
    return true
  }
}

/// A capsule-shaped bar, with a tick for how much of the window has passed:
/// a fill left of the tick is ahead of an even pace. An orange dashed tick
/// marks when the limit runs out at the pace so far, if that is before the reset. Drawn by hand because
/// NSLevelIndicator clips its top edge and squares its corners at this height.
/// The view is taller than the capsule so the tick can stand out above and below.
final class Bar: NSView {
  var percent = 0.0 { didSet { needsDisplay = true } }
  var elapsed: Double? { didSet { needsDisplay = true } }
  var runsOut: Double? { didSet { needsDisplay = true } }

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
    if let elapsed {
      NSColor.labelColor.setFill()
      NSRect(x: capsule.minX + capsule.width * elapsed - 1, y: bounds.minY, width: 2, height: bounds.height).fill()
    }
    guard let runsOut else { return }
    let x = capsule.minX + capsule.width * runsOut
    let dashes = NSBezierPath()
    dashes.move(to: NSPoint(x: x, y: bounds.minY))
    dashes.line(to: NSPoint(x: x, y: bounds.maxY))
    dashes.lineWidth = 2
    dashes.setLineDash([2, 1.5], count: 2, phase: 0)
    NSColor.systemOrange.setStroke()
    dashes.stroke()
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
    bar.isHidden = !limit.hasBar
    reset.isHidden = !limit.hasBar
    guard limit.hasBar else {
      used.stringValue = limit.note
      projection.isHidden = true
      setFrameSize(NSSize(width: 300, height: 26))
      return
    }
    used.stringValue = "\(Int(limit.percent))% used"
    bar.percent = limit.percent
    bar.elapsed = elapsedFraction(limit)
    reset.stringValue = limit.note
    let projected = pace(limit)
    bar.runsOut = projected?.runsOut
    projection.stringValue = projected?.text ?? ""
    projection.textColor = projected?.warning == true ? .systemOrange : .secondaryLabelColor
    projection.isHidden = projected == nil
    setFrameSize(NSSize(width: 300, height: projected == nil ? 60 : 76))
  }
}

/// One tool's part of the menu: a header, a status line and a row per limit.
/// The whole section hides while the tool has no login.
@MainActor
final class Section {
  let provider: Provider
  private let menu: NSMenu
  private let header: NSMenuItem
  private let statusLine = NSMenuItem()
  private var rows: [LimitRow] = []
  private var shown = 0
  private var fetching = false
  private var lastRequest = Date.distantPast
  private var nextRecovery = Date.distantPast
  private(set) var loggedIn = false
  private(set) var level: Double?
  var onChange: () -> Void = {}

  init(_ provider: Provider, in menu: NSMenu, before anchor: NSMenuItem) {
    self.provider = provider
    self.menu = menu
    header = .sectionHeader(title: provider.name)
    statusLine.isEnabled = false
    statusLine.title = "Loading…"
    let index = menu.index(of: anchor)
    menu.insertItem(header, at: index)
    menu.insertItem(statusLine, at: index + 1)
    // The cache shows the last good result at once after a restart, and its
    // age counts against the request throttle, so restarts cause no 429.
    if let data = try? Data(contentsOf: provider.cacheURL), let limits = try? provider.parse(data),
       let saved = try? provider.cacheURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
      show(limits, updated: saved)
      lastRequest = saved
    }
    layout()
  }

  /// The Claude endpoint answers 429 to a burst of requests, such as a menu
  /// opened several times in a row, so automatic refreshes wait 60 s after the
  /// last request. Refresh from the menu (force) does not.
  func refresh(force: Bool = false) {
    guard !fetching, force || Date().timeIntervalSince(lastRequest) >= 60 else { return }
    fetching = true
    lastRequest = Date()
    Task {
      defer {
        fetching = false
        layout()
        onChange()
      }
      do {
        let data = try await provider.fetch(Date() >= nextRecovery)
        nextRecovery = .distantPast
        show(try provider.parse(data), updated: Date())
        try? data.write(to: provider.cacheURL, options: .atomic)
      } catch FetchError.noToken {
        loggedIn = false
      } catch {
        // Keep polling for a manual login during the automatic startup cooldown.
        if case .expired = error as? FetchError, Date() >= nextRecovery {
          nextRecovery = Date().addingTimeInterval(30 * 60)
        }
        log("\(provider.name): \(error)")
        loggedIn = true
        statusLine.title = "\(error)"
      }
    }
  }

  private func show(_ limits: [Limit], updated: Date) {
    loggedIn = true
    level = limits.filter { provider.ringKinds.contains($0.kind) }.map(\.percent).max()
    let day: Date.FormatStyle.DateStyle = Calendar.current.isDateInToday(updated) ? .omitted : .abbreviated
    statusLine.title = "Updated \(updated.formatted(date: day, time: .shortened))"
    while rows.count < limits.count {
      let row = LimitRow()
      let rowItem = NSMenuItem()
      rowItem.view = row
      let last = rows.last?.enclosingMenuItem ?? statusLine
      menu.insertItem(rowItem, at: menu.index(of: last) + 1)
      rows.append(row)
    }
    shown = limits.count
    for (row, limit) in zip(rows, limits) { row.show(limit) }
  }

  private func layout() {
    header.isHidden = !loggedIn
    statusLine.isHidden = !loggedIn
    for (i, row) in rows.enumerated() { row.enclosingMenuItem?.isHidden = !loggedIn || i >= shown }
  }
}

@MainActor
final class StatusController: NSObject, NSMenuDelegate {
  private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
  private let menu = NSMenu()
  private let noLogin = NSMenuItem(title: "No Claude Code or Codex login", action: nil, keyEquivalent: "")
  private let refreshItem = NSMenuItem(title: "Refresh", action: #selector(refreshNow), keyEquivalent: "r")
  private var sections: [Section] = []

  override init() {
    super.init()
    menu.delegate = self
    menu.autoenablesItems = false
    noLogin.isEnabled = false
    menu.addItem(noLogin)
    menu.addItem(.separator())
    refreshItem.target = self
    menu.addItem(refreshItem)
    item.menu = menu
    sections = providers.map { Section($0, in: menu, before: noLogin) }
    for section in sections { section.onChange = { [weak self] in self?.update() } }
    update()
    let timer = Timer(timeInterval: 300, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.refresh() }
    }
    timer.tolerance = 30
    RunLoop.main.add(timer, forMode: .common)
    refresh()
  }

  nonisolated func menuWillOpen(_ menu: NSMenu) {
    MainActor.assumeIsolated { refresh() }
  }

  @objc private func refreshNow() { refresh(force: true) }

  func refresh(force: Bool = false) {
    for section in sections { section.refresh(force: force) }
  }

  private func update() {
    let active = sections.filter(\.loggedIn)
    noLogin.isHidden = !active.isEmpty
    item.button?.image = rings(active.isEmpty ? [nil] : active.map(\.level))
  }
}

// MARK: Main

// A Codex app-server that exits early must not take this process down with it.
signal(SIGPIPE, SIG_IGN)

if let flag = CommandLine.arguments.firstIndex(of: "--print") {
  let names = CommandLine.arguments.dropFirst(flag + 1).map { $0.lowercased() }
  let selected = providers.filter { names.isEmpty || names.contains($0.name.lowercased()) }
  Task {
    var failed = false
    for provider in selected {
      print(provider.name)
      do {
        for limit in try provider.parse(try await provider.fetch(false)) {
          guard limit.hasBar else {
            print("\(limit.title): \(limit.note)")
            continue
          }
          let projected = pace(limit).map { ". \($0.text)" } ?? ""
          print("\(limit.title): \(Int(limit.percent))% used. \(limit.note)\(projected)")
        }
      } catch FetchError.noToken {
        print(FetchError.noToken)
      } catch {
        print(error)
        failed = true
      }
    }
    exit(failed ? 1 : 0)
  }
  dispatchMain()
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = MainActor.assumeIsolated { StatusController() }
signal(SIGINT) { _ in exit(0) }
signal(SIGTERM) { _ in exit(0) }
app.run()
