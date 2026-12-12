import Foundation
import CoreBluetooth
import CryptoKit
import Network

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

struct PairTarget {
    var code:String
    var ip:String? = nil
    var port:UInt16 = 0
    static func parse(_ text:String) -> PairTarget? {
        guard text.utf8.count == 32 else {return nil}
        if text.allSatisfy({$0.isHexDigit}) {return PairTarget(code:text.uppercased())}
        guard text.hasPrefix("S2") else {return nil}
        let token = String(text.dropFirst(2)).replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/")+"=="
        guard let b=Data(base64Encoded:token), b.count==22, b.base64EncodedString()==token else{return nil}
        let local = b[0]==10 || (b[0]==172 && (16...31).contains(b[1])) || (b[0]==192 && b[1]==168)
        let port=UInt16(b[4])*256+UInt16(b[5])
        guard local,port>=1024 else{return nil}
        return PairTarget(code:b.dropFirst(6).map{String(format:"%02X",$0)}.joined(),
            ip:b.prefix(4).map{String($0)}.joined(separator:"."),port:port)
    }
    func signed(_ payload:Data)->Data {
        let k=SymmetricKey(data:Data(code.utf8))
        let tag=HMAC<SHA256>.authenticationCode(for:payload,using:k)
        return payload + Data(tag.prefix(16))
    }
    func ack(_ bytes:Data,after:Int,sent:Int)->Int?{
        guard bytes.count==23,bytes.prefix(4)==Data("SFR2".utf8),bytes==signed(Data(bytes.prefix(7))) else{return nil}
        let seq=Int(bytes[4]) | (Int(bytes[5])<<8) | (Int(bytes[6])<<16)
        return seq>after && seq<=sent ? seq : nil
    }
}

final class LocalLink {
    var target:PairTarget
    var status="Wi-Fi…", detail="Allow Local Network access on iPhone. Use the same network as your PC."
    var connection:NWConnection?
    var nonce=Data()
    var confirmed=false
    var acked=0, sent=0, pending=0, retries=0
    var start=0.0, lastPing=0.0, reply=0.0
    var now:Double { ProcessInfo.processInfo.systemUptime }
    init(_ t:PairTarget){target=t;open()}
    deinit {connection?.cancel()}
    func open(){
        guard let ip=target.ip,let port=NWEndpoint.Port(rawValue:target.port) else{return}
        connection?.cancel();confirmed=false;acked=0;pending=0;lastPing=0;start=now
        nonce=Data((0..<8).map{_ in UInt8.random(in:0...255)})
        let params=NWParameters.udp
        params.requiredInterfaceType = .wifi
        let c=NWConnection(host:NWEndpoint.Host(ip),port:port,using:params)
        connection=c
        c.stateUpdateHandler = { [weak self,weak c] state in
            guard let self,let c,self.connection === c else{return}
            switch state{
            case .ready:self.receive(c);self.ping()
            case .waiting(_):
                self.status="Check Wi-Fi";self.detail="Check Wi-Fi and allow Local Network access in Settings for SuprFLy."
            case .failed(_):
                self.status="No route";self.detail="Check Wi-Fi. Choose a fresh Wi-Fi code on Windows."
            default:break
            }
        }
        c.start(queue:.main)
    }
    func ping(){
        guard let c=connection,case .ready = c.state else{return}
        c.send(content:target.signed(Data("SFP2".utf8)+nonce),completion:.idempotent);lastPing=now
    }
    func receive(_ c:NWConnection){
        c.receiveMessage { [weak self,weak c] data,_,_,error in
            guard let self,let c,self.connection === c else{return}
            if error != nil {
                self.confirmed=false;self.status="No reply";self.detail="Check the network and Windows receiver."
                self.connection=nil;c.cancel();self.start=self.now;return
            }
            if let d=data {
                if !self.confirmed && d==self.target.signed(Data("SFA2".utf8)+self.nonce){
                    self.confirmed=true; self.reply=self.now;self.status="PC found";self.detail="Checking that Windows receives input."
                }else if self.confirmed,let n=self.target.ack(d,after:self.acked,sent:self.sent){
                    self.acked=n;self.reply=self.now;self.retries=0
                    self.status="Wi-Fi live";self.detail="Windows confirmed receipt of input. Enable controls on your PC."
                }
            }
            self.receive(c)
        }
    }
    func ready()->Bool{
        if confirmed && now-reply>2 {
            confirmed=false;acked=0;start=now;status="Retry Wi-Fi";detail="Windows stopped confirming reports. Retrying."
            nonce=Data((0..<8).map{_ in UInt8.random(in:0...255)})
        }
        if !confirmed{
            if now-start>7 {
                if retries<2 {retries+=1;open()}
                else {status="No reply";detail="Check Local Network permission, the PC firewall and Wi-Fi. Both devices need the same trusted network. Scan a new code."}
            }
            if now-lastPing>0.55 {ping()}
            return false
        }
        return pending<3
    }
    func send(_ data:Data,_ serial:Int){
        guard let c=connection else{return}
        sent=serial;pending+=1
        c.send(content:data,completion:.contentProcessed{[weak self,weak c] _ in
            guard let self,let c,self.connection === c else{return}
            self.pending=max(0,self.pending-1)
        })
    }
}

final class Link: NSObject, CBPeripheralManagerDelegate {
    private var manager: CBPeripheralManager!
    private var key: SymmetricKey?
    private var code = ""
    private var serial = 0
    private var input: CBMutableCharacteristic?
    private var proof: CBMutableCharacteristic?
    private var published:CBMutableService?
    private var peer: CBCentral?
    private var subscribers = Set<UUID>()
    private var blocked = false
    private var current = Report()
    private var label = "Link PC"
    private var local: LocalLink?
    private var authorized=Set<UUID>()
    private var start=0.0
    private var retry=false
    private var now:Double {ProcessInfo.processInfo.systemUptime}
    var status:String {local?.status ?? label}
    var detail:String {
        if let local {return local.detail}
        switch label {
        case "No PC":return "No Bluetooth handshake. Check the PC adapter or choose Wi-Fi on Windows and scan the new code."
        case "BLE search":return "Advertising on Bluetooth. Windows has not subscribed yet."
        case "PC found":return "Windows subscribed. Waiting for the session key."
        case "BLE linked":return "Windows verified the session. Check the input preview on your PC."
        case "BLE denied":return "Allow Bluetooth in iPhone Settings or scan a Windows Wi-Fi code."
        case "Wrong key":return "Start a new session on the PC and scan its new code."
        default:return "Open SuprFLy Link 2 on Windows. Choose Bluetooth or Wi-Fi, then scan your own PC’s QR code."
        }
    }
    private let streamID = CBUUID(string: "27b10001-f8f7-45eb-9606-47d710514142")
    private let helloID = CBUUID(string: "27b10002-f8f7-45eb-9606-47d710514142")
    var isLinked: Bool { peer != nil || (local?.acked ?? 0)>0 }
    var configured: Bool { key != nil }

    func pair(_ token: String) {
        guard let route=PairTarget.parse(token) else{return}
        disconnect()
        let token=route.code
        retry=false;start=now
        if token != code { serial = 0 }
        code = token
        key = SymmetricKey(data: Data(token.utf8))
        if route.ip != nil {local=LocalLink(route);return}
        if manager == nil { manager = CBPeripheralManager(delegate: self, queue: .main) }
        else { publish() }
        if manager.state != .poweredOn { label = "Check Bluetooth" }
    }
    private func mac(_ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: key!))
    }
    private func clear() {
        if manager?.state == .poweredOn { manager.stopAdvertising(); manager.removeAllServices() }
        authorized.removeAll();subscribers.removeAll()
        peer = nil; input = nil; proof = nil; published=nil; blocked = false
    }
    func disconnect() {
        if isLinked {send(Report())}; local=nil;clear(); key = nil; label = "Link PC"
    }
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard configured,local==nil else { return }
        if peripheral.state == .poweredOn { publish() }
        else { clear(); label = peripheral.state == .unauthorized ? "BLE denied" : "Bluetooth off" }
    }
    private func publish() {
        clear()
        guard manager.state == .poweredOn, configured else { return }
        start=now;label = "Starting…"
        let uuid = CBUUID(data: Data(mac(Data("service-v1".utf8)).prefix(16)))
        let service = CBMutableService(type: uuid, primary: true)
        let data = CBMutableCharacteristic(type: streamID, properties: [.notify], value: nil, permissions: [])
        let hello = CBMutableCharacteristic(type: helloID, properties: [.write], value: nil, permissions: [.writeable])
        input = data; proof = hello
        service.characteristics = [data, hello]
        published=service; manager.add(service)
    }
    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard configured, local==nil, service.uuid.data == Data(mac(Data("service-v1".utf8)).prefix(16)) else { return }
        guard error == nil else { label = "BLE error"; return }
        let alias="SF"+mac(Data("name-v2".utf8)).prefix(3).map{String(format:"%02X",$0)}.joined()
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey:[service.uuid],CBAdvertisementDataLocalNameKey:alias])
    }
    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if configured && local==nil && peer == nil { label = error == nil ? "BLE search" : "Retry link" }
    }
    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        guard configured,local==nil,characteristic.uuid==streamID,characteristic.service?.uuid==published?.uuid else{return}
        subscribers.insert(central.identifier)
        if peer==nil {label="PC found"}
        match(central)
    }
    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let req = requests.first else { return }
        guard configured, requests.count == 1, req.offset == 0, req.characteristic.uuid == helloID,
              local==nil,req.characteristic.service?.uuid==published?.uuid,
              req.value == Data(mac(Data("receiver-v1".utf8)).prefix(16)) else {
            peripheral.respond(to: req, withResult: .insufficientAuthorization); return
        }
        authorized.insert(req.central.identifier)
        peripheral.respond(to: req, withResult: .success)
        match(req.central)
    }
    private func match(_ c:CBCentral){
        guard authorized.contains(c.identifier),subscribers.contains(c.identifier) else{return}
        peer=c;blocked=false;label="BLE linked";retry=false
        send(current)
    }
    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard local==nil,characteristic.service?.uuid==published?.uuid else{return}
        authorized.remove(central.identifier);subscribers.remove(central.identifier);start=now
        if central.identifier == peer?.identifier { peer = nil; label = "BLE search" }
    }
    func send(_ report: Report) {
        current = report
        guard configured else{return}
        if let local {
            guard local.ready() else{return}
        } else {
            guard peer != nil,input != nil,!blocked else {
                if peer==nil && manager?.state == .poweredOn && now-start>10 {
                    if retry {label="No PC"}
                    else {retry=true;start=now;publish()}
                }
                return
            }
        }
        guard serial < 0xffffff else { local=nil;clear();key=nil;label = "New session"; return }
        serial += 1
        var data = Data(report.bytes(serial))
        data.append(contentsOf: mac(data).prefix(8))
        if let local {local.send(data,serial);return}
        guard let target=peer,let characteristic=input else{return}
        blocked = !manager.updateValue(data, for: characteristic, onSubscribedCentrals: [target])
    }
    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        blocked = false; if local==nil {send(current)}
    }
}