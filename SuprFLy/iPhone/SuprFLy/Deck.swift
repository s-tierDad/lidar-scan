import UIKit

/// A single, scrollable control panel. Live changes stay on this page.
/// The underlying surface ignores touches and emits only neutral reports.
final class Deck: UIView {
    private let stack=UIStackView()
    private let scroll=UIScrollView()
    private let accent=UIColor(red:0.47,green:1,blue:0.8,alpha:1)
    private let subtle=UIColor(red:0.69,green:0.76,blue:0.84,alpha:1)
    private let base=UIColor(red:0.034,green:0.065,blue:0.11,alpha:1)
    private let panel=UIColor(red:0.09,green:0.15,blue:0.21,alpha:1)
    private let titleLabel=UILabel()
    var close:(()->Void)?
    var refresh:(()->Void)?
    var page=""
    var position:CGFloat { get {scroll.contentOffset.y} set {layoutIfNeeded();scroll.layoutIfNeeded();scroll.contentOffset.y=min(newValue,max(0,scroll.contentSize.height-scroll.bounds.height))} }
    override init(frame:CGRect) {
        super.init(frame:frame)
        backgroundColor=base
        accessibilityViewIsModal=true
        let header=UIStackView()
        header.alignment = .center
        header.spacing=10
        let mark=UIImageView(image:UIImage(systemName:"paperplane.fill"))
        mark.tintColor=accent;mark.contentMode = .scaleAspectFit
        mark.widthAnchor.constraint(equalToConstant:26).isActive=true
        header.addArrangedSubview(mark)
        titleLabel.font = .systemFont(ofSize:23,weight:.bold)
        titleLabel.textColor = .white
        titleLabel.adjustsFontSizeToFitWidth=true;titleLabel.minimumScaleFactor=0.7
        titleLabel.accessibilityTraits = .header
        header.addArrangedSubview(titleLabel)
        let done=UIButton(type:.system)
        done.setTitle("Done",for:.normal); done.tintColor=accent
        done.titleLabel?.font = .systemFont(ofSize:17,weight:.bold)
        done.widthAnchor.constraint(equalToConstant:62).isActive=true
        done.addAction(UIAction { [weak self] _ in self?.close?() },for:.touchUpInside)
        header.addArrangedSubview(done)
        addSubview(header);addSubview(scroll);scroll.addSubview(stack)
        scroll.alwaysBounceVertical=true
        scroll.contentInsetAdjustmentBehavior = .never
        stack.axis = .vertical;stack.spacing=11
        for v in [header,scroll,stack] {v.translatesAutoresizingMaskIntoConstraints=false}
        let safe=safeAreaLayoutGuide
        let width=scroll.widthAnchor.constraint(equalTo:safe.widthAnchor,constant:-36)
        width.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo:safe.topAnchor),
            header.heightAnchor.constraint(equalToConstant:56),
            header.leadingAnchor.constraint(equalTo:scroll.leadingAnchor),header.trailingAnchor.constraint(equalTo:scroll.trailingAnchor),
            scroll.topAnchor.constraint(equalTo:header.bottomAnchor),scroll.bottomAnchor.constraint(equalTo:safe.bottomAnchor),
            scroll.centerXAnchor.constraint(equalTo:safe.centerXAnchor),width,scroll.widthAnchor.constraint(lessThanOrEqualToConstant:600),
            scroll.widthAnchor.constraint(lessThanOrEqualTo:safe.widthAnchor,constant:-36),
            stack.widthAnchor.constraint(equalTo:scroll.frameLayoutGuide.widthAnchor),
            stack.leadingAnchor.constraint(equalTo:scroll.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo:scroll.contentLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo:scroll.contentLayoutGuide.topAnchor,constant:8),
            stack.bottomAnchor.constraint(equalTo:scroll.contentLayoutGuide.bottomAnchor,constant:-26)
        ])
    }
    required init?(coder:NSCoder){fatalError()}
    override func accessibilityPerformEscape()->Bool {close?();return true}
    func show(_ id:String,_ title:String) {
        page=id;titleLabel.text=title;refresh=nil
        stack.arrangedSubviews.forEach{$0.removeFromSuperview()}
        scroll.setContentOffset(.zero,animated:false)
        isHidden=false
        UIAccessibility.post(notification:.screenChanged,argument:titleLabel)
    }
    #if targetEnvironment(simulator)
    func checkMargins(){
        layoutIfNeeded()
        scroll.layoutIfNeeded()
        stack.layoutIfNeeded()
        let safe=safeAreaLayoutGuide.layoutFrame
        precondition(scroll.frame.minX>=safe.minX+17 && scroll.frame.maxX<=safe.maxX-17,"Panel clipped")
        precondition(scroll.contentSize.width<=scroll.bounds.width+1 && stack.bounds.width>0,"Horizontal overflow")
        for v in stack.arrangedSubviews {
            precondition(v.frame.minX>=0 && v.frame.maxX<=scroll.bounds.width+1, "Control clipped")
        }
    }
    #endif
    private func text(_ s:String,_ size:CGFloat,_ color:UIColor,_ weight:UIFont.Weight)->UILabel {
        let l=UILabel()
        l.numberOfLines=0;l.text=s;l.textColor=color
        l.font=UIFontMetrics(forTextStyle:.body).scaledFont(for:.systemFont(ofSize:size,weight:weight),maximumPointSize:size*1.45)
        l.adjustsFontForContentSizeCategory=true
        return l
    }
    @discardableResult func note(_ s:String)->UILabel {
        let l=text(s,15,subtle,.regular)
        stack.addArrangedSubview(l)
        return l
    }
    func heading(_ s:String) {
        let l=text(s.uppercased(),12,accent,.bold)
        l.accessibilityTraits = .header
        if let last=stack.arrangedSubviews.last {stack.setCustomSpacing(20,after:last)}
        stack.addArrangedSubview(l)
    }
    private func row()->UIStackView {
        let box=UIStackView()
        box.spacing=12;box.alignment = .center
        box.backgroundColor=panel;box.layer.cornerRadius=16;box.layer.cornerCurve = .continuous
        box.isLayoutMarginsRelativeArrangement=true
        box.directionalLayoutMargins=NSDirectionalEdgeInsets(top:11,leading:15,bottom:11,trailing:15)
        stack.addArrangedSubview(box)
        return box
    }
    @discardableResult func button(_ title:String,_ icon:String,primary:Bool=false,_ tap:@escaping ()->Void)->UIButton {
        let b=UIButton(type:.system)
        var style=UIButton.Configuration.filled()
        style.title=title
        style.image=UIImage(systemName:icon);style.imagePadding=11
        style.baseBackgroundColor=primary ? accent : panel
        style.baseForegroundColor=primary ? base : .white
        style.background.cornerRadius=16;style.cornerStyle = .fixed
        style.contentInsets=NSDirectionalEdgeInsets(top:14,leading:16,bottom:14,trailing:16)
        style.titleLineBreakMode = .byWordWrapping
        b.configuration=style
        b.contentHorizontalAlignment = .leading
        b.heightAnchor.constraint(greaterThanOrEqualToConstant:52).isActive=true
        b.addAction(UIAction{ _ in tap() },for:.touchUpInside)
        stack.addArrangedSubview(b)
        return b
    }
    @discardableResult func toggle(_ title:String,_ value:Bool,_ change:@escaping(Bool)->Void)->UISwitch {
        let box=row()
        let t=UISwitch();t.isOn=value;t.accessibilityLabel=title
        t.onTintColor=UIColor(red:0.08,green:0.62,blue:0.45,alpha:1)
        t.addAction(UIAction{[weak t] _ in if let t {change(t.isOn)}},for:.valueChanged)
        box.addArrangedSubview(text(title,16,.white,.medium));box.addArrangedSubview(t)
        return t
    }
    func choose(_ names:[String],_ current:Int,_ change:@escaping(Int)->Void) {
        let group=UIStackView()
        group.spacing=5
        group.distribution = .fillEqually
        for (i,name) in names.enumerated(){
            let b=UIButton(type:.custom)
            b.titleLabel?.font = .systemFont(ofSize:15,weight:.semibold)
            b.titleLabel?.adjustsFontSizeToFitWidth=true;b.titleLabel?.minimumScaleFactor=0.7
            b.setTitle(name,for:.normal)
            b.layer.cornerRadius=14;b.layer.cornerCurve = .continuous
            b.setTitleColor(.white,for:.normal)
            b.setTitleColor(base,for:.selected)
            b.isSelected=i==current
            b.backgroundColor=b.isSelected ? accent : panel
            b.tintColor = .clear
            b.addAction(UIAction{[weak group,weak self] _ in
                guard let self,let group else{return}
                for (j,view) in group.arrangedSubviews.enumerated(){
                    guard let item=view as? UIButton else{continue}
                    item.isSelected=j==i
                    item.backgroundColor=item.isSelected ? self.accent : self.panel
                }
                change(i)
            },for:.touchUpInside)
            group.addArrangedSubview(b)
        }
        group.heightAnchor.constraint(equalToConstant:46).isActive=true
        stack.addArrangedSubview(group)
    }
    func gain(_ value:Double,_ change:@escaping(Double)->Void) {
        let box=row()
        let l=text(String(format:"%.2f×",value),16,.white,.bold)
        l.font = .monospacedDigitSystemFont(ofSize:16,weight:.bold)
        l.widthAnchor.constraint(equalToConstant:62).isActive=true
        let slider=UISlider()
        slider.accessibilityLabel="Sensitivity"
        slider.minimumValue=0.5;slider.maximumValue=3;slider.value=Float(value)
        slider.minimumTrackTintColor=accent
        slider.addAction(UIAction{[weak slider,weak l] _ in
            guard let slider else{return}
            let v=Double((slider.value*20).rounded())/20
            l?.text=String(format:"%.2f×",v)
            slider.accessibilityValue=l?.text;change(v)
        },for:.valueChanged)
        box.addArrangedSubview(slider);box.addArrangedSubview(l)
    }
    func progress(_ linked:Bool,_ searching:Bool) {
        for (i,s) in ["Open Link on Windows","Connect this iPhone","Enable controls on PC"].enumerated() {
            let active=linked ? 2 : searching ? 1 : 0
            let l=text((i<active ? "✓    " : "0\(i+1)   ")+s,17,i<=active ? accent : subtle,.semibold)
            stack.addArrangedSubview(l)
        }
    }
}
