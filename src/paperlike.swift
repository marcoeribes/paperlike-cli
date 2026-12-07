// paperlike — control a Dasung Paperlike (Mac Edition) monitor from the command line.
//
//   paperlike run        keep the monitor alive, handle global hotkeys, accept commands
//   paperlike status     show the monitor's current settings
//   paperlike set ...    change a monitor setting
//   paperlike hotkeys    show / change global hotkeys
//   paperlike help       full usage
//
// Why a long-running "run" process: the monitor blanks ("No Signal")
// whenever its USB-serial session closes, so exactly one
// process must keep the port open. All other commands talk to that process over
// a Unix socket instead of opening the port themselves.
//
// Protocol: 24 ASCII characters,
//   "5FF5" + cmd(2 hex) + option(2 hex) + "000000000000" + "A0FA", 115200 8N1.
// Replies: "5FF5" + type(F0 = ok) + cmd + data(6 bytes, 12 hex) + "A0FA".
//
// Build:  swiftc -O paperlike.swift -o paperlike

import AppKit
import Carbon
import CoreGraphics
import Foundation
import IOKit

// MARK: - Paths and small helpers

let supportDir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/paperlike")
let socketPath = (supportDir as NSString).appendingPathComponent("paperlike.sock")
let hotkeyFile = (supportDir as NSString).appendingPathComponent("hotkeys.json")
let configFile = (supportDir as NSString).appendingPathComponent("settings.json")

/// Saved program settings (not stored in the monitor).
struct Config: Codable {
    var cleanupEnabled = false      // scheduled cleanup on/off
    var cleanupSeconds = 596        // interval, minimum 30 s

    init() {}
    // Missing keys keep their defaults instead of discarding the whole file.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cleanupEnabled = try c.decodeIfPresent(Bool.self, forKey: .cleanupEnabled) ?? cleanupEnabled
        cleanupSeconds = try c.decodeIfPresent(Int.self, forKey: .cleanupSeconds) ?? cleanupSeconds
    }
}
func loadConfig() -> Config {
    guard let d = FileManager.default.contents(atPath: configFile),
          let c = try? JSONDecoder().decode(Config.self, from: d) else { return Config() }
    return c
}
func saveConfig(_ c: Config) {
    try? FileManager.default.createDirectory(atPath: supportDir, withIntermediateDirectories: true)
    let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    FileManager.default.createFile(atPath: configFile, contents: try! enc.encode(c))
}
func formatSeconds(_ s: Int) -> String {
    s % 60 == 0 ? "\(s / 60) min" : (s > 60 ? "\(s) s (\(s / 60) min \(s % 60) s)" : "\(s) s")
}
func cleanupDescription(_ c: Config) -> String {
    c.cleanupEnabled ? "every \(formatSeconds(c.cleanupSeconds))" : "off (interval when on: \(formatSeconds(c.cleanupSeconds)))"
}

/// Copy of the output for the log file when `paperlike run` writes to a Terminal
/// window. (With `paperlike start`, the output already goes to the log file.)
var logCopy: FileHandle?

func log(_ s: String) {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
    let line = "\(f.string(from: Date())) \(s)"
    print(line); fflush(stdout)
    logCopy?.write((line + "\n").data(using: .utf8)!)
}
func fail(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(1) }
func hex2(_ v: UInt8) -> String { String(format: "%02X", v) }
func pad(_ s: String, _ n: Int) -> String { s.count >= n ? s + " " : s + String(repeating: " ", count: n - s.count) }

// MARK: - Monitor settings model

struct Setting {
    let name: String        // CLI name
    let label: String       // human-readable label
    let cmd: UInt8          // command that changes it
    let query: UInt8        // 0A option that reads it
    let range: ClosedRange<Int>
    let names: [Int: String]
}

let speedNames = [1: "Fast", 2: "Fast+", 3: "Fast++", 4: "Fast+++", 5: "Fast++++"]
let settings: [Setting] = [
    Setting(name: "contrast", label: "Contrast Level", cmd: 0x01, query: 0x01, range: 1...9, names: [:]),
    Setting(name: "mode", label: "Display Mode", cmd: 0x02, query: 0x02, range: 1...4, names: [:]),
    Setting(name: "speed", label: "Refresh Speed", cmd: 0x04, query: 0x04, range: 1...5, names: speedNames),
    Setting(name: "light-mode", label: "Front Light Mode", cmd: 0x07, query: 0x07, range: 0...255, names: [:]),
    Setting(name: "light-temp", label: "Front Light Colour Temperature", cmd: 0x08, query: 0x08, range: 0...255, names: [:]),
    Setting(name: "light-brightness", label: "Front Light Brightness", cmd: 0x09, query: 0x09, range: 0...255, names: [:]),
]
func setting(_ name: String) -> Setting? { settings.first { $0.name == name } }

// Display modes: M1-M4 are mode values 1-4. If the monitor refuses value 1,
// M1 falls back to value 5, so a reported 5 is also shown as M1.
// "next" cycles M1 -> M2 -> M3 -> M4 -> M1.
let modeCycle = [1, 2, 3, 4]
let m1Fallback = 5

// MARK: - Wire format

func frame(_ cmd: UInt8, _ opt: UInt8) -> [UInt8] {
    Array(("5FF5" + hex2(cmd) + hex2(opt) + "000000000000" + "A0FA").utf8)
}

struct Reply {
    let raw: String
    let type: UInt8, cmd: UInt8
    let data: [UInt8]     // 6 bytes
    var ok: Bool { type == 0xF0 }
}

func parseReply(_ s: String) -> Reply? {
    guard s.count == 24, s.hasPrefix("5FF5"), s.hasSuffix("A0FA") else { return nil }
    let h = Array(s)
    func byte(_ i: Int) -> UInt8? { UInt8(String(h[i..<i + 2]), radix: 16) }
    guard let t = byte(4), let c = byte(6) else { return nil }
    let d = stride(from: 8, to: 20, by: 2).compactMap { byte($0) }
    guard d.count == 6 else { return nil }
    return Reply(raw: s, type: t, cmd: c, data: d)
}

// MARK: - Serial port (owned by the run process, used only on ioQueue)

final class Monitor {
    var fd: Int32 = -1
    var path: String?
    var buffer = ""
    let explicitPort: String?

    // cached state
    var version: [UInt8] = []
    var modeTableVersion = 0
    var values: [String: Int] = [:]
    var lastHeartbeatType: UInt8 = 0

    init(port: String?) { explicitPort = port }

    var isOpen: Bool { fd >= 0 }

    func findPort() -> String? {
        if let p = explicitPort { return p }
        let dev = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        return dev.filter { $0.hasPrefix("cu.usbserial-") || $0.hasPrefix("cu.wchusbserial") }.sorted().first.map { "/dev/" + $0 }
    }

    func open() throws {
        guard let p = findPort() else { throw NSError(domain: "paperlike", code: 1, userInfo: [NSLocalizedDescriptionKey: "monitor serial port not found"]) }
        let f = Darwin.open(p, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard f >= 0 else { throw NSError(domain: "paperlike", code: 2, userInfo: [NSLocalizedDescriptionKey: "cannot open \(p): \(String(cString: strerror(errno)))"]) }
        var t = termios()
        tcgetattr(f, &t)
        cfmakeraw(&t)
        t.c_cflag = tcflag_t(CS8 | CREAD | CLOCAL)
        cfsetspeed(&t, speed_t(115200))
        withUnsafeMutableBytes(of: &t.c_cc) { cc in cc[Int(VMIN)] = 0; cc[Int(VTIME)] = 0 }
        tcsetattr(f, TCSANOW, &t)
        var bits: Int32 = 0                                   // DTR and RTS low
        _ = withUnsafeMutablePointer(to: &bits) { ioctl(f, 0x8004_746D /* TIOCMSET */, $0) }
        tcflush(f, TCIOFLUSH)
        fd = f; path = p; buffer = ""
    }

    func close() { if fd >= 0 { Darwin.close(fd) }; fd = -1 }

    /// Read whatever is available into the buffer, waiting up to `timeout`.
    func pump(_ timeout: Double) throws {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let r = poll(&p, 1, Int32(timeout * 1000))
        if r < 0 && errno != EINTR { throw posixError("poll") }
        if r > 0 {
            if p.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { throw posixError("port closed") }
            var b = [UInt8](repeating: 0, count: 512)
            let n = read(fd, &b, b.count)
            if n < 0 && errno != EAGAIN { throw posixError("read") }
            if n == 0 { throw posixError("port closed") }
            if n > 0 { buffer += String(decoding: b[0..<n], as: UTF8.self) }
        }
    }

    func posixError(_ what: String) -> NSError {
        NSError(domain: "paperlike", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "\(what): \(String(cString: strerror(errno)))"])
    }

    /// Pull complete 24-char frames out of the buffer.
    func takeFrames() -> [String] {
        var out: [String] = []
        while let start = buffer.range(of: "5FF5") {
            buffer = String(buffer[start.lowerBound...])
            guard buffer.count >= 24 else { break }
            let f = String(buffer.prefix(24))
            if f.hasSuffix("A0FA") { out.append(f); buffer = String(buffer.dropFirst(24)) }
            else { buffer = String(buffer.dropFirst(4)) }      // resync
        }
        if buffer.count > 4096 { buffer = "" }
        return out
    }

    /// Send a command and wait for the reply matching `match`.
    @discardableResult
    func transact(_ cmd: UInt8, _ opt: UInt8, timeout: Double = 1.0, match: ((Reply) -> Bool)? = nil) throws -> Reply? {
        guard isOpen else { throw NSError(domain: "paperlike", code: 3, userInfo: [NSLocalizedDescriptionKey: "port not open"]) }
        let f = frame(cmd, opt)
        let w = f.withUnsafeBytes { write(fd, $0.baseAddress, f.count) }
        if w != f.count { throw posixError("write") }
        let isMatch = match ?? { $0.cmd == cmd }
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            try pump(max(0.01, end.timeIntervalSinceNow))
            for s in takeFrames() {
                if let r = parseReply(s) {
                    if isMatch(r) { return r }
                    log("monitor message (unrequested): \(s)")
                } else { log("monitor sent unparsable frame: \(s)") }
            }
        }
        return nil
    }

    func query(_ opt: UInt8) throws -> Reply? {
        try transact(0x0A, opt) { $0.cmd == 0x0A && $0.data.first == opt }
    }

    func queryValue(_ s: Setting) throws -> Int? {
        guard let r = try query(s.query), r.ok, r.data.count >= 2 else { return nil }
        values[s.name] = Int(r.data[1])
        return Int(r.data[1])
    }

    var hasFrontLight: Bool { (version.first ?? 0) & 0xFE == 0x30 }   // firmware 30/31 has a front light

    /// Ask for the firmware version (0A 10). The first question after opening the
    /// port sometimes goes unanswered, so try up to 3 times.
    func identify() throws {
        for _ in 0..<3 {
            if let r = try query(0x10), r.ok { version = Array(r.data.dropFirst()); return }
        }
        log("monitor didn't report its firmware version (will ask again later)")
    }

    /// Opening sequence: identify the monitor, then read and cache its settings.
    func handshake() throws {
        try identify()
        if let r = try query(0x13), r.ok, r.data.count >= 2 { modeTableVersion = Int(r.data[1]) }
        for s in settings where s.name == "contrast" || s.name == "mode" || s.name == "speed" { _ = try queryValue(s) }
        if hasFrontLight { for s in settings where s.name.hasPrefix("light-") { _ = try queryValue(s) } }
    }

    func heartbeat() throws -> Reply? {
        let r = try transact(0x20, 0x01)
        if let r = r, r.type != lastHeartbeatType {
            log("heartbeat reply \(hex2(r.type)) \(r.type == 0xF0 ? "(ok)" : "(status changed)")")
            lastHeartbeatType = r.type
        }
        return r
    }

    func modeName(_ v: Int) -> String {
        if v == m1Fallback { return "M1" }
        return modeCycle.contains(v) ? "M\(v)" : "unknown (value \(v))"
    }
}

// MARK: - Display helpers (relink, dithering)

let paperlikeVendor: UInt32 = 0x1263, paperlikeModel: UInt32 = 0x253C

func paperlikeDisplay() -> CGDirectDisplayID? {
    var n: UInt32 = 0; CGGetOnlineDisplayList(0, nil, &n)
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(n)); CGGetOnlineDisplayList(n, &ids, &n)
    return ids.first { CGDisplayVendorNumber($0) == paperlikeVendor && CGDisplayModelNumber($0) == paperlikeModel }
}

/// Switch the Paperlike to another refresh rate and straight back (session only).
/// The firmware clears its "No Signal" lock when the video link re-initialises;
/// no wait at the other rate is needed (tested: 0 s works, about 1.4 s in total).
func relink() -> String {
    let started = Date()
    guard let d = paperlikeDisplay(), let cur = CGDisplayCopyDisplayMode(d) else { return "Paperlike display not online" }
    let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
    let modes = (CGDisplayCopyAllDisplayModes(d, opts) as? [CGDisplayMode]) ?? []
    let other = modes.first { $0.pixelWidth == cur.pixelWidth && $0.pixelHeight == cur.pixelHeight && $0.width == cur.width && $0.refreshRate != cur.refreshRate }
        ?? modes.first { $0.ioDisplayModeID != cur.ioDisplayModeID }
    guard let o = other else { return "no alternate display mode" }
    func set(_ m: CGDisplayMode) -> CGError {
        var c: CGDisplayConfigRef?; CGBeginDisplayConfiguration(&c)
        CGConfigureDisplayWithDisplayMode(c, d, m, nil)
        return CGCompleteDisplayConfiguration(c, .forSession)
    }
    let e1 = set(o)
    let e2 = set(cur)
    let total = Date().timeIntervalSince(started)
    return "relink \(Int(cur.refreshRate)) Hz -> \(Int(o.refreshRate)) Hz -> \(Int(cur.refreshRate)) Hz, "
        + "took \(String(format: "%.1f", total)) s "
        + "(\(e1 == .success && e2 == .success ? "ok" : "error \(e1.rawValue)/\(e2.rawValue)"))"
}

/// Display modes at the Paperlike's current resolution, keyed by rounded refresh rate.
func refreshRateModes() -> (display: CGDirectDisplayID, current: CGDisplayMode, byRate: [Int: CGDisplayMode])? {
    guard let d = paperlikeDisplay(), let cur = CGDisplayCopyDisplayMode(d) else { return nil }
    let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
    let modes = (CGDisplayCopyAllDisplayModes(d, opts) as? [CGDisplayMode]) ?? []
    var byRate: [Int: CGDisplayMode] = [:]
    for m in modes where m.width == cur.width && m.height == cur.height &&
        m.pixelWidth == cur.pixelWidth && m.pixelHeight == cur.pixelHeight {
        byRate[Int(m.refreshRate.rounded())] = m
    }
    return (d, cur, byRate)
}

func displayDescription() -> String {
    guard let r = refreshRateModes() else { return "Paperlike display not online" }
    let c = r.current
    let res = c.pixelWidth == c.width ? "\(c.width)x\(c.height)" : "\(c.pixelWidth)x\(c.pixelHeight) (looks like \(c.width)x\(c.height))"
    return "\(res) @ \(Int(c.refreshRate.rounded())) Hz (available: \(r.byRate.keys.sorted().map { "\($0) Hz" }.joined(separator: ", ")))"
}

/// Change the Paperlike's refresh rate, keeping the resolution. Saved like a
/// change in System Settings > Displays (it survives logout and restart).
func setRefreshRate(_ raw: String) -> String {
    guard let r = refreshRateModes() else { return "ERR Paperlike display not online" }
    let rates = r.byRate.keys.sorted()
    let curHz = Int(r.current.refreshRate.rounded())
    var hz: Int?
    switch raw.lowercased() {
    case "up": hz = rates.first { $0 > curHz } ?? curHz
    case "down": hz = rates.last { $0 < curHz } ?? curHz
    default: hz = Int(raw.lowercased().replacingOccurrences(of: "hz", with: ""))
    }
    guard let h = hz, let mode = r.byRate[h] else {
        return "ERR invalid refresh rate '\(raw)'; available at this resolution: \(rates.map { "\($0)" }.joined(separator: ", ")), up, down"
    }
    if h == curHz { return "Refresh rate: already \(h) Hz" }
    var c: CGDisplayConfigRef?; CGBeginDisplayConfiguration(&c)
    CGConfigureDisplayWithDisplayMode(c, r.display, mode, nil)
    let e = CGCompleteDisplayConfiguration(c, .permanently)
    guard e == .success else { return "ERR macOS refused the change (error \(e.rawValue))" }
    let now = CGDisplayCopyDisplayMode(r.display).map { Int($0.refreshRate.rounded()) } ?? -1
    return "Refresh rate: \(curHz) Hz -> \(h) Hz" + (now == h ? "  (macOS confirms)" : "  (macOS now reports \(now) Hz)")
}

/// One selectable resolution of the Paperlike.
struct ResolutionOption {
    let token: String          // what the user types, e.g. "1600x900-hidpi"
    let width: Int, height: Int, pixelWidth: Int, pixelHeight: Int
    var hidpi: Bool { pixelWidth > width }
    let modes: [CGDisplayMode] // same resolution at different refresh rates
}

func resolutionOptions() -> (display: CGDirectDisplayID, current: CGDisplayMode, native: (Int, Int), options: [ResolutionOption])? {
    guard let d = paperlikeDisplay(), let cur = CGDisplayCopyDisplayMode(d) else { return nil }
    let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
    let modes = ((CGDisplayCopyAllDisplayModes(d, opts) as? [CGDisplayMode]) ?? []).filter { $0.isUsableForDesktopGUI() }
    guard let biggest = modes.max(by: { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight }) else { return nil }
    var groups: [String: [CGDisplayMode]] = [:]
    for m in modes { groups["\(m.width)x\(m.height)" + (m.pixelWidth > m.width ? "-hidpi" : ""), default: []].append(m) }
    let options = groups.map { token, ms in
        ResolutionOption(token: token, width: ms[0].width, height: ms[0].height,
                         pixelWidth: ms[0].pixelWidth, pixelHeight: ms[0].pixelHeight, modes: ms)
    }.sorted { ($0.width, $0.height, $0.hidpi ? 1 : 0) > ($1.width, $1.height, $1.hidpi ? 1 : 0) }
    return (d, cur, (biggest.pixelWidth, biggest.pixelHeight), options)
}

func resolutionNote(_ o: ResolutionOption, native: (Int, Int)) -> String {
    let isNativePixels = o.pixelWidth == native.0 && o.pixelHeight == native.1
    if isNativePixels && !o.hidpi { return "native, 1:1 pixels (sharpest, smallest text)" }
    if isNativePixels && o.hidpi { return "sharp: looks like \(o.width)x\(o.height), drawn at native \(native.0)x\(native.1)" }
    if o.hidpi { return "looks like \(o.width)x\(o.height), sent at \(o.pixelWidth)x\(o.pixelHeight) and scaled by the monitor" }
    return "scaled up by the monitor (softer)"
}

func resolutionList() -> String {
    guard let r = resolutionOptions() else { return "ERR Paperlike display not online" }
    let curToken = "\(r.current.width)x\(r.current.height)" + (r.current.pixelWidth > r.current.width ? "-hidpi" : "")
    var lines = ["Paperlike resolutions (* = current, \(Int(r.current.refreshRate.rounded())) Hz):"]
    for o in r.options {
        lines.append((o.token == curToken ? "* " : "  ") + pad(o.token, 17) + resolutionNote(o, native: r.native))
    }
    lines.append("Change with: paperlike set resolution <name from the list>   (or: native)")
    return lines.joined(separator: "\n")
}

/// Change the Paperlike's resolution, keeping the refresh rate if possible. Saved like
/// a change in System Settings > Displays.
func setResolution(_ raw: String) -> String {
    guard let r = resolutionOptions() else { return "ERR Paperlike display not online" }
    let want = raw.lowercased()
    let nativeToken = "\(r.native.0)x\(r.native.1)"
    let option = r.options.first { $0.token == (want == "native" ? nativeToken : want) }
        ?? r.options.first { "\($0.width)x\($0.height)" == want }          // "1600x900" also matches "1600x900-hidpi"
    guard let o = option else {
        return "ERR unknown resolution '\(raw)'. See the list with: paperlike get resolution"
    }
    let curHz = Int(r.current.refreshRate.rounded())
    let mode = o.modes.first { Int($0.refreshRate.rounded()) == curHz }
        ?? o.modes.max { $0.refreshRate < $1.refreshRate }!
    let curToken = "\(r.current.width)x\(r.current.height)" + (r.current.pixelWidth > r.current.width ? "-hidpi" : "")
    if o.token == curToken && Int(mode.refreshRate.rounded()) == curHz { return "Resolution: already \(o.token)" }
    var c: CGDisplayConfigRef?; CGBeginDisplayConfiguration(&c)
    CGConfigureDisplayWithDisplayMode(c, r.display, mode, nil)
    let e = CGCompleteDisplayConfiguration(c, .permanently)
    guard e == .success else { return "ERR macOS refused the change (error \(e.rawValue))" }
    let now = CGDisplayCopyDisplayMode(r.display)
    let ok = now.map { $0.width == mode.width && $0.height == mode.height && $0.pixelWidth == mode.pixelWidth } ?? false
    let hz = Int(mode.refreshRate.rounded())
    return "Resolution: \(curToken) -> \(o.token) @ \(hz) Hz" + (hz != curHz ? " (\(curHz) Hz isn't available at this resolution)" : "")
        + (ok ? "  (macOS confirms)" : "  (macOS reports something else; check paperlike get resolution)")
}

/// Force GPU dithering off on every display.
func disableDithering() -> Int {
    var it: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferAP"), &it) == KERN_SUCCESS else { return 0 }
    defer { IOObjectRelease(it) }
    var n = 0
    var svc = IOIteratorNext(it)
    while svc != 0 {
        let key = "enableDither" as CFString
        if let cur = IORegistryEntryCreateCFProperty(svc, key, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool, cur {
            if IORegistryEntrySetCFProperty(svc, key, kCFBooleanFalse) == KERN_SUCCESS { n += 1 }
        }
        IOObjectRelease(svc)
        svc = IOIteratorNext(it)
    }
    return n
}

// MARK: - Hotkeys

enum HotkeyAction: String, CaseIterable {
    case refresh = "refresh", modeNext = "mode-next", contrastUp = "contrast-up", contrastDown = "contrast-down"
    var label: String {
        switch self {
        case .refresh: return "Fast Refresh (ghost cleanup)"
        case .modeNext: return "Display Mode Switch"
        case .contrastUp: return "Increase Contrast"
        case .contrastDown: return "Decrease Contrast"
        }
    }
    /// Default hotkeys.
    var builtinDefault: Hotkey {
        switch self {
        case .refresh: return Hotkey(keyCode: 6, mods: ["ctrl"])        // Ctrl+Z
        case .modeNext: return Hotkey(keyCode: 46, mods: ["ctrl"])      // Ctrl+M
        case .contrastUp: return Hotkey(keyCode: 24, mods: ["ctrl"])    // Ctrl+=
        case .contrastDown: return Hotkey(keyCode: 27, mods: ["ctrl"])  // Ctrl+-
        }
    }
}

struct Hotkey: Codable, Equatable {
    var keyCode: Int
    var mods: [String]          // subset of ctrl, opt, shift, cmd

    var carbonMods: UInt32 {
        var m: UInt32 = 0
        if mods.contains("cmd") { m |= UInt32(cmdKey) }
        if mods.contains("shift") { m |= UInt32(shiftKey) }
        if mods.contains("opt") { m |= UInt32(optionKey) }
        if mods.contains("ctrl") { m |= UInt32(controlKey) }
        return m
    }
    var display: String {
        let order = ["ctrl": "Ctrl", "opt": "Opt", "shift": "Shift", "cmd": "Cmd"]
        let m = ["ctrl", "opt", "shift", "cmd"].filter { mods.contains($0) }.map { order[$0]! }
        return (m + [keyName(keyCode)]).joined(separator: "+")
    }
}

// macOS virtual key codes (ANSI layout)
let keyCodes: [String: Int] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
    "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
    "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36,
    "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
    "tab": 48, "space": 49, "`": 50, "delete": 51, "escape": 53, "f1": 122, "f2": 120, "f3": 99, "f4": 118,
    "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111, "home": 115,
    "pageup": 116, "end": 119, "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126,
]
func keyName(_ code: Int) -> String {
    let n = keyCodes.first { $0.value == code }?.key ?? "key\(code)"
    return n.count == 1 ? n.uppercased() : n.capitalized
}

func parseCombo(_ s: String) -> Hotkey? {
    let parts = s.lowercased().replacingOccurrences(of: " ", with: "").split(separator: "+", omittingEmptySubsequences: false).map(String.init)
    // "ctrl++" means Ctrl and the "+" key, which is "=" on ANSI keyboards
    var tokens = parts
    if s.hasSuffix("++") { tokens = Array(parts.dropLast(2)) + ["="] }
    guard let keyTok = tokens.last, !keyTok.isEmpty else { return nil }
    let alias = ["control": "ctrl", "option": "opt", "alt": "opt", "command": "cmd", "⌘": "cmd", "⌥": "opt", "⌃": "ctrl", "⇧": "shift"]
    var mods: [String] = []
    for t in tokens.dropLast() {
        let m = alias[t] ?? t
        guard ["ctrl", "opt", "shift", "cmd"].contains(m) else { return nil }
        if !mods.contains(m) { mods.append(m) }
    }
    let keyAlias = ["plus": "=", "minus": "-", "esc": "escape", "enter": "return", "backspace": "delete", "pgup": "pageup", "pgdn": "pagedown"]
    guard let code = keyCodes[keyAlias[keyTok] ?? keyTok] else { return nil }
    return Hotkey(keyCode: code, mods: mods)
}

/// Hotkeys in effect: saved file, else defaults. A null entry in the file means "disabled".
func loadHotkeys() -> (keys: [HotkeyAction: Hotkey], source: [HotkeyAction: String]) {
    var keys: [HotkeyAction: Hotkey] = [:], source: [HotkeyAction: String] = [:]
    var saved: [String: Hotkey?] = [:]
    if let d = FileManager.default.contents(atPath: hotkeyFile),
       let j = try? JSONDecoder().decode([String: Hotkey?].self, from: d) { saved = j }
    for a in HotkeyAction.allCases {
        if let entry = saved[a.rawValue] {
            if let k = entry { keys[a] = k; source[a] = "saved" } else { source[a] = "disabled" }
        } else {
            keys[a] = a.builtinDefault; source[a] = "default"
        }
    }
    return (keys, source)
}

func saveHotkeys(_ update: (inout [String: Hotkey?]) -> Void) {
    var saved: [String: Hotkey?] = [:]
    if let d = FileManager.default.contents(atPath: hotkeyFile),
       let j = try? JSONDecoder().decode([String: Hotkey?].self, from: d) { saved = j }
    update(&saved)
    try? FileManager.default.createDirectory(atPath: supportDir, withIntermediateDirectories: true)
    let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if saved.isEmpty { try? FileManager.default.removeItem(atPath: hotkeyFile) }
    else { FileManager.default.createFile(atPath: hotkeyFile, contents: try! enc.encode(saved)) }
}

// Registered hotkeys (run process only)
var hotkeyRefs: [EventHotKeyRef] = []
var hotkeyActions: [UInt32: HotkeyAction] = [:]
var hotkeyHandlerInstalled = false

func registerHotkeys() -> [String] {
    for r in hotkeyRefs { UnregisterEventHotKey(r) }
    hotkeyRefs = []; hotkeyActions = [:]
    if !hotkeyHandlerInstalled {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            if let a = hotkeyActions[id.id] { hotkeyPressed(a) }
            return noErr
        }, 1, &spec, nil, nil)
        hotkeyHandlerInstalled = true
    }
    var report: [String] = []
    let (keys, _) = loadHotkeys()
    for (i, a) in HotkeyAction.allCases.enumerated() {
        guard let k = keys[a] else { report.append("\(a.rawValue): disabled"); continue }
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: OSType(0x504C_484B) /* PLHK */, id: UInt32(i + 1))
        let st = RegisterEventHotKey(UInt32(k.keyCode), k.carbonMods, id, GetApplicationEventTarget(), 0, &ref)
        if st == noErr, let r = ref {
            hotkeyRefs.append(r); hotkeyActions[UInt32(i + 1)] = a
            report.append("\(a.rawValue): \(k.display)")
        } else {
            report.append("\(a.rawValue): \(k.display) NOT registered (error \(st)\(st == -9878 ? ", already used by another app" : ""))")
        }
    }
    return report
}

// MARK: - Run process

let ioQueue = DispatchQueue(label: "paperlike.io")
var monitor: Monitor!
var options = (relink: true, ditherOff: true, hotkeys: true)
var heartbeatTimer: DispatchSourceTimer?

func connectIfNeeded() {
    // ioQueue only
    if monitor.isOpen { return }
    do {
        try monitor.open()
        log("opened \(monitor.path ?? "?") (DTR/RTS low)")
        Thread.sleep(forTimeInterval: 0.5)
        try monitor.handshake()
        log("monitor version \(monitor.version.map(hex2).joined(separator: " ")); " + statusLine())
        _ = try monitor.heartbeat()
        if options.relink {
            DispatchQueue.main.async {
                log(relink())
                if options.ditherOff { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { applyDither(reason: "after relink") } }
            }
        }
    } catch {
        log("connect failed: \(error.localizedDescription); retrying at the next heartbeat (within 10 s)")
        monitor.close()
    }
}

var cleanupTimer: DispatchSourceTimer?

/// (Re)start the scheduled cleanup timer from the saved settings. ioQueue only.
func scheduleCleanup() -> String {
    cleanupTimer?.cancel(); cleanupTimer = nil
    let c = loadConfig()
    guard c.cleanupEnabled else { return "scheduled cleanup: off" }
    let t = DispatchSource.makeTimerSource(queue: ioQueue)
    t.schedule(deadline: .now() + .seconds(c.cleanupSeconds), repeating: .seconds(c.cleanupSeconds))
    t.setEventHandler {
        connectIfNeeded()
        guard monitor.isOpen else { return }
        do {
            let r = try monitor.transact(0x03, 0x00)
            log("scheduled cleanup sent\(r == nil ? " (no acknowledgement)" : "")")
        } catch {
            log("scheduled cleanup failed: \(error.localizedDescription)")
            monitor.close()
        }
    }
    t.resume()
    cleanupTimer = t
    return "scheduled cleanup: every \(formatSeconds(c.cleanupSeconds))"
}

func applyDither(reason: String) {
    guard options.ditherOff else { return }
    let n = disableDithering()
    if n > 0 { log("GPU dithering was on for \(n) display(s) (\(reason)); turned it off") }
}

func tick() {
    // ioQueue only
    connectIfNeeded()
    guard monitor.isOpen else { return }
    do { _ = try monitor.heartbeat() } catch {
        log("serial error: \(error.localizedDescription); reopening")
        monitor.close()
    }
    if options.ditherOff { DispatchQueue.main.async { applyDither(reason: "periodic check") } }
}

func statusLine() -> String {
    let m = monitor!
    var parts: [String] = []
    if let v = m.values["contrast"] { parts.append("contrast \(v)") }
    if let v = m.values["mode"] { parts.append("mode \(m.modeName(v))") }
    if let v = m.values["speed"] { parts.append("speed \(speedNames[v] ?? String(v))") }
    return parts.joined(separator: ", ")
}

func describe(_ s: Setting, _ v: Int) -> String {
    if s.name == "mode" { return monitor.modeName(v) }
    if let n = s.names[v] { return "\(v) (\(n))" }
    return String(v)
}

/// Change a setting and confirm by reading it back. ioQueue only.
func changeSetting(_ s: Setting, to raw: String) throws -> String {
    connectIfNeeded()
    guard monitor.isOpen else { return "ERR monitor not connected" }
    let current = try monitor.queryValue(s) ?? monitor.values[s.name]
    var target: Int?
    switch raw {
    case "up", "+":
        guard let c = current else { return "ERR could not read current \(s.name)" }
        target = min(c + 1, s.range.upperBound)
    case "down", "-":
        guard let c = current else { return "ERR could not read current \(s.name)" }
        target = max(c - 1, s.range.lowerBound)
    case "next" where s.name == "mode":
        let cur = current == m1Fallback ? 1 : current
        let i = cur.flatMap { modeCycle.firstIndex(of: $0) } ?? -1
        target = modeCycle[(i + 1) % modeCycle.count]
    default:
        if s.name == "mode", raw.uppercased().hasPrefix("M") {
            target = Int(raw.dropFirst()) ?? -1
        } else if s.name == "speed", let v = speedNames.first(where: { $0.value.lowercased() == raw.lowercased() })?.key {
            target = v
        } else { target = Int(raw) }
    }
    guard let t = target, s.range.contains(t) else {
        return "ERR invalid value '\(raw)' for \(s.name); allowed: \(allowedText(s))"
    }
    var sent = t
    var ack = try monitor.transact(s.cmd, UInt8(sent))
    Thread.sleep(forTimeInterval: 0.2)
    var confirmed = try monitor.queryValue(s)
    var note = ""
    if s.name == "mode", t == 1, confirmed != 1 {
        // monitor refused value 1: use the M1 fallback value
        sent = m1Fallback
        ack = try monitor.transact(s.cmd, UInt8(sent))
        Thread.sleep(forTimeInterval: 0.2)
        confirmed = try monitor.queryValue(s)
        note = "; value 1 was refused, used \(m1Fallback)"
    }
    let before = current.map { describe(s, $0) } ?? "?"
    let after = confirmed.map { describe(s, $0) } ?? "?"
    var msg = "\(s.label): \(before) -> \(describe(s, t))"
    msg += confirmed == sent ? "  (monitor confirms\(note))" : "  (monitor now reports \(after)\(ack == nil ? ", no acknowledgement" : "")\(note))"
    return msg
}

func allowedText(_ s: Setting) -> String {
    switch s.name {
    case "mode": return "M1-M4 (or 1-4), next"
    case "speed": return "1-5 (" + (1...5).map { speedNames[$0]! }.joined(separator: ", ") + "), up, down"
    case "contrast": return "1-9, up, down"
    default: return "0-255 (untested on this model)"
    }
}

func hotkeyPressed(_ a: HotkeyAction) {
    ioQueue.async {
        do {
            switch a {
            case .refresh:
                connectIfNeeded()
                try monitor.transact(0x03, 0x01)
                log("hotkey \(a.rawValue): full refresh sent")
            case .modeNext: log("hotkey \(a.rawValue): " + (try changeSetting(setting("mode")!, to: "next")))
            case .contrastUp: log("hotkey \(a.rawValue): " + (try changeSetting(setting("contrast")!, to: "up")))
            case .contrastDown: log("hotkey \(a.rawValue): " + (try changeSetting(setting("contrast")!, to: "down")))
            }
        } catch { log("hotkey \(a.rawValue) failed: \(error.localizedDescription)"); monitor.close() }
    }
}

/// Handle one request from a CLI client. Returns response text ("ERR ..." on failure).
func handleRequest(_ line: String) -> String {
    let args = line.split(separator: " ").map(String.init)
    guard let cmd = args.first else { return "ERR empty request" }
    if cmd == "hotkeys-reload" {
        var r = ""
        DispatchQueue.main.sync { r = registerHotkeys().joined(separator: "\n") }
        return r
    }
    if cmd == "relink" {
        var r = ""
        DispatchQueue.main.sync { r = relink() }
        log(r)
        if options.ditherOff { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { applyDither(reason: "after relink") } }
        return r
    }
    var out = ""
    ioQueue.sync {
        do {
            switch cmd {
            case "ping": out = "pong"
            case "pid": out = String(getpid())
            case "cleanup-reload": out = scheduleCleanup()
            case "status":
                connectIfNeeded()
                guard monitor.isOpen else { out = "ERR monitor not connected"; return }
                if monitor.version.isEmpty { try monitor.identify() }
                var lines = ["Port:            \(monitor.path ?? "?")",
                             "Firmware:        \(monitor.version.map(hex2).joined(separator: " "))",
                             "Display:         \(displayDescription())"]
                for s in settings where !s.name.hasPrefix("light-") || monitor.hasFrontLight {
                    let v = try monitor.queryValue(s)
                    lines.append(pad(s.name + ":", 17) + (v.map { describe(s, $0) } ?? "no answer"))
                }
                lines.append("Cleanup:         \(cleanupDescription(loadConfig()))")
                lines.append("Heartbeat reply: \(hex2(monitor.lastHeartbeatType))")
                out = lines.joined(separator: "\n")
            case "get":
                guard args.count >= 2, let s = setting(args[1]) else { out = "ERR usage: get <setting>"; return }
                connectIfNeeded()
                let v = try monitor.queryValue(s)
                out = "\(s.label): \(v.map { describe(s, $0) } ?? "no answer")\nallowed: \(allowedText(s))"
            case "set":
                guard args.count >= 3, let s = setting(args[1]) else { out = "ERR usage: set <setting> <value>"; return }
                out = try changeSetting(s, to: args[2])
            case "refresh":
                connectIfNeeded()
                let r = try monitor.transact(0x03, 0x01)
                out = r?.ok == true ? "full refresh sent (acknowledged)" : "full refresh sent (no acknowledgement)"
            case "raw":
                guard args.count == 3, let c = UInt8(args[1], radix: 16), let o = UInt8(args[2], radix: 16) else { out = "ERR usage: raw <cmd hex> <option hex>"; return }
                connectIfNeeded()
                let r = try monitor.transact(c, o)
                out = "sent \(String(decoding: frame(c, o), as: UTF8.self))  reply \(r?.raw ?? "none")"
            default: out = "ERR unknown request '\(cmd)'"
            }
        } catch {
            out = "ERR \(error.localizedDescription)"
            monitor.close()
        }
    }
    return out
}

// Unix socket server
var serverSource: DispatchSourceRead?

func startServer() {
    try? FileManager.default.createDirectory(atPath: supportDir, withIntermediateDirectories: true)
    if sendRequest("ping", quietFailure: true) != nil { fail("paperlike run is already running (socket \(socketPath))") }
    unlink(socketPath)
    let s = socket(AF_UNIX, SOCK_STREAM, 0)
    var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { p in _ = socketPath.utf8CString.withUnsafeBytes { memcpy(p.baseAddress, $0.baseAddress, min(p.count - 1, $0.count)) } }
    let len = socklen_t(MemoryLayout<sockaddr_un>.size)
    guard withUnsafePointer(to: &addr, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, len) } }) == 0,
          listen(s, 8) == 0 else { fail("cannot listen on \(socketPath): \(String(cString: strerror(errno)))") }
    chmod(socketPath, 0o600)
    let src = DispatchSource.makeReadSource(fileDescriptor: s, queue: DispatchQueue.global())
    src.setEventHandler {
        let c = accept(s, nil, nil)
        guard c >= 0 else { return }
        // A client that hangs up early must not kill this process (SIGPIPE on write).
        var one: Int32 = 1
        setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        DispatchQueue.global().async {
            var data = [UInt8](); var b = [UInt8](repeating: 0, count: 1024)
            while !data.contains(10) { let n = read(c, &b, b.count); if n <= 0 { break }; data += b[0..<n] }
            let line = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { close(c); return }          // connection check only (e.g. paperlike stop / start)
            let resp = handleRequest(line) + "\n"
            _ = resp.utf8CString.withUnsafeBytes { write(c, $0.baseAddress, $0.count - 1) }
            close(c)
        }
    }
    src.resume()
    serverSource = src
}

func run(_ args: [String]) {
    var port: String?
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--keep-dither": options.ditherOff = false
        case "--no-relink": options.relink = false
        case "--no-hotkeys": options.hotkeys = false
        case "--port": i += 1; port = i < args.count ? args[i] : nil
        default: fail("unknown option \(args[i]) for run; see: paperlike help")
        }
        i += 1
    }
    signal(SIGPIPE, SIG_IGN)      // never die because a socket or pipe peer went away
    monitor = Monitor(port: port)
    startServer()

    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)

    // In a Terminal window, also write everything to the log file so `paperlike log -f`
    // shows this session too. In the background, stdout already is the log file.
    let inTerminal = isatty(STDOUT_FILENO) != 0
    if inTerminal {
        prepareLogFile()
        if !FileManager.default.fileExists(atPath: logPath) { FileManager.default.createFile(atPath: logPath, contents: nil) }
        logCopy = FileHandle(forWritingAtPath: logPath)
        logCopy?.seekToEndOfFile()
    }
    log("===== paperlike run started (pid \(getpid()), \(inTerminal ? "in a Terminal window" : "in the background")) =====")
    log("GPU dithering: \(options.ditherOff ? "forced off" : "left alone"); relink: \(options.relink ? "on" : "off")\(port.map { "; port: " + $0 } ?? "")")
    log("keep this running; stopping it closes the port and the monitor will blank")
    if options.hotkeys { for l in registerHotkeys() { log("hotkey " + l) } }

    // heartbeat every 10 s, first one immediately
    let t = DispatchSource.makeTimerSource(queue: ioQueue)
    t.schedule(deadline: .now(), repeating: 10)
    t.setEventHandler { tick() }
    t.resume()
    heartbeatTimer = t
    log(ioQueue.sync { scheduleCleanup() })

    // after wake: re-handshake and relink; after display changes: re-apply dithering
    NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
        log("Mac woke from sleep; reconnecting")
        ioQueue.async { monitor.close(); connectIfNeeded() }
    }
    CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
        if flags.contains(.setModeFlag) || flags.contains(.addFlag) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { applyDither(reason: "display change") }
        }
    }, nil)

    for sig in [SIGINT, SIGTERM] {
        signal(sig, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        s.setEventHandler {
            log("stopping (the monitor will blank until paperlike run is started again)")
            ioQueue.sync { monitor.close() }
            unlink(socketPath)
            exit(0)
        }
        s.resume()
        signalSources.append(s)
    }
    app.run()
}
var signalSources: [DispatchSourceSignal] = []

// MARK: - CLI client side

func sendRequest(_ line: String, quietFailure: Bool = false) -> String? {
    let s = socket(AF_UNIX, SOCK_STREAM, 0)
    defer { close(s) }
    var one: Int32 = 1
    setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { p in _ = socketPath.utf8CString.withUnsafeBytes { memcpy(p.baseAddress, $0.baseAddress, min(p.count - 1, $0.count)) } }
    let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    guard ok == 0 else { return nil }
    let req = line + "\n"
    _ = req.utf8CString.withUnsafeBytes { write(s, $0.baseAddress, $0.count - 1) }
    var data = [UInt8](); var b = [UInt8](repeating: 0, count: 4096)
    while true { let n = read(s, &b, b.count); if n <= 0 { break }; data += b[0..<n] }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
}

func request(_ line: String) -> Never {
    guard let r = sendRequest(line) else {
        fail("paperlike run is not running.\nStart it first in its own Terminal window:\n  \(CommandLine.arguments[0]) run")
    }
    print(r)
    exit(r.hasPrefix("ERR") ? 1 : 0)
}

// MARK: - Background start / stop / log

let logPath = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/paperlike.log")

func executablePath() -> String {
    var size: UInt32 = 0
    _NSGetExecutablePath(nil, &size)
    var buf = [CChar](repeating: 0, count: Int(size))
    if _NSGetExecutablePath(&buf, &size) == 0 {
        return URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path
    }
    return URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
}

/// Create the log folder and start a fresh log once the current one passes 1 MB.
func prepareLogFile() {
    let fm = FileManager.default
    try? fm.createDirectory(atPath: (logPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    if let size = (try? fm.attributesOfItem(atPath: logPath))?[.size] as? Int, size > 1_000_000 {
        try? fm.removeItem(atPath: logPath + ".old")
        try? fm.moveItem(atPath: logPath, toPath: logPath + ".old")
    }
}

/// Process ID of the running `paperlike run`, asked from macOS via its socket
/// (works with any version of the program), or nil if none is running.
func runningPid() -> pid_t? {
    let s = socket(AF_UNIX, SOCK_STREAM, 0)
    defer { close(s) }
    var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { p in _ = socketPath.utf8CString.withUnsafeBytes { memcpy(p.baseAddress, $0.baseAddress, min(p.count - 1, $0.count)) } }
    let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    guard ok == 0 else { return nil }
    var pid: pid_t = 0
    var len = socklen_t(MemoryLayout<pid_t>.size)
    guard getsockopt(s, 0 /* SOL_LOCAL */, 0x002 /* LOCAL_PEERPID */, &pid, &len) == 0, pid > 0 else { return nil }
    return pid
}

/// Start `paperlike run` as a detached background process (own session, so closing
/// Terminal doesn't stop it), with its output appended to the log file.
func startBackground(_ runArgs: [String]) -> Never {
    if let running = runningPid() {
        fail("paperlike run is already running (pid \(running)). Stop it with: paperlike stop")
    }
    let fm = FileManager.default
    prepareLogFile()
    let startMark = (try? fm.attributesOfItem(atPath: logPath))?[.size] as? Int ?? 0

    let exe = executablePath()
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_addopen(&actions, 1, logPath, O_WRONLY | O_CREAT | O_APPEND, 0o644)
    posix_spawn_file_actions_adddup2(&actions, 1, 2)
    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))
    let cargs: [UnsafeMutablePointer<CChar>?] = ([exe, "run"] + runArgs).map { strdup($0) } + [nil]
    var pid: pid_t = 0
    let rc = posix_spawn(&pid, exe, &actions, &attr, cargs, environ)
    cargs.forEach { free($0) }
    posix_spawn_file_actions_destroy(&actions)
    posix_spawnattr_destroy(&attr)
    guard rc == 0 else { fail("could not start paperlike run: \(String(cString: strerror(rc)))") }

    // wait until it answers, or report why it stopped
    for _ in 0..<80 {
        if sendRequest("ping") != nil {
            print("paperlike run started in the background (pid \(pid)).")
            print("Log:  \(logPath)   (paperlike log -f to follow)")
            print("Stop: paperlike stop")
            exit(0)
        }
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) == pid {
            let s = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
            let newOutput = s.utf8.count > startMark ? String(s.utf8.dropFirst(startMark)) ?? "" : ""
            fail("paperlike run stopped right away:\n" + newOutput.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        usleep(100_000)
    }
    fail("paperlike run (pid \(pid)) was started but isn't answering yet. Check: paperlike log")
}

/// Stop a running `paperlike run`, whether it was started in the background or in a Terminal window.
func stopRunning() -> Never {
    guard let pid = runningPid() else { fail("paperlike run is not running") }
    kill(pid, SIGTERM)
    for _ in 0..<50 {
        if runningPid() == nil {
            print("stopped paperlike run (pid \(pid)); the monitor will blank until it's started again")
            exit(0)
        }
        usleep(100_000)
    }
    fail("sent a stop signal to pid \(pid), but it's still answering")
}

func showLog(follow: Bool) -> Never {
    guard FileManager.default.fileExists(atPath: logPath) else { fail("no log yet (\(logPath)); it's created when paperlike run or paperlike start runs") }
    let args = follow ? ["tail", "-n", "40", "-F", logPath] : ["tail", "-n", "40", logPath]
    let cargs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
    execv("/usr/bin/tail", cargs)
    fail("could not run tail: \(String(cString: strerror(errno)))")
}

func hotkeysCommand(_ args: [String]) {
    let sub = args.first ?? "list"
    switch sub {
    case "list":
        let (keys, source) = loadHotkeys()
        print("Global hotkeys (\(FileManager.default.fileExists(atPath: hotkeyFile) ? "saved in " + hotkeyFile : "defaults"))")
        for a in HotkeyAction.allCases {
            let k = keys[a]?.display ?? "-"
            print("  " + pad(a.rawValue, 15) + pad(k, 11) + pad(a.label, 31) + "[\(source[a]!)]")
        }
        print("\nChange:  paperlike hotkeys set <action> <combo>    e.g. paperlike hotkeys set refresh ctrl+shift+r")
        print("Disable: paperlike hotkeys clear <action>       Reset all: paperlike hotkeys reset")
        return
    case "set":
        guard args.count == 3, let a = HotkeyAction(rawValue: args[1]) else {
            fail("usage: paperlike hotkeys set <\(HotkeyAction.allCases.map { $0.rawValue }.joined(separator: "|"))> <combo>")
        }
        guard let k = parseCombo(args[2]) else {
            fail("can't understand '\(args[2])'. Use modifiers ctrl, opt, shift, cmd joined with '+', e.g. ctrl+z, ctrl+shift+f5, cmd+opt+r")
        }
        if k.mods.isEmpty { fail("a global hotkey needs at least one modifier (ctrl, opt, shift or cmd), otherwise it would steal normal typing") }
        let (keys, _) = loadHotkeys()
        if let clash = keys.first(where: { $0.key != a && $0.value == k }) { fail("\(k.display) is already used for \(clash.key.rawValue)") }
        saveHotkeys { $0[a.rawValue] = .some(k) }
        print("\(a.rawValue) -> \(k.display)")
    case "clear":
        guard args.count == 2, let a = HotkeyAction(rawValue: args[1]) else { fail("usage: paperlike hotkeys clear <action>") }
        saveHotkeys { $0[a.rawValue] = .some(nil) }
        print("\(a.rawValue) disabled")
    case "reset":
        saveHotkeys { $0.removeAll() }
        print("hotkeys reset to defaults")
    default:
        fail("unknown hotkeys command '\(sub)'; use list, set, clear or reset")
    }
    // tell a running daemon to pick up the change
    if let r = sendRequest("hotkeys-reload") { print("paperlike run updated:\n  " + r.replacingOccurrences(of: "\n", with: "\n  ")) }
    else { print("(takes effect next time you start paperlike run)") }
}

let usage = """
paperlike — control a Dasung Paperlike (Mac Edition) monitor from the command line

KEEP-ALIVE (start this first and leave it running)
  paperlike start [OPTIONS]              start paperlike run in the background; keeps
                                         running after you close Terminal, until you
                                         stop it, log out or restart
  paperlike stop                         stop it (the monitor then blanks)
  paperlike log [-f]                     show its log (-f: keep following, Ctrl+C to quit)
  paperlike run [OPTIONS]                run it in this Terminal window instead
                                         (Ctrl+C stops it — the monitor then blanks)
  OPTIONS: --keep-dither  --no-relink  --no-hotkeys  --port /dev/cu.usbserial-XXXX

      paperlike run opens the monitor's serial port and never closes it, sends
      the 10-second heartbeat, switches the refresh rate once to clear
      "No Signal", forces GPU dithering off (--keep-dither to skip), runs the
      scheduled cleanup and handles the global hotkeys. Don't run it together
      with other software that controls the monitor.

MONITOR SETTINGS (need paperlike run)
  paperlike status                       show all current settings
  paperlike get <setting>                show one setting and its allowed values
  paperlike set contrast <1-9|up|down>
  paperlike set mode <M1..M4|1-4|next>    M1 = 1, M2 = 2, M3 = 3, M4 = 4; next cycles M1-M4
                                         (M1 uses value 5 if the monitor refuses 1)
  paperlike set speed <1-5|up|down>       1=Fast ... 5=Fast++++ (e-ink update speed)
  paperlike set light-mode|light-brightness|light-temp <0-255>   (front light; untested)
  paperlike refresh                      full e-ink refresh (ghost cleanup)
  paperlike relink                       switch refresh rate away and straight back, to
                                         clear the monitor's "No Signal" lock
  paperlike raw <cmd> <option>           send any command, hex (advanced)

SCHEDULED CLEANUP (saved; carried out by paperlike run)
  paperlike get cleanup                  current schedule
  paperlike set cleanup <off|on|SECONDS> e.g. 300, 90s, 10m (minimum 30 s)

DISPLAY (macOS settings, work without paperlike run, saved like System Settings)
  paperlike get resolution               list resolutions (* = current)
  paperlike set resolution <WxH|WxH-hidpi|native>   e.g. 3200x1800, 1600x900-hidpi
  paperlike get refresh-rate             current and available refresh rates
  paperlike set refresh-rate <Hz|up|down>  e.g. 30 or 50

GLOBAL HOTKEYS (need paperlike run)
  paperlike hotkeys                      list (defaults: Ctrl+Z, Ctrl+M, Ctrl+=, Ctrl+-)
  paperlike hotkeys set <action> <combo> actions: refresh, mode-next, contrast-up, contrast-down
                                         combo: e.g. ctrl+z, ctrl+shift+r, cmd+opt+f5, ctrl+plus
  paperlike hotkeys clear <action>       disable one
  paperlike hotkeys reset                back to the defaults
"""

// MARK: - main

let argv = Array(CommandLine.arguments.dropFirst())
let settingNames = (settings.map { $0.name } + ["cleanup", "resolution", "refresh-rate"]).joined(separator: "|")
switch argv.first ?? "help" {
case "run": run(Array(argv.dropFirst()))
case "start": startBackground(Array(argv.dropFirst()))
case "stop": stopRunning()
case "log": showLog(follow: argv.dropFirst().contains("-f"))
case "status", "refresh", "ping": request(argv[0])
case "relink": request("relink")
case "get" where argv.count == 2 && argv[1] == "cleanup",
     "set" where argv.count == 2 && argv[1] == "cleanup":
    print("Scheduled cleanup: " + cleanupDescription(loadConfig()))
    print("allowed: off, on, or an interval of at least 30 s, e.g. 300, 90s, 10m")
    exit(0)
case "set" where argv.count == 3 && argv[1] == "cleanup":
    var c = loadConfig()
    let v = argv[2].lowercased()
    switch v {
    case "off": c.cleanupEnabled = false
    case "on": c.cleanupEnabled = true
    default:
        let n = v.hasSuffix("m") ? Int(v.dropLast()).map { $0 * 60 } : Int(v.hasSuffix("s") ? String(v.dropLast()) : v)
        guard let secs = n, secs >= 30, secs <= 86_400 else {
            fail("invalid cleanup value '\(argv[2])'; use off, on, or an interval from 30 s to 24 h, e.g. 300, 90s, 10m")
        }
        c.cleanupEnabled = true; c.cleanupSeconds = secs
    }
    saveConfig(c)
    print("Scheduled cleanup: " + cleanupDescription(c))
    if let r = sendRequest("cleanup-reload") { print("paperlike run updated: \(r)") }
    else { print("(takes effect when paperlike run starts)") }
    exit(0)
case "get" where argv.count == 2 && argv[1] == "resolution",
     "set" where argv.count == 2 && argv[1] == "resolution":
    let r = resolutionList()
    print(r)
    exit(r.hasPrefix("ERR") ? 1 : 0)
case "set" where argv.count == 3 && argv[1] == "resolution":
    let r = setResolution(argv[2])
    print(r)
    exit(r.hasPrefix("ERR") ? 1 : 0)
case "get" where argv.count == 2 && argv[1] == "refresh-rate",
     "set" where argv.count == 2 && argv[1] == "refresh-rate":
    // handled here, not by paperlike run: it's a macOS display setting, not a monitor command
    print("Refresh rate: " + displayDescription())
    exit(0)
case "set" where argv.count == 3 && argv[1] == "refresh-rate":
    let r = setRefreshRate(argv[2])
    print(r)
    exit(r.hasPrefix("ERR") ? 1 : 0)
case "get":
    guard argv.count == 2 else { fail("usage: paperlike get <\(settingNames)>") }
    guard setting(argv[1]) != nil else { fail("unknown setting '\(argv[1])'; settings: \(settingNames)") }
    request("get \(argv[1])")
case "set":
    guard argv.count >= 2, setting(argv[1]) != nil else { fail("usage: paperlike set <\(settingNames)> <value>") }
    if argv.count == 2 { request("get \(argv[1])") }        // no value: show current and allowed
    request("set \(argv[1]) \(argv[2])")
case "raw":
    guard argv.count == 3 else { fail("usage: paperlike raw <cmd hex> <option hex>") }
    request("raw \(argv[1]) \(argv[2])")
case "hotkeys": hotkeysCommand(Array(argv.dropFirst()))
case "help", "-h", "--help": print(usage)
default: fail("unknown command '\(argv[0])'\n\n" + usage)
}
