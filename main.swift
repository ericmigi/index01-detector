import CoreBluetooth
import Foundation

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

final class Scanner: NSObject, CBCentralManagerDelegate {
    private var central: CBCentralManager!
    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    func start() {
        central = CBCentralManager(delegate: self, queue: nil)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            print("Bluetooth on — scanning for Index 01 advertisements (ctrl-c to quit)...")
            central.scanForPeripherals(
                withServices: [ringServiceUUID],
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
            )
        case .unauthorized:
            print("Bluetooth permission denied. Grant it in System Settings > Privacy & Security > Bluetooth.")
            exit(1)
        case .poweredOff:
            print("Bluetooth is off.")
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
        let name = peripheral.name ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? "?"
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
    }
}

setvbuf(stdout, nil, _IONBF, 0)
let scanner = Scanner()
scanner.start()
RunLoop.main.run()
