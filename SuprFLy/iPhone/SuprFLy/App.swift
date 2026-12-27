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
    private let pad = Console(frame:.zero)
    private var ticker: CADisplayLink!
    private var running = false
    private var scanning = false
    private var foreground = true
    private var modal = false
    private let defaults = UserDefaults.standard
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { pad.mode == .mouse ? .portrait : .landscapeRight }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { pad.mode == .mouse ? .portrait : .landscapeRight }
    override func loadView() { view = pad }
    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        pad.haptics = !defaults.bool(forKey:"quiet")
        pad.gyro.tilt = defaults.bool(forKey:"tilt")
        pad.gyro.inverted = defaults.bool(forKey:"invert")
        pad.pointer.response.style = min(2,max(0,defaults.integer(forKey:"response5")))
        pad.pointer.pauseOnly = defaults.object(forKey:"pauseOnly5") as? Bool ?? true
        pad.pointer.precision = defaults.bool(forKey:"cameraPrecision")
        pad.pointer.scroll = defaults.bool(forKey:"scroll")
        pad.gyro.gain = defaults.object(forKey:"gyroGain") as? Double ?? 1
        pad.pointer.gain = Float(defaults.object(forKey:"pointerGain") as? Double ?? 1)
        pad.action = { [weak self] in self?.choose($0) }
        pad.onInput = { [weak self] in self?.frame() }
        ticker = CADisplayLink(target:self,selector:#selector(frame))
        ticker.preferredFramesPerSecond = 60
        ticker.add(to:.main,forMode:.common)
        ticker.isPaused = true
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated); orient(); start()
    }
    private func orient() {
        setNeedsUpdateOfSupportedInterfaceOrientations()
        view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations:supportedInterfaceOrientations)) { _ in }
        pad.setNeedsLayout()
    }
    func resume() { foreground = true; if isViewLoaded { if modal { ticker.isPaused=false }; start() } }
    func pause() { foreground = false; if isViewLoaded { stop() } }
    private func stop() {
        running = false; pad.releaseAll(); pad.link.send(Report.resting(pad.mode.rawValue,pad.pointer.count))
        pad.gyro.stop(); pad.pointer.stop(); ticker.isPaused = !(foreground && modal)
        UIApplication.shared.isIdleTimerDisabled = false
    }
    private func start() {
        guard !running, !modal, !scanning, foreground else {return}
        running = true; ticker.isPaused = false
        UIApplication.shared.isIdleTimerDisabled = pad.link.isLinked
        if !pad.editing {
            if pad.mode == .gyro { pad.gyro.start() }
            if pad.mode == .mouse { pad.pointer.start() }
        }
    }
    @objc private func frame() {
        guard running else {
            if foreground && modal && pad.link.isLinked {
                pad.link.send(Report.resting(pad.mode.rawValue,pad.pointer.count))
            }
            return
        }
        let state = pad.sample()
        pad.link.send(state)
        if UIApplication.shared.isIdleTimerDisabled != pad.link.isLinked {
            UIApplication.shared.isIdleTimerDisabled=pad.link.isLinked
        }
        pad.setNeedsDisplay()
    }
    private func choose(_ id:String) {
        if id.hasPrefix("mode"),let index = Int(id.suffix(1)),index < Mode.allCases.count {
            stop();pad.editing = false;pad.mode = Mode.allCases[index];orient();start()
        } else if id == "edit" {
            stop();pad.editing.toggle();pad.setNeedsLayout();start()
        } else if id == "link" { linkMenu() }
        else if id == "options" { options() }
    }
    private func menu(_ title:String,_ message:String,_ items:[(String,()->Void)]) {
        modal = true; stop()
        let alert = UIAlertController(title:title,message:message,preferredStyle:.actionSheet)
        func add(_ title:String,_ style:UIAlertAction.Style,_ action:@escaping ()->Void) {
            alert.addAction(UIAlertAction(title:title,style:style){ [weak self, weak alert] _ in
                guard let self else {return}
                let done: () -> Void = { self.modal = false;action();self.start() }
                if let coordinator = alert?.transitionCoordinator {
                    coordinator.animate(alongsideTransition:nil) { _ in done() }
                } else { DispatchQueue.main.asyncAfter(deadline:.now()+0.38,execute:done) }
            })
        }
        for pair in items {add(pair.0,.default,pair.1)}
        add("Close",.cancel,{})
        present(alert,animated:true)
    }
    private func options() {
        var items:[(String,()->Void)] = []
        func toggle(_ title:String,_ enabled:Bool,_ key:String,_ set:@escaping (Bool)->Void) {
            items.append((title+"   ·   "+(enabled ? "On" : "Off"), { [weak self] in
                set(!enabled); self?.defaults.set(!enabled,forKey:key)
            }))
        }
        let p = pad
        toggle("Haptics",!p.haptics,"quiet"){ p.haptics = !$0 }
        items[0].0 = "Haptics   ·   " + (p.haptics ? "On" : "Off")
        if p.mode == .mouse {
            items.append(("Sensitivity   ·   "+String(format:"%.2f×",p.pointer.gain),{[weak self] in self?.gain()}))
            items.append(("Response   ·   "+AirMotion.names[p.pointer.response.style],{[weak self] in self?.responseMenu()}))
            toggle("Centre pauses only",p.pointer.pauseOnly,"pauseOnly5"){p.pointer.pauseOnly=$0}
            toggle("Camera precision",p.pointer.precision,"cameraPrecision"){p.pointer.precision = $0}
            if p.pointer.precision {
            toggle("Depth scrolling",p.pointer.scroll,"scroll"){p.pointer.scroll = $0}
            items.append(("Calibrate physical tip",{ [weak self] in self?.calibrationHelp() }))
            if p.pointer.calibrated {items.append(("Reset tip",{ p.pointer.resetTip() }))}
            }
        } else {
            if p.mode == .gyro {
                items.append(("Sensitivity   ·   "+String(format:"%.2f×",p.gyro.gain),{[weak self] in self?.gain()}))
                toggle("Tilt instead of rate",p.gyro.tilt,"tilt"){p.gyro.tilt = $0}
                toggle("Invert pitch",p.gyro.inverted,"invert"){p.gyro.inverted = $0}
            }
            items.append(("Reset this layout",{p.reset()}))
        }
        items.append(("Virtual test   /   5.0",{[weak self] in self?.lab()}))
        menu("Tune "+pad.mode.label,p.mode == .mouse ? "Gyro tracks wrist turns. Camera precision adds physical tip movement and uses more battery." : "Changes are saved on this iPhone.",items)
    }
    private func responseMenu(){
        var options=[(String,()->Void)]()
        for (i,name) in AirMotion.names.enumerated(){
            options.append((name,{[weak self] in
                self?.pad.pointer.response.style=i
                self?.defaults.set(i,forKey:"response5")
            }))
        }
        menu("Wrist response","Steady softens small jitters. Fast follows quick turns. Turn off Centre pauses only to swipe on the circle.",options)
    }
    private func lab(){
        let tests=AirMotion.checks()
        let n=tests.filter{$0.1}.count
        let lines=tests.map{($0.1 ? "✓  " : "×  ")+$0.0}.joined(separator:"\n")
        menu("Virtual test  ·  \(n)/\(tests.count)",lines+"\n\nSensor restarts this launch   \(pad.pointer.restarts)\nSynthetic input stays on this phone. Check live movement separately in Link.",[("Run again",{[weak self] in self?.lab()})])
    }
    private func gain() {
        let values: [Double] = [0.5,0.75,1,1.5,2,3]
        menu("Sensitivity","Choose a multiplier.",values.map { v in
            (String(format:"%.2f×",v), { [weak self] in
                guard let self else {return}
                if self.pad.mode == .gyro {
                    self.pad.gyro.gain = v;self.defaults.set(v,forKey:"gyroGain")
                } else {self.pad.pointer.gain = Float(v);self.defaults.set(v,forKey:"pointerGain")}
            })
        })
    }
    private func calibrationHelp() {
        menu("Find the top center","Rest the middle of the phone’s top edge against a fixed point. When tracking is ready, hold still for three seconds. Then gently pivot left/right and forward/back for five seconds. Keep the rear camera clear.",
             [("Start calibration",{[weak self] in self?.start();self?.pad.pointer.calibrate()})])
    }
    private func linkMenu() {
        var items:[(String,()->Void)] = [
            ("Bluetooth  /  Find PC",{[weak self] in self?.pad.link.bluetooth()}),
            ("Scan Bluetooth or Wi-Fi QR",{[weak self] in self?.scan()}),
            ("Enter session key",{[weak self] in self?.manual()})]
        if let n=pad.link.compare {items.insert(("Pair with "+n,{[weak self] in self?.pad.link.approve(n)}),at:0)}
        if pad.link.configured {items.append(("Disconnect",{[weak self] in self?.pad.link.disconnect()}))}
        menu("SuprFLy 5.0  /  "+pad.link.status,pad.link.detail,items)
    }
    private func manual() {
        modal = true
        let dialog = UIAlertController(title:"Session key",message:"Enter both lines from Windows. Preserve upper and lower case.",preferredStyle:.alert)
        dialog.addTextField{ $0.autocapitalizationType = .none; $0.autocorrectionType = .no; $0.placeholder = "32 characters" }
        dialog.addAction(UIAlertAction(title:"Cancel",style:.cancel){ [weak self] _ in self?.modal = false; self?.start() })
        dialog.addAction(UIAlertAction(title:"Link",style:.default){ [weak self, weak dialog] _ in
            let key = (dialog?.textFields?.first?.text ?? "").filter{!$0.isWhitespace}
            guard let self else {return}
            if self.valid(key) { self.pad.link.pair(key);self.modal = false;self.start() }
            else {DispatchQueue.main.asyncAfter(deadline:.now()+0.4){self.manual()}}
        })
        present(dialog,animated:true)
    }
    private func valid(_ s:String) -> Bool { PairTarget.parse(s) != nil }
    private func scan() {
        modal = true
        if AVCaptureDevice.authorizationStatus(for:.video) == .notDetermined {
            AVCaptureDevice.requestAccess(for:.video){ [weak self] _ in DispatchQueue.main.async {self?.scan()} }
            return
        }
        guard DataScannerViewController.isSupported,DataScannerViewController.isAvailable,
              AVCaptureDevice.authorizationStatus(for:.video) == .authorized else {manual();return}
        let scanner = DataScannerViewController(recognizedDataTypes:[.barcode(symbologies:[.qr])],recognizesMultipleItems:false)
        scanner.delegate = self
        let cancel = UIButton(type:.system)
        cancel.configuration = .filled()
        cancel.setTitle("Cancel",for:.normal)
        cancel.addTarget(self,action:#selector(cancelScan),for:.touchUpInside)
        cancel.translatesAutoresizingMaskIntoConstraints = false
        let overlay = scanner.overlayContainerView
        overlay.addSubview(cancel)
        NSLayoutConstraint.activate([cancel.centerXAnchor.constraint(equalTo:overlay.centerXAnchor),
                                     cancel.bottomAnchor.constraint(equalTo:overlay.safeAreaLayoutGuide.bottomAnchor,constant:-14)])
        scanner.modalPresentationStyle = .fullScreen;scanning = true
        present(scanner,animated:true){ [weak self] in
            do {try scanner.startScanning()} catch {self?.cancelScan()}
        }
    }
    @objc private func cancelScan() {
        guard scanning else {return}
        scanning = false
        (presentedViewController as? DataScannerViewController)?.stopScanning()
        dismiss(animated:true){[weak self] in self?.modal = false;self?.start()}
    }
    func dataScanner(_ dataScanner:DataScannerViewController,didAdd addedItems:[RecognizedItem],allItems:[RecognizedItem]) {
        guard scanning else {return}
        for item in addedItems {
            if case .barcode(let code) = item, let value = code.payloadStringValue,valid(value) {
                pad.link.pair(value);cancelScan();return
            }
        }
    }
}
