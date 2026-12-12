import Foundation
import CoreBluetooth
import CryptoKit

struct Report {
    var mode: UInt8 = 0
    var buttons: UInt16 = 0
    var lt: UInt8 = 0, rt: UInt8 = 0
    var left = SIMD2<Double>.zero, right = SIMD2<Double>.zero
    var mouse = SIMD3<Int32>.zero
    func bytes(_ n: Int) -> [UInt8] {
        func lo(_ x: Int) -> UInt8 { UInt8(truncatingIfNeeded: x) }
        func axis(_ v: Double) -> UInt8 { lo(Int((max(-1, min(1, v)) * 127).rounded())) }
        var d = [mode, lo(n), lo(n >> 8), lo(n >> 16), lo(Int(buttons)), lo(Int(buttons) >> 8)]
        if mode == 3 {
            for v in [mouse.x, mouse.y, mouse.z] { d += [lo(Int(v)), lo(Int(v) >> 8)] }
        } else { d += [lt, rt, axis(left.x), axis(left.y), axis(right.x), axis(right.y)] }
        return d
    }
}

final class Link: NSObject, CBPeripheralManagerDelegate {
    private var manager: CBPeripheralManager!
    private var key: SymmetricKey?
    private var code = ""
    private var serial = 0
    private var input: CBMutableCharacteristic?
    private var proof: CBMutableCharacteristic?
    private var peer: CBCentral?
    private var subscribers = Set<UUID>()
    private var blocked = false
    private var current = Report()
    private(set) var status = "Link PC"
    private let streamID = CBUUID(string: "27b10001-f8f7-45eb-9606-47d710514142")
    private let helloID = CBUUID(string: "27b10002-f8f7-45eb-9606-47d710514142")
    var isLinked: Bool { peer != nil }
    var configured: Bool { key != nil }

    func pair(_ token: String) {
        guard token.utf8.count == 32, token.allSatisfy({$0.isHexDigit}) else { return }
        if token != code { serial = 0 }
        code = token
        key = SymmetricKey(data: Data(token.utf8))
        if manager == nil { manager = CBPeripheralManager(delegate: self, queue: .main) }
        else { publish() }
        if manager.state != .poweredOn { status = "Check Bluetooth" }
    }
    private func mac(_ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: key!))
    }
    private func clear() {
        if manager?.state == .poweredOn { manager.stopAdvertising(); manager.removeAllServices() }
        subscribers.removeAll()
        peer = nil; input = nil; proof = nil; blocked = false
    }
    func disconnect() {
        send(Report()); clear(); key = nil; status = "Link PC"
    }
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard configured else { return }
        if peripheral.state == .poweredOn { publish() }
        else { clear(); status = peripheral.state == .unauthorized ? "BLE denied" : "Bluetooth off" }
    }
    private func publish() {
        clear()
        guard manager.state == .poweredOn, configured else { return }
        status = "Starting…"
        let uuid = CBUUID(data: Data(mac(Data("service-v1".utf8)).prefix(16)))
        let service = CBMutableService(type: uuid, primary: true)
        let data = CBMutableCharacteristic(type: streamID, properties: [.notify], value: nil, permissions: [])
        let hello = CBMutableCharacteristic(type: helloID, properties: [.write], value: nil, permissions: [.writeable])
        input = data; proof = hello
        service.characteristics = [data, hello]
        manager.add(service)
    }
    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard configured, service.uuid.data == Data(mac(Data("service-v1".utf8)).prefix(16)) else { return }
        guard error == nil else { status = "BLE error"; return }
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey:[service.uuid]])
    }
    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if configured && peer == nil { status = error == nil ? "Waiting…" : "Retry link" }
    }
    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        if characteristic.uuid == streamID { subscribers.insert(central.identifier) }
    }
    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let req = requests.first else { return }
        guard configured, requests.count == 1, req.offset == 0, req.characteristic.uuid == helloID,
              subscribers.contains(req.central.identifier),
              req.value == Data(mac(Data("receiver-v1".utf8)).prefix(16)) else {
            peripheral.respond(to: req, withResult: .insufficientAuthorization); return
        }
        peer = req.central; blocked = false; status = "Linked"
        peripheral.respond(to: req, withResult: .success)
    }
    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        subscribers.remove(central.identifier)
        if central.identifier == peer?.identifier { peer = nil; status = "Waiting…" }
    }
    func send(_ report: Report) {
        current = report
        guard let target = peer, let characteristic = input, !blocked else { return }
        guard serial < 0xffffff else { clear(); status = "New session"; return }
        serial += 1
        var data = Data(report.bytes(serial))
        data.append(contentsOf: mac(data).prefix(8))
        blocked = !manager.updateValue(data, for: characteristic, onSubscribedCentrals: [target])
    }
    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        blocked = false; send(current)
    }
}