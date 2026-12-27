import UIKit
import simd

enum Mode: UInt8, CaseIterable {
    case pad = 1, gyro, mouse
    var label: String { switch self { case .pad: return "Pad"; case .gyro: return "Gyro"; case .mouse: return "3D Mouse" } }
}

private let mint = UIColor(red:0.52,green:1,blue:0.81,alpha:1)
private let slate = UIColor(red:0.10,green:0.15,blue:0.21,alpha:1)
private let faded = UIColor(red:0.61,green:0.70,blue:0.78,alpha:1)
private let ink = UIColor(red:0.035,green:0.066,blue:0.11,alpha:1)
private let amber = UIColor(red:1,green:0.72,blue:0.43,alpha:1)

private struct Key {
    var id: String
    var title: String
    var center: CGPoint
    var size: CGSize
    var movable: Bool
    var round: Bool
    var frame: CGRect { CGRect(x:center.x-size.width/2,y:center.y-size.height/2,width:size.width,height:size.height) }
}

final class Console: UIView {
    let gyro = Gyro(), pointer = Pointer(), link = Link()
    var mode: Mode = .mouse
    var editing = false
    var controlsCovered=false
    var bannerUntil=0.0
    var practicing=false
    private var cursor=CGPoint.zero
    private var last=SIMD3<Int32>.zero
    private var score=0
    private var missUntil=0.0
    private var savedField=CGRect.zero
    private var grid=CGMutablePath()
    private var gridBounds=CGRect.zero
    private let goals=[CGPoint(x:0.53,y:0.10),CGPoint(x:-0.4,y:-0.43),CGPoint(x:0.24,y:0.56),CGPoint(x:-0.55,y:0.24),CGPoint.zero]
    func beginPractice(){
        practicing=true;cursor = .zero;score=0;missUntil=0
        last=pointer.count;setNeedsLayout()
    }
    private func target(_ radius:CGFloat)->CGPoint {
        let g=goals[min(score,goals.count-1)]
        return CGPoint(x:g.x*radius,y:g.y*radius)
    }
    private func practiceStep(){
        let delta=pointer.count &- last
        last=pointer.count
        cursor.x += CGFloat(delta.x)*0.24
        cursor.y += CGFloat(delta.y)*0.24
        let m=max(1,hypot(cursor.x,cursor.y)/max(1,unit*126))
        cursor.x/=m;cursor.y/=m
    }
    private func practiceTap(){
        guard score<goals.count else{return}
        let g=target(143*unit)
        if hypot(g.x-cursor.x,g.y-cursor.y)<=23*unit {
            score+=1;missUntil=0
            if haptics {UINotificationFeedbackGenerator().notificationOccurred(.success)}
        }else{missUntil=CACurrentMediaTime()+0.4}
    }
    var haptics = true
    var action: ((String) -> Void)?
    var onInput: (() -> Void)?
    private let impact = UIImpactFeedbackGenerator(style:.rigid)
    private var keys = [Key]()
    private var swiping=false
    private var touches = [ObjectIdentifier:String]()
    private var start = [ObjectIdentifier:CGPoint]()
    private var axes = [String:SIMD2<Double>]()
    private var down: Set<String> { Set(touches.values) }
    private var area = CGRect.zero
    private var field = CGRect.zero
    private var unit: CGFloat = 1
    private var layoutName: String { "layout.\(mode.rawValue)" }
    private let buttonBits: [String:UInt16] = ["up":1,"down":2,"left":4,"right":8,"start":16,"back":32,"L3":64,"R3":128,
                                          "LB":256,"RB":512,"A":4096,"B":8192,"X":16384,"Y":32768]
    override init(frame:CGRect) {
        super.init(frame:frame)
        backgroundColor = ink; isMultipleTouchEnabled = true; isOpaque = true
        impact.prepare()
    }
    required init?(coder:NSCoder) { fatalError() }
    func releaseAll() { if down.contains("track"){pointer.clutch(false)};swiping=false;touches.removeAll(); start.removeAll(); axes.removeAll(); setNeedsDisplay() }
    func reset() { UserDefaults.standard.removeObject(forKey: layoutName); releaseAll(); setNeedsLayout() }
    func sample() -> Report {
        var r = Report()
        guard !editing else {return Report.resting(mode.rawValue,pointer.count)}
        r.mode = mode.rawValue
        let d = down
        if mode == .mouse {
            pointer.update(held:!d.contains("track"),fine:d.contains("fine"))
            if practicing {practiceStep()}
            r.mouse = pointer.count
            if d.contains("mc1") {r.buttons |= 1}
            if d.contains("mc2") {r.buttons |= 2}
            if d.contains("mc3") {r.buttons |= 4}
        } else {
            for id in d { r.buttons |= buttonBits[id] ?? 0 }
            r.left = axes["LS"] ?? .zero; r.right = axes["RS"] ?? .zero
            r.lt = d.contains("LT") ? 255 : 0; r.rt = d.contains("RT") ? 255 : 0
            if mode == .gyro { gyro.mix(&r) }
        }
        return r
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        keys.removeAll()
        area = bounds.inset(by:safeAreaInsets).insetBy(dx:8,dy:2)
        guard area.width > 100, area.height > 100 else { return }
        if savedField != area {releaseAll();savedField=area}
        let w = area.width, h = area.height, x = area.minX, y = area.minY
        func fixed(_ id:String,_ label:String,_ cx:CGFloat,_ cy:CGFloat,_ width:CGFloat,_ height:CGFloat = 40) {
            keys.append(Key(id:id,title:label,center:CGPoint(x:x+cx,y:y+cy),size:CGSize(width:width,height:height),movable:false,round:false))
        }
        let portrait = mode == .mouse
        let nav: CGFloat = portrait ? 92 : 48
        let barWidth: CGFloat = portrait ? min(w,390) : min(w*0.4,354)
        if practicing {
            fixed("practice","Finish",w-56,22,108,44)
        } else {
        for (i,m) in Mode.allCases.enumerated() {
            fixed("mode\(i)",m.label,w/2+(CGFloat(i)-1)*barWidth/3,portrait ? 68 : 22,barWidth/3-4)
        }
        fixed("link","",portrait ? w-56 : 60,21,112)
        fixed("options","Tune",portrait ? w-157 : w-36,21,70)
        if !portrait { fixed("edit",editing ? "Done" : "Edit",w-114,21,72) }
        }
        field = CGRect(x:x,y:y+nav,width:w,height:h-nav)
        unit = portrait ? min(w/390,field.height/650) : min(w/820,field.height/350)
        let saved = UserDefaults.standard.dictionary(forKey:layoutName) ?? [:]
        func control(_ id:String,_ name:String,_ fx:CGFloat,_ fy:CGFloat,_ width:CGFloat,_ height:CGFloat = 0) {
            let size = CGSize(width:width*unit,height:(height==0 ? width : height)*unit)
            var center = CGPoint(x:field.minX+fx*field.width,y:field.minY+fy*field.height)
            if !portrait,let xy = saved[id] as? [NSNumber],xy.count==2 {
                center = CGPoint(x:field.minX+CGFloat(xy[0].doubleValue)*field.width,y:field.minY+CGFloat(xy[1].doubleValue)*field.height)
            }
            var key = Key(id:id,title:name,center:center,size:size,movable:!portrait,round:height==0)
            constrain(&key); keys.append(key)
        }
        if portrait {
            control("track","HOLD TO PAUSE",0.5,0.40,286)
            if practicing {
                control("mc1","Tap to hit target",0.50,0.76,338,86)
            }else{
            control("mc1","Left",0.20,0.76,133,86)
            control("mc3","Mid",0.5,0.76,76,86)
            control("mc2","Right",0.80,0.76,133,86)
            }
            control("fine","Hold for fine",0.26,0.93,170,60)
            control("center","Recenter",0.74,0.93,170,60)
        } else {
            control("LT","LT",0.07,0.10,103,48); control("LB","LB",0.20,0.10,92,48)
            control("RT","RT",0.93,0.10,103,48); control("RB","RB",0.80,0.10,92,48)
            control("back","View",0.414,0.875,70,46); control("start","Menu",0.586,0.875,70,46)
            control("LS","L",0.121,0.55,165);control("RS","R",0.685,0.665,144)
            control("L3","L3",0.30,0.905,62,44);control("R3","R3",0.68,0.335,62,44)
            control("up","▲",0.31,0.337,48,48);control("down","▼",0.31,0.64,48,48)
            control("left","◀",0.246,0.488,48,48);control("right","▶",0.374,0.488,48,48)
            control("Y","Y",0.88,0.337,61);control("A","A",0.88,0.737,61)
            control("X","X",0.795,0.537,61);control("B","B",0.965,0.537,61)
            if mode == .gyro { control("center","Zero",0.5,0.69,90,42) }
        }
    }
    private func constrain(_ key: inout Key) {
        key.center.x = min(field.maxX-key.size.width/2,max(field.minX+key.size.width/2,key.center.x))
        key.center.y = min(field.maxY-key.size.height/2,max(field.minY+key.size.height/2,key.center.y))
    }
    private func stick(_ k:Key,_ p:CGPoint) {
        let radius = Double(k.size.width)*0.34
        let x = Double(p.x-k.center.x)/radius, y = Double(k.center.y-p.y)/radius
        let len = hypot(x,y)
        axes[k.id] = len < 0.09 ? .zero : SIMD2(x,y) * (min(1,(len-0.09)/0.91)/len)
    }
    override func touchesBegan(_ set:Set<UITouch>,with event:UIEvent?) {
        guard !controlsCovered else{return}
        for t in set {
            let p = t.location(in:self), token = ObjectIdentifier(t)
            guard let k = keys.last(where:{ key in
                if key.round {return hypot(p.x-key.center.x,p.y-key.center.y) <= key.size.width/2 + 2}
                return key.frame.insetBy(dx:-1,dy:-2).contains(p)
            }) else { continue }
            if haptics && k.id != "track" {impact.impactOccurred(intensity:0.72);impact.prepare()}
            if !k.movable && (k.id.hasPrefix("mode") || ["options","link","edit","practice"].contains(k.id)) {
                action?(k.id);return
            }
            if down.contains(k.id) {continue}
            if !editing && k.id == "center" { pointer.center(); gyro.center();cursor = .zero; continue }
            if k.id.hasPrefix("mc"){pointer.settleClick(true);if practicing {practiceTap()}}
            if k.id=="track"{swiping=false;pointer.clutch(true)}
            touches[token] = k.id;start[token] = CGPoint(x:p.x-k.center.x,y:p.y-k.center.y)
            if !editing && ["LS","RS"].contains(k.id) {stick(k,p)}
        }
        onInput?(); setNeedsDisplay()
    }
    override func touchesMoved(_ set:Set<UITouch>,with event:UIEvent?) {
        for t in set {
            let token = ObjectIdentifier(t), p = t.location(in:self)
            guard let id = touches[token],let i = keys.firstIndex(where:{$0.id==id}) else {continue}
            var k = keys[i]
            if id=="track" && !editing && !pointer.pauseOnly,let old=start[token] {
                let next=CGPoint(x:p.x-k.center.x,y:p.y-k.center.y)
                if !swiping {
                    guard AirMotion.intentional(Double(next.x-old.x),Double(next.y-old.y)) else {continue}
                    swiping=true
                }else{pointer.swipe(next.x-old.x,next.y-old.y,fine:down.contains("fine"))}
                start[token]=next
            } else if editing && k.movable, let offset = start[token] {
                k.center = CGPoint(x:p.x-offset.x,y:p.y-offset.y);constrain(&k);keys[i] = k
            } else if ["LS","RS"].contains(id) {stick(k,p)}
        }
        setNeedsDisplay()
    }
    private func finish(_ set:Set<UITouch>) {
        for t in set {
            let token = ObjectIdentifier(t)
            if let id = touches.removeValue(forKey:token) {axes[id] = nil;if id.hasPrefix("mc"){pointer.settleClick(false)};if id=="track"{swiping=false;pointer.clutch(false)}}
            start[token] = nil
        }
        if editing && !controlsCovered && !keys.isEmpty {
            var map = [String:[Double]]()
            for k in keys where k.movable {
                map[k.id] = [Double((k.center.x-field.minX)/field.width),Double((k.center.y-field.minY)/field.height)]
            }
            UserDefaults.standard.set(map,forKey:layoutName)
        }
        onInput?();setNeedsDisplay()
    }
    override func touchesEnded(_ set:Set<UITouch>,with event:UIEvent?) {finish(set)}
    override func touchesCancelled(_ set:Set<UITouch>,with event:UIEvent?) {finish(set)}
    private func label(_ s:String,_ p:CGPoint,_ size:CGFloat,_ color:UIColor,_ weight:UIFont.Weight = .semibold) {
        let desired=(s as NSString).size(withAttributes:[.font:UIFont.systemFont(ofSize:size,weight:weight)]).width
        let limit=min(p.x-area.minX,area.maxX-p.x)*2
        let size=size*min(1,max(1,limit-4)/max(1,desired))
        let a:[NSAttributedString.Key:Any] = [.font:UIFont.systemFont(ofSize:size,weight:weight),.foregroundColor:color]
        let str = s as NSString, z = str.size(withAttributes:a)
        str.draw(at:CGPoint(x:p.x-z.width/2,y:p.y-z.height/2),withAttributes:a)
    }
    private func ring(_ p:CGPoint,_ radius:CGFloat,_ fill:UIColor,_ edge:UIColor,_ width:CGFloat = 1) {
        let a = UIBezierPath(arcCenter:p,radius:radius,startAngle:0,endAngle:.pi*2,clockwise:true)
        fill.setFill();a.fill();edge.setStroke();a.lineWidth = width;a.stroke()
    }
    override func draw(_ rect:CGRect) {
        guard unit > 0, field.width > 0 else { return }
        let cx = field.midX, cy = field.midY, s = unit, d = down
        let active = mode == .gyro ? amber : mint
        let c = UIGraphicsGetCurrentContext()!
        if field != gridBounds {
            gridBounds=field;grid=CGMutablePath()
            for x in stride(from:field.minX,to:field.maxX,by:19) {
                for y in stride(from:field.minY+6,to:field.maxY,by:19) {grid.addEllipse(in:CGRect(x:x,y:y,width:1.5,height:1.5))}
            }
        }
        c.setFillColor(slate.cgColor);c.addPath(grid);c.fillPath()
        if mode == .mouse {
            label("SuprFLy",CGPoint(x:area.minX+47,y:area.minY+20),20,mint,.black)
            if practicing {
                label("PRACTICE   /   PHONE ONLY",CGPoint(x:cx,y:area.minY+68),13*s,mint,.bold)
                label(score==5 ? "5 of 5  ·  Tap Finish" : "Target  \(score+1) of 5",CGPoint(x:cx,y:field.minY+field.height*0.055),20*s,.white,.bold)
                label(score==5 ? "Ready for Windows" : "Turn your wrist to aim. Hold the circle to pause.",CGPoint(x:cx,y:field.minY+field.height*0.113),13*s,faded)
            } else {
                let status = pointer.fitting || (pointer.precision && !pointer.ready && !link.configured) ? pointer.status : link.hint ?? (CACurrentMediaTime()<bannerUntil ? "Enable controls on your PC" : pointer.status)
                label(status,CGPoint(x:cx,y:field.minY+field.height*0.083),17*s,.white)
            }
        } else {
            label(link.hint ?? "SuprFLy",CGPoint(x:cx,y:field.minY+field.height*0.12),link.hint==nil ? 23*s : 11*s,active,.black)
            let p = CGPoint(x:cx,y:cy-24*s)
            if editing {
                label("DRAG",p,18*s,amber)
                label("TO MOVE",CGPoint(x:cx,y:p.y+21*s),12*s,amber)
            } else if mode == .gyro {
                ring(p,52*s,slate,amber.withAlphaComponent(0.35))
                let a = gyro.angles
                let off = CGFloat(min(1,max(-1,a.y)))*35*s
                c.saveGState();c.translateBy(x:p.x,y:p.y);c.rotate(by:CGFloat(a.z))
                c.setStrokeColor(amber.cgColor);c.setLineWidth(2);c.move(to:CGPoint(x:-35*s,y:-off));c.addLine(to:CGPoint(x:35*s,y:-off));c.strokePath();c.restoreGState()
                ring(CGPoint(x:cx+CGFloat(min(1,max(-1,a.x)))*36*s,y:p.y),5*s,.white,.clear)
                label(gyro.active ? (gyro.tilt ? "TILT" : "RATE") : "NO GYRO",CGPoint(x:cx,y:p.y+32*s),10*s,.white)
            } else {
                for i in 0..<3 {
                    let y = p.y + CGFloat(i)*11*s
                    let w = CGFloat(30-i*7)*s
                    let path = UIBezierPath()
                    path.move(to:CGPoint(x:cx-w,y:y));path.addLine(to:CGPoint(x:cx,y:y-13*s));path.addLine(to:CGPoint(x:cx+w,y:y))
                    path.lineWidth = 5*s;path.lineCapStyle = .round;path.lineJoinStyle = .round
                    mint.withAlphaComponent(1-CGFloat(i)*0.28).setStroke();path.stroke()
                }
                label("TOUCH",CGPoint(x:cx,y:p.y+51*s),11*s,faded)
            }
        }
        for k in keys {
            let pressed = d.contains(k.id), p = k.center, r = k.size.width/2
            let selected = k.id=="practice" || k.id == "mode\(mode.rawValue-1)" || (k.id == "edit" && editing)
            let color = ["B":UIColor.systemPink,"X":UIColor.systemBlue,"Y":amber,"A":mint][k.id] ?? active
            let fill = pressed || selected ? color : slate
            let outline = editing && k.movable ? amber : (k.round ? color.withAlphaComponent(0.6) : UIColor.white.withAlphaComponent(0.10))
            if ["LS","RS"].contains(k.id) {
                ring(p,r,ink,outline,2)
                ring(p,r*0.79,slate,UIColor.white.withAlphaComponent(0.1))
                let v = axes[k.id] ?? .zero
                let pos = CGPoint(x:p.x+CGFloat(v.x)*r*0.55,y:p.y-CGFloat(v.y)*r*0.55)
                ring(pos,r*0.45,pressed ? color : UIColor(white:0.23,alpha:1),color.withAlphaComponent(0.65),2)
                label(k.title,pos,18*s,pressed ? ink : .white)
            } else if k.id == "track" {
                ring(p,r,slate,outline,2)
                for i in 1...3 {ring(p,r*CGFloat(i)/4,.clear,active.withAlphaComponent(0.2))}
                for i in 0..<48 {
                    let angle=CGFloat(i)*CGFloat.pi/24
                    let v=CGPoint(x:cos(angle),y:sin(angle))
                    let l:CGFloat=(i%4==0 ? 12:5)*s
                    c.setLineWidth(1.5*s);c.setStrokeColor((pressed ? amber : mint).withAlphaComponent(i%4==0 ? 0.65:0.26).cgColor)
                    c.move(to:CGPoint(x:p.x+(r-6*s)*v.x,y:p.y+(r-6*s)*v.y))
                    c.addLine(to:CGPoint(x:p.x+(r-6*s-l)*v.x,y:p.y+(r-6*s-l)*v.y));c.strokePath()
                }
                if practicing {
                    if score<5 {
                        let g=target(r)
                        let goal=CGPoint(x:p.x+g.x,y:p.y+g.y)
                        ring(goal,23*s,mint.withAlphaComponent(0.18),mint,2)
                        ring(goal,5*s,mint,.clear)
                        let cp=CGPoint(x:p.x+cursor.x,y:p.y+cursor.y)
                        ring(cp,11*s,ink,missUntil>CACurrentMediaTime() ? .systemPink : .white,2)
                        ring(cp,3*s,.white,.clear)
                    }else{
                        label("COMPLETE",p,20*s,mint,.black)
                    }
                    continue
                }
                let v=pointer.speed
                let factor=CGFloat(44)*s/max(24,CGFloat(simd_length(v)))
                let dot=CGPoint(x:p.x+CGFloat(v.x)*factor,y:p.y+CGFloat(v.y)*factor)
                ring(dot,14*s,pressed ? amber : ink,pressed ? amber : mint,2)
                ring(dot,5*s,mint,.clear)
                label(AirMotion.names[pointer.response.style].uppercased()+"  /  "+String(format:"%.2f×",pointer.gain),CGPoint(x:p.x,y:p.y+100*s),11*s,faded,.bold)
                label(pressed ? (pointer.pauseOnly ? "RELEASE TO AIM" : "SWIPE TO MOVE") : k.title,CGPoint(x:p.x,y:p.y+61*s),16*s,active,.bold)
                label(pressed ? (swiping ? "TRACKPAD" : "PAUSED") : (pointer.precision ? "MOVE OR TILT" : "TURN OR TILT"),CGPoint(x:p.x,y:p.y-61*s),12*s,faded)
            } else {
                let path = UIBezierPath(roundedRect:k.frame,cornerRadius:k.round ? r : min(17,k.size.height*0.36))
                fill.setFill();path.fill();outline.setStroke();path.lineWidth = 1.2;path.stroke()
                let text = k.id == "link" ? (link.status=="Check Bluetooth" ? "Check BLE" : link.status) : k.title
                let font: CGFloat = k.movable || mode == .mouse && k.id != "link" && k.id != "options" && !k.id.hasPrefix("mode") ? (k.round ? 24 : 16)*s : 14
                if k.id=="link" && !link.configured {mint.setFill();path.fill()}
                let fg: UIColor = (k.id=="link" && !link.configured) || selected || pressed ? ink : (k.id == "link" || k.round ? color : .white)
                label(text,p,font,fg,.bold)
            }
        }
    }
}
