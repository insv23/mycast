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
    0x35: "escape",
    0x7A: "f1", 0x78: "f2", 0x63: "f3", 0x76: "f4", 0x60: "f5",
    0x61: "f6", 0x62: "f7", 0x64: "f8", 0x65: "f9", 0x6D: "f10",
    0x67: "f11", 0x6F: "f12",
    0x69: "f13", 0x6B: "f14", 0x71: "f15", 0x6A: "f16",
    0x40: "f17", 0x4F: "f18", 0x50: "f19",
    // 0x5A (F20) is reserved internally as the HID proxy for physical Caps Lock.
    0x7E: "up", 0x7D: "down", 0x7B: "left", 0x7C: "right",
    0x75: "forwarddelete", 0x72: "help",
    0x73: "home", 0x77: "end", 0x74: "pageup", 0x79: "pagedown",
    0x52: "kp0", 0x53: "kp1", 0x54: "kp2", 0x55: "kp3", 0x56: "kp4",
    0x57: "kp5", 0x58: "kp6", 0x59: "kp7", 0x5B: "kp8", 0x5C: "kp9",
    0x41: "kpdecimal", 0x45: "kpplus", 0x4E: "kpminus",
    0x43: "kpmultiply", 0x4B: "kpdivide", 0x51: "kpequals",
    0x4C: "kpenter", 0x47: "kpclear",
]

// System media & brightness keys sent via NX_SYSDEFINED (subtype 8) rather than
// plain CGKeyCode events, matching IOKit/hidsystem/ev_keymap.h NX_KEYTYPE_*.
let mediaKeyTypes: [String: Int] = [
    "volumeup": 0,        // NX_KEYTYPE_SOUND_UP
    "volumedown": 1,      // NX_KEYTYPE_SOUND_DOWN
    "brightnessup": 2,    // NX_KEYTYPE_BRIGHTNESS_UP
    "brightnessdown": 3,  // NX_KEYTYPE_BRIGHTNESS_DOWN
    "mute": 7,            // NX_KEYTYPE_MUTE
    "playpause": 16,      // NX_KEYTYPE_PLAY
    "nexttrack": 17,      // NX_KEYTYPE_NEXT
    "prevtrack": 18,      // NX_KEYTYPE_PREVIOUS
]

// Keys that macOS's HID driver and AppKit shortcut recorder tag with
// maskSecondaryFn (0x800000) or maskNumericPad (0x200000). Attaching the same
// implicit flags on keyDown/keyUp lets synthetic F1-F19 and keypad keys match
// macOS Symbolic Hotkeys and app shortcuts identically to a physical keyboard.
let functionFlagKeys: Set<String> = [
    "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10",
    "f11", "f12", "f13", "f14", "f15", "f16", "f17", "f18", "f19",
    "home", "end", "pageup", "pagedown", "forwarddelete", "help",
]

let numericPadKeys: Set<String> = [
    "kp0", "kp1", "kp2", "kp3", "kp4", "kp5", "kp6", "kp7", "kp8", "kp9",
    "kpdecimal", "kpplus", "kpminus", "kpmultiply", "kpdivide",
    "kpequals", "kpenter", "kpclear",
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
// unused F20 (HID 0x70000006F) via hidutil's UserKeyMapping and restore the
// previous mapping on reload/exit. F13-F19 stay free for user bindings.
final class CapsRemapper {
    static let capsHID: UInt64 = 0x700000039
    static let proxyHID: UInt64 = 0x70000006F       // F20
    static let legacyProxyHID: UInt64 = 0x70000006D // F18 (from 0.2.0)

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
                if let prior = existing.first(where: {
                    $0.src == Self.capsHID && $0.dst != Self.proxyHID && $0.dst != Self.legacyProxyHID
                }) {
                    savedPriorCapsDst = prior.dst
                }
            }
            var next = existing.filter { $0.src != Self.capsHID }
            next.append((Self.capsHID, Self.proxyHID))
            if writeMappings(next) {
                active = true
            }
        } else {
            let hasOurs = existing.contains {
                $0.src == Self.capsHID && ($0.dst == Self.proxyHID || $0.dst == Self.legacyProxyHID)
            }
            if !hasOurs {
                active = false
                savedPriorCapsDst = nil
                return
            }
            var next = existing.filter {
                !($0.src == Self.capsHID && ($0.dst == Self.proxyHID || $0.dst == Self.legacyProxyHID))
            }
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
    static let capsProxyCode: CGKeyCode = 0x5A // kVK_F20

    var config: Config?
    var configPath: String

    var held: Set<CGKeyCode> = []
    var swallowed: Set<CGKeyCode> = []
    var capsHeld = false
    var fnHeld = false
    let capsRemapper = CapsRemapper()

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
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.capsRemapper.reapplyIfNeeded()
        }
    }

    func shutdown() {
        capsRemapper.setEnabled(false)
    }

    private func layerHasActiveBinding(_ item: Item) -> Bool {
        if let rel = item.onRelease, rel.type != .note { return true }
        if let dbl = item.onDoubleTap, dbl.type != .note { return true }
        if let keys = item.keys, keys.values.contains(where: { $0.type != .note }) { return true }
        return false
    }

    func configNeedsCapsRemap(_ cfg: Config?) -> Bool {
        guard let items = cfg?.items else { return false }
        for item in items where item.kind == .hold {
            if (item.mods ?? []).contains("caps") && layerHasActiveBinding(item) {
                return true
            }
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
        if capsHeld {
            return nil
        }
        let now = CACurrentMediaTime()
        syncModifiers(modsIn(event.flags), now: now, fromFlagsEvent: false)
        capsHeld = true
        syncModifiers(modsIn(event.flags), now: now, fromFlagsEvent: true)
        return nil
    }

    func handleCapsProxyUp(event: CGEvent) -> Unmanaged<CGEvent>? {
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
        guard let layer = holdLayer(for: mods) else { return }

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

    func postMediaKey(_ keyType: Int, modifierFlags: NSEvent.ModifierFlags = []) {
        for down in [true, false] {
            let state = down ? 0xA : 0xB
            let flags = NSEvent.ModifierFlags(rawValue: UInt(state << 8)).union(modifierFlags)
            let data1 = (keyType << 16) | (state << 8)
            guard let ev = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: data1,
                data2: -1
            ), let cg = ev.cgEvent else { continue }
            cg.setIntegerValueField(.eventSourceUserData, value: Helper.syntheticTag)
            cg.post(tap: .cghidEventTap)
        }
    }

    private func postSyntheticFlagsChanged(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let ev = CGEvent(source: nil) else { return }
        ev.type = .flagsChanged
        ev.setIntegerValueField(.keyboardEventKeycode, value: Int64(keyCode))
        ev.flags = flags
        ev.setIntegerValueField(.eventSourceUserData, value: Helper.syntheticTag)
        ev.post(tap: .cghidEventTap)
    }

    private func physicalModifierFlags() -> CGEventFlags {
        var flags: CGEventFlags = []
        for code in held {
            guard let name = modifierNames[code] else { continue }
            switch name {
            case "lctrl", "rctrl": flags.insert(.maskControl)
            case "lalt", "ralt": flags.insert(.maskAlternate)
            case "lshift", "rshift": flags.insert(.maskShift)
            case "lcmd", "rcmd": flags.insert(.maskCommand)
            default: continue
            }
            if let bit = deviceMods[name] {
                flags.insert(CGEventFlags(rawValue: bit))
            }
        }
        return flags
    }

    func postKey(_ target: Action) {
        guard let name = target.key else {
            report("error", "key not found: ?")
            return
        }
        var flags: CGEventFlags = []
        var nsMods: NSEvent.ModifierFlags = []
        var modSteps: [(CGKeyCode, CGEventFlags)] = []
        func add(_ mod: String, _ flag: CGEventFlags, _ ns: NSEvent.ModifierFlags, _ keyCode: CGKeyCode) {
            var stepFlag = flag
            if let bit = deviceMods[mod] {
                stepFlag.insert(CGEventFlags(rawValue: bit))
            }
            flags.insert(stepFlag)
            nsMods.insert(ns)
            modSteps.append((keyCode, stepFlag))
        }
        for mod in target.mods ?? [] {
            switch mod {
            case "lctrl": add(mod, .maskControl, .control, 0x3B)
            case "rctrl": add(mod, .maskControl, .control, 0x3E)
            case "lalt": add(mod, .maskAlternate, .option, 0x3A)
            case "ralt": add(mod, .maskAlternate, .option, 0x3D)
            case "lshift": add(mod, .maskShift, .shift, 0x38)
            case "rshift": add(mod, .maskShift, .shift, 0x3C)
            case "lcmd": add(mod, .maskCommand, .command, 0x37)
            case "rcmd": add(mod, .maskCommand, .command, 0x36)
            default: break
            }
        }
        if let mediaType = mediaKeyTypes[name] {
            postMediaKey(mediaType, modifierFlags: nsMods)
            return
        }
        guard let code = keyCodes[name] else {
            report("error", "key not found: \(name)")
            return
        }
        var keyFlags = flags
        if functionFlagKeys.contains(name) {
            keyFlags.insert(.maskSecondaryFn)
        }
        if numericPadKeys.contains(name) {
            keyFlags.insert(.maskNumericPad)
        }
        // Only wrap modifiers not already held physically (ignoring Caps Lock,
        // which is remapped to F20 and not a real macOS modifier flag), and
        // unwind back to physicalFlags so held layer keys stay intact.
        let physicalFlags = physicalModifierFlags()
        let extraSteps = modSteps.filter { !physicalFlags.contains($0.1) }
        if !extraSteps.isEmpty {
            var cur = physicalFlags
            for (modCode, stepFlag) in extraSteps {
                cur.insert(stepFlag)
                postSyntheticFlagsChanged(keyCode: modCode, flags: cur)
            }
        }
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { continue }
            event.flags = keyFlags
            event.setIntegerValueField(.eventSourceUserData, value: Helper.syntheticTag)
            event.post(tap: .cghidEventTap)
        }
        if !extraSteps.isEmpty {
            for i in stride(from: extraSteps.count - 1, through: 0, by: -1) {
                var cur = physicalFlags
                for j in 0..<i {
                    cur.insert(extraSteps[j].1)
                }
                postSyntheticFlagsChanged(keyCode: extraSteps[i].0, flags: cur)
            }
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
