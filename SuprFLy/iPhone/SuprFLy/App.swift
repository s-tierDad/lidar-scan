import UIKit
import VisionKit
import Vision
import AVFoundation

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let ws = scene as? UIWindowScene else { return }
        let w = UIWindow(windowScene: ws)
        w.rootViewController = FlightController()
        window = w; w.makeKeyAndVisible()
    }
    func sceneDidBecomeActive(_ scene: UIScene) { (window?.rootViewController as? FlightController)?.resume() }
    func sceneWillResignActive(_ scene: UIScene) { (window?.rootViewController as? FlightController)?.pause() }
}

final class FlightController: UIViewController, DataScannerViewControllerDelegate {
    private let pad=Console(frame:.zero)
    private let deck=Deck(frame:.zero)
    private var ticker:CADisplayLink!
    private var running=false, scanning=false, foreground=true, modal=false
    private var nextPulse=0.0, nextStatus=0.0
    private var wasLinked=false
    private var pendingCode:String?
    private var started=false
    private var practiceBase:SIMD3<Int32>?
    private var scannerHint:UILabel?
    private var lastSignature=""
    private let defaults=UserDefaults.standard
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { pad.mode == .mouse ? .portrait : .landscapeRight }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { pad.mode == .mouse ? .portrait : .landscapeRight }
    override func loadView() { view = pad }
    override func viewDidLoad(){
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        pad.haptics = !defaults.bool(forKey:"quiet")
        pad.gyro.tilt=defaults.bool(forKey:"tilt")
        pad.gyro.inverted=defaults.bool(forKey:"invert")
        pad.pointer.response.style = min(2,max(0,defaults.object(forKey:"response5") as? Int ?? 1))
        pad.pointer.pauseOnly = defaults.object(forKey:"pauseOnly5") as? Bool ?? true
        pad.pointer.precision=defaults.bool(forKey:"cameraPrecision")
        pad.pointer.scroll=defaults.bool(forKey:"scroll")
        pad.gyro.gain=defaults.object(forKey:"gyroGain") as? Double ?? 1
        pad.pointer.gain=Float(defaults.object(forKey:"pointerGain") as? Double ?? 1)
        pad.action = { [weak self] in self?.choose($0) }
        pad.onInput = { [weak self] in self?.frame() }
        deck.frame=pad.bounds; deck.autoresizingMask=[.flexibleWidth,.flexibleHeight]
        deck.isHidden=true;pad.addSubview(deck)
        deck.close={ [weak self] in self?.dismissDeck() }
        ticker=CADisplayLink(target:self,selector:#selector(frame))
        ticker.preferredFramesPerSecond=60
        ticker.add(to:.main,forMode:.common)
        ticker.isPaused=true
    }
    override func viewDidAppear(_ animated:Bool) {
        super.viewDidAppear(animated)
        if !started {
            started=true
            orient()
            if !defaults.bool(forKey:"intro51") { linkMenu() }
            #if targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("--walkthrough") {walkthrough()}
            #endif
        }
        start()
    }
    private func orient(){
        setNeedsUpdateOfSupportedInterfaceOrientations()
        view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations:supportedInterfaceOrientations)) { _ in }
        pad.setNeedsLayout()
    }
    func resume(){ foreground=true; if isViewLoaded {start()} }
    func pause(){ foreground=false; if isViewLoaded {stop()} }
    private var idle:Report { Report.resting(pad.mode.rawValue,practiceBase ?? pad.pointer.count) }
    private func stop(){
        running=false
        pad.releaseAll();pad.link.send(idle)
        pad.gyro.stop();pad.pointer.stop()
        ticker.isPaused = !foreground
        UIApplication.shared.isIdleTimerDisabled=false
    }
    private func start(){
        guard foreground else{return}
        ticker.isPaused=false
        guard !running,!modal,!scanning else{return}
        running=true
        UIApplication.shared.isIdleTimerDisabled=pad.link.isLinked
        if !pad.editing {
            if pad.mode == .gyro { pad.gyro.start() }
            if pad.mode == .mouse {
                pad.pointer.start()
                if calibrateWhenActive {calibrateWhenActive=false;pad.pointer.calibrate()}
            }
        }
    }
    @objc private func frame(){
        guard foreground else{return}
        let now=CACurrentMediaTime()
        if running {
            let report=pad.sample()
            pad.link.send(practiceBase==nil ? report : idle)
            if UIApplication.shared.isIdleTimerDisabled != pad.link.isLinked { UIApplication.shared.isIdleTimerDisabled=pad.link.isLinked }
            // Send at display rate. Redraw a static pad only on touch or link changes.
            if pad.mode != .pad || now>=nextStatus {pad.setNeedsDisplay()}
        } else if modal && pad.link.configured && now>=nextPulse {
            nextPulse=now+0.06
            pad.link.send(idle)
        }
        if now < nextStatus {return}
        nextStatus=now+0.15
        if running && pad.editing {pad.setNeedsDisplay()}
        if wasLinked != pad.link.isLinked {
            wasLinked=pad.link.isLinked
            if wasLinked {
                pad.bannerUntil=now+7
                if pad.haptics { UINotificationFeedbackGenerator().notificationOccurred(.success) }
            }
        }
        guard !scanning,presentedViewController==nil else{return}
        if let digits=pad.link.compare {
            if pendingCode != digits {
                pendingCode=digits
                linkMenu()
            }
        } else {pendingCode=nil}
        if modal {deck.refresh?()}
    }
    private func choose(_ id:String){
        guard !modal,!scanning else{return}
        if id=="practice" {options();return}
        if id.hasPrefix("mode"),let index=Int(id.suffix(1)),index<Mode.allCases.count {
            let next=Mode.allCases[index]
            guard next != pad.mode else{return}
            stop();endPractice();pad.editing=false;pad.mode=next;orient();start()
        } else if id=="edit" {
            stop();pad.editing.toggle();pad.setNeedsLayout();start()
        } else if id=="link" { linkMenu() }
        else if id=="options" {options()}
    }
    private func show(_ id:String,_ title:String) {
        if !modal {modal=true;stop();endPractice()}
        pad.controlsCovered=true
        deck.show(id,title)
        ticker.isPaused = !foreground
    }
    private func dismissDeck(){
        guard !scanning else{return}
        defaults.set(true,forKey:"intro51")
        deck.isHidden=true;deck.refresh=nil
        pad.controlsCovered=false;modal=false
        pad.link.resetBaseline()
        pad.setNeedsLayout()
        start()
        UIAccessibility.post(notification:.screenChanged,argument:nil)
    }
    private func beginPractice(){
        practiceBase=pad.pointer.count
        pad.beginPractice()
        dismissDeck()
    }
    private func endPractice(){
        if let base=practiceBase {
            pad.pointer.count=base;pad.pointer.center();pad.practicing=false
            practiceBase=nil;pad.link.resetBaseline();pad.setNeedsLayout()
        }
    }
    private func options(){
        show("tune","Tune "+pad.mode.label)
        let mouse=pad.mode == .mouse
        let p=pad.pointer
        if mouse {
            deck.heading("Wrist response")
            deck.choose(AirMotion.names,p.response.style){ [weak self] i in
                self?.pad.pointer.response.style=i;self?.defaults.set(i,forKey:"response5")
            }
            deck.note("Steady smooths small shakes. Fast follows quick turns.")
        }
        if mouse || pad.mode == .gyro {
            deck.heading("Sensitivity")
            deck.gain(mouse ? Double(p.gain) : pad.gyro.gain){ [weak self] v in
                guard let self else{return}
                if mouse {self.pad.pointer.gain=Float(v);self.defaults.set(v,forKey:"pointerGain")}
                else {self.pad.gyro.gain=v;self.defaults.set(v,forKey:"gyroGain")}
            }
        }
        if mouse {
            deck.button("Try five targets on this phone","scope",primary:true){[weak self] in self?.beginPractice()}
            deck.note("Practice keeps your PC pointer still. Tap Finish to return here.")
            deck.heading("Centre circle")
            deck.choose(["Pause only","Pause + swipe"],p.pauseOnly ? 0 : 1){[weak self] i in
                self?.pad.pointer.pauseOnly=i==0;self?.defaults.set(i==0,forKey:"pauseOnly5")
            }
            deck.note("Hold to reposition your hand. Release to aim again. Swipe adds touchpad control while held.")
            deck.heading("Physical movement")
            deck.toggle("Camera precision",p.precision){ [weak self] on in
                self?.pad.pointer.precision=on;self?.defaults.set(on,forKey:"cameraPrecision")
                self?.optionsPreservingPosition()
            }
            deck.note("Gyro uses wrist turns. Camera adds top-edge movement and uses more battery.")
            if p.precision {
                deck.toggle("Depth scrolling",p.scroll){ [weak self] on in
                    self?.pad.pointer.scroll=on;self?.defaults.set(on,forKey:"scroll")
                }
                deck.button(p.calibrated ? "Recalibrate top edge" : "Calibrate top edge","viewfinder"){[weak self] in self?.calibrationHelp()}
                if p.calibrated {deck.button("Use default top edge","arrow.counterclockwise"){[weak self] in self?.pad.pointer.resetTip();self?.optionsPreservingPosition()}}
            }
        } else {
            if pad.mode == .gyro {
                deck.heading("Gyro control")
                deck.choose(["Turn speed","Tilt angle"],pad.gyro.tilt ? 1 : 0){[weak self] i in
                    self?.pad.gyro.tilt=i==1;self?.defaults.set(i==1,forKey:"tilt")
                }
                deck.toggle("Invert pitch",pad.gyro.inverted){[weak self] on in
                    self?.pad.gyro.inverted=on;self?.defaults.set(on,forKey:"invert")
                }
                deck.note("Tilt holds the stick away from centre. Tap Zero in your natural grip to recenter.")
            }
            deck.heading("Controller layout")
            deck.note("Tap Edit to move controls. Pad and Gyro keep their own layouts. Select gamepad output in Windows Link to use a virtual controller.")
            deck.button("Reset this layout","arrow.counterclockwise"){[weak self] in self?.confirmReset()}
        }
        deck.heading("Feedback and checks")
        deck.toggle("Haptics",pad.haptics){[weak self] on in
            self?.pad.haptics=on;self?.defaults.set(!on,forKey:"quiet")
            if on {UIImpactFeedbackGenerator(style:.medium).impactOccurred()}
        }
        deck.button("Virtual test and diagnostics","waveform.path.ecg"){[weak self] in self?.lab()}
        if mouse {deck.button("Restore mouse defaults","arrow.counterclockwise"){[weak self] in self?.confirmReset()}}
        deck.note("Saved on this iPhone  ·  SuprFLy 5.1")
    }
    private func optionsPreservingPosition(){
        let y=deck.position
        options()
        deck.position=y
    }
    private func confirmReset(){
        let mouse=pad.mode == .mouse
        show("reset",mouse ? "Restore mouse?" : "Reset layout?")
        deck.note(mouse ? "Use Steady at 1× with pause only. Camera and depth scrolling turn off. Your top-edge calibration stays saved." : "This replaces your custom button positions for "+pad.mode.label+".")
        deck.button("Keep current settings","chevron.left",primary:true){[weak self] in self?.options()}
        deck.button("Restore defaults","arrow.counterclockwise"){[weak self] in
            guard let self else{return}
            if mouse {
                let p=self.pad.pointer
                p.response.style=1;p.gain=1;p.pauseOnly=true;p.precision=false;p.scroll=false
                for k in ["response5","pointerGain","pauseOnly5","cameraPrecision","scroll"] {self.defaults.removeObject(forKey:k)}
            }else{self.pad.reset()}
            self.options()
        }
    }
    private func lab(){
        let tests=AirMotion.checks()+Report.checks()
        let n=tests.filter{$0.1}.count
        show("lab","Virtual test")
        deck.heading("\(n) of \(tests.count) checks passed")
        deck.note("Synthetic input stays on this phone. These checks do not test the Windows cursor or radio.")
        let live=deck.note("")
        deck.refresh={ [weak self,weak live] in
            guard let self else{return}
            let l=self.pad.link
            let age=l.outputAge.map{String(format:"%.1f s ago",$0)} ?? "none"
            live?.text="\(l.route)  ·  \(l.status)\nLast output queued   \(age)\nBluetooth restarts   \(l.recoveries)    Sensor restarts   \(self.pad.gyro.restarts+self.pad.pointer.restarts)"
        }
        deck.refresh?()
        deck.button("Run again","arrow.clockwise",primary:true){[weak self] in self?.lab()}
        deck.button("Return to Tune","slider.horizontal.3"){[weak self] in self?.options()}
        for (name,ok) in tests {deck.note((ok ? "✓    " : "Failed    ")+name)}
    }
    private func calibrationHelp(){
        show("tip","Top-edge calibration")
        deck.note("Use a well-lit room. Leave the rear camera clear and move gently until the countdown appears.")
        deck.heading("First 3 seconds")
        deck.note("Rest the middle of the phone’s top edge against a fixed point. Hold it there.")
        deck.heading("Next 5 seconds")
        deck.note("Pivot gently left and right, then forward and back. Keep the top centre fixed throughout.")
        if AVCaptureDevice.authorizationStatus(for:.video) == .denied || AVCaptureDevice.authorizationStatus(for:.video) == .restricted {
            deck.note("Allow camera access, then come back here to calibrate.")
            deck.button("Open iPhone settings","gear",primary:true){
                if let url=URL(string:UIApplication.openSettingsURLString){UIApplication.shared.open(url)}
            }
        } else {
            deck.button("Start calibration","viewfinder",primary:true){[weak self] in self?.requestCalibration()}
        }
        deck.button("Return to Tune","chevron.left"){[weak self] in self?.options()}
    }
    private var calibrateWhenActive=false
    private func requestCalibration(){
        if AVCaptureDevice.authorizationStatus(for:.video) == .notDetermined {
            AVCaptureDevice.requestAccess(for:.video){ [weak self] granted in
                DispatchQueue.main.async {
                    guard let self,self.modal,self.deck.page=="tip" else{return}
                    if granted {self.requestCalibration()} else {self.calibrationHelp()}
                }
            }
            return
        }
        calibrateWhenActive=true;dismissDeck()
    }
    private var signature:String {
        let l=pad.link
        return [l.route,l.status,l.detail,l.compare ?? "",String(l.isLinked)].joined(separator:"|")
    }
    private func linkMenu(){
        let l=pad.link
        let intro = !defaults.bool(forKey:"intro51") && !l.configured
        lastSignature=signature
        show("link",intro ? "Welcome to SuprFLy" : "Link PC")
        deck.refresh={ [weak self] in
            guard let self, self.lastSignature != self.signature else{return}
            self.linkMenu()
        }
        if let digits=l.compare {
            deck.heading("Check both screens")
            deck.note("Approve this connection only if Windows Link shows the same six digits.")
            deck.button("Pair with "+digits,"checkmark.shield",primary:true){ [weak self] in
                guard let self, self.pad.link.compare==digits else{return}
                self.pad.link.approve(digits);self.linkMenu()
            }
            deck.button("Decline","xmark"){[weak self] in self?.pad.link.disconnect();self?.linkMenu()}
            return
        }
        deck.progress(l.isLinked,l.configured)
        deck.heading(l.configured ? l.route+"  /  "+l.status : "SuprFLy 5.1  /  Quick start")
        deck.note(l.detail)
        if l.isLinked {
            deck.button("Return to "+pad.mode.label,"arrow.right",primary:true){[weak self] in self?.dismissDeck()}
            deck.note("Pause on Windows with Ctrl + Alt + F12. To recover a frozen pointer, pause and enable controls again.")
            deck.button("Virtual test and diagnostics","waveform.path.ecg"){[weak self] in self?.lab()}
        } else if l.configured {
            if l.status=="BLE denied" {
                deck.button("Open iPhone settings","gear"){
                    if let url=URL(string:UIApplication.openSettingsURLString){UIApplication.shared.open(url)}
                }
            }
            deck.note("Leave the app open. You can tap Done while it connects.")
        }
        deck.button(l.configured ? "Scan a new PC code" : "Scan Bluetooth or Wi-Fi QR","qrcode.viewfinder",primary:!l.isLinked){[weak self] in self?.scan()}
        if !l.isLinked {
            deck.button("Bluetooth Auto pair","antenna.radiowaves.left.and.right"){[weak self] in
                self?.pad.link.bluetooth();self?.linkMenu()
            }
            deck.button("Enter session key","keyboard"){[weak self] in self?.manual()}
        }
        if l.configured {deck.button("Disconnect","xmark.circle"){[weak self] in self?.pad.link.disconnect();self?.linkMenu()}}
        if pad.mode == .mouse && !l.isLinked {
            deck.heading("Try it first")
            deck.button("Practice on this phone","scope"){[weak self] in self?.beginPractice()}
            deck.note("Point the top edge forward and turn your wrist. Hold the centre to pause. Camera precision is optional in Tune.")
        }
    }
    private func manual(_ prompt:String="Enter both lines from the PC. Uppercase and lowercase matter."){
        guard presentedViewController==nil else{return}
        let dialog=UIAlertController(title:"Session key",message:prompt,preferredStyle:.alert)
        dialog.addTextField{f in
            f.autocapitalizationType = .none;f.autocorrectionType = .no;f.spellCheckingType = .no
            f.smartDashesType = .no;f.smartQuotesType = .no;f.placeholder="32 characters"
        }
        dialog.addAction(UIAlertAction(title:"Cancel",style:.cancel))
        let accept=UIAlertAction(title:"Connect",style:.default){[weak self,weak dialog] _ in
            guard let self,let value=dialog?.textFields?.first?.text else{return}
            let code=String(value.filter{!$0.isWhitespace})
            if PairTarget.parse(code) != nil { self.pad.link.pair(code);self.linkMenu() }
        }
        accept.isEnabled=false
        dialog.addAction(accept)
        dialog.textFields?.first?.addAction(UIAction{[weak dialog,weak accept] _ in
            let s=String((dialog?.textFields?.first?.text ?? "").filter{!$0.isWhitespace})
            let valid=PairTarget.parse(s) != nil
            accept?.isEnabled=valid
            dialog?.message=valid ? "Ready to connect" : s.count>=32 ? "Unrecognized key. Check both lines or generate a new code." : "\(s.count) of 32 characters. Enter both lines."
        },for:.editingChanged)
        present(dialog,animated:true)
    }
    private func scan(){
        guard !scanning,presentedViewController==nil else{return}
        if AVCaptureDevice.authorizationStatus(for:.video) == .notDetermined {
            AVCaptureDevice.requestAccess(for:.video){[weak self] _ in DispatchQueue.main.async {self?.scan()}}
            return
        }
        guard DataScannerViewController.isSupported, DataScannerViewController.isAvailable,
              AVCaptureDevice.authorizationStatus(for:.video) == .authorized else {
            manual("Camera unavailable. Enter both lines from Link or allow Camera in Settings.")
            return
        }
        let scanner=DataScannerViewController(recognizedDataTypes:[.barcode(symbologies:[.qr])],recognizesMultipleItems:false)
        scanner.delegate=self
        var style=UIButton.Configuration.filled()
        style.title="Cancel";style.cornerStyle = .capsule;style.buttonSize = .large
        let cancel=UIButton(configuration:style,primaryAction:UIAction{ [weak self] _ in self?.cancelScan() })
        let label=UILabel()
        label.text="Scan the code in Windows Link";label.font = .systemFont(ofSize:16,weight:.semibold)
        label.textColor = .white;label.backgroundColor=UIColor.black.withAlphaComponent(0.72);label.layer.cornerRadius=14;label.clipsToBounds=true
        label.numberOfLines=0;label.textAlignment = .center
        scannerHint=label
        let overlay=scanner.overlayContainerView
        for v in [label,cancel] {overlay.addSubview(v);v.translatesAutoresizingMaskIntoConstraints=false}
        let safe=overlay.safeAreaLayoutGuide
        NSLayoutConstraint.activate([cancel.centerXAnchor.constraint(equalTo:safe.centerXAnchor),cancel.bottomAnchor.constraint(equalTo:safe.bottomAnchor,constant:-14),
            label.leadingAnchor.constraint(equalTo:safe.leadingAnchor,constant:16),label.trailingAnchor.constraint(equalTo:safe.trailingAnchor,constant:-16),
            label.topAnchor.constraint(equalTo:safe.topAnchor,constant:8),label.heightAnchor.constraint(greaterThanOrEqualToConstant:54)])
        scanner.modalPresentationStyle = .fullScreen;scanning=true
        present(scanner,animated:true){ [weak self] in do {try scanner.startScanning()} catch {self?.cancelScan(true)} }
    }
    private func cancelScan(_ fallback:Bool=false) {
        guard scanning else{return}
        scanning=false;scannerHint=nil
        (presentedViewController as? DataScannerViewController)?.stopScanning()
        dismiss(animated:true){[weak self] in
            self?.linkMenu()
            if fallback {self?.manual("Scanner unavailable. Type the session key from Windows.")}
        }
    }
    func dataScanner(_ scanner:DataScannerViewController,becameUnavailableWithError error:DataScannerViewController.ScanningUnavailable){
        cancelScan(true)
    }
    func dataScanner(_ scanner:DataScannerViewController,didAdd addedItems:[RecognizedItem],allItems:[RecognizedItem]) {
        guard scanning else{return}
        for item in addedItems {
            if case .barcode(let code)=item,let value=code.payloadStringValue,PairTarget.parse(value) != nil {
                pad.link.pair(value);cancelScan();return
            }
        }
        scannerHint?.text="Code not recognized. Try New code in Windows Link."
    }
    #if targetEnvironment(simulator)
    private func walkthrough(){
        // Simulator-only smoke test. No real radio, camera or PC actions.
        let folder=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0]
        func snapshot(_ name:String){
            self.pad.layoutIfNeeded()
            if !self.deck.isHidden {self.deck.checkMargins()}
            let format=UIGraphicsImageRendererFormat()
            format.scale=1
            let image=UIGraphicsImageRenderer(bounds:self.pad.bounds,format:format).image{ctx in self.pad.layer.render(in:ctx.cgContext)}
            try! image.jpegData(compressionQuality:0.8)!.write(to:folder.appendingPathComponent(name+".jpg"))
        }
        func press(_ title:String){
            func find(_ view:UIView)->UIButton?{
                if let button=view as? UIButton,button.configuration?.title==title || button.currentTitle==title {return button}
                for child in view.subviews {if let b=find(child){return b}}
                return nil
            }
            guard let b=find(self.deck) else {fatalError("Missing "+title)}
            b.sendActions(for:.touchUpInside)
        }
        Task { @MainActor in
            func wait() async {try? await Task.sleep(nanoseconds:550_000_000)}
            await wait()
            self.linkMenu();await wait();snapshot("welcome")
            press("Practice on this phone");await wait()
            precondition(self.pad.practicing && self.running && !self.modal)
            snapshot("practice")
            self.choose("practice");await wait()
            precondition(!self.pad.practicing && self.modal && self.deck.page=="tune")
            snapshot("tuning")
            press("Fast");precondition(self.pad.pointer.response.style==2)
            press("Steady");precondition(self.pad.pointer.response.style==1)
            press("Virtual test and diagnostics");await wait()
            precondition(self.deck.page=="lab");snapshot("diagnostics")
            press("Return to Tune");await wait();press("Done");await wait()
            precondition(self.running && !self.modal)
            snapshot("mouse")
            self.choose("mode0");await wait()
            precondition(self.pad.mode == .pad)
            snapshot("pad")
            self.choose("options");await wait();snapshot("landscape")
            press("Done");await wait()
            self.choose("edit");await wait();precondition(self.pad.editing)
            self.choose("edit");self.choose("mode1");await wait()
            precondition(self.pad.mode == .gyro)
            snapshot("gyro")
            self.choose("mode2");await wait();self.pause();precondition(!self.running)
            self.resume();await wait();precondition(self.running && self.pad.mode == .mouse)
            try! "PASS: walked welcome, practice, Tune, diagnostics, mouse, pad, editing, gyro, pause and resume".write(to:folder.appendingPathComponent("result.txt"),atomically:true,encoding:.utf8)
        }
    }
    #endif
}
