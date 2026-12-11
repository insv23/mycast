// mycast-helper is the system-level half of mycast. It watches the keyboard
// with an active CGEventTap, decides which presses a binding takes, and does
// the things only a native process can do: switching an app's window, typing
// text, and swallowing a key outright.
//
// Three rules keep the rest of the system working:
//   - Modifier keys are never swallowed, only the last key of a combination.
//     Swallowing Option would leave the whole system thinking Option is up.
//   - A press that matches no binding is passed through untouched.
//   - A gesture fires on release, never on press, so a chord that turns out to
//     be the prefix of a real shortcut does not fire first.

import Cocoa
import ApplicationServices
import Carbon.HIToolbox
import IOKit
import IOKit.hid

// MARK: - Config

// A layer is one row of the flat list the user builds. Its kind decides how it
// is triggered; a divider holds no bindings and only groups the list.
enum ItemKind: String, Decodable {
    case hold, divider
}

struct Item: Decodable {
    var kind: ItemKind
    var id: String
    var title: String?
    var label: String?
    // hold: the modifier keys held down, each side its own name.
    var mods: [String]?
    // hold: what each key does.
    var keys: [String: Action]?
    // hold: what one clean tap of the modifiers alone does.
    var onRelease: Action?
    // hold: what two clean taps of the same modifiers do.
    var onDoubleTap: Action?
    // hold: how long the two taps may be apart, in milliseconds.
    var window: Int?
}

enum ActionKind: String, Decodable {
    case app, note, block, key
}

struct Action: Decodable {
    var type: ActionKind
    var bundleID: String?
    var text: String?
    var mods: [String]?
    var key: String?
}

struct Config: Decodable {
    var items: [Item]
}

// MARK: - Key names

// Virtual keycodes on the ANSI layout, as the names bindings.json uses.
let keyNames: [CGKeyCode: String] = [
    0x00: "a", 0x01: "s", 0x02: "d", 0x03: "f", 0x04: "h", 0x05: "g",
    0x06: "z", 0x07: "x", 0x08: "c", 0x09: "v", 0x0B: "b", 0x0C: "q",
    0x0D: "w", 0x0E: "e", 0x0F: "r", 0x10: "y", 0x11: "t", 0x12: "1",
    0x13: "2", 0x14: "3", 0x15: "4", 0x16: "6", 0x17: "5", 0x18: "equal",
    0x19: "9", 0x1A: "7", 0x1B: "minus", 0x1C: "8", 0x1D: "0",
    0x1E: "rightbracket", 0x1F: "o", 0x20: "u", 0x21: "leftbracket",
    0x22: "i", 0x23: "p", 0x25: "l", 0x26: "j", 0x27: "quote", 0x28: "k",
    0x29: "semicolon", 0x2A: "backslash", 0x2B: "comma", 0x2C: "slash",
    0x2D: "n", 0x2E: "m", 0x2F: "period", 0x32: "grave",
    0x24: "return", 0x30: "tab", 0x31: "space", 0x33: "delete",
    0x35: "escape", 0x39: "caps",
    0x7A: "f1", 0x78: "f2", 0x63: "f3", 0x76: "f4", 0x60: "f5",
    0x61: "f6", 0x62: "f7", 0x64: "f8", 0x65: "f9", 0x6D: "f10",
    0x67: "f11", 0x6F: "f12",
    0x7E: "up", 0x7D: "down", 0x7B: "left", 0x7C: "right",
    0x73: "home", 0x77: "end", 0x74: "pageup", 0x79: "pagedown",
]

// Modifier keycodes, each side its own entry: this is what the framework's
// own shortcut API cannot express.
let modifierNames: [CGKeyCode: String] = [
    0x3B: "lctrl", 0x3E: "rctrl",
    0x3A: "lalt", 0x3D: "ralt",
    0x38: "lshift", 0x3C: "rshift",
    0x37: "lcmd", 0x36: "rcmd",
    0x39: "caps",
    0x3F: "fn",
]

let keyCodes: [String: CGKeyCode] = Dictionary(uniqueKeysWithValues: keyNames.map { ($0.value, $0.key) })

let deviceMods: [String: UInt64] = [
    "lctrl": 0x00000001, "lshift": 0x00000002, "rshift": 0x00000004,
    "lcmd": 0x00000008, "rcmd": 0x00000010,
    "lalt": 0x00000020, "ralt": 0x00000040, "rctrl": 0x00002000,
]

// MARK: - Caps Lock HID remapping

// macOS treats physical Caps Lock as a locking toggle with debounce and
// optional CJK/Latin input switching, so a plain CGEventTap cannot observe a
// clean press/release or suppress the system toggle while held. When any layer
// uses Caps Lock, we temporarily remap physical Caps Lock (HID 0x700000039) to
// unused F18 (HID 0x70000006D) via hidutil's UserKeyMapping and restore the
// previous mapping on reload/exit.
final class CapsRemapper {
    static let capsHID: UInt64 = 0x700000039
    static let proxyHID: UInt64 = 0x70000006D // F18

    private(set) var active = false
    private var syncedOnce = false
    private var savedPriorCapsDst: UInt64?

    private func runHidutil(_ args: [String]) -> (Int32, Data)? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
        proc.arguments = args
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return (proc.terminationStatus, data)
        } catch {
            return nil
        }
    }

    private func readMappings() -> [(src: UInt64, dst: UInt64)]? {
        guard let (status, data) = runHidutil(["property", "--get", "UserKeyMapping"]),
              status == 0 else {
            return nil
        }
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.isEmpty || text == "(null)" {
            return []
        }
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let arr = plist as? [[String: Any]] else {
            return nil
        }
        var pairs: [(UInt64, UInt64)] = []
        for entry in arr {
            if let s = entry["HIDKeyboardModifierMappingSrc"] as? NSNumber,
               let d = entry["HIDKeyboardModifierMappingDst"] as? NSNumber {
                pairs.append((s.uint64Value, d.uint64Value))
            }
        }
        return pairs
    }

    private func writeMappings(_ pairs: [(src: UInt64, dst: UInt64)]) -> Bool {
        let items: [[String: UInt64]] = pairs.map {
            [
                "HIDKeyboardModifierMappingSrc": $0.src,
                "HIDKeyboardModifierMappingDst": $0.dst,
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: ["UserKeyMapping": items]),
              let json = String(data: data, encoding: .utf8),
              let (status, _) = runHidutil(["property", "--set", json]) else {
            return false
        }
        return status == 0
    }

    func setEnabled(_ want: Bool, forceWrite: Bool = false) {
        if syncedOnce && active == want && !forceWrite {
            return
        }
        guard let existing = readMappings() else { return }
        syncedOnce = true
        if want {
            let alreadyOurs = existing.contains { $0.src == Self.capsHID && $0.dst == Self.proxyHID }
            if alreadyOurs && !forceWrite {
                active = true
                return
            }
            if !alreadyOurs {
                if let prior = existing.first(where: { $0.src == Self.capsHID && $0.dst != Self.proxyHID }) {
                    savedPriorCapsDst = prior.dst
                }
            }
            var next = existing.filter { $0.src != Self.capsHID }
            next.append((Self.capsHID, Self.proxyHID))
            if writeMappings(next) {
                active = true
            }
        } else {
            let hasOurs = existing.contains { $0.src == Self.capsHID && $0.dst == Self.proxyHID }
            if !hasOurs {
                active = false
                savedPriorCapsDst = nil
                return
            }
            var next = existing.filter { !($0.src == Self.capsHID && $0.dst == Self.proxyHID) }
            if let prior = savedPriorCapsDst {
                next.append((Self.capsHID, prior))
                savedPriorCapsDst = nil
            }
            if writeMappings(next) {
                active = false
            }
        }
    }

    func reapplyIfNeeded() {
        if active {
            setEnabled(true, forceWrite: true)
        }
    }
}

// MARK: - State

final class Helper {
    static let syntheticTag: Int64 = 0x4D794343
    static let capsCode: CGKeyCode = 0x39
    static let capsProxyCode: CGKeyCode = 0x4F // kVK_F18

    var config: Config?
    var configPath: String

    var held: Set<CGKeyCode> = []
    var swallowed: Set<CGKeyCode> = []
    var capsHeld = false
    var fnHeld = false
    let capsRemapper = CapsRemapper()
    var lastNonASCIISourceID: String?

    // One gesture is one session: modifiers pressed together, nothing else,
    // then all released. Firing on release is what keeps Ctrl+Shift+K
    // working; the cap is what keeps a held modifier from counting as a tap.
    var sessionActive = false
    var sessionMods: Set<String> = []
    var sessionClean = true
    var sessionStartedAt: CFTimeInterval = 0

    // The last clean tap, so that a second one on the same modifiers inside
    // the window becomes the double instead of two singles.
    var lastSolo: [String] = []
    var lastSoloAt: CFTimeInterval = 0

    // When a layer has both gestures, the single waits out the double window
    // so a double does not fire the single first. Any input cancels it.
    var pendingSolo: DispatchWorkItem?

    init(configPath: String) {
        self.configPath = configPath
        rememberCurrentNonASCIISource()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.capsRemapper.reapplyIfNeeded()
        }
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.rememberCurrentNonASCIISource()
        }
    }

    func shutdown() {
        capsRemapper.setEnabled(false)
    }

    func configNeedsCapsRemap(_ cfg: Config?) -> Bool {
        guard let items = cfg?.items else { return false }
        for item in items where item.kind == .hold {
            if (item.mods ?? []).contains("caps") { return true }
            if let act = item.keys?["caps"], act.type != .note { return true }
        }
        return false
    }

    func syncCapsRemap() {
        let want = activeTap != nil && configNeedsCapsRemap(config)
        capsRemapper.setEnabled(want)
        if !capsRemapper.active && capsHeld {
            capsHeld = false
            syncModifiers(modsIn(CGEventSource.flagsState(.combinedSessionState)),
                          now: CACurrentMediaTime(), fromFlagsEvent: false)
        }
    }

    func reload() {
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: configPath))
            config = try JSONDecoder().decode(Config.self, from: data)
            syncCapsRemap()
            let layers = config?.items.filter { $0.kind != .divider }.count ?? 0
            report("log", "loaded \(layers) layers")
        } catch {
            report("error", "config: \(error.localizedDescription)")
        }
    }

    // MARK: Layers

    var holdLayers: [Item] {
        config?.items.filter { $0.kind == .hold } ?? []
    }

    // A chord layer is the one whose modifier set is exactly what is held:
    // every modifier counts, and its side.
    func holdLayer(for mods: [String]) -> Item? {
        let want = mods.sorted()
        return holdLayers.first { ($0.mods ?? []).sorted() == want }
    }

    func hasLayerContaining(_ mods: Set<String>) -> Bool {
        holdLayers.contains { mods.isSubset(of: Set($0.mods ?? [])) }
    }

    // How long one press-and-release may last before it reads as a hold.
    static let tapCap: CFTimeInterval = 0.5

    // A layer's own double window, in seconds, clamped to what the UI offers.
    func doubleWindow(_ layer: Item) -> CFTimeInterval {
        let ms = layer.window ?? 350
        return CFTimeInterval(min(max(ms, 10), 800)) / 1000
    }

    // MARK: Key handling

    func handleTapEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if event.getIntegerValueField(.eventSourceUserData) == Helper.syntheticTag {
            return Unmanaged.passUnretained(event)
        }
        let code = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))

        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // The system turned the tap off, so every press made while it was
            // off went unseen. Take the modifiers from the keyboard's flags
            // instead of clearing them: a modifier still held must not read as
            // a new press when it comes up.
            lastSolo = []
            capsHeld = capsRemapper.active && CGEventSource.keyState(.hidSystemState, key: Helper.capsProxyCode)
            fnHeld = CGEventSource.flagsState(.combinedSessionState).contains(.maskSecondaryFn)
                && CGEventSource.keyState(.hidSystemState, key: 0x3F)
            syncModifiers(modsIn(CGEventSource.flagsState(.combinedSessionState)),
                          now: CACurrentMediaTime(), fromFlagsEvent: false)
            swallowed = swallowed.filter { CGEventSource.keyState(.combinedSessionState, key: $0) }
            debug("tap disabled by the system; state synced and tap re-enabled")
            if let activeTap {
                CGEvent.tapEnable(tap: activeTap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        case .flagsChanged:
            if code == 0x3F {
                fnHeld = event.flags.contains(.maskSecondaryFn)
            } else if !event.flags.contains(.maskSecondaryFn) {
                fnHeld = false
            }
            handleFlagsChanged(flags: event.flags)
            // Modifiers always pass through: swallowing one makes the system
            // believe it was never pressed, and every shortcut that uses it
            // breaks system-wide.
            return Unmanaged.passUnretained(event)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel:
            // A modifier used together with the mouse is a modifier, not a
            // tap: Cmd+click, Control+click, Option+drag all land here.
            sessionClean = false
            lastSolo = []
            cancelPendingSolo()
            return Unmanaged.passUnretained(event)
        case .keyDown:
            if capsRemapper.active && code == Helper.capsProxyCode {
                return handleCapsProxyDown(event: event)
            }
            return handleKeyDown(code: code, event: event)
        case .keyUp:
            if capsRemapper.active && code == Helper.capsProxyCode {
                return handleCapsProxyUp(event: event)
            }
            // A press we took must not leave the app waiting for its release.
            if swallowed.contains(code) {
                swallowed.remove(code)
                return nil
            }
            return Unmanaged.passUnretained(event)
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    // The modifier keys an event reports as down, each side its own bit. The
    // flags word is the source of truth: inferring presses from the event
    // stream itself makes one missed or repeated event turn every later press
    // into a release until the helper restarts.
    func modsIn(_ flags: CGEventFlags) -> Set<CGKeyCode> {
        var down: Set<CGKeyCode> = []
        for (code, name) in modifierNames {
            if name == "caps" {
                if capsHeld { down.insert(code) }
                continue
            }
            if name == "fn" {
                if fnHeld { down.insert(code) }
                continue
            }
            if let bit = deviceMods[name], flags.rawValue & bit != 0 {
                down.insert(code)
            }
        }
        return down
    }

    func handleCapsProxyDown(event: CGEvent) -> Unmanaged<CGEvent>? {
        // Ignore autorepeat while Caps Lock is held down.
        if capsHeld || swallowed.contains(Helper.capsProxyCode) {
            return nil
        }
        let now = CACurrentMediaTime()
        syncModifiers(modsIn(event.flags), now: now, fromFlagsEvent: false)

        let curMods = heldModifierNames()
        let canExtendLayer = !curMods.isEmpty && hasLayerContaining(Set(curMods).union(["caps"]))
        if !curMods.isEmpty,
           !canExtendLayer,
           let layer = holdLayer(for: curMods),
           let target = layer.keys?["caps"] {
            sessionClean = false
            lastSolo = []
            cancelPendingSolo()
            swallowed.insert(Helper.capsProxyCode)
            if target.type == .note {
                triggerCapsLock()
                return nil
            }
            let title = layer.title ?? layer.id
            run(target: target, where: title + " · CAPS")
            return nil
        }

        capsHeld = true
        syncModifiers(modsIn(event.flags), now: now, fromFlagsEvent: true)
        return nil
    }

    func handleCapsProxyUp(event: CGEvent) -> Unmanaged<CGEvent>? {
        if swallowed.contains(Helper.capsProxyCode) {
            swallowed.remove(Helper.capsProxyCode)
            return nil
        }
        if capsHeld {
            capsHeld = false
            syncModifiers(modsIn(event.flags), now: CACurrentMediaTime(), fromFlagsEvent: true)
        }
        return nil
    }

    func modifierNameSet(_ codes: Set<CGKeyCode>) -> Set<String> {
        Set(codes.compactMap { modifierNames[$0] })
    }

    // syncModifiers makes held match the keys really down, and turns each
    // difference into the press or release the session logic works on. A press
    // the tap never saw still lands in held, so the next key press routes by
    // the modifiers the user is actually holding. Such a press cannot have
    // started a clean tap, so a session only counts as one when its whole
    // modifier set arrived together with the event being handled.
    func syncModifiers(_ truth: Set<CGKeyCode>, now: CFTimeInterval, fromFlagsEvent: Bool) {
        if truth == held { return }
        let pressed = truth.subtracting(held)
        let released = held.subtracting(truth)
        held = truth

        for code in pressed.sorted() {
            debug("mod \(modifierNames[code] ?? "?") down")
        }
        for code in released.sorted() {
            debug("mod \(modifierNames[code] ?? "?") up")
        }

        if !pressed.isEmpty {
            cancelPendingSolo()
            if sessionActive {
                sessionMods.formUnion(modifierNameSet(pressed))
            } else {
                sessionActive = true
                sessionStartedAt = now
                sessionMods = modifierNameSet(truth)
                sessionClean = fromFlagsEvent && pressed == truth
            }
        }

        // The gesture ends once every modifier is up again.
        if !released.isEmpty, held.isEmpty, sessionActive {
            let mods = sessionMods.sorted()
            let clean = sessionClean
            let duration = now - sessionStartedAt
            sessionActive = false
            sessionClean = true
            endSession(mods: mods, clean: clean, duration: duration,
                       startedAt: sessionStartedAt, now: now)
        }
    }

    func handleFlagsChanged(flags: CGEventFlags) {
        syncModifiers(modsIn(flags), now: CACurrentMediaTime(), fromFlagsEvent: true)
    }

    // Called once all modifiers are up. A tap is clean, short, and on a set
    // of modifiers that names a layer; the second one inside the layer's
    // window is the double. The window is the gap between the first release
    // and the second press, so a slow second press does not eat it.
    func endSession(mods: [String], clean: Bool, duration: CFTimeInterval,
                    startedAt: CFTimeInterval, now: CFTimeInterval) {
        let fits = clean && duration <= Helper.tapCap
        let same = mods == lastSolo
        lastSolo = []
        guard fits else { return }
        guard let layer = holdLayer(for: mods) else {
            // Physical Caps Lock was remapped for another layer (e.g. caps+lshift
            // or lalt+caps), so a clean solo tap still behaves like native Caps Lock.
            if mods == ["caps"] {
                debug("single caps without standalone layer -> native caps")
                triggerCapsLock()
            }
            return
        }

        let label = mods.joined(separator: "+")
        if same, startedAt - lastSoloAt <= doubleWindow(layer),
           let target = layer.onDoubleTap {
            cancelPendingSolo()
            debug("double \(label) after \(Int((startedAt - lastSoloAt) * 1000))ms")
            run(target: target, where: "双击 " + label)
            return
        }

        // Not a double: this tap may still be the first half of one.
        if layer.onDoubleTap != nil {
            lastSolo = mods
            lastSoloAt = now
        }

        guard let target = layer.onRelease else { return }
        let where_ = "只按 " + label
        if layer.onDoubleTap != nil {
            scheduleSolo(after: doubleWindow(layer)) {
                self.debug("single \(label) after the double window")
                self.run(target: target, where: where_)
            }
        } else {
            debug("single \(label) in \(Int(duration * 1000))ms")
            run(target: target, where: where_)
        }
    }

    func scheduleSolo(after delay: CFTimeInterval, _ fire: @escaping () -> Void) {
        cancelPendingSolo()
        let work = DispatchWorkItem(block: fire)
        pendingSolo = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func cancelPendingSolo() {
        pendingSolo?.cancel()
        pendingSolo = nil
    }

    func handleKeyDown(code: CGKeyCode, event: CGEvent) -> Unmanaged<CGEvent>? {
        // Repeats of a key we already took stay taken.
        if swallowed.contains(code) {
            return nil
        }

        // A modifier the tap missed must still count when this press routes:
        // the flags on the event say which ones are really down.
        syncModifiers(modsIn(event.flags), now: CACurrentMediaTime(), fromFlagsEvent: false)

        // Any key ends the gesture and the chance of a second tap: this was
        // a shortcut, not a tap.
        sessionClean = false
        lastSolo = []
        cancelPendingSolo()

        guard let keyName = keyNames[code] else {
            return Unmanaged.passUnretained(event)
        }

        let mods = heldModifierNames()
        guard let layer = holdLayer(for: mods),
              let target = layer.keys?[keyName] else {
            return Unmanaged.passUnretained(event)
        }

        // A note names the key and leaves it to the app: nothing fires and
        // the press goes through untouched.
        if target.type == .note {
            return Unmanaged.passUnretained(event)
        }

        swallowed.insert(code)
        let title = layer.title ?? layer.id
        run(target: target, where: title + " · " + keyName.uppercased())
        return nil
    }

    func heldModifierNames() -> [String] {
        held.compactMap { modifierNames[$0] }.sorted()
    }

    // MARK: Actions

    func run(target: Action, where label: String) {
        switch target.type {
        case .block:
            report("fired", "\(label) → 屏蔽")
        case .app:
            toggleApp(target)
            report("fired", "\(label) → " + (target.bundleID ?? "?"))
        case .key:
            postKey(target)
            report("fired", "\(label) → " + keyLabel(target))
        case .note:
            return
        }
        Socket.shared.send(["type": "fired", "layer": label, "action": target.type.rawValue])
    }

    func keyLabel(_ target: Action) -> String {
        let symbols: [String: String] = [
            "lctrl": "⌃L", "rctrl": "⌃R",
            "lalt": "⌥L", "ralt": "⌥R",
            "lshift": "⇧L", "rshift": "⇧R",
            "lcmd": "⌘L", "rcmd": "⌘R",
        ]
        let mods = (target.mods ?? []).map { symbols[$0] ?? $0 }
        return (mods + [target.key?.uppercased() ?? "?"]).joined(separator: " ")
    }

    func postKey(_ target: Action) {
        if target.key == "caps" {
            if (target.mods ?? []).isEmpty {
                triggerCapsLock()
            } else {
                toggleCapsLockState()
            }
            return
        }
        guard let name = target.key, let code = keyCodes[name] else {
            report("error", "key not found: \(target.key ?? "?")")
            return
        }
        var flags: CGEventFlags = []
        func add(_ mod: String, _ flag: CGEventFlags) {
            flags.insert(flag)
            if let bit = deviceMods[mod] {
                flags.insert(CGEventFlags(rawValue: bit))
            }
        }
        for mod in target.mods ?? [] {
            switch mod {
            case "lctrl": add(mod, .maskControl)
            case "rctrl": add(mod, .maskControl)
            case "lalt": add(mod, .maskAlternate)
            case "ralt": add(mod, .maskAlternate)
            case "lshift": add(mod, .maskShift)
            case "rshift": add(mod, .maskShift)
            case "lcmd": add(mod, .maskCommand)
            case "rcmd": add(mod, .maskCommand)
            default: break
            }
        }
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { continue }
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: Helper.syntheticTag)
            event.post(tap: .cghidEventTap)
        }
    }

    // MARK: Caps Lock output

    // Mirrors a short native tap of Caps Lock on macOS: when the user enabled
    // "Use the Caps Lock key to switch to and from ABC" (TISRomanSwitchState=1)
    // and has a non-ASCII input source enabled, switch input source; otherwise
    // toggle the Caps Lock modifier lock state via IOKit.
    func triggerCapsLock() {
        if isCapsInputSwitchEnabled(), hasNonASCIIInputSource() {
            setCapsLockState(false)
            if !postSelectPreviousInputSourceHotkey() {
                toggleInputSourceViaTIS()
            }
            return
        }
        toggleCapsLockState()
    }

    func isCapsInputSwitchEnabled() -> Bool {
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        if let val = CFPreferencesCopyAppValue("TISRomanSwitchState" as CFString, kCFPreferencesAnyApplication) as? NSNumber {
            return val.intValue == 1
        }
        return false
    }

    private func inputSourceString(_ source: TISInputSource, _ key: CFString) -> String? {
        guard let raw = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }

    private func inputSourceBool(_ source: TISInputSource, _ key: CFString) -> Bool {
        guard let raw = TISGetInputSourceProperty(source, key) else { return false }
        return Unmanaged<CFBoolean>.fromOpaque(raw).takeUnretainedValue() == kCFBooleanTrue
    }

    private func isASCIILayout(_ source: TISInputSource) -> Bool {
        let type = inputSourceString(source, kTISPropertyInputSourceType)
        let ascii = inputSourceBool(source, kTISPropertyInputSourceIsASCIICapable)
        return ascii && type == (kTISTypeKeyboardLayout as String)
    }

    private func enabledKeyboardSources() -> [TISInputSource] {
        let filter: [String: Any] = [
            kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
            kTISPropertyInputSourceIsSelectCapable as String: true,
            kTISPropertyInputSourceIsEnabled as String: true,
        ]
        guard let list = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] else {
            return []
        }
        return list
    }

    func rememberCurrentNonASCIISource() {
        guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return }
        if !isASCIILayout(current), let id = inputSourceString(current, kTISPropertyInputSourceID) {
            lastNonASCIISourceID = id
        }
    }

    func hasNonASCIIInputSource() -> Bool {
        enabledKeyboardSources().contains { !isASCIILayout($0) }
    }

    // Triggering macOS's own "Select the previous input source" symbolic hotkey
    // (#60) lets WindowServer/HIToolbox perform the switch natively, avoiding
    // the Sonoma/Sequoia CJK focus bug in out-of-process TISSelectInputSource.
    func postSelectPreviousInputSourceHotkey() -> Bool {
        let domain = "com.apple.symbolichotkeys" as CFString
        CFPreferencesAppSynchronize(domain)
        guard let all = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, domain) as? [String: Any],
              let entry = all["60"] as? [String: Any],
              let enabled = entry["enabled"] as? Bool, enabled,
              let value = entry["value"] as? [String: Any],
              let params = value["parameters"] as? [Any], params.count >= 3,
              let keyCodeNum = params[1] as? NSNumber,
              let modsNum = params[2] as? NSNumber else {
            return false
        }
        let keyCode = keyCodeNum.intValue
        if keyCode < 0 || keyCode == 65535 { return false }
        let modMask: UInt64 = CGEventFlags.maskShift.rawValue
            | CGEventFlags.maskControl.rawValue
            | CGEventFlags.maskAlternate.rawValue
            | CGEventFlags.maskCommand.rawValue
        let flags = CGEventFlags(rawValue: modsNum.uint64Value & modMask)
        for down in [true, false] {
            guard let ev = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: down) else { continue }
            ev.flags = flags
            ev.setIntegerValueField(.eventSourceUserData, value: Helper.syntheticTag)
            ev.post(tap: .cghidEventTap)
        }
        return true
    }

    func toggleInputSourceViaTIS() {
        guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return }
        if !isASCIILayout(current) {
            if let id = inputSourceString(current, kTISPropertyInputSourceID) {
                lastNonASCIISourceID = id
            }
            if let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() {
                TISSelectInputSource(ascii)
            }
            return
        }
        let sources = enabledKeyboardSources()
        if let wanted = lastNonASCIISourceID,
           let hit = sources.first(where: { inputSourceString($0, kTISPropertyInputSourceID) == wanted }) {
            TISSelectInputSource(hit)
            return
        }
        if let first = sources.first(where: { !isASCIILayout($0) }) {
            TISSelectInputSource(first)
        }
    }

    private func withHIDConnect(_ body: (io_connect_t) -> Void) {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        var connect: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connect) == KERN_SUCCESS else {
            return
        }
        defer { IOServiceClose(connect) }
        body(connect)
    }

    func setCapsLockState(_ on: Bool) {
        withHIDConnect { connect in
            var state = false
            if IOHIDGetModifierLockState(connect, Int32(kIOHIDCapsLockState), &state) == KERN_SUCCESS,
               state != on {
                _ = IOHIDSetModifierLockState(connect, Int32(kIOHIDCapsLockState), on)
            }
        }
    }

    func toggleCapsLockState() {
        withHIDConnect { connect in
            var state = false
            guard IOHIDGetModifierLockState(connect, Int32(kIOHIDCapsLockState), &state) == KERN_SUCCESS else {
                return
            }
            _ = IOHIDSetModifierLockState(connect, Int32(kIOHIDCapsLockState), !state)
        }
    }

    // An app may be named by bundle identifier; a bundle without one is named
    // by the path the installed-apps list falls back to.
    func appURL(_ target: Action) -> URL? {
        guard let name = target.bundleID else { return nil }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) {
            return url
        }
        if name.hasPrefix("/") {
            return URL(fileURLWithPath: name)
        }
        return nil
    }

    // The behaviour the whole app is built on: launch it when it is not
    // running, bring it forward when it is behind, hide it when it is in
    // front, and give it a window when it has none.
    //
    // Bringing an app forward is not the same as activating its process:
    // activating leaves an app with no open window showing nothing, and
    // leaves minimized windows in the Dock. Opening the app again is what a
    // Dock click does, and Launch Services turns that into the reopen event
    // the app answers itself, so it makes the window the app wants to make.
    func toggleApp(_ target: Action) {
        guard let url = appURL(target) else {
            report("error", "app not found: \(target.bundleID ?? "?")")
            return
        }

        if let bundleID = target.bundleID,
           let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
           !running.isTerminated {
            if running.isActive, hasVisibleWindow(running.processIdentifier) {
                debug("toggle \(bundleID): hide")
                running.hide()
                focusTopWindow(excluding: running.processIdentifier)
                return
            }
            debug("toggle \(bundleID): reopen")
            openApp(url)
            return
        }
        debug("toggle \(target.bundleID ?? "?"): launch")
        openApp(url)
    }

    // onScreenWindowOwners lists the pids of the windows on screen, front to
    // back: only windows at the normal layer, tall enough to be a window
    // rather than a status item. Nil means the list could not be read, which
    // callers must treat as "unknown", not as "nothing on screen".
    func onScreenWindowOwners() -> [pid_t]? {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }

        var owners: [pid_t] = []
        for window in list {
            guard let owner = window[kCGWindowOwnerPID as String] as? pid_t else { continue }
            guard let layer = window[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
                  let height = bounds["Height"], height > 1
            else { continue }
            owners.append(owner)
        }
        return owners
    }

    // hasVisibleWindow tells whether the app shows anything at all: a window
    // on screen at the normal layer. An app that is frontmost with nothing
    // showing must be given a window rather than hidden, or the press looks
    // like it did nothing. Assuming a window when the list cannot be read
    // keeps the hide half of the toggle working.
    func hasVisibleWindow(_ pid: pid_t) -> Bool {
        guard let owners = onScreenWindowOwners() else { return true }
        return owners.contains(pid)
    }

    // focusTopWindow hands the keyboard to the app whose window is now the
    // front one. Hiding an app only takes its windows off screen: the app
    // underneath keeps its window out of the key state, so the first click
    // there is spent activating the window instead of reaching the control
    // under the pointer. The system's own choice of the next front app comes
    // from its activation history and can be an app the user cannot see, so
    // the window stack decides instead: the front app is the one that was
    // front of the windows still showing, which is the app the user was in
    // before. This app is skipped because it is the settings window of this
    // launcher, not part of what the user was working in.
    func focusTopWindow(excluding hidden: pid_t) {
        guard let owners = onScreenWindowOwners() else { return }
        for owner in owners where owner != hidden && owner != getppid() {
            guard let app = NSRunningApplication(processIdentifier: owner), !app.isTerminated else { continue }
            let activated = app.activate(options: [.activateAllWindows])
            debug("focus \(app.localizedName ?? "?") after hiding: \(activated)")
            return
        }
    }

    func openApp(_ url: URL) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        // Launching an app through a launcher is not a document the user
        // opened, so it stays out of Recents.
        config.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
            if let error {
                self.report("error", "open: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Reporting

    func debug(_ message: String) {
        if ProcessInfo.processInfo.environment["MYCAST_DEBUG"] != nil {
            FileHandle.standardError.write("[debug] \(message)\n".data(using: .utf8)!)
        }
    }

    func report(_ type: String, _ message: String) {
        debug("[\(type)] \(message)")
        Socket.shared.send(["type": type, "message": message])
    }
}

// MARK: - Socket

// Sends newline-delimited JSON to the Go app. Reconnects lazily so a restart
// of the app does not take the helper down with it.
final class Socket {
    static let shared = Socket()
    var fd: Int32 = -1
    var path: String = ""
    var queue = DispatchQueue(label: "mycast.socket")

    func configure(path: String) {
        self.path = path
    }

    func connect() -> Bool {
        if fd >= 0 { return true }
        guard !path.isEmpty else { return false }
        let sock = socket(AF_UNIX, SOCK_STREAM, 0)
        if sock < 0 { return false }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        path.withCString { src in
            withUnsafeMutablePointer(to: &addr.sun_path) { dst in
                dst.withMemoryRebound(to: CChar.self, capacity: 104) { d in
                    _ = strncpy(d, src, 103)
                }
            }
        }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Foundation.connect(sock, $0, size)
            }
        }
        if ok != 0 {
            close(sock)
            return false
        }
        fd = sock
        readLoop()
        return true
    }

    func send(_ payload: [String: Any]) {
        queue.async {
            guard self.connect(),
                  let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
            var line = data
            line.append(0x0A)
            line.withUnsafeBytes { buf in
                guard let base = buf.baseAddress else { return }
                var written = 0
                while written < line.count {
                    let n = write(self.fd, base + written, line.count - written)
                    if n <= 0 {
                        close(self.fd)
                        self.fd = -1
                        return
                    }
                    written += n
                }
            }
        }
    }

    // The app answers on the same connection, for example to ask for a reload.
    func readLoop() {
        let fd = self.fd
        DispatchQueue.global().async {
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = read(fd, &chunk, chunk.count)
                if n <= 0 { break }
                buffer.append(contentsOf: chunk[0..<n])
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<nl]
                    buffer.removeSubrange(buffer.startIndex...nl)
                    if let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                       let cmd = obj["type"] as? String, cmd == "reload" {
                        DispatchQueue.main.async { engine?.reload() }
                    }
                }
            }
            DispatchQueue.main.async { Socket.shared.fd = -1 }
        }
    }
}

// MARK: - Main

var engine: Helper?
// The tap the app currently runs, so the callback can turn it back on.
var activeTap: CFMachPort?
var signalSources: [DispatchSourceSignal] = []

func loadConfigPath() -> String {
    if let p = ProcessInfo.processInfo.environment["MYCAST_BINDINGS"] {
        return p
    }
    let args = CommandLine.arguments
    if args.count > 1 { return args[1] }
    let home = FileManager.default.homeDirectoryForCurrentUser
    return home.appendingPathComponent("Library/Application Support/mycast/bindings.json").path
}

func tapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let engine else { return Unmanaged.passUnretained(event) }
    return engine.handleTapEvent(proxy: proxy, type: type, event: event)
}

func startTap() -> Bool {
    let mask = (1 << CGEventType.keyDown.rawValue)
        | (1 << CGEventType.keyUp.rawValue)
        | (1 << CGEventType.flagsChanged.rawValue)
        | (1 << CGEventType.leftMouseDown.rawValue)
        | (1 << CGEventType.rightMouseDown.rawValue)
        | (1 << CGEventType.otherMouseDown.rawValue)
        | (1 << CGEventType.scrollWheel.rawValue)

    guard let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: CGEventMask(mask),
        callback: tapCallback,
        userInfo: nil
    ) else {
        engine?.report("error", "cannot create event tap; grant 辅助功能 to \(CommandLine.arguments[0])")
        return false
    }

    activeTap = tap
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    engine?.syncCapsRemap()

    let info: [String: Any] = [
        "type": "hello",
        "pid": ProcessInfo.processInfo.processIdentifier,
        "ax": true,
        "layers": engine?.config?.items.filter { $0.kind != .divider }.count ?? 0,
        "actions": engine?.config?.items.reduce(0) { $0 + ($1.keys?.count ?? 0) } as Any,
    ]
    Socket.shared.send(info)
    return true
}

func main() {
    let configPath = loadConfigPath()

    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    let trusted = AXIsProcessTrustedWithOptions(options)

    Socket.shared.configure(path: ProcessInfo.processInfo.environment["MYCAST_SOCKET"] ?? "")
    engine = Helper(configPath: configPath)
    engine?.reload()

    var waitTimer: Timer?
    if trusted {
        if !startTap() { exit(2) }
    } else {
        engine?.report("error", "等待辅助功能授权；在系统设置中启用后会自动继续")
        waitTimer = Timer(timeInterval: 1.0, repeats: true) { _ in
            guard AXIsProcessTrusted() else { return }
            waitTimer?.invalidate()
            waitTimer = nil
            engine?.report("log", "辅助功能已授权")
            if !startTap() { exit(2) }
        }
        RunLoop.current.add(waitTimer!, forMode: .common)
    }

    for sig in [SIGTERM, SIGINT] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        src.setEventHandler {
            engine?.shutdown()
            exit(0)
        }
        src.resume()
        signalSources.append(src)
    }

    let timer = Timer(timeInterval: 1.0, repeats: true) { _ in
        if let tap = activeTap, !CGEvent.tapIsEnabled(tap: tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        if getppid() == 1 {
            engine?.shutdown()
            exit(0)
        }
    }
    RunLoop.current.add(timer, forMode: .common)

    CFRunLoopRun()
}

main()
