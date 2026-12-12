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
