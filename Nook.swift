// Nook: a notch island for MacBooks with a notch (Apple silicon, macOS 15+).
import AppKit
import SwiftUI
import CoreAudio
import AudioToolbox
import EventKit
import UniformTypeIdentifiers

// position and duration in seconds; at is when position was read, so the bar can move between reads.
typealias Track = (app: String, title: String, artist: String, playing: Bool, position: Double, duration: Double, at: Date)
typealias Device = (name: String, battery: Int?)
typealias Lyric = (time: Double, text: String)
// A short message in the closed notch; page is what hovering it opens.
typealias Notice = (icon: String, image: NSImage?, title: String, detail: String, page: Page?)
let playerQueue = DispatchQueue(label: "nook.player")  // AppleScript can block for seconds: never on main
var notch = CGSize(width: 200, height: 32)  // real size is set at launch

enum Page: String, CaseIterable {
    case media = "Media", calendar = "Calendar", weather = "Weather", timer = "Timer"
    case notes = "Notes", shelf = "Shelf", bluetooth = "Bluetooth", system = "System"
    var icon: String {
        switch self {
        case .media: "music.note"
        case .calendar: "calendar"
        case .weather: "cloud.sun.fill"
        case .timer: "timer"
        case .notes: "note.text"
        case .shelf: "tray.full.fill"
        case .bluetooth: "headphones"
        case .system: "cpu"
        }
    }
}

struct Pomodoro {
    var end: Date? = nil  // set while running
    var left: Double = 25 * 60  // seconds left while paused
    var onBreak = false
    var length: Double { onBreak ? 5 * 60 : 25 * 60 }
    func remaining(_ now: Date) -> Double { end.map { max(0, $0.timeIntervalSince(now)) } ?? left }
}

struct Forecast: Decodable {
    struct Now: Decodable { let temperature_2m: Double; let weather_code: Int }
    struct Hours: Decodable { let time: [String]; let temperature_2m: [Double]; let weather_code: [Int] }
    struct Days: Decodable { let temperature_2m_max: [Double]; let temperature_2m_min: [Double] }
    let current: Now, hourly: Hours, daily: Days
}

final class Model: ObservableObject {
    @Published var expanded = false
    @Published var locked = false
    @Published var track: Track? = nil
    @Published var art: NSImage? = nil
    var skipEdge = Edge.trailing  // read by the slide animation when the song changes
    @Published var hud: (icon: String, level: Float, label: String)? = nil
    @Published var page: Page? = nil { didSet { if let page { lastPage = page; load(page) } } }
    var lastPage = Page.calendar
    @Published var snap: Int? = nil  // window snap: hovered tile, -1 for none, nil when not dragging a window
    @Published var shelf = (UserDefaults.standard.stringArray(forKey: "shelf") ?? []).map { URL(fileURLWithPath: $0) } {
        didSet { UserDefaults.standard.set(shelf.map(\.path), forKey: "shelf") }
    }
    @Published var events: [EKEvent] = []
    @Published var reminders: [EKReminder] = []
    @Published var forecast: Forecast? = nil
    @Published var city = ""
    @Published var devices: [Device] = []
    @Published var stats = (cpu: 0.0, ram: 0.0, disk: 0.0)
    @Published var pomodoro = Pomodoro()
    @Published var notice: Notice? = nil
    @Published var lyrics: [Lyric] = []
    @Published var dropping = false  // files are being dragged over the notch
    private var announced = Set<String>()  // events already shown as starting soon
    private var hideNotice: DispatchWorkItem?
    private var key = ""
    private var hideHUD: DispatchWorkItem?
    private var devicesLoaded = false
    private var ticks: [UInt32] = [0, 0, 0, 0]
    private var weatherAt = Date.distantPast
    let store = EKEventStore()

    init() {
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
            self?.loadCalendar()
        }
    }

    func load(_ p: Page) {
        switch p {
        case .calendar: loadCalendar()
        case .weather: loadWeather()
        case .system: sampleStats()
        default: break
        }
    }

    func showNotice(_ icon: String, _ title: String, _ detail: String, image: NSImage? = nil, page: Page? = nil, seconds: Double = 5) {
        withAnimation { notice = (icon, image, title, detail, page) }
        hideNotice?.cancel()
        hideNotice = DispatchWorkItem { [weak self] in withAnimation { self?.notice = nil } }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: hideNotice!)
    }

    func showHUD(_ icon: String, _ level: Float, _ label: String) {
        hud = (icon, level, label)
        hideHUD?.cancel()
        hideHUD = DispatchWorkItem { [weak self] in self?.hud = nil }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: hideHUD!)
    }

    // MARK: Media

    func refresh() {
        playerQueue.async { let t = Player.current(); DispatchQueue.main.async { self.apply(t) } }
    }

    private func apply(_ t: Track?) {
        let k = t.map { "\($0.app)|\($0.title)|\($0.artist)" } ?? ""
        guard k != key else { track = t; return }  // same song: only play state changed
        key = k
        withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { track = t; art = nil }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.skipEdge = .trailing }  // songs that end on their own slide in from the right
        lyrics = []
        guard let t else { return }
        Player.artwork(t.app) { [weak self] img in if self?.key == k { self?.art = img } }
        fetchLyrics(t, k)
    }

    // Synced lyrics from LRCLIB (free, no key). Songs it doesn't know simply show no lyrics.
    func fetchLyrics(_ t: Track, _ k: String) {
        var c = URLComponents(string: "https://lrclib.net/api/get")!
        c.queryItems = [.init(name: "track_name", value: t.title), .init(name: "artist_name", value: t.artist)]
        var req = URLRequest(url: c.url!)
        req.setValue("Nook (https://github.com/hirquitik/nook)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { d, _, _ in
            let lrc = (d.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["syncedLyrics"] as? String
            let ls = parseLRC(lrc ?? "")
            DispatchQueue.main.async { if self.key == k { self.lyrics = ls } }
        }.resume()
    }

    func skip(_ cmd: String) {
        guard let t = track else { return }
        skipEdge = cmd == "next track" ? .trailing : .leading
        Player.send(t.app, cmd)
        refresh()  // serial queue: runs after the command
    }

    func seek(_ seconds: Double) {
        guard let t = track else { return }
        track = (t.app, t.title, t.artist, t.playing, seconds, t.duration, Date())  // move the bar now, not on the next read
        Player.send(t.app, "set player position to \(Int(seconds))")  // Int: a decimal comma would break the script
    }

    // MARK: Calendar and to-dos (macOS Calendar and Reminders)

    func loadCalendar() {
        store.requestFullAccessToEvents { ok, _ in
            guard ok else { return }
            let today = Calendar.current.startOfDay(for: Date())
            let ev = self.store.events(matching: self.store.predicateForEvents(withStart: today - 3 * 86400, end: today + 4 * 86400, calendars: nil))
            DispatchQueue.main.async { self.events = ev.sorted { $0.startDate < $1.startDate }; self.announceEvents() }
        }
        store.requestFullAccessToReminders { ok, _ in
            guard ok else { return }
            self.store.fetchReminders(matching: self.store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)) { r in
                DispatchQueue.main.async { self.reminders = r ?? [] }
            }
        }
    }

    // Events starting in the next 10 minutes show once in the closed notch.
    func announceEvents() {
        let now = Date()
        for e in events where !e.isAllDay && e.startDate > now && e.startDate <= now + 600 && !announced.contains(e.eventIdentifier) {
            announced.insert(e.eventIdentifier)
            showNotice("calendar", "Event", "\(e.title ?? "") · \(e.startDate.formatted(date: .omitted, time: .shortened))", page: .calendar, seconds: 10)
        }
    }

    func complete(_ r: EKReminder) {
        r.isCompleted = true
        try? store.save(r, commit: true)
        reminders.removeAll { $0 == r }
    }

    func deleteReminder(_ r: EKReminder) {
        try? store.remove(r, commit: true)
        reminders.removeAll { $0 == r }
    }

    func addReminder(_ title: String) {
        guard !title.isEmpty, let list = store.defaultCalendarForNewReminders() else { return }
        let r = EKReminder(eventStore: store)
        r.title = title
        r.calendar = list
        try? store.save(r, commit: true)
        loadCalendar()
    }

    // MARK: Weather (Open-Meteo, no key)

    // Place from the city typed on the Weather page, else from the IP address (like Apple apps
    // without Location access), else Istanbul.
    func loadWeather(force: Bool = false) {
        guard force || Date().timeIntervalSince(weatherAt) > 1800 else { return }
        let city = UserDefaults.standard.string(forKey: "city") ?? ""
        if !city.isEmpty {
            var c = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")!
            c.queryItems = [.init(name: "name", value: city), .init(name: "count", value: "1")]
            getJSON(c.url!) { j in
                let r = (j?["results"] as? [[String: Any]])?.first
                if let lat = r?["latitude"] as? Double, let lon = r?["longitude"] as? Double { self.fetchWeather(lat, lon, r?["name"] as? String ?? city) }
                else { self.city = "\(city) not found" }
            }
        } else {
            getJSON(URL(string: "https://ipinfo.io/json")!) { j in
                let ll = (j?["loc"] as? String)?.split(separator: ",").compactMap { Double($0) } ?? []
                if ll.count == 2 { self.fetchWeather(ll[0], ll[1], j?["city"] as? String ?? "") }
                else { self.fetchWeather(41.01, 28.98, "Istanbul") }
            }
        }
    }

    // done runs on main.
    func getJSON(_ url: URL, _ done: @escaping ([String: Any]?) -> Void) {
        URLSession.shared.dataTask(with: url) { d, _, _ in
            let j = d.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            DispatchQueue.main.async { done(j) }
        }.resume()
    }

    func fetchWeather(_ lat: Double, _ lon: Double, _ name: String) {
        let unit = Locale.current.measurementSystem == .us ? "&temperature_unit=fahrenheit" : ""
        let url = URL(string: "https://api.open-meteo.com/v1/forecast?latitude=\(lat)&longitude=\(lon)&current=temperature_2m,weather_code&hourly=temperature_2m,weather_code&forecast_hours=6&daily=temperature_2m_max,temperature_2m_min&forecast_days=1&timezone=auto\(unit)")!
        URLSession.shared.dataTask(with: url) { d, _, _ in
            let f = d.flatMap { try? JSONDecoder().decode(Forecast.self, from: $0) }
            DispatchQueue.main.async { if let f { self.forecast = f; self.city = name; self.weatherAt = Date() } }
        }.resume()
    }

    // MARK: Pomodoro

    func toggleTimer() {
        if let e = pomodoro.end { pomodoro.left = max(0, e.timeIntervalSinceNow); pomodoro.end = nil }
        else { pomodoro.end = Date() + pomodoro.left }
    }

    // Called every second.
    func tick() {
        if page == .system { sampleStats() }
        guard let e = pomodoro.end, e <= Date() else { return }
        NSSound(named: "Glass")?.play()
        pomodoro.onBreak.toggle()
        pomodoro.left = pomodoro.length
        pomodoro.end = Date() + pomodoro.left
        showNotice(pomodoro.onBreak ? "cup.and.saucer.fill" : "timer", pomodoro.onBreak ? "Break time" : "Back to focus", clock(pomodoro.left), page: .timer)
    }

    // MARK: Bluetooth

    func loadDevices() {
        DispatchQueue.global(qos: .utility).async {
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
            p.arguments = ["SPBluetoothDataType", "-json"]
            p.standardOutput = out
            guard (try? p.run()) != nil else { return }
            let list = bluetoothDevices(out.fileHandleForReading.readDataToEndOfFile())
            DispatchQueue.main.async { self.setDevices(list) }
        }
    }

    private func setDevices(_ list: [Device]) {
        if devicesLoaded {
            for d in list {
                let old = devices.first { $0.name == d.name }
                let level = d.battery.map { "\($0)%" } ?? "Connected"
                if old == nil { showNotice("headphones", d.name, level, page: .bluetooth) }
                else if let b = d.battery, b <= 20, (old?.battery ?? 100) > 20 { showNotice("battery.25", d.name, "Low · \(level)", page: .bluetooth) }
            }
        }
        devicesLoaded = true
        devices = list
    }

    // MARK: Drop actions

    func drop(_ action: String, _ urls: [URL]) {
        dropping = false
        switch action {
        case "Shelf":
            shelf += urls.filter { !shelf.contains($0) }
            page = .shelf
        case "iCloud":
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = urls.allSatisfy { (try? FileManager.default.copyItem(at: $0, to: iCloudDrive.appendingPathComponent($0.lastPathComponent))) != nil }
                DispatchQueue.main.async { self.showNotice("icloud.and.arrow.up", "iCloud Drive", ok ? "Saved" : "Couldn't save (same name?)") }
            }
        case "AirDrop": NSSharingService(named: .sendViaAirDrop)?.perform(withItems: urls)
        case "Open": urls.forEach { NSWorkspace.shared.open($0) }
        case "Zip": zip(urls)
        case "Trash": NSWorkspace.shared.recycle(urls) { done, _ in self.showNotice("trash", "Trash", "\(done.count) moved") }
        default: break
        }
    }

    // Each file becomes name.zip next to it.
    func zip(_ urls: [URL]) {
        DispatchQueue.global(qos: .userInitiated).async {
            for u in urls where u.pathExtension != "zip" {
                let out = u.appendingPathExtension("zip"), p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                p.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", u.path, out.path]
                guard (try? p.run()) != nil else { continue }
                p.waitUntilExit()
                if p.terminationStatus == 0 { DispatchQueue.main.async { self.showNotice("doc.zipper", "Zipped", out.lastPathComponent) } }
            }
        }
    }

    // MARK: System monitor

    func sampleStats() {
        var cpu = host_cpu_load_info(), n = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / 4)
        _ = withUnsafeMutablePointer(to: &cpu) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &n) } }
        let t = [cpu.cpu_ticks.0, cpu.cpu_ticks.1, cpu.cpu_ticks.2, cpu.cpu_ticks.3]  // user, system, idle, nice
        let d = Swift.zip(t, ticks).map { Double($0 &- $1) }
        ticks = t
        var vm = vm_statistics64(), m = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / 4)
        _ = withUnsafeMutablePointer(to: &vm) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(m)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &m) } }
        // Same sum as Activity Monitor's "Memory Used": app memory + wired + compressed.
        let pages = max(0, Int(vm.internal_page_count) - Int(vm.purgeable_count)) + Int(vm.wire_count) + Int(vm.compressor_page_count)
        let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        stats = ((d[0] + d[1] + d[3]) / max(1, d.reduce(0, +)),
                 Double(pages * Int(getpagesize())) / Double(ProcessInfo.processInfo.physicalMemory),
                 1 - Double(v?.volumeAvailableCapacityForImportantUsage ?? 0) / Double(max(1, v?.volumeTotalCapacity ?? 1)))
    }

    // MARK: Layout

    enum Live { case hud, notice, timer, media, none }

    // What the closed notch shows on its sides, most urgent first.
    var live: Live { hud != nil ? .hud : notice != nil ? .notice : pomodoro.end != nil ? .timer : track?.playing == true ? .media : .none }

    // Page that hovering the notch opens.
    var hoverPage: Page? {
        switch live {
        case .notice: notice?.page ?? (track != nil ? .media : nil)
        case .timer: .timer
        default: track != nil ? .media : nil
        }
    }

    var size: CGSize {
        if page != nil || snap != nil { return CGSize(width: 600, height: 230) }
        if dropping { return CGSize(width: 600, height: notch.height + 120) }
        if expanded { return CGSize(width: notch.width * 1.2, height: notch.height * 1.2) }
        let wing: CGFloat = switch live { case .hud: 100; case .notice: 170; case .timer: 80; case .media: 50; case .none: 0 }
        return CGSize(width: notch.width + 2 * wing, height: notch.height)
    }
}

enum Player {
    // Only query players that are already running, so we never launch them.
    static let apps = [("Music", "com.apple.Music"), ("Spotify", "com.spotify.client")]

    static func script(_ src: String) -> NSAppleEventDescriptor? {
        var err: NSDictionary?
        return NSAppleScript(source: "with timeout of 2 seconds\n\(src)\nend timeout")?.executeAndReturnError(&err)
    }

    // Prefers a player that is playing, so a paused Music track never hides Spotify.
    static func current() -> Track? {
        var found: [Track] = []
        for (name, id) in apps where !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty {
            let dur = name == "Spotify" ? "((duration of current track) div 1000)" : "((duration of current track) as integer)"  // Spotify gives ms
            let s = """
            tell application "\(name)"
              if player state is stopped then return ""
              return (name of current track) & "\\n" & (artist of current track) & "\\n" & (player state as string) & "\\n" & (player position as integer) & "\\n" & \(dur)
            end tell
            """
            let p = script(s)?.stringValue?.components(separatedBy: "\n") ?? []
            if p.count == 5 { found.append((name, p[0], p[1], p[2] == "playing", Double(p[3]) ?? 0, Double(p[4]) ?? 0, Date())) }
        }
        return found.first { $0.playing } ?? found.first
    }

    // Calls done on main.
    static func artwork(_ app: String, _ done: @escaping (NSImage?) -> Void) {
        playerQueue.async {
            if app == "Music" {
                let img = (script("tell application \"Music\" to return raw data of artwork 1 of current track")?.data).flatMap { NSImage(data: $0) }
                return DispatchQueue.main.async { done(img) }
            }
            guard let s = script("tell application \"Spotify\" to return artwork url of current track")?.stringValue,
                  let url = URL(string: s) else { return DispatchQueue.main.async { done(nil) } }
            URLSession.shared.dataTask(with: url) { d, _, _ in
                DispatchQueue.main.async { done(d.flatMap { NSImage(data: $0) }) }
            }.resume()
        }
    }

    static func send(_ app: String, _ cmd: String) { playerQueue.async { _ = script("tell application \"\(app)\" to \(cmd)") } }
}

enum Volume {
    static var device: AudioObjectID {
        var id = AudioObjectID(0), size = UInt32(MemoryLayout<AudioObjectID>.size)
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id)
        return id
    }

    static func addr(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        .init(mSelector: sel, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    }

    static func read<T>(_ sel: AudioObjectPropertySelector, _ v: T) -> T {
        var v = v, s = UInt32(MemoryLayout<T>.size), a = addr(sel)
        AudioObjectGetPropertyData(device, &a, 0, nil, &s, &v)
        return v
    }

    static func write<T>(_ sel: AudioObjectPropertySelector, _ v: T) {
        var v = v, a = addr(sel)
        AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(MemoryLayout<T>.size), &v)
    }

    static var level: Float { read(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, Float32(0)) }
    static var muted: Bool { read(kAudioDevicePropertyMute, UInt32(0)) != 0 }

    // HDMI/some USB outputs have no software volume: then we leave the keys to macOS.
    static var settable: Bool {
        var a = addr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume), b: DarwinBoolean = false
        return AudioObjectIsPropertySettable(device, &a, &b) == noErr && b.boolValue
    }

    static func press(_ code: Int) {
        if code == 7 { return write(kAudioDevicePropertyMute, UInt32(muted ? 0 : 1)) }
        if code == 0 { write(kAudioDevicePropertyMute, UInt32(0)) }
        write(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, Float32(step(level, up: code == 0)))
    }
}

// Built-in display brightness. Apple silicon has no public API for it, so this uses the private DisplayServices framework.
enum Brightness {
    typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32
    static let lib = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
    static let getter = dlsym(lib, "DisplayServicesGetBrightness").map { unsafeBitCast($0, to: Get.self) }
    static let setter = dlsym(lib, "DisplayServicesSetBrightness").map { unsafeBitCast($0, to: Set.self) }
    static var onChange: ((Float) -> Void)?

    // nil when the lid is closed or the API is gone: then the keys go to macOS.
    static var display: CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8), n = UInt32(0)
        CGGetActiveDisplayList(8, &ids, &n)
        return ids.prefix(Int(n)).first { CGDisplayIsBuiltin($0) != 0 }
    }

    static func press(_ code: Int) -> Bool {
        guard let getter, let setter, let d = display else { return false }
        var v: Float = 0
        guard getter(d, &v) == 0 else { return false }
        let n = step(v, up: code == 2)
        _ = setter(d, n)
        onChange?(n)
        return true
    }
}

// One of 16 steps up or down, like macOS.
func step(_ v: Float, up: Bool) -> Float { min(1, max(0, ((v * 16).rounded() + (up ? 1 : -1)) / 16)) }

// Decodes an NX_SYSDEFINED media-key data1: volume up 0, down 1, brightness up 2, down 3, mute 7, and key-down.
func mediaKey(_ data1: Int) -> (code: Int, down: Bool)? {
    let code = (data1 & 0xFFFF0000) >> 16
    guard [0, 1, 2, 3, 7].contains(code) else { return nil }
    return (code, (data1 & 0xFF00) >> 8 == 0xA)
}

func elapsed(_ t: Track, _ now: Date) -> Double {
    min(t.duration, t.position + (t.playing ? now.timeIntervalSince(t.at) : 0))
}

func clock(_ s: Double) -> String { Duration.seconds(Int(s)).formatted(.time(pattern: .minuteSecond)) }

// dx is finger travel in points: swipe left for next, right for previous.
func swipeCommand(_ dx: CGFloat) -> String? { dx < -60 ? "next track" : dx > 60 ? "previous track" : nil }

func dayProgress(_ d: Date) -> Double { d.timeIntervalSince(Calendar.current.startOfDay(for: d)) / 86400 }

// WMO weather codes from Open-Meteo.
func weatherIcon(_ c: Int) -> String {
    switch c {
    case 0: "sun.max.fill"
    case 1...3: "cloud.sun.fill"
    case 45, 48: "cloud.fog.fill"
    case 71...77, 85, 86: "cloud.snow.fill"
    case 95...: "cloud.bolt.rain.fill"
    default: "cloud.rain.fill"
    }
}

// Connected devices from `system_profiler SPBluetoothDataType -json`, with the lowest battery
// (AirPods report left, right and case separately).
func bluetoothDevices(_ d: Data) -> [Device] {
    guard let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let list = (j["SPBluetoothDataType"] as? [[String: Any]])?.first?["device_connected"] as? [[String: [String: Any]]]
    else { return [] }
    return list.flatMap { $0.map { name, v in
        (name, ["device_batteryLevelMain", "device_batteryLevelLeft", "device_batteryLevelRight"]
            .compactMap { (v[$0] as? String).flatMap { Int($0.dropLast()) } }.min())
    } }
}

// LRC lines look like "[01:23.45] words".
func parseLRC(_ s: String) -> [Lyric] {
    s.split(separator: "\n").compactMap { line in
        guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return nil }
        let stamp = line[line.index(after: line.startIndex)..<close].split(separator: ":")
        guard stamp.count == 2, let m = Double(stamp[0]), let sec = Double(stamp[1]) else { return nil }
        return (m * 60 + sec, line[line.index(after: close)...].trimmingCharacters(in: .whitespaces))
    }
    .sorted { $0.time < $1.time }
}

func lyricLine(_ ls: [Lyric], _ t: Double) -> String { ls.last { $0.time <= t }?.text ?? "" }

let iCloudDrive = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")

// Tiles shown while files are dragged over the notch; iCloud only when iCloud Drive is on.
let dropTiles: [(name: String, icon: String, detail: String)] = [
    ("Shelf", "tray", "Keep here"), ("iCloud", "icloud.and.arrow.up", "Save to Drive"),
    ("AirDrop", "square.and.arrow.up", "Send nearby"), ("Open", "macwindow", "Default app"),
    ("Zip", "doc.zipper", "Compress"), ("Trash", "trash", "Move to Trash"),
].filter { $0.name != "iCloud" || FileManager.default.fileExists(atPath: iCloudDrive.path) }

// macOS has no API for other apps' notifications, so this reads the banner Notification Center
// is showing through Accessibility.
// shortcut: depends on how macOS lays out its banners; a macOS update can hide them from Nook.
enum Banners {
    static func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
    }

    static func find(_ e: AXUIElement, _ depth: Int) -> AXUIElement? {
        if (attr(e, kAXSubroleAttribute) as? String)?.hasPrefix("AXNotificationCenter") == true { return e }
        guard depth < 6 else { return nil }
        for c in attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] { if let f = find(c, depth + 1) { return f } }
        return nil
    }

    static func texts(_ e: AXUIElement, _ depth: Int = 0) -> [String] {
        let own = (attr(e, kAXRoleAttribute) as? String) == kAXStaticTextRole ? [attr(e, kAXValueAttribute) as? String ?? ""] : []
        guard depth < 6 else { return own }
        return own + (attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? []).flatMap { texts($0, depth + 1) }
    }

    // Reads the banner on screen and closes it, so it only shows in the notch.
    static func take() -> (app: String, title: String, body: String)? {
        guard let nc = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").first else { return nil }
        for w in attr(AXUIElementCreateApplication(nc.processIdentifier), kAXWindowsAttribute) as? [AXUIElement] ?? [] {
            guard let b = find(w, 0) else { continue }
            let found = banner(attr(b, kAXDescriptionAttribute) as? String ?? "", texts(b))
            var names: CFArray?
            AXUIElementCopyActionNames(b, &names)
            // Banners name their actions like "Name:Close\nTarget:…"; closing also clears it from Notification Center.
            if let close = (names as? [String])?.first(where: { $0.contains("Close") || $0 == "AXCancel" }) {
                AXUIElementPerformAction(b, close as CFString)
            }
            return found
        }
        return nil
    }
}

// The banner's description starts with the app name; its texts are title then body.
func banner(_ desc: String, _ texts: [String]) -> (app: String, title: String, body: String)? {
    let parts = desc.components(separatedBy: ", "), t = texts.filter { !$0.isEmpty }
    let title = t.first ?? (parts.count > 1 ? parts[1] : ""), body = t.count > 1 ? t.dropFirst().joined(separator: " ") : parts.dropFirst(2).joined(separator: ", ")
    return title.isEmpty && body.isEmpty ? nil : (parts[0], title, body)
}

// Window snap layouts: x, y from the top, width, height as parts of the usable screen.
let snapTiles: [(name: String, r: CGRect)] = [
    ("Left half", CGRect(x: 0, y: 0, width: 0.5, height: 1)), ("Right half", CGRect(x: 0.5, y: 0, width: 0.5, height: 1)),
    ("Full screen", CGRect(x: 0, y: 0, width: 1, height: 1)),
    ("Left third", CGRect(x: 0, y: 0, width: 1 / 3, height: 1)), ("Center third", CGRect(x: 1 / 3, y: 0, width: 1 / 3, height: 1)),
    ("Right third", CGRect(x: 2 / 3, y: 0, width: 1 / 3, height: 1)),
    ("Top left", CGRect(x: 0, y: 0, width: 0.5, height: 0.5)), ("Top right", CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5)),
    ("Bottom left", CGRect(x: 0, y: 0.5, width: 0.5, height: 0.5)), ("Bottom right", CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)),
]

// Accessibility puts the origin at the top left of the main screen; Cocoa at the bottom left.
func snapFrame(_ u: CGRect, visible v: CGRect, mainHeight h: CGFloat) -> CGRect {
    CGRect(x: v.minX + u.minX * v.width, y: h - v.maxY + u.minY * v.height, width: u.width * v.width, height: u.height * v.height)
}

func axWindow() -> AXUIElement? {
    guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
    var w: CFTypeRef?
    guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as CFString, &w) == .success else { return nil }
    return (w as! AXUIElement)
}

func axPosition(_ w: AXUIElement) -> CGPoint {
    var v: CFTypeRef?, p = CGPoint.zero
    if AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &v) == .success { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
    return p
}

func axSetFrame(_ w: AXUIElement, _ r: CGRect) {
    var p = r.origin, s = r.size
    for _ in 0..<2 {  // twice: resizing can push the window back, so place it again
        AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!)
        AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &s)!)
    }
}

var tap: CFMachPort?

// Swallows volume and brightness keys so the macOS pop-ups never show; Nook shows its own instead.
let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    let pass = Unmanaged.passUnretained(event)
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        return pass
    }
    guard type.rawValue == 14, let e = NSEvent(cgEvent: event), e.subtype.rawValue == 8,
          let k = mediaKey(e.data1) else { return pass }
    if k.code == 2 || k.code == 3 {
        guard Brightness.display != nil else { return pass }
        return !k.down || Brightness.press(k.code) ? nil : pass
    }
    guard Volume.settable else { return pass }
    if k.down { Volume.press(k.code) }
    return nil
}

struct IslandView: View {
    @ObservedObject var m: Model
    @AppStorage("notes") var notes = ""
    @State var newTodo = ""
    @State var dropTarget: String? = nil
    @State var day = Calendar.current.startOfDay(for: Date())  // chosen day on the calendar page
    @State var showTodos = false
    @State var cityInput = ""

    var body: some View {
        let open = m.page != nil || m.snap != nil
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                UnevenRoundedRectangle(bottomLeadingRadius: open || m.dropping ? 28 : 10, bottomTrailingRadius: open || m.dropping ? 28 : 10).fill(.black)
                if m.dropping {
                    dropMenu.padding(.top, notch.height + 4).padding(.horizontal, 16).transition(.opacity)
                } else if let s = m.snap {
                    snapView(s).padding(.top, notch.height + 10).padding(.horizontal, 20).transition(.opacity)
                } else if let p = m.page {
                    VStack(spacing: 10) {
                        tabBar
                        content(p).frame(maxHeight: .infinity)
                    }
                    .padding(.horizontal, 20).padding(.bottom, 14).transition(.opacity)
                } else if m.expanded {
                    // Hover only grows the notch; a click opens the last page.
                    Color.clear.contentShape(Rectangle()).onTapGesture { m.page = m.lastPage }
                        .accessibilityAddTraits(.isButton).accessibilityLabel("Open Nook")
                } else {
                    live.transition(.opacity)
                }
            }
            .frame(width: m.size.width, height: m.size.height)
            .clipped()
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: m.size)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .foregroundStyle(.white)
        .contextMenu { Button("Quit Nook") { NSApp.terminate(nil) } }
    }

    // Four page buttons on each side of the camera.
    var tabBar: some View {
        HStack(spacing: 0) {
            tabs(Page.allCases.prefix(4))
            Color.clear.frame(width: notch.width)
            tabs(Page.allCases.suffix(4))
        }
        .frame(height: notch.height)
    }

    func tabs(_ ps: ArraySlice<Page>) -> some View {
        HStack(spacing: 4) {
            ForEach(ps, id: \.self) { p in
                Button { m.page = p } label: {
                    Image(systemName: p.icon).frame(width: 34, height: 24)
                        .background(m.page == p ? .white.opacity(0.2) : .clear, in: Capsule())
                }
                .buttonStyle(.plain).accessibilityLabel(p.rawValue)
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder func content(_ p: Page) -> some View {
        switch p {
        case .media:
            if m.track != nil { PlayerView(m: m) } else { empty("Nothing playing in Music or Spotify") }
        case .calendar: calendar
        case .weather: weather
        case .timer: timer
        case .notes:
            TextEditor(text: $notes).font(.body).scrollContentBackground(.hidden)
                .padding(8).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        case .shelf:
            shelf.onDrop(of: [.fileURL], isTargeted: nil) { ps in loadURLs(ps) { m.drop("Shelf", $0) }; return true }
        case .bluetooth: bluetooth
        case .system: system
        }
    }

    func empty(_ s: String) -> some View { Text(s).foregroundStyle(.gray).frame(maxWidth: .infinity, maxHeight: .infinity) }

    // Header, then either the week with the chosen day's events, or the to-do list.
    var calendar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(showTodos ? "To do" : "Calendar").font(.headline)
                if !showTodos {
                    Text(day.formatted(.dateTime.month(.wide).year())).font(.callout).foregroundStyle(.gray)
                    Button("Today") { day = Calendar.current.startOfDay(for: Date()) }
                        .buttonStyle(.plain).font(.caption.bold()).padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.white.opacity(0.15), in: Capsule())
                }
                Spacer()
                ForEach([(false, "calendar", "Calendar"), (true, "checklist", "To do")], id: \.0) { todo, icon, name in
                    Button { showTodos = todo } label: {
                        Image(systemName: icon).foregroundStyle(showTodos == todo ? .blue : .gray)
                    }
                    .buttonStyle(.plain).accessibilityLabel(name)
                }
            }
            if showTodos { todos } else { week }
        }
    }

    var week: some View {
        let cal = Calendar.current, today = cal.startOfDay(for: Date())
        let days = (-3...3).compactMap { cal.date(byAdding: .day, value: $0, to: today) }
        let dayEvents = m.events.filter { cal.isDate($0.startDate, inSameDayAs: day) || ($0.startDate < day && $0.endDate > day) }
        return HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 0) {
                Text(day.formatted(.dateTime.month(.abbreviated))).font(.system(size: 30, weight: .bold))
                Text(day.formatted(.dateTime.year())).font(.callout).foregroundStyle(.gray)
            }
            .padding(.top, 10)
            HStack(spacing: 4) {
                ForEach(days, id: \.self) { d in
                    let picked = cal.isDate(d, inSameDayAs: day), isToday = d == today
                    Button { day = d } label: {
                        VStack(spacing: 4) {
                            Text(d.formatted(.dateTime.weekday(.abbreviated)).uppercased()).font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(isToday ? .blue : .gray)
                            Text(d.formatted(.dateTime.day())).font(.system(size: picked ? 26 : 20, weight: picked ? .bold : .regular))
                                .foregroundStyle(picked ? .blue : .white)
                            Circle().fill(m.events.contains { cal.isDate($0.startDate, inSameDayAs: d) } ? (picked ? .blue : .gray) : .clear)
                                .frame(width: 4, height: 4)
                        }
                        .frame(width: 32).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(d.formatted(date: .complete, time: .omitted))
                }
            }
            .padding(.top, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if dayEvents.isEmpty { Text("No events").font(.callout).foregroundStyle(.gray) }
                    ForEach(dayEvents, id: \.eventIdentifier) { e in
                        HStack(alignment: .top, spacing: 10) {
                            VStack(alignment: .trailing, spacing: 1) {
                                Text(e.isAllDay ? "All day" : e.startDate.formatted(date: .omitted, time: .shortened)).foregroundStyle(.blue)
                                if !e.isAllDay { Text(e.endDate.formatted(date: .omitted, time: .shortened)).foregroundStyle(.gray) }
                            }
                            .font(.caption.monospacedDigit()).frame(width: 52, alignment: .trailing)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(e.title ?? "").font(.callout.weight(.semibold)).lineLimit(1)
                                if let loc = e.location, !loc.isEmpty {
                                    Label(loc, systemImage: "mappin").font(.caption).foregroundStyle(.gray).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                            Circle().fill(Color(cgColor: e.calendar.cgColor)).frame(width: 6, height: 6).padding(.top, 5)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .scrollIndicators(.never)
        }
    }

    var todos: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(m.reminders, id: \.calendarItemIdentifier) { r in
                    HStack {
                        Button { m.complete(r) } label: { Image(systemName: "circle") }
                            .buttonStyle(.plain).accessibilityLabel("Complete \(r.title ?? "")")
                        Text(r.title ?? "").font(.callout).lineLimit(1)
                    }
                    .contextMenu { Button("Delete") { m.deleteReminder(r) } }
                }
                TextField("Add a to-do", text: $newTodo).textFieldStyle(.plain).font(.callout)
                    .onSubmit { m.addReminder(newTodo); newTodo = "" }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
    }

    @ViewBuilder var weather: some View {
        if let f = m.forecast {
            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 4) {
                    // Type a city and press Return; leave it empty to follow the IP address.
                    TextField(m.city.isEmpty ? "City" : m.city, text: $cityInput).textFieldStyle(.plain).font(.headline)
                        .onSubmit { UserDefaults.standard.set(cityInput, forKey: "city"); cityInput = ""; m.loadWeather(force: true) }
                        .accessibilityLabel("City, \(m.city)")
                    HStack {
                        Image(systemName: weatherIcon(f.current.weather_code)).symbolRenderingMode(.multicolor).font(.largeTitle)
                        Text("\(Int(f.current.temperature_2m.rounded()))°").font(.system(size: 44, weight: .light))
                    }
                    Text("H \(Int(f.daily.temperature_2m_max.first ?? 0))°  L \(Int(f.daily.temperature_2m_min.first ?? 0))°")
                        .font(.callout).foregroundStyle(.gray)
                }
                Spacer()
                ForEach(f.hourly.time.indices, id: \.self) { i in
                    VStack(spacing: 8) {
                        Text(f.hourly.time[i].suffix(5).prefix(2)).font(.caption).foregroundStyle(.gray)
                        Image(systemName: weatherIcon(f.hourly.weather_code[i])).symbolRenderingMode(.multicolor)
                        Text("\(Int(f.hourly.temperature_2m[i].rounded()))°").font(.callout)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    var timer: some View {
        TimelineView(.periodic(from: .now, by: 1)) { c in
            let t = m.pomodoro, left = t.remaining(c.date)
            HStack(spacing: 30) {
                ZStack {
                    Circle().stroke(.white.opacity(0.2), lineWidth: 8)
                    Circle().trim(from: 0, to: 1 - left / t.length)
                        .stroke(t.onBreak ? .green : .orange, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text(clock(left)).font(.title2.monospacedDigit())
                }
                .frame(width: 130, height: 130)
                .accessibilityElement().accessibilityLabel("\(clock(left)) left")
                VStack(alignment: .leading, spacing: 14) {
                    Text(t.onBreak ? "Break" : "Focus").font(.title3.bold())
                    HStack(spacing: 18) {
                        Button { m.toggleTimer() } label: { Image(systemName: t.end == nil ? "play.fill" : "pause.fill").font(.title2) }
                            .buttonStyle(.plain).accessibilityLabel(t.end == nil ? "Start" : "Pause")
                        Button { m.pomodoro = Pomodoro() } label: { Image(systemName: "arrow.counterclockwise").font(.title2) }
                            .buttonStyle(.plain).accessibilityLabel("Reset")
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder var shelf: some View {
        if m.shelf.isEmpty {
            empty("Drop files on the notch to keep them here")
        } else {
            HStack(spacing: 16) {
                ScrollView(.horizontal) {
                    HStack(spacing: 12) {
                        ForEach(m.shelf, id: \.self) { u in
                            VStack(spacing: 4) {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: u.path)).resizable().frame(width: 52, height: 52)
                                Text(u.lastPathComponent).font(.caption2).lineLimit(1).frame(width: 70)
                            }
                            .onDrag { NSItemProvider(contentsOf: u) ?? NSItemProvider() }  // drag out to use the file
                            .contextMenu {
                                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([u]) }
                                Button("Remove from shelf") { m.shelf.removeAll { $0 == u } }
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 10) {
                    Button { NSSharingService(named: .sendViaAirDrop)?.perform(withItems: m.shelf) } label: { Label("AirDrop", systemImage: "airplayaudio") }
                    Button { m.zip(m.shelf) } label: { Label("Zip", systemImage: "doc.zipper") }
                    Button { m.shelf = [] } label: { Label("Clear", systemImage: "xmark.circle") }
                }
                .buttonStyle(.plain).font(.callout)
            }
        }
    }

    @ViewBuilder var bluetooth: some View {
        if m.devices.isEmpty {
            empty("No Bluetooth devices connected")
        } else {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(m.devices, id: \.name) { d in
                    HStack {
                        Text(d.name).lineLimit(1)
                        Spacer()
                        if let b = d.battery {
                            ProgressView(value: Double(b) / 100).tint(b <= 20 ? .red : .green).frame(width: 80)
                            Text("\(b)%").monospacedDigit().frame(width: 40, alignment: .trailing)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
                Spacer(minLength: 0)
            }
        }
    }

    var system: some View {
        HStack(spacing: 50) {
            gauge("CPU", m.stats.cpu)
            gauge("Memory", m.stats.ram)
            gauge("Disk", m.stats.disk)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func gauge(_ name: String, _ v: Double) -> some View {
        VStack(spacing: 8) {
            Gauge(value: min(1, max(0, v))) { Text(name) } currentValueLabel: { Text("\(Int(v * 100))") }
                .gaugeStyle(.accessoryCircularCapacity).tint(v > 0.85 ? .red : .white).scaleEffect(1.3)
            Text(name).font(.caption).foregroundStyle(.gray).padding(.top, 6)
        }
        .accessibilityElement().accessibilityLabel("\(name) \(Int(v * 100)) percent")
    }

    // Layout tiles; the one under the pointer lights up.
    func snapView(_ sel: Int) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                ForEach(snapTiles.indices, id: \.self) { i in
                    GeometryReader { g in
                        let r = snapTiles[i].r
                        RoundedRectangle(cornerRadius: 3).fill(i == sel ? .white : .white.opacity(0.5))
                            .frame(width: g.size.width * r.width - 2, height: g.size.height * r.height - 2)
                            .offset(x: g.size.width * r.minX + 1, y: g.size.height * r.minY + 1)
                    }
                    .frame(height: 34)
                    .background(.white.opacity(i == sel ? 0.25 : 0.1), in: RoundedRectangle(cornerRadius: 5))
                }
            }
            Text(snapTiles.indices.contains(sel) ? snapTiles[sel].name : "Move onto a layout").font(.callout).foregroundStyle(.gray)
        }
    }

    // The closed notch: something on each side of the camera, or nothing.
    @ViewBuilder var live: some View {
        switch m.live {
        case .hud:
            if let h = m.hud {
                sides { Image(systemName: h.icon) } right: {
                    ProgressView(value: Double(h.level)).progressViewStyle(.linear).tint(.white).frame(width: 64)
                }
                .accessibilityElement().accessibilityLabel("\(h.label) \(Int(h.level * 100)) percent")
            }
        case .notice:
            if let n = m.notice {
                sides {
                    HStack(spacing: 6) {
                        if let img = n.image { Image(nsImage: img).resizable().frame(width: 18, height: 18) }
                        else { Image(systemName: n.icon) }
                        Text(n.title).lineLimit(1)
                    }
                } right: { Text(n.detail).lineLimit(1).foregroundStyle(.white.opacity(0.8)) }
                .font(.callout).accessibilityElement(children: .combine)
            }
        case .timer:
            TimelineView(.periodic(from: .now, by: 1)) { c in
                let t = m.pomodoro, left = t.remaining(c.date), color: Color = t.onBreak ? .green : .orange
                sides {
                    Circle().trim(from: 0, to: 1 - left / t.length).stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90)).background(Circle().stroke(color.opacity(0.25), lineWidth: 2.5)).frame(width: 15, height: 15)
                } right: { Text(clock(left)).font(.callout.monospacedDigit()).foregroundStyle(color) }
                .accessibilityElement().accessibilityLabel("\(t.onBreak ? "Break" : "Focus") timer, \(clock(left)) left")
            }
        case .media:
            sides {
                PlayerView(m: m).art(20, 5)
            } right: {
                TimelineView(.periodic(from: .now, by: 0.15)) { c in
                    let x = c.date.timeIntervalSinceReferenceDate
                    HStack(spacing: 2) {
                        ForEach(0..<4, id: \.self) { i in
                            Capsule().frame(width: 2.5, height: 4 + 9 * abs(sin(x * (2.1 + Double(i) * 0.7) + Double(i))))
                        }
                    }
                    .animation(.easeInOut(duration: 0.15), value: x)
                }
                .frame(height: 14)
            }
            .accessibilityElement().accessibilityLabel("Playing \(m.track?.title ?? "")")
        case .none:
            EmptyView()
        }
    }

    // Left content, the camera gap, right content; each side centered in its wing.
    func sides(@ViewBuilder _ left: () -> some View, @ViewBuilder right: () -> some View) -> some View {
        HStack(spacing: 0) {
            left().frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 14)
            Color.clear.frame(width: notch.width)
            right().frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 14)
        }
        .frame(height: notch.height)
    }

    // Drag files onto a tile to act on them.
    var dropMenu: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Drop to act", systemImage: "hand.raised").font(.caption).foregroundStyle(.gray)
            HStack(spacing: 0) {
                ForEach(dropTiles, id: \.name) { tile in
                    VStack(spacing: 4) {
                        Image(systemName: tile.icon).font(.title2).frame(height: 30)
                        Text(tile.name).font(.callout.bold())
                        Text(tile.detail).font(.caption2).foregroundStyle(.gray).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.white.opacity(dropTarget == tile.name ? 0.18 : 0), in: RoundedRectangle(cornerRadius: 14))
                    .scaleEffect(dropTarget == tile.name ? 1.05 : 1)
                    .animation(.spring(response: 0.25), value: dropTarget)
                    .onDrop(of: [.fileURL], isTargeted: Binding(get: { dropTarget == tile.name },
                                                                set: { dropTarget = $0 ? tile.name : dropTarget == tile.name ? nil : dropTarget })) { ps in
                        loadURLs(ps) { m.drop(tile.name, $0) }
                        return true
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding(.bottom, 12)
    }

    func loadURLs(_ ps: [NSItemProvider], _ done: @escaping ([URL]) -> Void) {
        let g = DispatchGroup(), lock = NSLock()
        var out: [URL] = []
        for p in ps {
            g.enter()
            _ = p.loadObject(ofClass: URL.self) { u, _ in
                if let u { lock.lock(); out.append(u); lock.unlock() }
                g.leave()
            }
        }
        g.notify(queue: .main) { done(out) }
    }
}

// Art, title, controls and the progress bar. Used in the notch and on the lock screen.
struct PlayerView: View {
    @ObservedObject var m: Model
    var big = false  // lock screen: large art on top, controls, then the bar (like an iPhone lock screen)
    @State private var scrub: Double? = nil  // 0...1 while dragging the bar

    var body: some View {
        if big, let t = m.track {
            VStack(spacing: 22) {
                art(240, 18).id(t.app + t.title + t.artist).transition(.push(from: m.skipEdge))
                    .shadow(color: .black.opacity(0.4), radius: 20)
                if !m.lyrics.isEmpty { lyric(t, .title3.weight(.semibold)) }
                controls(t, .system(size: 30), spacing: 48)
                if t.duration > 0 { progress(t).frame(width: 320) }
            }
            .shadow(color: .black.opacity(0.3), radius: 4)  // readable on bright wallpapers
        } else {
            VStack(spacing: 12) {
                row
                if let t = m.track, t.duration > 0 { progress(t) }
                if let t = m.track, !m.lyrics.isEmpty { lyric(t, .callout) }
            }
        }
    }

    // The line being sung now.
    func lyric(_ t: Track, _ font: Font) -> some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { c in
            let line = lyricLine(m.lyrics, elapsed(t, c.date))
            Text(line.isEmpty ? "♪" : line).font(font).lineLimit(1).foregroundStyle(.white.opacity(0.85))
                .id(line).transition(.opacity.combined(with: .move(edge: .bottom)))
                .animation(.easeInOut(duration: 0.3), value: line)
        }
        .frame(height: 22).clipped()
    }

    func art(_ size: CGFloat, _ radius: CGFloat) -> some View {
        Group {
            if let art = m.art { Image(nsImage: art).resizable().scaledToFill() }
            else { Image(systemName: "music.note").font(.system(size: size / 3)).frame(maxWidth: .infinity, maxHeight: .infinity).background(.gray.opacity(0.3)) }
        }
        .frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: radius))
        .accessibilityHidden(true)
    }

    func controls(_ t: Track, _ font: Font, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            button("backward.fill", label: "Previous track", font) { m.skip("previous track") }
            button(t.playing ? "pause.fill" : "play.fill", label: t.playing ? "Pause" : "Play", font) {
                Player.send(t.app, "playpause"); m.refresh()
            }
            button("forward.fill", label: "Next track", font) { m.skip("next track") }
        }
    }

    // Elapsed time, a round-ended bar, total time. Ticks every second while the island is open.
    func progress(_ t: Track) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let e = scrub.map { $0 * t.duration } ?? elapsed(t, ctx.date)
            HStack(spacing: 10) {
                if !big { Text(clock(e)) }  // lock screen shows the bar only
                // Click or drag anywhere on the bar to jump; the song moves when you let go.
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.25))
                        Capsule().fill(.white).frame(width: g.size.width * e / t.duration)
                    }
                    .frame(height: scrub == nil ? 5 : 8).frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { scrub = min(1, max(0, $0.location.x / g.size.width)) }
                        .onEnded { _ in if let f = scrub { m.seek(f * t.duration) }; scrub = nil })
                }
                .frame(height: 14)
                if !big { Text(clock(t.duration)) }
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.7))
            .accessibilityElement().accessibilityLabel("\(clock(e)) of \(clock(t.duration))")
            .accessibilityAdjustableAction { m.seek(min(t.duration, max(0, e + ($0 == .increment ? 10 : -10)))) }
        }
    }

    var row: some View {
        HStack(alignment: .center, spacing: 14) {
            if let t = m.track {
                // New id per song so skipping slides the old song out and the new one in.
                HStack(spacing: 14) {
                    art(56, 10)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t.title).font(.headline).lineLimit(1)
                        Text(t.artist).font(.subheadline).foregroundStyle(.gray).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .id(t.app + t.title + t.artist)
                .transition(.push(from: m.skipEdge))
                controls(t, .title3, spacing: 14)
            }
        }
    }

    func button(_ icon: String, label: String, _ font: Font, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(font) }
            .buttonStyle(.plain).accessibilityLabel(label)
    }
}

// Lock screen player between the clock and the user picture, only while something is loaded in Music or Spotify.
struct LockView: View {
    @ObservedObject var m: Model

    var body: some View {
        ZStack {
            if m.locked && m.track != nil {
                PlayerView(m: m, big: true).transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(.white)
        .animation(.easeInOut(duration: 0.3), value: m.locked && m.track != nil)
    }
}

// macOS has no public way to draw on the lock screen. This moves a window into a private SkyLight
// space that sits above it (level 400, "notification center at screen lock").
// shortcut: private API, can break in a macOS update; then the lock widget just doesn't appear.
func showAboveLockScreen(_ w: NSWindow) {
    let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    func fn<T>(_ name: String, _: T.Type) -> T? { dlsym(sky, name).map { unsafeBitCast($0, to: T.self) } }
    guard let conn = fn("SLSMainConnectionID", (@convention(c) () -> Int32).self),
          let create = fn("SLSSpaceCreate", (@convention(c) (Int32, Int32, Int32) -> UInt64).self),
          let level = fn("SLSSpaceSetAbsoluteLevel", (@convention(c) (Int32, UInt64, Int32) -> Int32).self),
          let show = fn("SLSShowSpaces", (@convention(c) (Int32, CFArray) -> Int32).self),
          let add = fn("SLSSpaceAddWindowsAndRemoveFromSpaces", (@convention(c) (Int32, UInt64, CFArray, Int32) -> Int32).self)
    else { return }
    let c = conn(), space = create(c, 1, 0)
    _ = level(c, space, 400)
    _ = show(c, [NSNumber(value: space)] as CFArray)
    _ = add(c, space, [NSNumber(value: w.windowNumber)] as CFArray, 7)
}

// Borderless panels can't take typing by default; notes and to-dos need it.
final class KeyPanel: NSPanel { override var canBecomeKey: Bool { true } }

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = Model()
    var panel: NSPanel!
    var lockPanel: NSPanel!
    var screen: NSScreen!
    var swipeX: CGFloat = 0
    var watchedDevice = AudioObjectID(0)
    var dragCount = 0  // drag pasteboard count at mouse-down: a change means files are being dragged
    var dragWindow: (AXUIElement, CGPoint)?  // window under a mouse drag and where it started

    // The island's area at the top center of the screen.
    func rect(_ s: CGSize) -> NSRect {
        let f = screen.frame
        return NSRect(x: f.midX - s.width / 2, y: f.maxY - s.height, width: s.width, height: s.height)
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        // Prefer the built-in display with a notch; fall back to the main screen.
        screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main!
        let f = screen.frame
        notch.height = max(screen.safeAreaInsets.top, NSStatusBar.system.thickness)
        if let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea { notch.width = r.minX - l.maxX }

        panel = KeyPanel(contentRect: rect(CGSize(width: 640, height: 260)),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar + 1  // above the menu bar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.contentView = NSHostingView(rootView: IslandView(m: model))
        panel.orderFrontRegardless()

        // Lock screen card, centered between the clock and the user picture. Its space is always shown,
        // so the window stays transparent and click-through unless the screen is locked.
        lockPanel = NSPanel(contentRect: NSRect(x: f.midX - 220, y: f.midY - 250, width: 440, height: 460),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        lockPanel.backgroundColor = .clear
        lockPanel.isOpaque = false
        lockPanel.hasShadow = false
        lockPanel.canBecomeVisibleWithoutLogin = true
        lockPanel.ignoresMouseEvents = true
        lockPanel.contentView = NSHostingView(rootView: LockView(m: model))
        lockPanel.orderFrontRegardless()
        showAboveLockScreen(lockPanel)
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            self?.model.locked = true; self?.model.refresh()
        }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            self?.model.locked = false
        }

        model.refresh()
        model.loadDevices()
        // Poll the mouse instead of tracking areas so the panel can stay click-through while collapsed.
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.hover() }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.model.tick() }
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.model.loadCalendar() }
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.readBanner() }  // fast, so the banner barely shows
        model.loadCalendar()
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.model.refresh()
            self?.model.loadDevices()
            if tap == nil { self?.installTap() }  // picks up Accessibility access once granted
        }

        NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in self?.swipe(e); return e }
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] e in self?.windowDrag(e) }
        Brightness.onChange = { [weak self] v in self?.model.showHUD("sun.max.fill", v, "Brightness") }
        watchVolume()
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        installTap()
    }

    func hover() {
        lockPanel.ignoresMouseEvents = !(model.locked && model.track != nil)
        guard model.snap == nil else { return }
        let mouse = NSEvent.mouseLocation
        let pressed = NSEvent.pressedMouseButtons & 1 == 1
        // Files dragged up to the notch open the drop menu.
        if pressed, !model.dropping, NSPasteboard(name: .drag).changeCount != dragCount, model.page == nil,
           rect(CGSize(width: notch.width + 80, height: notch.height + 30)).contains(mouse) {
            model.expanded = false
            model.dropping = true
            panel.ignoresMouseEvents = false
            return
        }
        if model.dropping {
            // Let a drop finish before closing; close if the drag ended or left.
            if !pressed || !rect(model.size).insetBy(dx: -40, dy: -40).contains(mouse) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [self] in
                    if NSEvent.pressedMouseButtons & 1 == 0 || !rect(model.size).insetBy(dx: -40, dy: -40).contains(NSEvent.mouseLocation) {
                        model.dropping = false
                        panel.ignoresMouseEvents = !model.expanded
                    }
                }
            }
            return
        }
        let want = rect(model.size).insetBy(dx: -4, dy: -4).contains(mouse)
        guard want != model.expanded else { return }
        model.expanded = want
        model.page = want ? model.hoverPage : nil
        panel.ignoresMouseEvents = !want
        if want { model.refresh() }
        else if panel.isKeyWindow { NSWorkspace.shared.frontmostApplication?.activate() }  // give typing back
    }

    var lastBanner = ""
    var readingBanner = false

    // Mirror a new notification banner in the notch, with the sending app's icon.
    func readBanner() {
        guard tap != nil, !readingBanner else { return }  // needs Accessibility, like the event tap; one read at a time
        readingBanner = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let b = Banners.take()
            DispatchQueue.main.async {
                self?.readingBanner = false
                guard let self, let b else { self?.lastBanner = ""; return }
                let key = "\(b.app)|\(b.title)|\(b.body)"
                guard key != self.lastBanner else { return }
                self.lastBanner = key
                let icon = NSWorkspace.shared.runningApplications.first { $0.localizedName == b.app }?.icon
                let who = b.app.isEmpty ? b.title : b.app, what = b.app.isEmpty ? b.body : [b.title, b.body].filter { !$0.isEmpty }.joined(separator: " · ")
                self.model.showNotice("bell.fill", who, what, image: icon, seconds: 6)
            }
        }
    }

    // Window snap: drag any window to the top of the screen, let go over a layout.
    func windowDrag(_ e: NSEvent) {
        switch e.type {
        case .leftMouseDown:
            dragWindow = nil
            dragCount = NSPasteboard(name: .drag).changeCount
        case .leftMouseDragged:
            guard let w = dragWindow ?? axWindow().map({ ($0, axPosition($0)) }) else { return }
            dragWindow = w
            let mouse = NSEvent.mouseLocation
            guard axPosition(w.0) != w.1, mouse.y > screen.frame.maxY - notch.height * 2 else { model.snap = nil; return }
            let r = rect(CGSize(width: 600, height: 230)).insetBy(dx: 20, dy: 0)
            let i = Int(floor((mouse.x - r.minX) / (r.width / CGFloat(snapTiles.count))))
            model.expanded = false
            model.page = nil
            model.snap = snapTiles.indices.contains(i) ? i : -1
        case .leftMouseUp:
            if let i = model.snap, i >= 0, let w = dragWindow?.0 {
                let to = snapFrame(snapTiles[i].r, visible: screen.visibleFrame, mainHeight: NSScreen.screens[0].frame.height)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { axSetFrame(w, to) }  // after macOS finishes its own drop
            }
            model.snap = nil
            dragWindow = nil
        default: break
        }
    }

    func swipe(_ e: NSEvent) {
        guard model.page == .media, !model.locked else { return }
        if e.phase == .began { swipeX = 0 }
        swipeX += e.isDirectionInvertedFromDevice ? e.scrollingDeltaX : -e.scrollingDeltaX
        if e.phase == .ended, let cmd = swipeCommand(swipeX) { model.skip(cmd) }
    }

    func installTap() {
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                eventsOfInterest: 1 << 14, callback: tapCallback, userInfo: nil)
        guard let tap else { return }  // nil until Nook has Accessibility access
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
    }

    func watchVolume() {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, .main) { [weak self] _, _ in self?.watchDevice() }
        watchDevice()
    }

    // shortcut: listeners on old output devices are never removed; harmless, they only re-show the HUD.
    func watchDevice() {
        let d = Volume.device
        guard d != watchedDevice else { return }
        watchedDevice = d
        for sel in [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyMute] {
            var a = Volume.addr(sel)
            AudioObjectAddPropertyListenerBlock(d, &a, .main) { [weak self] _, _ in
                let muted = Volume.muted, v = muted ? 0 : Volume.level
                self?.model.showHUD(v == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", v, muted ? "Muted, volume" : "Volume")
            }
        }
    }
}

// precondition, not assert: asserts are stripped from the -O build that build.sh makes.
if CommandLine.arguments.contains("--selftest") {
    precondition(mediaKey(0x000A00)! == (0, true))     // volume up, key down
    precondition(mediaKey(0x010B00)! == (1, false))    // volume down, key up
    precondition(mediaKey(0x020A00)! == (2, true))     // brightness up
    precondition(mediaKey(0x070A00)! == (7, true))     // mute
    precondition(mediaKey(0x100A00) == nil)            // play/pause is left alone
    precondition(step(0.5, up: true) == 9 / 16 && step(1, up: true) == 1 && step(0, up: false) == 0)
    precondition(swipeCommand(-100) == "next track" && swipeCommand(100) == "previous track" && swipeCommand(20) == nil)
    let t: Track = ("Music", "", "", true, 10, 200, Date(timeIntervalSince1970: 0))
    precondition(elapsed(t, Date(timeIntervalSince1970: 5)) == 15 && elapsed(t, Date(timeIntervalSince1970: 999)) == 200)
    precondition(clock(75) == "1:15" && clock(0) == "0:00")
    // Screen 1000x900 with a 100 pt menu bar: the usable area starts 100 pt from the top.
    precondition(snapFrame(snapTiles[0].r, visible: CGRect(x: 0, y: 0, width: 1000, height: 800), mainHeight: 900) == CGRect(x: 0, y: 100, width: 500, height: 800))
    precondition(snapFrame(snapTiles[9].r, visible: CGRect(x: 0, y: 0, width: 1000, height: 800), mainHeight: 900) == CGRect(x: 500, y: 500, width: 500, height: 400))
    let bt = #"{"SPBluetoothDataType":[{"device_connected":[{"AirPods":{"device_batteryLevelLeft":"80%","device_batteryLevelRight":"60%"}},{"Mouse":{}}]}]}"#
    let devs = bluetoothDevices(Data(bt.utf8))
    precondition(devs.count == 2 && devs[0] == ("AirPods", 60) && devs[1].battery == nil)
    precondition(bluetoothDevices(Data("junk".utf8)).isEmpty)
    precondition(weatherIcon(0) == "sun.max.fill" && weatherIcon(61) == "cloud.rain.fill" && weatherIcon(96) == "cloud.bolt.rain.fill")
    let noon = Calendar.current.startOfDay(for: Date()) + 43200
    precondition(abs(dayProgress(noon) - 0.5) < 0.05)  // DST days are 23 or 25 hours
    var p = Pomodoro(end: Date(timeIntervalSince1970: 100))
    precondition(p.remaining(Date(timeIntervalSince1970: 40)) == 60 && p.remaining(Date(timeIntervalSince1970: 200)) == 0)
    p.end = nil
    precondition(p.remaining(Date()) == 25 * 60)
    let ls = parseLRC("[00:01.50] one\n[01:02.00] two\nno stamp\n[00:03.00]")
    precondition(ls.count == 3 && ls[2].time == 62 && lyricLine(ls, 2) == "one" && lyricLine(ls, 0) == "" && lyricLine(ls, 4) == "" && lyricLine(ls, 70) == "two")
    precondition(banner("WhatsApp, Nora, Where are you?", ["Nora", "Where are you?"])! == ("WhatsApp", "Nora", "Where are you?"))
    precondition(banner("Mail, Ali, Hi there", [])! == ("Mail", "Ali", "Hi there"))
    precondition(banner("", []) == nil)
    print("selftest ok")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)  // no Dock icon; right-click the island to quit
app.run()
