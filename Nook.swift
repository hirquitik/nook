// Nook: a notch island for MacBooks with a notch (Apple silicon, macOS 15+).
import AppKit
import SwiftUI
import CoreAudio
import AudioToolbox

// position and duration in seconds; at is when position was read, so the bar can move between reads.
typealias Track = (app: String, title: String, artist: String, playing: Bool, position: Double, duration: Double, at: Date)
let playerQueue = DispatchQueue(label: "nook.player")  // AppleScript can block for seconds: never on main

final class Model: ObservableObject {
    @Published var expanded = false
    @Published var locked = false
    @Published var track: Track? = nil
    @Published var art: NSImage? = nil
    var skipEdge = Edge.trailing  // read by the slide animation when the song changes
    @Published var hud: (icon: String, level: Float, label: String)? = nil
    private var key = ""

    func refresh() {
        playerQueue.async { let t = Player.current(); DispatchQueue.main.async { self.apply(t) } }
    }

    private func apply(_ t: Track?) {
        let k = t.map { "\($0.app)|\($0.title)|\($0.artist)" } ?? ""
        guard k != key else { track = t; return }  // same song: only play state changed
        key = k
        withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { track = t; art = nil }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.skipEdge = .trailing }  // songs that end on their own slide in from the right
        if let t { Player.artwork(t.app) { [weak self] img in if self?.key == k { self?.art = img } } }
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
    let notch: CGSize
    var open: Bool { m.expanded && m.track != nil }
    var width: CGFloat { open ? 440 : m.expanded ? notch.width * 1.2 : m.hud != nil ? notch.width + 200 : notch.width }
    var height: CGFloat { open ? 175 : m.expanded ? notch.height * 1.2 : notch.height }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                UnevenRoundedRectangle(bottomLeadingRadius: open ? 28 : 10,
                                       bottomTrailingRadius: open ? 28 : 10)
                    .fill(.black)
                if open {
                    PlayerView(m: m).padding(.top, notch.height + 6).padding(.horizontal, 20).transition(.opacity)
                } else if !m.expanded, let h = m.hud {
                    hud(h).transition(.opacity)
                }
            }
            .frame(width: width, height: height)
            .clipped()
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: width)
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: height)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .foregroundStyle(.white)
        .contextMenu { Button("Quit Nook") { NSApp.terminate(nil) } }
    }

    // Icon on the left of the notch, level bar on the right.
    func hud(_ h: (icon: String, level: Float, label: String)) -> some View {
        HStack(spacing: 0) {
            Image(systemName: h.icon).frame(width: 100)
            Color.clear.frame(width: notch.width)
            ProgressView(value: Double(h.level)).progressViewStyle(.linear).tint(.white)
                .frame(width: 70).padding(.trailing, 30)
        }
        .frame(height: notch.height)
        .accessibilityElement().accessibilityLabel("\(h.label) \(Int(h.level * 100)) percent")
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
                controls(t, .system(size: 30), spacing: 48)
                if t.duration > 0 { progress(t).frame(width: 320) }
            }
            .shadow(color: .black.opacity(0.3), radius: 4)  // readable on bright wallpapers
        } else {
            VStack(spacing: 12) {
                row
                if let t = m.track, t.duration > 0 { progress(t) }
            }
        }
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

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = Model()
    var panel: NSPanel!
    var lockPanel: NSPanel!
    var swipeX: CGFloat = 0
    var hideHUD: DispatchWorkItem?
    var watchedDevice = AudioObjectID(0)

    func applicationDidFinishLaunching(_ n: Notification) {
        // Prefer the built-in display with a notch; fall back to the main screen.
        let screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main!
        let f = screen.frame
        var notch = CGSize(width: 200, height: max(screen.safeAreaInsets.top, NSStatusBar.system.thickness))
        if let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            notch.width = r.minX - l.maxX
        }

        let size = NSSize(width: 480, height: 200)
        panel = NSPanel(contentRect: NSRect(x: f.midX - size.width / 2, y: f.maxY - size.height, width: size.width, height: size.height),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar + 1  // above the menu bar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.contentView = NSHostingView(rootView: IslandView(m: model, notch: notch))
        panel.orderFrontRegardless()

        let collapsedRect = NSRect(x: f.midX - notch.width / 2, y: f.maxY - notch.height, width: notch.width, height: notch.height)
        let expandedRect = NSRect(x: f.midX - 220, y: f.maxY - 175, width: 440, height: 175)
        let grownRect = NSRect(x: f.midX - notch.width * 0.6, y: f.maxY - notch.height * 1.2, width: notch.width * 1.2, height: notch.height * 1.2)

        // Lock screen card, centered between the clock and the user picture. Its space is always shown,
        // so the window stays transparent and click-through unless the screen is locked.
        lockPanel = NSPanel(contentRect: NSRect(x: f.midX - 220, y: f.midY - 220, width: 440, height: 400),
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
        // Poll the mouse instead of tracking areas so the panel can stay click-through while collapsed.
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.lockPanel.ignoresMouseEvents = !(self.model.locked && self.model.track != nil)
            let zone = !self.model.expanded ? collapsedRect : self.model.track != nil ? expandedRect : grownRect
            let want = zone.insetBy(dx: -4, dy: -4).contains(NSEvent.mouseLocation)
            if want != self.model.expanded {
                self.model.expanded = want
                self.panel.ignoresMouseEvents = !want
                if want { self.model.refresh() }
            }
        }
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.model.refresh()
            if tap == nil { self?.installTap() }  // picks up Accessibility access once granted
        }

        NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in self?.swipe(e); return e }
        Brightness.onChange = { [weak self] v in self?.showHUD("sun.max.fill", v, "Brightness") }
        watchVolume()
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        installTap()
    }

    func swipe(_ e: NSEvent) {
        guard model.expanded, !model.locked else { return }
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
                self?.showHUD(v == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", v, muted ? "Muted, volume" : "Volume")
            }
        }
    }

    func showHUD(_ icon: String, _ level: Float, _ label: String) {
        model.hud = (icon, level, label)
        hideHUD?.cancel()
        hideHUD = DispatchWorkItem { [weak self] in self?.model.hud = nil }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: hideHUD!)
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
    print("selftest ok")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)  // no Dock icon; right-click the island to quit
app.run()
