@preconcurrency import CoreBluetooth
import Foundation

enum ConnectionState: String, Equatable, Sendable {
    case disconnected
    case scanning
    case connecting
    case discoveringServices
    case ready
    case error
}

struct DiscoveredPeripheral: Identifiable, Sendable {
    let id: UUID
    let name: String
    let rssi: Int
    nonisolated(unsafe) let peripheral: CBPeripheral
}

@MainActor
final class BLETransport: NSObject, ObservableObject {
    @Published var connectionState: ConnectionState = .disconnected
    @Published var discoveredPeripherals: [DiscoveredPeripheral] = []
    @Published var connectedPeripheralName: String?
    @Published var negotiatedMTU: Int = 20
    @Published var batteryLevel: Int? = nil

    private var centralManager: CBCentralManager!
    private var connectedPeripheral: CBPeripheral?
    private var dataCharacteristic: CBCharacteristic?
    private var nusTxCharacteristic: CBCharacteristic?
    private var nusRxCharacteristic: CBCharacteristic?
    private var batteryCharacteristic: CBCharacteristic?

    private var portFD: Int32 = -1
    private let portWriteQueue = DispatchQueue(label: "com.proxbuddy.ble.port", qos: .userInteractive)
    private var bleOutbox = Data()
    private var pendingDiscoveries: [UUID: DiscoveredPeripheral] = [:]
    private var discoveryFlushWork: DispatchWorkItem?
    private static let rssiBucket = 5

    /// Reconnect by ourselves when the link drops. Set for a firmware update: the
    /// BWM restarts after its own upgrade, and the client keeps redialing the
    /// loopback port until the device answers again.
    var holdsLink = false

    let connectionEvents: AsyncStream<ConnectionState>
    private let connectionContinuation: AsyncStream<ConnectionState>.Continuation

    override init() {
        (connectionEvents, connectionContinuation) = AsyncStream.makeStream(of: ConnectionState.self)
        super.init()
        centralManager = CBCentralManager(
            delegate: self,
            queue: .main
        )
    }

    // MARK: - Port Attachment (Relay between pm3 & BLE)

    /// Called by PM3Session after the local tcp: accept completes.
    func attach(portFD: Int32) {
        self.portFD = portFD
        startRelayLoop(fd: portFD)
    }

    private func startRelayLoop(fd: Int32) {
        Task.detached(priority: .userInteractive) { [weak self] in
            var buf = [UInt8](repeating: 0, count: 512)
            while true {
                let n = read(fd, &buf, buf.count)
                guard n > 0 else { break }
                let data = Data(buf[..<n])
                await self?.writeToBLE(data: data)
            }
        }
    }

    /// pm3 engine wrote bytes -> send out over BLE to PM5
    private func writeToBLE(data: Data) {
        // With the link down these bytes are lost anyway. Queued, they would reach
        // the device as a burst of stale commands once it is back.
        guard !data.isEmpty, connectionState == .ready else { return }
        bleOutbox.append(data)
        pumpBLEOutbox()
    }

    /// Honor CoreBluetooth's without-response credit. Firing every chunk at once
    /// silently drops ATT writes after a burst (flash IAP dies around ~15 blocks).
    private func pumpBLEOutbox() {
        guard connectionState == .ready, let peripheral = connectedPeripheral else { return }
        let targetChar = dataCharacteristic ?? nusRxCharacteristic
        guard let char = targetChar else { return }

        let withoutResponse = char.properties.contains(.writeWithoutResponse)
        let chunkSize = max(1, negotiatedMTU - 3)

        while bleOutbox.isEmpty == false {
            if withoutResponse && peripheral.canSendWriteWithoutResponse == false {
                return
            }
            let n = min(chunkSize, bleOutbox.count)
            let chunk = bleOutbox.prefix(n)
            peripheral.writeValue(
                Data(chunk),
                for: char,
                type: withoutResponse ? .withoutResponse : .withResponse
            )
            bleOutbox.removeSubrange(..<bleOutbox.index(bleOutbox.startIndex, offsetBy: n))
            if withoutResponse == false {
                return
            }
        }
    }

    /// Relay verbatim. The loopback socket is a byte stream and the pm3 client
    /// frames the stream itself, so re-framing here only added a way to get it
    /// wrong: it had to assume every non-NG frame was exactly 544 bytes, and one
    /// lost byte then offset the window for the rest of the session.
    private func receivedFromBLE(_ data: Data) {
        let fd = portFD
        guard fd >= 0, data.isEmpty == false else { return }
        portWriteQueue.async {
            Self.writeAll(fd: fd, data)
        }
    }

    // Runs on portWriteQueue, so it must not inherit the class's MainActor isolation.
    nonisolated private static func writeAll(fd: Int32, _ data: Data) {
        data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = write(fd, base.advanced(by: sent), data.count - sent)
                if n > 0 {
                    sent += n
                } else if n < 0 && (errno == EINTR || errno == EAGAIN) {
                    continue
                } else {
                    return
                }
            }
        }
    }

    // MARK: - Scanning & Connection Management

    func startScanning() {
        discoveryFlushWork?.cancel()
        discoveryFlushWork = nil
        pendingDiscoveries.removeAll()
        discoveredPeripherals = []
        connectionState = .scanning
        // Scan for ALL peripherals — the PM5 may not advertise our specific service
        // UUIDs in its advertisement packet. We filter by name on discovery instead.
        centralManager.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    func stopScanning() {
        discoveryFlushWork?.cancel()
        discoveryFlushWork = nil
        flushDiscoveries()
        centralManager.stopScan()
        if connectionState == .scanning { connectionState = .disconnected }
    }

    private func ingestDiscovery(_ discovered: DiscoveredPeripheral) {
        if let idx = discoveredPeripherals.firstIndex(where: { $0.id == discovered.id }) {
            let old = discoveredPeripherals[idx]
            if old.name == discovered.name && old.rssi / Self.rssiBucket == discovered.rssi / Self.rssiBucket {
                return
            }
            pendingDiscoveries[discovered.id] = discovered
            scheduleDiscoveryFlush()
        } else {
            discoveredPeripherals.append(discovered)
        }
    }

    private func scheduleDiscoveryFlush() {
        guard discoveryFlushWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.discoveryFlushWork = nil
            self?.flushDiscoveries()
        }
        discoveryFlushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func flushDiscoveries() {
        guard !pendingDiscoveries.isEmpty else { return }
        let pending = pendingDiscoveries
        pendingDiscoveries.removeAll(keepingCapacity: true)
        var list = discoveredPeripherals
        var changed = false
        for (id, discovered) in pending {
            if let idx = list.firstIndex(where: { $0.id == id }) {
                let old = list[idx]
                if old.name == discovered.name && old.rssi / Self.rssiBucket == discovered.rssi / Self.rssiBucket {
                    continue
                }
                list[idx] = discovered
                changed = true
            } else {
                list.append(discovered)
                changed = true
            }
        }
        if changed { discoveredPeripherals = list }
    }

    func connect(to discovered: DiscoveredPeripheral) {
        stopScanning()
        holdsLink = false
        connectionState = .connecting
        connectedPeripheral = discovered.peripheral
        centralManager.connect(discovered.peripheral, options: nil)
    }

    /// False if the link is not up within `timeout`.
    func waitUntilReady(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while connectionState != .ready {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return true
    }

    /// Nobody waits on `connectionEvents` during a held link; an event left in
    /// its buffer would be taken for the result of the next connect.
    private func emit(_ state: ConnectionState) {
        guard !holdsLink else { return }
        _ = connectionContinuation.yield(state)
    }

    private func clearLinkState() {
        dataCharacteristic = nil
        nusTxCharacteristic = nil
        nusRxCharacteristic = nil
        batteryCharacteristic = nil
        batteryLevel = nil
        negotiatedMTU = 20
        bleOutbox.removeAll()
    }

    /// A pending CoreBluetooth connect has no timeout, it completes when the
    /// device advertises again.
    private func reconnectHeldPeripheral() {
        guard holdsLink, let peripheral = connectedPeripheral else { return }
        connectionState = .connecting
        centralManager.connect(peripheral, options: nil)
    }

    func disconnect() {
        holdsLink = false
        if let p = connectedPeripheral {
            centralManager.cancelPeripheralConnection(p)
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension BLETransport: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            if central.state != .poweredOn && connectionState != .disconnected {
                connectionState = .error
                _ = connectionContinuation.yield(.error)
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let name = peripheral.name
            ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String
            ?? ""
        let id   = peripheral.identifier
        let rssi = RSSI.intValue

        let serviceUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let hasMatchingService = serviceUUIDs.contains(where: {
            $0 == PM5BLE.sppServiceUUID || $0 == PM5BLE.nusServiceUUID || $0.uuidString.uppercased().contains("AE86")
        })

        let isPM5Candidate = name.lowercased().contains("proxmark")
            || name.lowercased().contains("pm5")
            || name.lowercased().contains("pm3")
            || name.lowercased().contains("iceman")
            || name.lowercased().contains("bwm")

        // Strictly show only PM5/Proxmark devices or devices advertising PM5 SPP service
        guard hasMatchingService || isPM5Candidate else { return }

        let displayName = name.isEmpty ? "Proxmark5" : name

        MainActor.assumeIsolated {
            let discovered = DiscoveredPeripheral(id: id, name: displayName, rssi: rssi, peripheral: peripheral)
            ingestDiscovery(discovered)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            connectionState = .discoveringServices
            connectedPeripheralName = peripheral.name ?? "Proxmark5"
            peripheral.delegate = self
            peripheral.discoverServices(nil)
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            if holdsLink {
                Task {
                    try? await Task.sleep(for: .seconds(1))
                    reconnectHeldPeripheral()
                }
                return
            }
            connectionState = .error
            connectedPeripheral = nil
            emit(.error)
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            clearLinkState()
            if holdsLink {
                reconnectHeldPeripheral()
                return
            }
            connectionState = .disconnected
            connectedPeripheral = nil
            connectedPeripheralName = nil
            emit(.disconnected)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {}
}

// MARK: - CBPeripheralDelegate

extension BLETransport: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services else {
            MainActor.assumeIsolated {
                if holdsLink, let held = connectedPeripheral {
                    // Drop the link, didDisconnectPeripheral dials again.
                    centralManager.cancelPeripheralConnection(held)
                    return
                }
                connectionState = .error
                emit(.error)
            }
            return
        }

        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    /// New BWM firmware may come back with another GATT table than the one iOS cached.
    nonisolated func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        let rediscover = MainActor.assumeIsolated {
            guard holdsLink else { return false }
            clearLinkState()
            connectionState = .discoveringServices
            return true
        }
        if rediscover { peripheral.discoverServices(nil) }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard error == nil, let characteristics = service.characteristics else { return }

        for char in characteristics {
            let uStr = char.uuid.uuidString.uppercased()
            if char.uuid == PM5BLE.sppDataCharUUID || uStr.contains("AE88") {
                peripheral.setNotifyValue(true, for: char)
                MainActor.assumeIsolated { dataCharacteristic = char }
            } else if char.uuid == PM5BLE.batteryLevelCharUUID || uStr.contains("2A19") {
                peripheral.setNotifyValue(true, for: char)
                peripheral.readValue(for: char)
                MainActor.assumeIsolated { batteryCharacteristic = char }
            } else if char.uuid == PM5BLE.nusTxCharUUID {
                peripheral.setNotifyValue(true, for: char)
                MainActor.assumeIsolated { nusTxCharacteristic = char }
            } else if char.uuid == PM5BLE.nusRxCharUUID {
                MainActor.assumeIsolated { nusRxCharacteristic = char }
            }
        }

        let payloadMTU = peripheral.maximumWriteValueLength(for: .withoutResponse)
        MainActor.assumeIsolated {
            if dataCharacteristic != nil || (nusTxCharacteristic != nil && nusRxCharacteristic != nil) {
                negotiatedMTU = max(20, payloadMTU + 3)
                if connectionState != .ready {
                    connectionState = .ready
                    emit(.ready)
                }
            }
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard error == nil, let data = characteristic.value else { return }

        if characteristic.uuid == PM5BLE.sppDataCharUUID || characteristic.uuid == PM5BLE.nusTxCharUUID {
            MainActor.assumeIsolated { receivedFromBLE(data) }
            } else if characteristic.uuid == PM5BLE.batteryLevelCharUUID {
                if let firstByte = data.first {
                    let level = Int(firstByte)
                    // BAS 0x2A19 is 0–100. 0xFF means "unknown" on the PM5 BWM.
                    MainActor.assumeIsolated {
                        self.batteryLevel = (0...100).contains(level) ? level : nil
                    }
                }
            }
    }

    nonisolated func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        MainActor.assumeIsolated { pumpBLEOutbox() }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        MainActor.assumeIsolated { pumpBLEOutbox() }
    }
}
