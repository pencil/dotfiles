// scarlett-mic: a clean virtual microphone from a Focusrite Scarlett Solo 4th Gen,
// with a menu bar item to watch it and to pause it.
//
// The Scarlett exposes four input channels to macOS: Input 1, Input 2 and a
// stereo Loopback pair that mirrors whatever the Mac plays through the
// interface. Apps that mix every input channel feed the far end of a call back
// to itself. Neither Focusrite Control 2 nor Audio MIDI Setup can hide the
// Loopback pair, so this tool copies Input 1 alone into a virtual cable device
// (VB-Cable), which apps then select as the microphone.
//
// Why an aggregate device: both devices join a private aggregate with the
// Scarlett as clock master and drift compensation on the cable. One IO callback
// then sees the input and output buffers in lock step, so there is no ring
// buffer, no latency creep, and the HAL absorbs clock drift between the two.
//
// Why the modern IOProcID API: Chrome restarts both devices when a call's audio
// pipeline starts (its echo-cancellation unit binds microphone and default
// output together). IOProcIDs survive that restart. The legacy function-pointer
// API used by sox and LadioCast does not, which is why those die mid-call.
//
// Why the duck check: macOS voice processing (VoiceProcessingIO, which Firefox,
// Safari and many call apps use for echo cancellation) ducks the call's output
// device, here the Scarlett, by about 30 dB, and that includes everyone reading
// its input. Firefox releases the duck right away and other apps when they
// stop, but a reader that was already running can miss the release and stay
// 30 dB down until it is rebuilt, so the call hears the voice that quiet.
// Readers started later are unaffected, so the forwarder briefly opens a fresh
// one every few seconds and rebuilds its IO when its own input is far quieter.
//
// Why the sleep handling: the Scarlett sits behind USB hubs, and Power Nap
// wakes the Mac in the dark every few minutes. An IO start that reaches the
// USB audio driver before the bus is up (usbaudiod logs "Unable to enqueue IO",
// 0xe00002f0) can leave the Scarlett's stream broken until the device
// re-enumerates: every start by any app then fails with error 35 while
// coreaudiod loops on config changes. So all IO stops before the system
// sleeps and starts again only after a full wake; dark wakes post no
// NSWorkspace wake notification, so they never touch the devices. A wake that
// falls back to a dark wake (a notification wake lights the screen for two
// seconds) posts did-wake but no will-sleep, so every check also reads the
// kernel's power capabilities, which lack audio in a dark wake.
//
// The menu bar icon is outline while quiet, filled while Input 1 carries voice,
// slashed while paused, and badged when a device is missing. Its menu shows
// input meters, the latest duck check, and IO and restart stats. Pause writes
// silence to the cable and is never remembered across a relaunch. There is no
// Quit: launchd keeps the process alive, and ./dotfiles reloads it.
//
// Check: with this running, speech must register on the cable's input:
//   ffmpeg -f avfoundation -i ":VB-Cable" -t 5 -af astats -f null -
import AppKit
import CoreAudio
import IOKit.pwr_mgt
import Synchronization

// MARK: CoreAudio helpers

func log(_ message: String) {
  let f = DateFormatter()
  f.dateFormat = "yyyy-MM-dd HH:mm:ss"
  print("\(f.string(from: Date())) \(message)")
  fflush(stdout)
}

/// Shows a macOS notification through osascript, because an executable
/// outside an app bundle cannot use UNUserNotificationCenter.
func notify(_ message: String) {
  let script = Process()
  script.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
  script.arguments = ["-e", "on run argv", "-e", "display notification (item 1 of argv) with title \"scarlett-mic\"",
                      "-e", "end run", message]
  do { try script.run() } catch { log("notification failed: \(error)") }
}

/// The kernel's power root. It rewrites its "System Capabilities" property
/// (named in xnu's IOPMrootDomain.cpp, not in the SDK) after every wake and
/// every switch between a full and a dark wake.
let powerRoot = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))

/// False in a dark wake, which runs without the audio capability. True when
/// the property cannot be read, so a change in macOS cannot stop forwarding.
func systemHasAudio() -> Bool {
  guard let property = IORegistryEntryCreateCFProperty(powerRoot, "System Capabilities" as CFString, kCFAllocatorDefault, 0),
        let capabilities = property.takeRetainedValue() as? NSNumber else { return true }
  return capabilities.intValue & Int(kIOPMSystemCapabilityAudio) != 0
}

func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
  AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
  var a = address(selector)
  var value: Unmanaged<CFString>?
  var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
  guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value) == noErr, let value else { return "" }
  return value.takeRetainedValue() as String
}

func value<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, default fallback: T) -> T {
  var a = address(selector, scope)
  var result = fallback
  var size = UInt32(MemoryLayout<T>.size)
  return AudioObjectGetPropertyData(object, &a, 0, nil, &size, &result) == noErr ? result : fallback
}

func objectIDs(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
  var a = address(selector, scope)
  var size: UInt32 = 0
  guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size) == noErr else { return [] }
  var value = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
  guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value) == noErr else { return [] }
  return value
}

func device(named prefix: String) -> AudioObjectID? {
  objectIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
    .first { string($0, kAudioObjectPropertyName).hasPrefix(prefix) }
}

// MARK: Forwarder

/// Routes channel 1 of the input device into every channel of the output
/// device through a private aggregate device. All methods run on the main
/// thread; the IO callback shares state with it only through atomics.
final class Forwarder {
  static let supervisorInterval: TimeInterval = 5
  /// Two supervisor periods without a callback, so one late tick cannot trigger it.
  static let stallTimeout: TimeInterval = 10
  /// USB devices behind a hub can re-enumerate right after a wake.
  static let wakeSettleDelay: TimeInterval = 5

  let inputPrefix: String
  let outputPrefix: String
  private(set) var running = false {
    didSet {
      if running != oldValue { onRunningChanged?(running) }
    }
  }
  var onRunningChanged: ((Bool) -> Void)?
  private(set) var inputName = ""
  private(set) var outputName = ""
  let paused = Atomic<Bool>(false)
  private let callbacks = Atomic<Int>(0)
  /// Bit pattern of the largest |sample| on channel 1 since the last readPeak().
  /// Non-negative floats order like their bit patterns, so an integer max works.
  private let peakBits = Atomic<UInt32>(0)
  /// Channel 1 peaks of the forwarder and of the fresh reference reader over
  /// one duck check window, in the same bit-pattern form.
  private let windowPeakBits = Atomic<UInt32>(0)
  private let referencePeakBits = Atomic<UInt32>(0)
  /// Sum of squared channel 1 samples in fixed point (2^40 per unit), and the
  /// number of frames summed, since the last readRMS().
  private let squareSum = Atomic<UInt64>(0)
  private let squareFrames = Atomic<Int>(0)
  private var reference: AudioDeviceIOProcID?
  private var referenceDevice: AudioObjectID = 0
  private var duckChecks = 0
  private var aggregate: AudioObjectID = 0
  private var ioProc: AudioDeviceIOProcID?
  /// The callback count at the last time it was seen to advance, and when.
  private var progressCount = 0
  private var progressAt = Date()
  private var lastSupervisedAt = Date.distantPast
  private var announcedWait = false
  /// Failed starts and stalls since IO last made progress.
  private var failures = 0
  private var nextStartAttempt = Date.distantPast
  /// True from the system's will-sleep, or from a dark wake seen without one,
  /// until the next full wake.
  private(set) var asleep = false
  /// True once retries have failed long enough that only re-enumerating the
  /// device is likely to help.
  private(set) var wedged = false
  var onWedged: (() -> Void)?
  private(set) var missingDeviceNames: [String] = []
  /// Why the forwarder last stopped, so the next successful start counts as a
  /// restart for the menu; nil for the first start.
  private var pendingReason: String?

  // Stats for the menu.
  private(set) var startedAt = Date()
  private(set) var callbacksAtStart = 0
  private(set) var formatLines: [String] = []
  private(set) var restarts = 0
  private(set) var lastRestart = ""
  private(set) var overloads = 0
  private(set) var lastCheck: (ours: Float, fresh: Float)?
  var callbackCount: Int { callbacks.load(ordering: .relaxed) }

  init(inputPrefix: String, outputPrefix: String) {
    self.inputPrefix = inputPrefix
    self.outputPrefix = outputPrefix
  }

  func readPeak() -> Float { Float(bitPattern: peakBits.exchange(0, ordering: .relaxed)) }

  func readRMS() -> Float {
    let frames = squareFrames.exchange(0, ordering: .relaxed)
    let sum = squareSum.exchange(0, ordering: .relaxed)
    return frames > 0 ? Float((Double(sum) / 0x1p40 / Double(frames)).squareRoot()) : 0
  }

  /// Starts when waiting, both devices exist and the retry delay has passed;
  /// stops when a device vanished. Does nothing outside a full wake.
  /// `checkStall` is only true from the periodic supervisor timer, whose
  /// spacing tells a stall apart from a suspended process.
  func tick(checkStall: Bool) {
    guard awake() else { return }
    missingDeviceNames = [inputPrefix, outputPrefix].filter { device(named: $0) == nil }
    if !missingDeviceNames.isEmpty {
      // Re-enumeration is what clears a broken USB stream, so a device that
      // comes back starts at once instead of waiting out the old backoff.
      clearFailures()
      if running {
        pendingReason = "device"
        stop()
      }
      if !announcedWait {
        log("missing \(missingDeviceNames.joined(separator: " and "))")
        announcedWait = true
      }
    } else if running {
      if checkStall { checkProgress() }
    } else if Date() >= nextStartAttempt {
      _ = start()
    }
  }

  /// Restarts the IO after `stallTimeout` without a callback. Timers do not
  /// fire while the process is suspended, as in system sleep, so a late tick
  /// says nothing about the IO and only begins a fresh window.
  private func checkProgress() {
    let now = Date()
    let count = callbacks.load(ordering: .relaxed)
    let late = now.timeIntervalSince(lastSupervisedAt) > 2 * Self.supervisorInterval
    lastSupervisedAt = now
    if count != progressCount {
      if failures > 0 {
        log("IO running")
        clearFailures()
      }
      progressCount = count
      progressAt = now
      return
    }
    if late {
      progressAt = now
      return
    }
    guard now.timeIntervalSince(progressAt) >= Self.stallTimeout else { return }
    log("IO stalled for \(Int(now.timeIntervalSince(progressAt))) s")
    pendingReason = "stall"
    stop()
    recordFailure()
  }

  /// Spaces out the next start after a failed start or a stall. Each attempt
  /// on a broken stream costs coreaudiod a config change, so after the last
  /// step the stream counts as wedged and retries drop to every five minutes.
  private func recordFailure() {
    failures += 1
    let delays: [TimeInterval] = [5, 15, 30, 60]
    let delay = failures <= delays.count ? delays[failures - 1] : 300
    if failures == delays.count + 1 {
      wedged = true
      log("\(failures) failed attempts in a row; \(inputPrefix) likely needs a replug")
      onWedged?()
    }
    nextStartAttempt = Date().addingTimeInterval(delay)
    log("retrying in \(Int(delay)) s")
  }

  private func clearFailures() {
    failures = 0
    wedged = false
    nextStartAttempt = .distantPast
  }

  /// Stops all IO so the USB stream is idle while the system sleeps, and holds
  /// off until `systemDidWake()`. The system delays sleep for a limited time
  /// while a will-sleep observer runs.
  func systemWillSleep() {
    guard !asleep else { return }
    asleep = true
    log("system will sleep, stopping IO")
    pendingReason = nil
    stop()
  }

  /// False while the system sleeps or is in a dark wake. A dark wake reached
  /// without a will-sleep leaves the devices as they are until the next full
  /// wake, because a stop or start on the Scarlett before then can break it.
  private func awake() -> Bool {
    guard !asleep else { return false }
    guard systemHasAudio() else {
      asleep = true
      log("dark wake without a sleep notice; waiting for a full wake")
      return false
    }
    return true
  }

  /// Called on a full wake only; dark wakes post no wake notification.
  func systemDidWake() {
    guard asleep else { return }
    asleep = false
    clearFailures()
    nextStartAttempt = Date().addingTimeInterval(Self.wakeSettleDelay)
    log("system woke, starting in \(Int(Self.wakeSettleDelay)) s")
  }

  private func start() -> Bool {
    var succeeded = false
    // Success clears nothing here: a start can succeed and still deliver no
    // callbacks, so only progress seen by checkProgress() ends the backoff.
    defer { if !succeeded { recordFailure() } }
    guard let inputDevice = device(named: inputPrefix), let outputDevice = device(named: outputPrefix) else { return false }
    inputName = string(inputDevice, kAudioObjectPropertyName)
    outputName = string(outputDevice, kAudioObjectPropertyName)
    let inputUID = string(inputDevice, kAudioDevicePropertyDeviceUID)
    let outputUID = string(outputDevice, kAudioDevicePropertyDeviceUID)
    let composition: [String: Any] = [
      // A unique UID per attempt, so an aggregate that failed to be destroyed
      // cannot block the creation of its replacement.
      kAudioAggregateDeviceUIDKey as String: "com.local.scarlett-mic.\(UUID().uuidString)",
      kAudioAggregateDeviceNameKey as String: "scarlett-mic",
      kAudioAggregateDeviceIsPrivateKey as String: 1,
      kAudioAggregateDeviceMainSubDeviceKey as String: inputUID,
      kAudioAggregateDeviceSubDeviceListKey as String: [
        [kAudioSubDeviceUIDKey as String: inputUID],
        [kAudioSubDeviceUIDKey as String: outputUID, kAudioSubDeviceDriftCompensationKey as String: 1],
      ],
    ]
    var agg: AudioObjectID = 0
    var status = AudioHardwareCreateAggregateDevice(composition as CFDictionary, &agg)
    guard status == noErr else {
      log("aggregate device creation failed: \(status)")
      return false
    }
    // The callback receives one buffer per aggregate stream, in the aggregate's
    // own stream order. That order does not always follow the sub-device list
    // and can change when a device re-enumerates, so the sub-device list cannot
    // be used to place the buffers. Identify the Scarlett's input buffer by its
    // channel count, which is unique among the members, and place the cable's
    // output buffer by the matching sub-device position. Reading the wrong input
    // buffer binds the callback to the cable's own input, a silent loop.
    func streamChannels(_ stream: AudioObjectID) -> Int {
      var a = address(kAudioStreamPropertyVirtualFormat)
      var format = AudioStreamBasicDescription()
      var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
      guard AudioObjectGetPropertyData(stream, &a, 0, nil, &size, &format) == noErr else { return -1 }
      return Int(format.mChannelsPerFrame)
    }
    let inStreams = objectIDs(agg, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)
    let outStreams = objectIDs(agg, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
    let inChannels = inStreams.map(streamChannels)
    let outChannels = outStreams.map(streamChannels)
    let scarlettChannels = objectIDs(inputDevice, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)
      .map(streamChannels).reduce(0, +)
    log("aggregate input buffers \(inChannels), output buffers \(outChannels); \(inputName) has \(scarlettChannels) input channels")
    // Each member contributes one stream per scope, in the same member order for
    // both scopes, so the Scarlett's output buffer sits at its input position and
    // the cable's output buffer is the other one.
    guard inStreams.count == 2, outStreams.count == 2,
          let inputIndex = inChannels.firstIndex(of: scarlettChannels),
          inChannels.filter({ $0 == scarlettChannels }).count == 1 else {
      log("could not identify the \(inputName) input buffer; retrying")
      AudioHardwareDestroyAggregateDevice(agg)
      return false
    }
    let outputIndex = 1 - inputIndex

    var proc: AudioDeviceIOProcID?
    status = AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { _, inputData, _, outputData, _ in
      self.callbacks.add(1, ordering: .relaxed)
      let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
      let outputs = UnsafeMutableAudioBufferListPointer(outputData)
      // Silence every output stream, including the Scarlett's own, which the HAL
      // mixes with other apps; then write Input 1 into the cable alone.
      for buffer in outputs {
        if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
      }
      // Identify the buffers on every cycle rather than trusting the indexes
      // found at start, so a changed stream order can never leave us reading
      // the cable's own input. The Scarlett is the input buffer whose channel
      // count is unique among the members; the cable's output is the member
      // counterpart of the other input.
      guard inputs.count == 2, outputs.count == 2 else { return }
      let scarIn = Int(inputs[0].mNumberChannels) == scarlettChannels ? 0 : 1
      let cableOut = 1 - scarIn
      guard Int(inputs[scarIn].mNumberChannels) == scarlettChannels,
            let source = inputs[scarIn].mData, let destination = outputs[cableOut].mData else { return }
      let inChannels = Int(inputs[scarIn].mNumberChannels)
      let outChannels = Int(outputs[cableOut].mNumberChannels)
      let frames = min(Int(inputs[scarIn].mDataByteSize) / 4 / inChannels,
                       Int(outputs[cableOut].mDataByteSize) / 4 / outChannels)
      let src = source.assumingMemoryBound(to: Float.self)
      let dst = destination.assumingMemoryBound(to: Float.self)
      let mute = self.paused.load(ordering: .relaxed)
      var peak: Float = 0
      var squares: Float = 0
      for frame in 0..<frames {
        let sample = src[frame * inChannels]
        peak = max(peak, abs(sample))
        squares += sample * sample
        if !mute {
          for channel in 0..<outChannels { dst[frame * outChannels + channel] = sample }
        }
      }
      self.peakBits.max(peak.bitPattern, ordering: .relaxed)
      self.windowPeakBits.max(peak.bitPattern, ordering: .relaxed)
      self.squareSum.add(UInt64(Double(squares) * 0x1p40), ordering: .relaxed)
      self.squareFrames.add(frames, ordering: .relaxed)
    }
    guard status == noErr, let proc else {
      log("IOProc creation failed: \(status)")
      AudioHardwareDestroyAggregateDevice(agg)
      return false
    }
    status = AudioDeviceStart(agg, proc)
    guard status == noErr else {
      log("IO start failed: \(status)")
      AudioDeviceDestroyIOProcID(agg, proc)
      AudioHardwareDestroyAggregateDevice(agg)
      return false
    }
    aggregate = agg
    ioProc = proc
    announcedWait = false
    progressCount = callbacks.load(ordering: .relaxed)
    progressAt = Date()

    // The listener is destroyed with the aggregate.
    var overload = address(kAudioDeviceProcessorOverload)
    AudioObjectAddPropertyListenerBlock(agg, &overload, DispatchQueue.main) { _, _ in self.overloads += 1 }
    let rate = value(agg, kAudioDevicePropertyNominalSampleRate, default: Float64(0))
    let bufferFrames = value(agg, kAudioDevicePropertyBufferFrameSize, default: UInt32(0))
    func latency(_ scope: AudioObjectPropertyScope) -> Double {
      let frames = value(agg, kAudioDevicePropertyLatency, scope, default: UInt32(0))
        + value(agg, kAudioDevicePropertySafetyOffset, scope, default: UInt32(0))
      return rate > 0 ? Double(frames) / rate * 1000 : 0
    }
    formatLines = [
      String(format: "%g kHz · buffer %u frames (%.1f ms)", rate / 1000, bufferFrames, rate > 0 ? Double(bufferFrames) / rate * 1000 : 0),
      String(format: "Latency in %.1f / out %.1f ms · %d → %d ch",
             latency(kAudioObjectPropertyScopeInput), latency(kAudioObjectPropertyScopeOutput), scarlettChannels, outChannels[outputIndex]),
    ]
    startedAt = Date()
    callbacksAtStart = progressCount
    if let reason = pendingReason {
      let clock = DateFormatter()
      clock.dateFormat = "HH:mm"
      restarts += 1
      lastRestart = "\(reason) at \(clock.string(from: startedAt))"
      pendingReason = nil
    }
    log("routing \(inputName) channel 1 (input buffer \(inputIndex)) -> \(outputName) (output buffer \(outputIndex))")
    running = true
    succeeded = true
    return true
  }

  private func stop() {
    guard running else { return }
    stopReference()
    if let proc = ioProc {
      AudioDeviceStop(aggregate, proc)
      AudioDeviceDestroyIOProcID(aggregate, proc)
    }
    let status = AudioHardwareDestroyAggregateDevice(aggregate)
    if status != noErr { log("aggregate device destroy failed: \(status)") }
    ioProc = nil
    aggregate = 0
    running = false
  }

  /// Runs once a second. Every fifth tick it opens a fresh reader on the input
  /// device, and on the next tick compares the two channel 1 peaks over that
  /// second. A stuck duck reads about 30 dB down, normal jitter within 15 dB,
  /// so it restarts below a tenth (-20 dB). Room noise alone peaks well above
  /// the -60 dBFS floor, so this also works between words.
  func checkDuck() {
    guard running, awake() else { return }
    duckChecks += 1
    if reference != nil {
      stopReference()
      let fresh = Float(bitPattern: referencePeakBits.load(ordering: .relaxed))
      let ours = Float(bitPattern: windowPeakBits.load(ordering: .relaxed))
      lastCheck = (ours, fresh)
      guard fresh > 1e-3, ours < fresh / 10 else { return }
      log(String(format: "input ducked (%.0f dBFS, a fresh reader gets %.0f dBFS), restarting", 20 * log10(ours), 20 * log10(fresh)))
      restart("duck")
    } else if duckChecks % 5 == 0, let device = device(named: inputPrefix) {
      windowPeakBits.store(0, ordering: .relaxed)
      referencePeakBits.store(0, ordering: .relaxed)
      var proc: AudioDeviceIOProcID?
      let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, inputData, _, _, _ in
        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        guard let first = inputs.first, let data = first.mData, first.mNumberChannels > 0 else { return }
        let samples = data.assumingMemoryBound(to: Float.self)
        var peak: Float = 0
        for i in stride(from: 0, to: Int(first.mDataByteSize) / 4, by: Int(first.mNumberChannels)) { peak = max(peak, abs(samples[i])) }
        self.referencePeakBits.max(peak.bitPattern, ordering: .relaxed)
      }
      guard status == noErr, let proc else { return }
      guard AudioDeviceStart(device, proc) == noErr else {
        AudioDeviceDestroyIOProcID(device, proc)
        return
      }
      reference = proc
      referenceDevice = device
    }
  }

  private func stopReference() {
    guard let proc = reference else { return }
    AudioDeviceStop(referenceDevice, proc)
    AudioDeviceDestroyIOProcID(referenceDevice, proc)
    reference = nil
  }

  /// Tears the aggregate down and builds it fresh, rediscovering the buffer
  /// layout. The menu's Restart item uses this to recover at once instead of
  /// waiting for the stall timer.
  func restart(_ reason: String) {
    pendingReason = reason
    stop()
    _ = start()
  }
}

// MARK: Menu bar

func dB(_ amplitude: Float) -> Float { amplitude > 0 ? 20 * log10(amplitude) : -.infinity }

func dBText(_ level: Float) -> String { level.isFinite ? String(format: "%6.1f dBFS", max(level, -99.9)) : "    silent" }

/// A menu row with a fixed-width name, a bar over -60...0 dBFS that turns
/// yellow above -12 and red above -6, and a fixed-width value, so nothing
/// shifts sideways as the numbers change.
final class MeterRow: NSView {
  static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
  private let bar = NSLevelIndicator(frame: NSRect(x: 76, y: 5, width: 160, height: 12))
  private let value = NSTextField(labelWithString: "")

  init(_ name: String) {
    super.init(frame: NSRect(x: 0, y: 0, width: 340, height: 22))
    let label = NSTextField(labelWithString: name)
    label.frame = NSRect(x: 18, y: 3, width: 56, height: 16)
    value.frame = NSRect(x: 242, y: 3, width: 90, height: 16)
    for field in [label, value] {
      field.font = Self.font
      field.textColor = .secondaryLabelColor
      addSubview(field)
    }
    bar.levelIndicatorStyle = .continuousCapacity
    bar.minValue = 0
    bar.maxValue = 60
    bar.warningValue = 48
    bar.criticalValue = 54
    addSubview(bar)
  }

  required init?(coder: NSCoder) { fatalError("not used") }

  func show(_ level: Float) {
    bar.doubleValue = level.isFinite ? Double(min(max(level + 60, 0), 60)) : 0
    value.stringValue = dBText(level)
  }
}

final class StatusController: NSObject {
  private let forwarder: Forwarder
  private var meter: Timer?
  private var meterRate = 0
  private var statusImages: [String: NSImage] = [:]
  private var currentSymbol: String?
  private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  private let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
  private let peakRow = MeterRow("Peak")
  private let holdRow = MeterRow("Hold")
  private let rmsRow = MeterRow("RMS")
  private let checkLine = NSMenuItem()
  private let oursRow = MeterRow("Ours")
  private let freshRow = MeterRow("Fresh")
  private let uptimeLine = NSMenuItem()
  private let restartsLine = NSMenuItem()
  private let formatLine = NSMenuItem()
  private let latencyLine = NSMenuItem()
  private let callbacksLine = NSMenuItem()
  private var statsItems: [NSMenuItem] = []
  private let pauseItem = NSMenuItem(title: "Pause", action: #selector(togglePause), keyEquivalent: "")
  private let restartItem = NSMenuItem(title: "Restart", action: #selector(restartForwarding), keyEquivalent: "")
  private var loudUntil = Date.distantPast
  // Meter ballistics: the shown peak rises at once and falls at 60 dB/s, RMS
  // is a 100 ms average, and the hold keeps the highest peak for 3 s.
  private var shownPeak = -Float.infinity
  private var meanSquare: Float = 0
  private var hold = -Float.infinity
  private var holdUntil = Date.distantPast
  private var lastTick = Date()
  private var menuOpen = false
  private var callbackRate = 0.0
  private var rateSample = (count: 0, at: Date())

  init(forwarder: Forwarder) {
    self.forwarder = forwarder
    super.init()
    let menu = NSMenu()
    menu.autoenablesItems = false
    menu.delegate = self
    statusLine.isEnabled = false
    pauseItem.target = self
    restartItem.target = self
    func row(_ view: NSView) -> NSMenuItem {
      let item = NSMenuItem()
      item.view = view
      return item
    }
    statsItems = [
      .separator(), row(peakRow), row(holdRow), row(rmsRow),
      .separator(), checkLine, row(oursRow), row(freshRow),
      .separator(), uptimeLine, restartsLine, formatLine, latencyLine, callbacksLine,
    ]
    menu.addItem(statusLine)
    for stat in statsItems {
      stat.isEnabled = false
      menu.addItem(stat)
    }
    menu.addItem(.separator())
    menu.addItem(pauseItem)
    menu.addItem(restartItem)
    item.menu = menu
    refresh()
  }

  private func show(_ item: NSMenuItem, _ text: String) {
    item.attributedTitle = NSAttributedString(string: text, attributes: [.font: MeterRow.font, .foregroundColor: NSColor.secondaryLabelColor])
  }

  private func duration(_ interval: TimeInterval) -> String {
    let s = Int(interval)
    if s >= 3600 { return String(format: "%dh %02dm", s / 3600, s / 60 % 60) }
    if s >= 60 { return String(format: "%dm %02ds", s / 60, s % 60) }
    return "\(s)s"
  }

  @objc private func togglePause() {
    let now = forwarder.paused.load(ordering: .relaxed)
    forwarder.paused.store(!now, ordering: .relaxed)
    log(now ? "resumed" : "paused")
    refresh()
  }

  @objc private func restartForwarding() {
    log("restart requested")
    forwarder.restart("manual")
    refresh()
  }

  func forwardingStateDidChange(_ running: Bool) {
    syncMeterTimer(running: running)
    refresh()
  }

  private func syncMeterTimer(running: Bool? = nil) {
    guard running ?? forwarder.running else {
      meter?.invalidate()
      meter = nil
      meterRate = 0
      return
    }
    let rate = menuOpen ? 30 : 5
    guard meter == nil || meterRate != rate else { return }
    meter?.invalidate()
    let timer = Timer(timeInterval: 1.0 / Double(rate), repeats: true) { [weak self] _ in self?.refresh() }
    timer.tolerance = timer.timeInterval / 10
    meter = timer
    meterRate = rate
    RunLoop.main.add(timer, forMode: .common)
  }

  private func statusImage(named symbol: String) -> NSImage? {
    if let image = statusImages[symbol] { return image }
    let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Microphone status")
    statusImages[symbol] = image
    return image
  }

  /// Runs at 30 Hz while the menu is open for smooth meters, and 5 Hz while
  /// closed so the speaking indicator stays responsive without continuously
  /// driving AppKit at display-like rates.
  func refresh() {
    let now = Date()
    let dt = Float(min(now.timeIntervalSince(lastTick), 0.5))
    lastTick = now
    let dBFS = dB(forwarder.readPeak())
    // Room noise peaks around -35 dBFS; speech sits well above -25.
    if dBFS > -25 { loudUntil = now.addingTimeInterval(0.3) }
    shownPeak = max(dBFS, shownPeak - 60 * dt)
    let rms = forwarder.readRMS()
    meanSquare += (rms * rms - meanSquare) * min(1, dt / 0.1)
    if dBFS >= hold || now > holdUntil {
      hold = dBFS
      holdUntil = now.addingTimeInterval(3)
    }
    let count = forwarder.callbackCount
    let elapsed = now.timeIntervalSince(rateSample.at)
    if elapsed >= 1 {
      callbackRate = Double(count - rateSample.count) / elapsed
      rateSample = (count, now)
    }

    let paused = forwarder.paused.load(ordering: .relaxed)
    let symbol: String
    let text: String
    if !forwarder.running {
      symbol = "mic.badge.xmark"
      if !forwarder.missingDeviceNames.isEmpty {
        text = "Missing \(forwarder.missingDeviceNames.joined(separator: " and "))"
      } else if forwarder.wedged {
        text = "\(forwarder.inputPrefix) is not streaming; replug it"
      } else {
        text = "Unable to start forwarding"
      }
    } else if paused {
      symbol = "mic.slash.fill"
      text = "Paused"
    } else {
      symbol = now < loudUntil ? "mic.fill" : "mic"
      text = "\(forwarder.inputName) channel 1 → \(forwarder.outputName)"
    }
    if currentSymbol != symbol {
      currentSymbol = symbol
      item.button?.image = statusImage(named: symbol)
    }
    guard menuOpen else { return }

    statusLine.title = text
    pauseItem.title = paused ? "Resume" : "Pause"
    pauseItem.isEnabled = forwarder.running
    for stat in statsItems { stat.isHidden = !forwarder.running }
    peakRow.show(shownPeak)
    holdRow.show(hold)
    rmsRow.show(dB(meanSquare.squareRoot()))
    if let check = forwarder.lastCheck {
      let ours = dB(check.ours), fresh = dB(check.fresh)
      show(checkLine, ours.isFinite && fresh.isFinite
        ? String(format: "Duck check every 5 s: Δ %+.1f dB", ours - fresh)
        : "Duck check every 5 s: no signal")
      oursRow.show(ours)
      freshRow.show(fresh)
    } else {
      show(checkLine, "Duck check every 5 s: pending")
    }
    show(uptimeLine, "Up \(duration(now.timeIntervalSince(forwarder.startedAt))) · dropouts \(forwarder.overloads)")
    show(restartsLine, forwarder.restarts == 0 ? "Restarts 0" : "Restarts \(forwarder.restarts), last: \(forwarder.lastRestart)")
    show(formatLine, forwarder.formatLines.first ?? "")
    show(latencyLine, forwarder.formatLines.last ?? "")
    show(callbacksLine, String(format: "Callbacks %.1f/s · ", callbackRate) + "\((count - forwarder.callbacksAtStart).formatted()) since start")
  }
}

extension StatusController: NSMenuDelegate {
  func menuWillOpen(_ menu: NSMenu) {
    menuOpen = true
    syncMeterTimer()
    refresh()
  }

  func menuDidClose(_ menu: NSMenu) {
    menuOpen = false
    syncMeterTimer()
  }
}

// MARK: Main

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let forwarder = Forwarder(
  inputPrefix: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Scarlett Solo",
  outputPrefix: CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "VB-Cable")
forwarder.onWedged = {
  notify("\(forwarder.inputPrefix) is not streaming. Unplug it and plug it back in to restore the microphone.")
}
forwarder.tick(checkStall: false)
let controller = StatusController(forwarder: forwarder)
forwarder.onRunningChanged = { [weak controller] running in
  controller?.forwardingStateDidChange(running)
}
controller.forwardingStateDidChange(forwarder.running)

let workspace = NSWorkspace.shared.notificationCenter
workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
  forwarder.systemWillSleep()
  controller.refresh()
}
// Some MacBooks miss didWake in some lid transitions; the screens waking is
// the backup signal. Neither is posted for a dark wake.
for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
  workspace.addObserver(forName: name, object: nil, queue: .main) { _ in
    forwarder.systemDidWake()
    controller.refresh()
  }
}

// A reconnected or removed device is handled within a second; the timer covers stalls.
var deviceList = address(kAudioHardwarePropertyDevices)
AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &deviceList, DispatchQueue.main) { _, _ in
  forwarder.tick(checkStall: false)
  controller.refresh()
}
let supervisor = Timer(timeInterval: Forwarder.supervisorInterval, repeats: true) { _ in
  forwarder.tick(checkStall: true)
  controller.refresh()
}
let duckCheck = Timer(timeInterval: 1, repeats: true) { _ in forwarder.checkDuck() }
RunLoop.main.add(supervisor, forMode: .common)
RunLoop.main.add(duckCheck, forMode: .common)
signal(SIGINT) { _ in exit(0) }
signal(SIGTERM) { _ in exit(0) }
// A private aggregate device is destroyed with its owning process.
app.run()
