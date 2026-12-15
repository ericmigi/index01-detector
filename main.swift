import AppKit
import ApplicationServices
import CoreBluetooth
import CoreGraphics
import Foundation
import ServiceManagement

// Index 01 (ring) advertisement payload:
//   bytes 0-3  cacheableStateFingerprint (uint32 LE)
//   byte  4    truncatedCollectionCount
//   byte  5    flags
let ringServiceUUID = CBUUID(string: "607B5C9B-3700-4E94-F44A-2DF900BCB0C3")

struct RingAdvertisement {
    let fingerprint: UInt32
    let collectionCount: UInt8
    let flags: UInt8

    init?(manufacturerData: Data) {
        // CoreBluetooth includes the 2-byte company ID prefix; payload follows.
        guard manufacturerData.count >= 8 else { return nil }
        let p = manufacturerData.dropFirst(2)
        fingerprint = p.prefix(4).reversed().reduce(0) { ($0 << 8) | UInt32($1) }
        collectionCount = p[p.startIndex + 4]
        flags = p[p.startIndex + 5]
    }

    var firmwareImage: String {
        switch fingerprint {
        case 0xDEADDEAD: return "FAILSAFE"
        case 0xDEADBEEF: return "PRODTEST"
        default: return "primary"
        }
    }

    var flagNames: String {
        var names: [String] = []
        if flags & 0x08 != 0 { names.append("dark") }
        if flags & 0x10 != 0 { names.append("hasDebugInfo") }
        if flags & 0x20 != 0 { names.append("RECORDING") }
        if flags & 0x40 != 0 { names.append("needsServicing") }
        if flags & 0x80 != 0 { names.append("moving") }
        return names.isEmpty ? "-" : names.joined(separator: ",")
    }
}

struct Trigger {
    let title: String
    let keyCode: CGKeyCode
    let isModifier: Bool
}

let modifierFlagMap: [CGKeyCode: CGEventFlags] = [
    54: .maskCommand, 55: .maskCommand,
    56: .maskShift, 60: .maskShift,
    58: .maskAlternate, 61: .maskAlternate,
    59: .maskControl, 62: .maskControl,
    63: .maskSecondaryFn,
]

let presetTriggers = [
    Trigger(title: "fn 🌐", keyCode: 63, isModifier: true),
    Trigger(title: "F13", keyCode: 105, isModifier: false),
    Trigger(title: "F14", keyCode: 107, isModifier: false),
    Trigger(title: "F15", keyCode: 113, isModifier: false),
]

var customTrigger: Trigger? {
    let d = UserDefaults.standard
    guard let label = d.string(forKey: "customKeyLabel") else { return nil }
    return Trigger(title: "Custom: \(label)",
                   keyCode: CGKeyCode(d.integer(forKey: "customKeyCode")),
                   isModifier: d.bool(forKey: "customKeyIsModifier"))
}

var currentTrigger: Trigger {
    let saved = UserDefaults.standard.string(forKey: "triggerKey")
    if saved == "custom", let c = customTrigger { return c }
    return presetTriggers.first { $0.title == saved } ?? presetTriggers[0]
}

func sendTrigger(down: Bool) {
    let t = currentTrigger
    let src = CGEventSource(stateID: .hidSystemState)
    guard let ev = CGEvent(keyboardEventSource: src, virtualKey: t.keyCode, keyDown: down) else { return }
    if t.isModifier, let flag = modifierFlagMap[t.keyCode] {
        ev.flags = down ? flag : []
    } else {
        // A new event inherits whatever modifiers the system currently reports as held.
        // If another app has left one set (e.g. Cmd after a synthetic paste), the
        // trigger would arrive as Cmd+F13 and no hotkey would match. Send it bare.
        ev.flags = []
    }
    ev.post(tap: .cghidEventTap)
}

final class Scanner: NSObject, CBCentralManagerDelegate {
    private var central: CBCentralManager!
    private var held = false
    private var lastRecordingSeen = Date.distantPast
    private var latched = false
    private var lastRecFlag = false
    private var edgeTimes: [Date] = []
    private var lastLatchToggle = Date.distantPast
    private var holdArmed = true
    // Tap-to-toggle mode state
    private var lastCount: UInt8?
    private var lastTap = Date.distantPast
    var tapMode: Bool { UserDefaults.standard.bool(forKey: "tapToggle") }
    var onStatus: ((String) -> Void)?
    var onHold: ((Bool) -> Void)?
    var onLatch: ((Bool) -> Void)?
    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    var bluetoothOK: Bool { central?.state == .poweredOn }

    func start() {
        central = CBCentralManager(delegate: self, queue: nil)
        // macOS throttles long-running scans; periodic restart keeps the duty cycle fresh.
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            guard let self, self.central.state == .poweredOn, !self.held else { return }
            self.central.stopScan()
            self.central.scanForPeripherals(
                withServices: [ringServiceUUID],
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
            )
        }
        // Stuck-key failsafe: ring can vanish mid-hold (out of range / phone connects).
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, self.held, !self.latched,
                  Date().timeIntervalSince(self.lastRecordingSeen) > 2.0 else { return }
            self.updateHold(recording: false, reason: "timeout, no RECORDING adv for 2s")
        }
    }

    func forceRelease() {
        latched = false
        holdArmed = false
        updateHold(recording: false, reason: "forced release from menu")
        onLatch?(false)
    }

    // Latch toggle = two recording-start edges within 2.5s ("click, beat, click").
    // Collection count is unusable as a click signal: a plain hold increments it
    // every ~1s as audio splits into 4KB chunks. A hold can never produce two
    // start edges, so this cannot false-trigger on push-to-talk. The gap between
    // clicks must be long enough (~0.5s) for a flag-off adv to be observed — the
    // ring fast-advertises for 3s after release, so that's reliable.
    // holdArmed: after unlatching, push-to-talk stays disarmed until a flag-off
    // adv is seen, because macOS can serve a stale pinned-RECORDING payload.
    private func handleAdv(recording: Bool, name: String) {
        let now = Date()
        if !recording { holdArmed = true }
        if recording && !lastRecFlag && now.timeIntervalSince(lastLatchToggle) > 2.5 {
            if latched {
                latched = false
                lastLatchToggle = now
                edgeTimes.removeAll()
                holdArmed = false
                onLatch?(false)
                print(">>> LATCH OFF (click)")
            } else {
                edgeTimes.append(now)
                edgeTimes.removeAll { now.timeIntervalSince($0) > 2.5 }
                if edgeTimes.count >= 2 {
                    latched = true
                    lastLatchToggle = now
                    edgeTimes.removeAll()
                    onLatch?(true)
                    print(">>> LATCH ON (double-click)")
                }
            }
        }
        lastRecFlag = recording
        updateHold(recording: latched || (recording && holdArmed),
                   reason: latched ? "latched" : "adv from \(name)")
    }

    // Tap-to-toggle: a ring tap sends ONE short trigger keypress (for apps whose
    // hotkey toggles recording on keydown, e.g. Superwhisper "Toggle Recording").
    // The collection count is the only reliable signal: RECORDING adverts are often
    // not seen at all, and their timing is too loose to measure press length.
    // The count grows by one per ~4KB audio chunk, so a tap is exactly +1 and a
    // hold (the ring's own Hold & Talk gesture) is +2 or more and is ignored.
    // A press is judged once it has ended, i.e. on the first advert without RECORDING.
    private func handleTap(adv: RingAdvertisement) {
        let now = Date()
        guard let base = lastCount else {
            lastCount = adv.collectionCount       // first advert after launch: baseline only
            return
        }
        if adv.flags & 0x20 != 0 { return }       // press in progress
        let diff = adv.collectionCount &- base    // UInt8 wraps at 256
        guard diff != 0 else { return }
        lastCount = adv.collectionCount
        guard diff < 32 else { return }           // reset or jump: rebaseline, no tap
        guard diff == 1 else {
            print(">>> hold ignored (count +\(diff))")
            return
        }
        guard now.timeIntervalSince(lastTap) > 1.0 else { return }
        lastTap = now
        sendTrigger(down: true)
        onHold?(true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { sendTrigger(down: false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.onHold?(false) }
        print(">>> TAP → \(currentTrigger.title) press (count +1)")
    }

    private func updateHold(recording: Bool, reason: String) {
        if recording { lastRecordingSeen = Date() }
        guard recording != held else { return }
        held = recording
        sendTrigger(down: recording)
        onHold?(recording)
        print(">>> \(currentTrigger.title) \(recording ? "DOWN" : "UP") (\(reason))")
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            print("Bluetooth on — scanning for Index 01 advertisements...")
            onStatus?("Scanning…")
            central.scanForPeripherals(
                withServices: [ringServiceUUID],
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
            )
        case .unauthorized:
            print("Bluetooth permission denied.")
            onStatus?("Bluetooth permission denied")
        case .poweredOff:
            print("Bluetooth is off.")
            onStatus?("Bluetooth off")
        default:
            break
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let ts = timeFormatter.string(from: Date())
        let rawName = peripheral.name ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? "?"
        let name = String(rawName.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint && $0.value >= 0x20 })
        let id = peripheral.identifier.uuidString.prefix(8)

        guard let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              let adv = RingAdvertisement(manufacturerData: mfg) else {
            print("[\(ts)] \(id) \(name) rssi=\(RSSI) (no parseable manufacturer data)")
            return
        }
        let hex = mfg.dropFirst(2).map { String(format: "%02x", $0) }.joined()
        print("[\(ts)] \(id) \(name) rssi=\(RSSI) fw=\(adv.firmwareImage) " +
              "fingerprint=0x\(String(format: "%08X", adv.fingerprint)) " +
              "collections=\(adv.collectionCount) flags=[\(adv.flagNames)] raw=\(hex)")
        onStatus?("\(name)  \(RSSI) dBm  recordings: \(adv.collectionCount)")
        if tapMode {
            handleTap(adv: adv)
        } else {
            handleAdv(recording: adv.flags & 0x20 != 0, name: name)
        }
    }
}

final class KeyCaptureView: NSView {
    var onCapture: ((CGKeyCode, Bool, String) -> Void)?
    var onCancel: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onCancel?(); return }
        let label = fKeyNames[event.keyCode]
            ?? event.charactersIgnoringModifiers?.uppercased()
            ?? "key \(event.keyCode)"
        onCapture?(CGKeyCode(event.keyCode), false, label)
    }

    override func flagsChanged(with event: NSEvent) {
        let code = CGKeyCode(event.keyCode)
        guard modifierFlagMap[code] != nil else { return }
        // Only capture on press: the relevant device-independent flag must be set.
        guard !event.modifierFlags.intersection([.command, .shift, .option, .control, .function]).isEmpty else { return }
        onCapture?(code, true, modifierNames[code] ?? "mod \(code)")
    }

    private let fKeyNames: [UInt16: String] = [
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7",
        100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13",
        107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19",
    ]
    private let modifierNames: [CGKeyCode: String] = [
        54: "Right ⌘", 55: "⌘", 56: "⇧", 58: "⌥", 59: "⌃",
        60: "Right ⇧", 61: "Right ⌥", 62: "Right ⌃", 63: "fn 🌐",
    ]
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var captureWindow: NSWindow?
    private var statusItem: NSStatusItem!
    private let scanner = Scanner()
    private let statusMenuItem = NSMenuItem(title: "No ring seen yet", action: nil, keyEquivalent: "")
    private let bluetoothItem = NSMenuItem(title: "Bluetooth", action: #selector(fixBluetooth), keyEquivalent: "")
    private let accessibilityItem = NSMenuItem(title: "Accessibility", action: #selector(fixAccessibility), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
    private let tapModeItem = NSMenuItem(title: "Tap-to-Toggle Mode", action: #selector(toggleTapMode), keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        setIcon()

        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())
        menu.addItem(bluetoothItem)
        menu.addItem(accessibilityItem)
        menu.addItem(.separator())

        let triggerMenu = NSMenu()
        for t in presetTriggers {
            let item = NSMenuItem(title: t.title, action: #selector(pickTrigger(_:)), keyEquivalent: "")
            item.target = self
            triggerMenu.addItem(item)
        }
        triggerMenu.addItem(.separator())
        let customItem = NSMenuItem(title: "Custom", action: #selector(pickCustom), keyEquivalent: "")
        customItem.target = self
        customItem.tag = 99
        triggerMenu.addItem(customItem)
        let recordItem = NSMenuItem(title: "Record Custom Key…", action: #selector(recordCustomKey), keyEquivalent: "")
        recordItem.target = self
        triggerMenu.addItem(recordItem)
        let triggerRoot = NSMenuItem(title: "Trigger Key", action: nil, keyEquivalent: "")
        menu.setSubmenu(triggerMenu, for: triggerRoot)
        menu.addItem(triggerRoot)

        menu.addItem(tapModeItem)
        menu.addItem(loginItem)
        let releaseItem = NSMenuItem(title: "Release Trigger Key", action: #selector(forceRelease), keyEquivalent: "")
        menu.addItem(releaseItem)
        let helpItem = NSMenuItem(title: "How to Use…", action: #selector(showHelp), keyEquivalent: "")
        helpItem.target = self
        menu.addItem(helpItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        for item in [bluetoothItem, accessibilityItem, loginItem, releaseItem, tapModeItem] { item.target = self }
        statusItem.menu = menu

        scanner.onStatus = { [weak self] s in
            guard let self else { return }
            self.statusMenuItem.title = self.isLatched ? "LATCHED — double-click ring to release" : s
        }
        scanner.onHold = { [weak self] held in
            self?.isHeld = held
            self?.setIcon()
        }
        scanner.onLatch = { [weak self] latched in
            self?.isLatched = latched
            self?.setIcon()
        }
        scanner.start()

        if !AXIsProcessTrusted() {
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        }
    }

    private var isHeld = false
    private var isLatched = false

    private func setIcon() {
        let symbol = isLatched ? "lock.circle.fill" : (isHeld ? "record.circle.fill" : "record.circle")
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "Index 01 detector") {
            img.isTemplate = true
            statusItem.button?.image = img
            statusItem.button?.title = ""
        } else {
            statusItem.button?.image = nil
            statusItem.button?.title = isLatched ? "🔒" : (isHeld ? "●" : "◉")
        }
    }

    @objc private func forceRelease() {
        scanner.forceRelease()
    }

    @objc private func showHelp() {
        let alert = NSAlert()
        alert.messageText = "Index 01 Detector"
        alert.informativeText = """
        Turns your Index 01 ring button into a dictation key for Wispr Flow (or anything with a push-to-talk hotkey).

        RING GESTURES
        •  Hold — push-to-talk: the trigger key is held down while you hold the ring button, released when you let go.
        •  Double-click (click, short pause, click) — latch: the trigger key stays held hands-free. Icon shows 🔒.
        •  Any single press while latched — releases the latch.

        TAP-TO-TOGGLE MODE (optional, off by default)
        •  For apps whose hotkey toggles dictation on a keypress (e.g. Superwhisper “Toggle Recording”).
        •  A tap sends one short press of the trigger key: tap to start, tap to stop.
        •  A longer hold is ignored, so the ring’s own Hold & Talk gesture still goes only to the phone.
        •  Replaces the Hold and Double-click gestures above while it is on.

        MENU BAR ICON
        ◎  idle    ●  key held    🔒  latched

        SETUP
        •  Trigger Key: pick fn/F13–F15 or “Record Custom Key…” to match your Wispr Flow hotkey.
        •  Set Wispr Flow to push-to-talk on that same key.
        •  Needs Bluetooth + Accessibility permissions (status shown in menu, click to fix).

        NOTES
        •  Hold and Double-click only work while the ring is NOT connected to the phone app (it stops advertising when connected). Tap-to-Toggle also works with the phone connected.
        •  “Release Trigger Key” is the escape hatch if the key ever gets stuck.
        •  Detection is BLE-based: expect ~½–1 s of latency, occasionally more at long range.
        """
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let axOK = AXIsProcessTrusted()
        let btAuth = CBManager.authorization == .allowedAlways
        bluetoothItem.title = "Bluetooth: \(btAuth ? (scanner.bluetoothOK ? "✓" : "authorized, radio off") : "✗ — click to fix")"
        accessibilityItem.title = "Accessibility: \(axOK ? "✓" : "✗ — click to fix")"
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        tapModeItem.state = scanner.tapMode ? .on : .off
        if let sub = menu.item(withTitle: "Trigger Key")?.submenu {
            let current = currentTrigger.title
            for item in sub.items {
                if item.tag == 99 {
                    item.title = customTrigger?.title ?? "Custom (none recorded)"
                    item.isEnabled = customTrigger != nil
                    item.state = customTrigger?.title == current ? .on : .off
                } else {
                    item.state = item.title == current ? .on : .off
                }
            }
        }
    }

    @objc private func pickCustom() {
        guard customTrigger != nil else { return }
        UserDefaults.standard.set("custom", forKey: "triggerKey")
        print("Trigger key set to \(currentTrigger.title)")
    }

    @objc private func recordCustomKey() {
        let view = KeyCaptureView(frame: NSRect(x: 0, y: 0, width: 340, height: 90))
        let win = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        win.title = "Press the trigger key (esc to cancel)"
        win.contentView = view
        win.level = .floating
        win.center()
        win.isReleasedWhenClosed = false
        let done: () -> Void = { [weak self] in
            self?.captureWindow?.close()
            self?.captureWindow = nil
        }
        view.onCapture = { code, isModifier, label in
            let d = UserDefaults.standard
            d.set(Int(code), forKey: "customKeyCode")
            d.set(isModifier, forKey: "customKeyIsModifier")
            d.set(label, forKey: "customKeyLabel")
            d.set("custom", forKey: "triggerKey")
            print("Recorded custom trigger key: \(label) (code \(code), modifier=\(isModifier))")
            done()
        }
        view.onCancel = done
        captureWindow = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(view)
    }

    @objc private func pickTrigger(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.title, forKey: "triggerKey")
        print("Trigger key set to \(sender.title)")
    }

    @objc private func toggleTapMode() {
        let new = !scanner.tapMode
        scanner.forceRelease()
        UserDefaults.standard.set(new, forKey: "tapToggle")
        print("Tap-to-Toggle mode \(new ? "ON" : "OFF")")
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            print("Login item change failed: \(error)")
        }
    }

    @objc private func fixBluetooth() {
        open(pane: "Privacy_Bluetooth")
    }

    @objc private func fixAccessibility() {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        open(pane: "Privacy_Accessibility")
    }

    private func open(pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }
}

setvbuf(stdout, nil, _IONBF, 0)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
