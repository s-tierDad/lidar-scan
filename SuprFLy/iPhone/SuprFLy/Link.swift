import Foundation
import CoreBluetooth
import CryptoKit
import Network
import Darwin

struct Report {
    static func checks()->[(String,Bool)] {
        var s=Stream()
        var r=Report.resting(3,SIMD3(8000,-8000,3))
        let first=s.prepare(r,at:1)
        r.mouse.x+=4
        let second=s.prepare(r,at:1.02)
        r.mouse.x+=6000;r.buttons=1
        let gap=s.prepare(r,at:3)
        let held=s.prepare(r,at:3.02)
        r.buttons=0
        _=s.prepare(r,at:3.04)
        r.mouse.x+=7
        let resumed=s.prepare(r,at:3.06)
        var q=Backpressure()
        q.begin(0);q.begin(1)
        let timeout=q.stalled(0.5) && !q.expired(1.9) && q.expired(2)
        q.clear()
        return [("Neutral start",first.mouse == .zero && second.mouse.x==4),
                ("Reconnect without jump",gap.mouse==second.mouse && resumed.mouse.x==11),
                ("Release before rearming",gap.buttons==0 && held.buttons==0),
                ("Bluetooth stall timer",timeout && !q.blocked)]
    }
    var mode: UInt8 = 0
    var buttons: UInt16 = 0
    var lt: UInt8 = 0, rt: UInt8 = 0
    var left = SIMD2<Double>.zero, right = SIMD2<Double>.zero
    var mouse = SIMD3<Int32>.zero
    static func resting(_ mode:UInt8,_ count:SIMD3<Int32>)->Report {
        var r=Report()
        r.mode=mode
        if mode==3 { r.mouse=count }
        return r
    }
    // Keep a separate cumulative cursor for the wire. Motion while disconnected
    // or in local practice must never be delivered as one jump on reconnect.
    struct Stream {
        private var previous:SIMD3<Int32>?
        private var cursor=SIMD3<Int32>.zero
        private var last:Double?
        private var disarmed=true
        mutating func interrupt() { last=nil; previous=nil; disarmed=true }
        mutating func prepare(_ input:Report, at now:Double)->Report {
            if last.map({now-$0>0.25}) ?? true { interrupt() }
            last=now
            let idle=Report.resting(input.mode,cursor)
            if disarmed {
                disarmed=input.buttons != 0 || input.lt != 0 || input.rt != 0
                previous=input.mode==3 ? input.mouse : nil
                return idle
            }
            var out=input
            if input.mode==3 {
                if let start=previous { cursor = cursor &+ (input.mouse &- start) }
                previous=input.mouse
                out.mouse=cursor
            } else {previous=nil}
            return out
        }
    }
    struct Backpressure {
        private var since:Double?
        var blocked:Bool { since != nil }
        mutating func begin(_ t:Double) { if since==nil {since=t} }
        mutating func clear() { since=nil }
        func stalled(_ t:Double)->Bool { since.map{t-$0>=0.4} ?? false }
        func expired(_ t:Double)->Bool { since.map{t-$0>=2} ?? false }
    }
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
    var listen=false
    var digits:String {
        let b=signed(Data("compare-v3".utf8)).suffix(16)
        let n=b.prefix(3).reduce(0){($0<<8)+Int($1)}
        return String(format:"%06d",n%1000000)
    }
    func answer(_ d:Data)->Data? {
        guard d.count==28,d.prefix(4)==Data("SFP2".utf8),d==signed(Data(d.prefix(12))) else{return nil}
        return signed(Data("SFA2".utf8)+d.dropFirst(4).prefix(8))
    }
    static func parse(_ text:String) -> PairTarget? {
        guard text.utf8.count == 32 else {return nil}
        if text.allSatisfy({$0.isHexDigit}) {return PairTarget(code:text.uppercased())}
        guard text.hasPrefix("S2") || text.hasPrefix("S3") else {return nil}
        let token = String(text.dropFirst(2)).replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/")+"=="
        guard let b=Data(base64Encoded:token), b.count==22, b.base64EncodedString()==token else{return nil}
        let local = b[0]==10 || (b[0]==172 && (16...31).contains(b[1])) || (b[0]==192 && b[1]==168)
        let port=UInt16(b[4])*256+UInt16(b[5])
        guard local,port>=1024 else{return nil}
        return PairTarget(code:b.dropFirst(6).map{String(format:"%02X",$0)}.joined(),
            ip:b.prefix(4).map{String($0)}.joined(separator:"."),port:port,listen:text.hasPrefix("S3"))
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
                self.confirmed=false;self.acked=0;self.pending=0
                self.status="Check Wi-Fi";self.detail="Check Wi-Fi and allow Local Network access in Settings for SuprFLy."
            case .failed(_):
                self.confirmed=false;self.acked=0;self.pending=0;self.connection=nil;c.cancel()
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
                self.confirmed=false;self.acked=0;self.pending=0;self.status="No reply";self.detail="Check the network and Windows receiver."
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

final class PhoneListener {
    var target:PairTarget
    var status="Wi-Fi...", detail="Allow Local Network. Enter the phone address in SuprFLy Link on the PC."
    var hint:String?
    var listener:NWListener?
    var client:NWConnection?
    var confirmed=false
    var acked=0, sent=0, pending=0
    var start=0.0, reply=0.0
    var now:Double { ProcessInfo.processInfo.systemUptime }
    init(_ t:PairTarget){target=t;open()}
    deinit {client?.cancel();listener?.cancel()}
    static func addressOf(_ h:NWEndpoint.Host)->String? {
        var d:Data
        switch h {
        case .ipv4(let ip): d=ip.rawValue
        case .ipv6(let ip):
            guard ip.rawValue.prefix(12)==Data(Array(repeating:UInt8(0),count:10)+[255,255]) else{return nil}
            d=Data(ip.rawValue.suffix(4))
        default:return nil
        }
        return d.map{ String($0) }.joined(separator:".")
    }
    static func address()->String? {
        var head:UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head)==0,let first=head else{return nil}
        defer {freeifaddrs(first)}
        var p=head
        while let item=p {
            let f=item.pointee
            p=f.ifa_next
            guard let sa=f.ifa_addr,sa.pointee.sa_family==UInt8(AF_INET),String(cString:f.ifa_name)=="en0" else{continue}
            var host=[CChar](repeating:0,count:Int(NI_MAXHOST))
            if getnameinfo(sa,socklen_t(sa.pointee.sa_len),&host,socklen_t(host.count),nil,0,NI_NUMERICHOST)==0{return String(cString:host)}
        }
        return nil
    }
    func showIP(){
        if let ip=Self.address(){
            status="Enter IP";hint="Enter on PC   "+ip
            detail="Type "+ip+" on the PC and press Connect. Stay on this Wi-Fi network."
        }else{hint="Join Wi-Fi";status="No Wi-Fi";detail="Join the PC's Wi-Fi, then scan again."}
    }
    func open(){
        start=now
        do{
            let tcp=NWProtocolTCP.Options();tcp.noDelay=true
            let params=NWParameters(tls:nil,tcp:tcp)
            params.requiredInterfaceType = .wifi
            let l=try NWListener(using:params,on:NWEndpoint.Port(rawValue:target.port)!)
            listener=l
            l.stateUpdateHandler = { [weak self] state in
                guard let self else{return}
                switch state {
                case .ready:if !self.confirmed{self.showIP()}
                case .failed(_):self.status="Rescan";self.hint="Choose New code on Windows";self.detail="Check Local Network permission and scan a new Wi-Fi code."
                case .waiting(_):self.status="Check Wi-Fi";self.hint="Allow Local Network in Settings"
                default:break
                }
            }
            l.newConnectionHandler = { [weak self] c in
                guard let self, self.client==nil,case .hostPort(let host,_) = c.endpoint,
                      Self.addressOf(host)==self.target.ip else{c.cancel();return}
                self.client=c;self.reply=self.now
                c.stateUpdateHandler = { [weak self,weak c] state in
                    guard let self,let c,self.client===c else{return}
                    switch state {
                    case .ready:self.read(c)
                    case .failed(_),.cancelled:self.drop()
                    default:break
                    }
                }
                c.start(queue:.main)
            }
            l.start(queue:.main)
        }catch{status="Rescan";hint="Scan a new Wi-Fi code"}
    }
    func drop(){
        let c=client;client=nil;c?.cancel();confirmed=false;pending=0;acked=0;start=now;showIP()
    }
    func read(_ c:NWConnection){
        let size=confirmed ? 23 : 28
        c.receive(minimumIncompleteLength:size,maximumLength:size){[weak self,weak c] data,_,complete,error in
            guard let self,let c,self.client===c else{return}
            guard !complete,error==nil,let data,data.count==size else{self.drop();return}
            if !self.confirmed {
                guard let reply=self.target.answer(data) else{self.drop();return}
                self.confirmed=true;self.status="PC found";self.hint="Checking input"
                c.send(content:reply,completion:.idempotent)
            }else{
                guard let n=self.target.ack(data,after:self.acked,sent:self.sent) else{self.drop();return}
                self.acked=n;self.status="Wi-Fi live";self.hint=nil;self.detail="Windows confirmed input. Enable controls on your PC."
            }
            self.reply=self.now;self.read(c)
        }
    }
    func ready()->Bool {
        if client != nil && now-reply>4 {drop()}
        if client==nil && now-start>180 {
            listener?.cancel();listener=nil;status="Rescan";hint="Scan a fresh Wi-Fi code";detail="The pairing window closed. Scan again."
        }
        return confirmed && pending<3
    }
    func send(_ data:Data,_ serial:Int){
        guard let c=client else{return}
        sent=serial;pending+=1
        c.send(content:data,completion:.contentProcessed{[weak self,weak c] error in
            guard let self,let c,self.client===c else{return}
            if error != nil {self.drop();return}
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
    private var queue=Report.Backpressure()
    private var stream=Report.Stream()
    private(set) var recoveries=0
    private(set) var lastOutput:Double?
    var route:String { lan != nil || local != nil ? "Wi-Fi" : direct ? "Auto pair" : configured ? "Bluetooth" : "Offline" }
    var stalled:Bool { queue.stalled(now) }
    var outputAge:Double? { lastOutput.map{max(0,now-$0)} }
    var reportNumber:Int { serial }
    private var current = Report()
    private var label = "Link PC"
    private var local: LocalLink?
    private var lan:PhoneListener?
    private var direct=false
    private var candidate:CBCentral?
    private var accepted:UUID?
    private let directID=CBUUID(string:"27b10003-f8f7-45eb-9606-47d710514142")
    var compare:String? {candidate==nil ? nil : PairTarget(code:code).digits}
    var hint:String? {
        if let n=compare{return "Compare "+n+" on PC"}
        if let hint=lan?.hint {return hint}
        if stalled {return "Signal stalled · Retrying"}
        if !configured {return "Tap Link PC to connect"}
        if isLinked {return nil}
        switch status {
        case "No PC","Wrong key","Retry link","BLE error","Rescan":return "Tap Link for a fresh code"
        case "Bluetooth off","Check Bluetooth","Check BLE":return "Turn Bluetooth on"
        case "BLE denied":return "Allow Bluetooth in Settings"
        case "BLE search":return direct ? "Use Auto pair on PC" : "Looking for your PC…"
        default:return status
        }
    }
    func bluetooth(){
        disconnect()
        direct=true;retry=false;start=now;serial=0;code=""
        if manager==nil {manager=CBPeripheralManager(delegate:self,queue:.main)}
        else if manager.state == .poweredOn {publish()}
        if manager.state != .poweredOn {label=manager.state == .unauthorized ? "BLE denied" : "Bluetooth off"}
    }
    func approve(_ digits:String){
        guard direct,let c=candidate,compare==digits else{return}
        candidate=nil;accepted=c.identifier;authorized.insert(c.identifier)
        label="Connecting";start=now;match(c)
    }
    private var authorized=Set<UUID>()
    private var start=0.0
    private var retry=false
    private var now:Double {ProcessInfo.processInfo.systemUptime}
    var status:String {stalled ? "Retrying…" : lan?.status ?? local?.status ?? label}
    var detail:String {
        if let n=compare {return "Only accept if your PC shows "+n+". Otherwise disconnect."}
        if stalled {return "Bluetooth stopped accepting updates. Retrying automatically. Check Enable controls on the PC once it returns."}
        if let lan{return lan.detail}
        if let local {return local.detail}
        switch label {
        case "No PC":return "No Bluetooth handshake. Check the PC adapter or choose Wi-Fi on Windows and scan the new code."
        case "Bluetooth off","Check Bluetooth","Check BLE":return "Turn Bluetooth on in iPhone Settings and on the PC."
        case "BLE error","Retry link":return "Bluetooth could not start. Turn Bluetooth on, then use a fresh code."
        case "BLE search":return direct ? "Choose Auto pair in Windows Link. Check both screens for the same six digits." : "Keep Link open on the PC with the same Bluetooth code showing. If it stays here, choose New code and scan again."
        case "PC found":return "Windows subscribed. Waiting for the session key."
        case "BLE linked":return "Check the Windows preview, then choose Enable controls. If the pointer stops, pause and enable controls again."
        case "BLE denied":return "Allow Bluetooth in iPhone Settings or scan a Windows Wi-Fi code."
        case "Wrong key":return "Start a new session on the PC and scan its new code."
        default:return "Open SuprFLy Link on Windows. Select Bluetooth, then scan the code shown on your PC."
        }
    }
    private let streamID = CBUUID(string: "27b10001-f8f7-45eb-9606-47d710514142")
    private let helloID = CBUUID(string: "27b10002-f8f7-45eb-9606-47d710514142")
    var isLinked: Bool { (peer != nil && !stalled) || (lan?.confirmed == true && (lan?.acked ?? 0)>0) || (local?.confirmed == true && (local?.acked ?? 0)>0) }
    var configured: Bool { direct || key != nil }

    func pair(_ token: String) {
        guard let route=PairTarget.parse(token) else{return}
        disconnect()
        let token=route.code
        retry=false;start=now
        if token != code { serial = 0 }
        code = token
        key = SymmetricKey(data: Data(token.utf8))
        if route.listen {lan=PhoneListener(route);return}
        if route.ip != nil {local=LocalLink(route);return}
        if manager == nil { manager = CBPeripheralManager(delegate: self, queue: .main) }
        else { publish() }
        if manager.state != .poweredOn { label = manager.state == .unauthorized ? "BLE denied" : "Bluetooth off" }
    }
    private func mac(_ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: key!))
    }
    private func clear() {
        if manager?.state == .poweredOn { manager.stopAdvertising(); manager.removeAllServices() }
        candidate=nil;authorized.removeAll();subscribers.removeAll()
        peer = nil; input = nil; proof = nil; published=nil; queue.clear();stream.interrupt();lastOutput=nil
    }
    func disconnect() {
        if isLinked {send(Report.resting(current.mode,current.mouse))}; local=nil;lan=nil;direct=false;accepted=nil;clear(); key = nil; label = "Link PC"
    }
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard configured,local==nil && lan==nil else { return }
        if peripheral.state == .poweredOn { publish() }
        else { clear(); label = peripheral.state == .unauthorized ? "BLE denied" : "Bluetooth off" }
    }
    private func publish() {
        clear()
        guard manager.state == .poweredOn, configured else { return }
        start=now;label = "Starting…"
        let uuid = direct ? directID : CBUUID(data: Data(mac(Data("service-v1".utf8)).prefix(16)))
        let service = CBMutableService(type: uuid, primary: true)
        let data = CBMutableCharacteristic(type: streamID, properties: [.notify], value: nil, permissions: [])
        let hello = CBMutableCharacteristic(type: helloID, properties: [.write], value: nil, permissions: direct ? [.writeable,.writeEncryptionRequired] : [.writeable])
        input = data; proof = hello
        service.characteristics = [data, hello]
        published=service; manager.add(service)
    }
    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard configured, local==nil && lan==nil, service === published else { return }
        guard error == nil else { label = "BLE error"; return }
        let alias=direct ? "SuprFLy" : "SF"+mac(Data("name-v2".utf8)).prefix(3).map{String(format:"%02X",$0)}.joined()
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey:[service.uuid],CBAdvertisementDataLocalNameKey:alias])
    }
    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if configured && local==nil && lan==nil && peer == nil { label = error == nil ? "BLE search" : "Retry link" }
    }
    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        guard configured,local==nil && lan==nil,characteristic.uuid==streamID,characteristic.service?.uuid==published?.uuid else{return}
        subscribers.insert(central.identifier)
        if peer==nil && candidate==nil {label="PC found"; start=now}
        match(central)
    }
    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let req = requests.first else { return }
        if direct {
            guard requests.count==1, req.offset==0, req.characteristic.uuid==helloID,
                  req.characteristic.service?.uuid==directID,let d=req.value,d.count==16,
                  (peer==nil || peer?.identifier==req.central.identifier),
                  (candidate==nil || candidate?.identifier==req.central.identifier) else{
                peripheral.respond(to:req,withResult:.insufficientAuthorization);return
            }
            let next=d.map{String(format:"%02X",$0)}.joined()
            let known=(next==code && accepted==req.central.identifier)
            if next != code {serial=0;accepted=nil;authorized.removeAll();peer=nil;queue.clear();stream.interrupt()}
            code=next;key=SymmetricKey(data:Data(code.utf8));start=now
            peripheral.respond(to:req,withResult:.success)
            if known{authorized.insert(req.central.identifier);match(req.central)}
            else{candidate=req.central;label="Pair "+PairTarget(code:code).digits}
            return
        }
        guard configured, requests.count == 1, req.offset == 0, req.characteristic.uuid == helloID,
              local==nil && lan==nil,req.characteristic.service?.uuid==published?.uuid,
              req.value == Data(mac(Data("receiver-v1".utf8)).prefix(16)) else {
            peripheral.respond(to: req, withResult: .insufficientAuthorization); return
        }
        authorized.insert(req.central.identifier)
        peripheral.respond(to: req, withResult: .success)
        match(req.central)
    }
    private func match(_ c:CBCentral){
        guard authorized.contains(c.identifier),subscribers.contains(c.identifier) else{return}
        if peer?.identifier != c.identifier {stream.interrupt();queue.clear()}
        peer=c;label="BLE linked";retry=false
        send(current)
    }
    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard local==nil && lan==nil,characteristic.service?.uuid==published?.uuid else{return}
        authorized.remove(central.identifier);subscribers.remove(central.identifier);start=now
        if central.identifier == candidate?.identifier {candidate=nil;label="BLE search"}
        if central.identifier == peer?.identifier { peer = nil; queue.clear(); stream.interrupt(); label = "BLE search" }
    }
    func resetBaseline(){stream.interrupt()}
    func send(_ report: Report) {
        current = report
        guard configured else{return}
        if let lan {
            guard lan.ready() else{if !lan.confirmed {stream.interrupt()};return}
        }else if let local {
            guard local.ready() else{if !local.confirmed {stream.interrupt()};return}
        } else {
            if queue.expired(now),peer != nil {
                recoveries+=1
                retry=false
                publish()
                return
            }
            guard peer != nil,input != nil,!queue.blocked else {
                if candidate != nil {if now-start>85{disconnect()};return}
                if peer==nil && manager?.state == .poweredOn && now-start>(direct ? 55 : 10) {
                    if retry {label="No PC"}
                    else {retry=true;start=now;publish()}
                }
                return
            }
        }
        guard serial < 0xffffff else { local=nil;lan=nil;direct=false;clear();key=nil;label = "New session"; return }
        serial += 1
        var next=stream
        let outgoing=next.prepare(report,at:now)
        var data = Data(outgoing.bytes(serial))
        data.append(contentsOf: mac(data).prefix(8))
        if lan != nil || local != nil {stream=next;lastOutput=now}
        if let lan {lan.send(data,serial);return}
        if let local {local.send(data,serial);return}
        guard let target=peer,let characteristic=input else{return}
        if manager.updateValue(data, for: characteristic, onSubscribedCentrals: [target]){
            stream=next;lastOutput=now
        }else{queue.begin(now)}
    }
    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        guard local==nil,lan==nil,queue.blocked else{return}
        queue.clear();send(current)
    }
}
