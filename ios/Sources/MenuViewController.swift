import UIKit

final class MenuViewController: UIViewController {
    private let mode = UISegmentedControl(items: ["SteamVR", "GrassVR"])
    private let ip = UITextField()
    private let status = UILabel()
    private let k1 = UISlider(), k2 = UISlider(), sep = UISlider()
    private let d = UserDefaults.standard

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var prefersStatusBarHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(white: 0.07, alpha: 1)
        let title = UILabel(); title.text = "IVRClone"; title.textColor = .white; title.font = .boldSystemFont(ofSize: 24)
        mode.selectedSegmentIndex = d.integer(forKey: "mode")
        ip.placeholder = "IP ПК, например 192.168.1.50"; ip.text = d.string(forKey: "ip")
        ip.borderStyle = .roundedRect; ip.keyboardType = .numbersAndPunctuation; ip.autocorrectionType = .no
        k1.minimumValue = 0; k1.maximumValue = 0.8; k1.value = d.object(forKey: "k1") as? Float ?? 0.25
        k2.minimumValue = 0; k2.maximumValue = 0.8; k2.value = d.object(forKey: "k2") as? Float ?? 0.15
        sep.minimumValue = -0.3; sep.maximumValue = 0.3; sep.value = d.object(forKey: "sep") as? Float ?? 0
        let go = UIButton(type: .system); go.setTitle("Старт", for: .normal); go.titleLabel?.font = .boldSystemFont(ofSize: 20)
        go.addTarget(self, action: #selector(start), for: .touchUpInside)
        status.textColor = .lightGray; status.font = .systemFont(ofSize: 13); status.numberOfLines = 0
        status.text = "В VR: двойной тап — центровка, тройной тап — выход."
        func row(_ t: String, _ s: UISlider) -> UIStackView {
            let l = UILabel(); l.text = t; l.textColor = .white; l.font = .systemFont(ofSize: 14); l.widthAnchor.constraint(equalToConstant: 150).isActive = true
            let r = UIStackView(arrangedSubviews: [l, s]); r.spacing = 8; return r
        }
        let stack = UIStackView(arrangedSubviews: [title, mode, ip, row("Искажение k1", k1), row("Искажение k2", k2), row("Расстояние линз", sep), go, status])
        stack.axis = .vertical; stack.spacing = 10; stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = UIScrollView(); scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll); scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            scroll.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),
            scroll.topAnchor.constraint(equalTo: view.topAnchor, constant: 12), scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor), stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor), stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor)])
        view.addGestureRecognizer(UITapGestureRecognizer(target: view, action: #selector(UIView.endEditing(_:))))
    }

    @objc private func start() {
        d.set(mode.selectedSegmentIndex, forKey: "mode"); d.set(ip.text, forKey: "ip")
        d.set(k1.value, forKey: "k1"); d.set(k2.value, forKey: "k2"); d.set(sep.value, forKey: "sep")
        if mode.selectedSegmentIndex == 1 { status.text = "GrassVR: будет на этапе 3 (своя среда и трекинг рук)."; return }
        guard let host = ip.text?.trimmingCharacters(in: .whitespaces), !host.isEmpty else { status.text = "Введи IP ПК."; return }
        let vc = StreamViewController(host: host, k1: k1.value, k2: k2.value, sep: sep.value)
        vc.modalPresentationStyle = .fullScreen
        present(vc, animated: false)
    }
}
