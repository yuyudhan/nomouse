// Timing and resource probes for scripts/bench/macos.sh.
//
//   mac_bench overlay-level                 print the screen saver window level (nomouse's
//                                           label panels)
//   mac_bench usage <pid>                   print <pid>'s CPU time and memory as key=value:
//                                           cpu_ms, rss_kib, footprint_kib, peak_footprint_kib
//   mac_bench windows <pid> <min-layer>     print how many of <pid>'s windows are on screen at
//                                           <min-layer> or above
//   mac_bench layers <pid>                  print each of <pid>'s on-screen windows: layer,
//                                           x,y widthxheight (to find an app's overlay level)
//   mac_bench show <pid> <min-layer> <timeout-s> <chord>
//                                           press <chord> (such as ctrl+space) and poll every
//                                           millisecond until <pid> has more windows on screen
//                                           at <min-layer> or above than before; print the time
//                                           from the key going down to the poll that saw them
//                                           (ms), the polls made and the mean cost of one poll
//                                           (ms). Exits 1 on timeout.
//
// The overlay's appearing is read from the window list, which needs no Screen Recording
// permission; posting the key needs the Accessibility grant of the process running this.
import AppKit
import Darwin

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("mac_bench: \(message)\n".utf8))
    exit(1)
}

func pidArgument(_ argument: String) -> pid_t {
    guard let pid = pid_t(argument) else { fail("not a pid: \(argument)") }
    return pid
}

func intArgument(_ argument: String) -> Int {
    guard let value = Int(argument) else { fail("not a number: \(argument)") }
    return value
}

/// The on-screen windows of `pid`, front to back.
func onScreen(_ pid: pid_t) -> [[String: Any]] {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    return windows.filter { $0[kCGWindowOwnerPID as String] as? Int == Int(pid) }
}

func count(_ pid: pid_t, atLeast level: Int) -> Int {
    onScreen(pid).filter { $0[kCGWindowLayer as String] as? Int ?? 0 >= level }.count
}

/// Nanoseconds per mach absolute time unit: rusage CPU times are in those units.
func nanosecondsPerTick() -> Double {
    var timebase = mach_timebase_info_data_t()
    guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom != 0 else {
        fail("no mach timebase")
    }
    return Double(timebase.numer) / Double(timebase.denom)
}

func usage(_ pid: pid_t) -> rusage_info_v4 {
    var info = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
        }
    }
    guard status == 0 else { fail("cannot read the resource usage of \(pid): errno \(errno)") }
    return info
}

let named: [String: UInt16] = ["escape": 53, "return": 36, "tab": 48, "space": 49]

/// Modifier flags and the left-hand key that sets each one.
let modifierKeys: [(CGEventFlags, UInt16)] = [
    (.maskControl, 59), (.maskAlternate, 58), (.maskShift, 56), (.maskCommand, 55),
]

func chord(_ spec: String) -> (UInt16, CGEventFlags) {
    var flags: CGEventFlags = []
    var key = ""
    for part in spec.lowercased().split(separator: "+").map(String.init) {
        switch part {
        case "ctrl": flags.insert(.maskControl)
        case "alt": flags.insert(.maskAlternate)
        case "shift": flags.insert(.maskShift)
        case "meta", "cmd": flags.insert(.maskCommand)
        default: key = part
        }
    }
    guard let code = named[key] else { fail("unknown key in \(spec): use \(named.keys.sorted())") }
    return (code, flags)
}

func send(_ code: UInt16, down: Bool, _ flags: CGEventFlags) {
    let source = CGEventSource(stateID: .hidSystemState)
    guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else {
        fail("cannot create a key event")
    }
    event.flags = flags
    event.post(tap: .cghidEventTap)
}

func milliseconds(since start: UInt64) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
}

/// Presses `spec` as a real keyboard would (modifiers down first, up last) and polls for the
/// overlay from the main key going down; the key's release runs on another thread meanwhile.
func show(_ pid: pid_t, _ level: Int, _ timeout: Double, _ spec: String) {
    let (code, flags) = chord(spec)
    let held = modifierKeys.filter { flags.contains($0.0) }
    let before = count(pid, atLeast: level)
    var current: CGEventFlags = []
    for (flag, key) in held {
        current.insert(flag)
        send(key, down: true, current)
        usleep(15_000)
    }
    let start = DispatchTime.now().uptimeNanoseconds
    send(code, down: true, flags)
    let release = DispatchGroup()
    let pressed = current
    DispatchQueue.global().async(group: release) {
        var still = pressed
        usleep(15_000)
        send(code, down: false, flags)
        for (flag, key) in held.reversed() {
            usleep(15_000)
            still.remove(flag)
            send(key, down: false, still)
        }
    }
    var polls = 0
    var polling = 0.0
    var seen: Double?
    while milliseconds(since: start) < timeout * 1000 {
        let pollStart = DispatchTime.now().uptimeNanoseconds
        let now = count(pid, atLeast: level)
        polls += 1
        polling += milliseconds(since: pollStart)
        if now > before {
            seen = milliseconds(since: start)
            break
        }
        usleep(1000)
    }
    // Every key must be up again before exiting, or the system keeps a modifier held.
    release.wait()
    guard let elapsed = seen else { fail("no new window of \(pid) at layer \(level) within \(timeout) s") }
    print(String(format: "%.2f %d %.3f", elapsed, polls, polling / Double(polls)))
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else { fail("usage: mac_bench <command> [arguments]") }
switch (command, arguments.count) {
case ("overlay-level", 1):
    print(Int(CGWindowLevelForKey(.screenSaverWindow)))
case ("usage", 2):
    let info = usage(pidArgument(arguments[1]))
    let cpu = Double(info.ri_user_time + info.ri_system_time) * nanosecondsPerTick() / 1_000_000
    print(String(format: "cpu_ms=%.3f", cpu))
    print("rss_kib=\(info.ri_resident_size / 1024)")
    print("footprint_kib=\(info.ri_phys_footprint / 1024)")
    print("peak_footprint_kib=\(info.ri_lifetime_max_phys_footprint / 1024)")
case ("windows", 3):
    print(count(pidArgument(arguments[1]), atLeast: intArgument(arguments[2])))
case ("layers", 2):
    for window in onScreen(pidArgument(arguments[1])) {
        let layer = window[kCGWindowLayer as String] as? Int ?? 0
        var frame = CGRect.null
        if let dictionary = window[kCGWindowBounds as String] as? NSDictionary,
            let rect = CGRect(dictionaryRepresentation: dictionary)
        {
            frame = rect
        }
        print("\(layer) \(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))")
    }
case ("show", 5):
    guard let timeout = Double(arguments[3]) else { fail("not a number: \(arguments[3])") }
    show(pidArgument(arguments[1]), intArgument(arguments[2]), timeout, arguments[4])
default:
    fail("unknown command: \(arguments.joined(separator: " "))")
}
