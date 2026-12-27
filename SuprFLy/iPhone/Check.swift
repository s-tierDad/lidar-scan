import Foundation
import simd
import CryptoKit

// Run as a macOS script after including the app's Report and PivotFit types.
func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format:"%02x", $0) }.joined() }
let key = SymmetricKey(data: Data("0123456789ABCDEF0123456789ABCDEF".utf8))
func sign(_ bytes: [UInt8]) -> String {
    hex(Array(HMAC<SHA256>.authenticationCode(for: Data(bytes),using: key)))
}
var packet = Report()
packet.mode = 1
packet.buttons = 4097
packet.lt = 255
packet.left = SIMD2(-1,1)
packet.right = SIMD2(0,-2.0/127.0)
let raw = packet.bytes(1)
precondition(hex(raw) == "010100000110ff00817f00fe")
precondition(sign(raw).hasPrefix("c452a84588284c63"))
precondition(sign(Array("service-v1".utf8)).hasPrefix("047f771d95011daa91172bf43726be78"))
precondition(sign(Array("receiver-v1".utf8)).hasPrefix("9eb038cd190c9b58661d920267fd66e8"))
packet.mode = 3
packet.buttons = 3
packet.mouse = SIMD3(-2,65539,-1)
precondition(hex(packet.bytes(0x10002)) == "030200010300feff0300ffff")
let offset = SIMD3<Float>(-0.019,-0.024,0.004)
var fit = PivotFit()
var flat = PivotFit()
precondition(fit.estimate() == nil)
for i in 0..<300 {
    let angle = Float(i) * 2 * Float.pi / 300
    let q = simd_quatf(angle:0.36*sin(angle),axis:SIMD3<Float>(1,0,0))
    let w = simd_quatf(angle:0.33*cos(2*angle),axis:SIMD3<Float>(0,1,0))
    let r = simd_float3x3(q*w)
    let t = SIMD3<Float>(0.3,0.5,-0.4) - r*offset
    fit.poses.append((r,t))
    flat.poses.append((simd_float3x3(q), t))
}
precondition(simd_length(fit.estimate()! - offset) < 0.0001)
precondition(flat.estimate() == nil)
print("PASS: frame layout, HMAC, rollover, pivot, degenerate calibration")

let dst=PairTarget.parse("S2wKgBKsr-ASNFZ4mrze8BI0VniavN7w")!
precondition(dst.ip=="192.168.1.42" && dst.port==51966 && dst.code=="0123456789ABCDEF0123456789ABCDEF")
precondition(PairTarget.parse(dst.code)?.ip==nil)
precondition(PairTarget.parse("S2wKgBKsr-ASNFZ4mrze8BI0VniavN7x")==nil)
let ping=dst.signed(Data("SFP2".utf8)+Data([1,2,3,4,5,6,7,8]))
precondition(hex(Array(ping))=="5346503201020304050607081d4d2be8a94085e1e9b569ec8b8b390d")
let ack=dst.signed(Data("SFR2".utf8)+Data([1,0,0]))
precondition(hex(Array(ack))=="534652320100001efb3893c873026d5524762262839efb")
precondition(dst.ack(ack,after:0,sent:1)==1)
precondition(dst.ack(ack,after:1,sent:1)==nil)
precondition(dst.ack(ack,after:0,sent:0)==nil)
print("PASS: Windows QR decode, BLE key, authenticated Wi-Fi challenge and receipts")

let phone=PairTarget.parse("S3wKgBKsr-ASNFZ4mrze8BI0VniavN7w")!
precondition(phone.listen && phone.ip==dst.ip && phone.code==dst.code && !dst.listen)
precondition(phone.digits=="627510")
precondition(hex(Array(phone.answer(ping)!))=="53464132010203040506070807866cbe82ff8e109df1c10da03b6e98")
precondition(phone.answer(ack)==nil)
print("PASS: Bluetooth comparison, PC-initiated TCP pairing and challenge")

let flatG=SIMD3<Double>(0,0,-1)
let uprightG=SIMD3<Double>(0,-1,0)
precondition(AirMotion.step(SIMD3(0,0,-1),flatG,0.016).x>10)
precondition(AirMotion.step(SIMD3(0,-1,0),uprightG,0.016).x>10)
precondition(AirMotion.step(SIMD3(1,0,0),flatG,0.016).y < -10)
precondition(AirMotion.step(SIMD3(0.002,0,0),flatG,0.016) == .zero)
precondition(AirMotion.step(SIMD3(1,0,0),flatG,1) == .zero)
print("PASS: flat and upright air mouse, vertical movement, stillness and stale sample")

precondition(!AirMotion.intentional(5,6))
precondition(!AirMotion.intentional(-11,0))
precondition(AirMotion.intentional(0,12))
precondition(AirMotion.intentional(-10,10))
print("PASS: small thumb movements ignored and deliberate swipes detected")


for (name,ok) in AirMotion.checks(){precondition(ok,name);print("PASS: "+name)}
var frames=0
for preset in 0...2 {
    for hz in [30,60,90,120] {
        var filter=AirMotion()
        filter.style=preset
        let interval=1.0/Double(hz)
        var travel:Float=0
        for i in 0..<(hz*600) {
            let phase=i%(hz*10)
            let rate:Double=phase<hz*4 ? -0.55 : phase<hz*8 ? 0.55 : 0.005
            let raw=AirMotion.step(SIMD3(0,0,rate),flatG,interval)
            let out=filter.filter(raw,interval)
            precondition(out.x.isFinite && out.y==0 && out.z==0)
            if phase>=hz*8 {precondition(out == .zero)}
            else {precondition(out.x*raw.x>0)}
            travel+=out.x
            frames+=1
        }
        precondition(abs(travel)<1)
        precondition(filter.filter(SIMD3(100,0,0),0.45) == .zero)
    }
}
print("PASS: \(frames) simulated frames across 12 rate and response combinations")
for m:UInt8 in [1,2,3] {
    let idle=Report.resting(m,SIMD3(8192,-5,0))
    for n in 1...600 {
        let bytes=idle.bytes(n)
        precondition(bytes[0]==m && bytes[4]==0 && bytes[5]==0)
        precondition(bytes.suffix(6)==idle.bytes(0).suffix(6))
    }
}
print("PASS: 1800 neutral menu reports, all modes")

for (name,value) in Report.checks() {precondition(value,name);print("PASS: "+name)}
for mode:UInt8 in [1,2,3] {
    var replay=Report.Stream()
    var state=Report.resting(mode,.zero)
    for tick in 0..<72000 {
        let cycle=tick%600
        state.mouse.x &+= 5
        state.buttons=cycle>=290 && cycle<=382 ? 1 : 0
        if cycle>=300 && cycle<380 {continue}
        let v=replay.prepare(state,at:Double(tick)/60)
        if cycle>=380 && cycle<=383 {precondition(v.buttons==0)}
        if cycle==290 {precondition(v.buttons==1)}
    }
}
print("PASS: 360 held-button interruptions over 216000 simulated ticks")
