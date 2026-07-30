import AppKit
import ApplicationServices
import CoreBluetooth
import CoreGraphics
import Foundation
import ServiceManagement

// Index 01 (ring) advertisement payload — layout from HaversineAdvertisement.c
// (see pebble_ai_firmware_context.md §9):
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
    let isFn: Bool
}

let triggers = [
    Trigger(title: "fn 🌐", keyCode: 63, isFn: true),
    Trigger(title: "F13", keyCode: 105, isFn: false),
    Trigger(title: "F14", keyCode: 107, isFn: false),
    Trigger(title: "F15", keyCode: 113, isFn: false),
]

var currentTrigger: Trigger {
    let saved = UserDefaults.standard.string(forKey: "triggerKey")
    return triggers.first { $0.title == saved } ?? triggers[0]
}

func sendTrigger(down: Bool) {
    let t = currentTrigger
    let src = CGEventSource(stateID: .hidSystemState)
    guard let ev = CGEvent(keyboardEventSource: src, virtualKey: t.keyCode, keyDown: down) else { return }
    if t.isFn { ev.flags = down ? .maskSecondaryFn : [] }
    ev.post(tap: .cghidEventTap)
}

final class Scanner: NSObject, CBCentralManagerDelegate {
    private var central: CBCentralManager!
    private var held = false
    private var lastRecordingSeen = Date.distantPast
    var onStatus: ((String) -> Void)?
    var onHold: ((Bool) -> Void)?
    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    var bluetoothOK: Bool { central?.state == .poweredOn }

    func start() {
        central = CBCentralManager(delegate: self, queue: nil)
        // Stuck-key failsafe: ring can vanish mid-hold (out of range / phone connects).
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, self.held,
                  Date().timeIntervalSince(self.lastRecordingSeen) > 2.0 else { return }
            self.updateHold(recording: false, reason: "timeout, no RECORDING adv for 2s")
        }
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
        updateHold(recording: adv.flags & 0x20 != 0, reason: "adv from \(name)")
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let scanner = Scanner()
    private let statusMenuItem = NSMenuItem(title: "No ring seen yet", action: nil, keyEquivalent: "")
    private let bluetoothItem = NSMenuItem(title: "Bluetooth", action: #selector(fixBluetooth), keyEquivalent: "")
    private let accessibilityItem = NSMenuItem(title: "Accessibility", action: #selector(fixAccessibility), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        setIcon(held: false)

        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())
        menu.addItem(bluetoothItem)
        menu.addItem(accessibilityItem)
        menu.addItem(.separator())

        let triggerMenu = NSMenu()
        for t in triggers {
            let item = NSMenuItem(title: t.title, action: #selector(pickTrigger(_:)), keyEquivalent: "")
            item.target = self
            triggerMenu.addItem(item)
        }
        let triggerRoot = NSMenuItem(title: "Trigger Key", action: nil, keyEquivalent: "")
        menu.setSubmenu(triggerMenu, for: triggerRoot)
        menu.addItem(triggerRoot)

        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        for item in [bluetoothItem, accessibilityItem, loginItem] { item.target = self }
        statusItem.menu = menu

        scanner.onStatus = { [weak self] s in self?.statusMenuItem.title = s }
        scanner.onHold = { [weak self] held in self?.setIcon(held: held) }
        scanner.start()

        if !AXIsProcessTrusted() {
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        }
    }

    private func setIcon(held: Bool) {
        if let img = NSImage(systemSymbolName: held ? "record.circle.fill" : "record.circle",
                             accessibilityDescription: "Index 01 detector") {
            img.isTemplate = true
            statusItem.button?.image = img
            statusItem.button?.title = ""
        } else {
            statusItem.button?.image = nil
            statusItem.button?.title = held ? "●" : "◉"
        }
        print("status item set, button=\(statusItem.button != nil), visible=\(statusItem.isVisible)")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let axOK = AXIsProcessTrusted()
        let btAuth = CBManager.authorization == .allowedAlways
        bluetoothItem.title = "Bluetooth: \(btAuth ? (scanner.bluetoothOK ? "✓" : "authorized, radio off") : "✗ — click to fix")"
        accessibilityItem.title = "Accessibility: \(axOK ? "✓" : "✗ — click to fix")"
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        if let sub = menu.item(withTitle: "Trigger Key")?.submenu {
            for item in sub.items { item.state = item.title == currentTrigger.title ? .on : .off }
        }
    }

    @objc private func pickTrigger(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.title, forKey: "triggerKey")
        print("Trigger key set to \(sender.title)")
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
