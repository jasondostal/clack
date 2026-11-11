import UIKit

/// One key on the accessory row, drawn as a keycap.
///
/// The control fills its whole slot (the touch target); the cap is inset in it. The
/// cap stands `Elevation.keyTravel` above a darker lip (its side wall). Pressed, the cap
/// travels down onto the lip and the lip disappears; this happens on touch-down, with
/// no animation, and the release animates back up. Under Reduce Motion the cap doesn't
/// move: it darkens instead.
///
/// Drawn with a few static layers (a gradient face, a lip, an optional LED pip): no
/// shadows, blurs or redraws per press, only a transform and colour swap.
final class KeycapView: UIControl {
    enum Kind {
        case character
        /// esc, ctrl, tab, hide: the darker modifier colourway.
        case modifier
    }

    /// A latching key (ctrl) shows an LED pip: unlit when off, lit when latched; when
    /// locked the pip widens to a bar and the cap stays down.
    enum Latch: Equatable {
        case notLatching
        case off
        case oneShot
        case locked
    }

    let kind: Kind
    var latch: Latch = .notLatching {
        didSet { if latch != oldValue { applyAppearance(animated: true); updateAccessibility() } }
    }
    /// Legend in the accent colour (esc: the contrasting keycap).
    var accentLegend = false {
        didSet { applyAppearance(animated: false) }
    }
    /// Debug screenshots: show the key held down.
    var forcePressed = false {
        didSet { applyAppearance(animated: false) }
    }

    private let palette = Palette.current
    /// The cap's side wall: a short vertical gradient, with a dark contact line under it
    /// so it separates from the plate as well as from the face.
    private let lip = CAGradientLayer()
    private let contact = CALayer()
    private let cap = UIView()
    private let face = CAGradientLayer()
    private let pip = CALayer()
    private let label = UILabel()
    private let image = UIImageView()
    private let legendText: String?

    /// Vertical inset of the cap in the slot; the horizontal gap between caps.
    static let verticalInset: CGFloat = 5
    static let gap: CGFloat = 5

    init(kind: Kind, title: String? = nil, symbol: String? = nil, accessibilityLabel: String) {
        self.kind = kind
        self.legendText = title
        super.init(frame: .zero)
        isExclusiveTouch = false
        layer.addSublayer(contact)
        layer.addSublayer(lip)
        contact.cornerRadius = Radius.key
        cap.isUserInteractionEnabled = false
        cap.layer.addSublayer(face)
        cap.layer.addSublayer(pip)
        addSubview(cap)
        face.cornerRadius = Radius.key
        face.masksToBounds = true
        lip.cornerRadius = Radius.key
        pip.cornerRadius = 1.5
        pip.isHidden = true
        for layer in [lip, contact, face, pip] {
            layer.actions = ["position": NSNull(), "bounds": NSNull(), "colors": NSNull(),
                             "backgroundColor": NSNull(), "hidden": NSNull(), "frame": NSNull()]
        }

        if let title {
            label.text = title
            label.textAlignment = .center
            // Words (esc, ctrl) smaller than single symbols, so both read at the same weight.
            label.font = title.count > 1 ? Typeface.monoUI(13, .semibold) : Typeface.monoUI(18, .medium)
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.7
            cap.addSubview(label)
        }
        if let symbol {
            image.image = UIImage(systemName: symbol,
                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
            image.contentMode = .center
            cap.addSubview(image)
        }

        isAccessibilityElement = true
        self.accessibilityLabel = accessibilityLabel
        accessibilityTraits = [.button, .keyboardKey]
        applyAppearance(animated: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { applyAppearance(animated: !isHighlighted) } }
    }

    private var isDown: Bool { isHighlighted || forcePressed || latch == .locked }

    // MARK: Layout

    /// The cap's rectangle (face plus lip) in the slot.
    private var capRect: CGRect {
        bounds.insetBy(dx: Self.gap / 2, dy: Self.verticalInset)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let rect = capRect
        let travel = Elevation.keyTravel
        let faceRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height - travel)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lip.frame = faceRect.offsetBy(dx: 0, dy: travel)
        contact.frame = lip.frame.offsetBy(dx: 0, dy: 1)
        let transform = cap.transform
        cap.transform = .identity
        cap.frame = faceRect
        cap.transform = transform
        face.frame = cap.bounds
        CATransaction.commit()
        layoutLegend()
    }

    private func layoutLegend() {
        let bounds = cap.bounds
        // Latching keys keep the pip clear above the legend.
        let shift: CGFloat = latch == .notLatching ? 0 : 2.5
        let legendRect = bounds.insetBy(dx: 3, dy: 0).offsetBy(dx: 0, dy: shift)
        label.frame = legendRect
        image.frame = legendRect
        let pipWidth: CGFloat = latch == .locked ? min(20, bounds.width - 12) : 8
        pip.frame = CGRect(x: (bounds.width - pipWidth) / 2, y: 5, width: pipWidth, height: 3)
    }

    // MARK: Appearance

    private func applyAppearance(animated: Bool) {
        let reduceMotion = Motion.reduceMotion
        let latched = latch == .oneShot || latch == .locked
        let down = isDown

        let base: RGB
        let lipColor: UIColor
        if latched {
            base = palette.accent
            lipColor = palette.accent.mixed(with: .black, 0.45)
        } else {
            base = kind == .modifier ? palette.modifierCap : palette.cap
            lipColor = (kind == .modifier ? palette.modifierLip : palette.capLip).uiColor
        }

        let colors: [CGColor]
        if down {
            // In the case: flat, a touch darker, no lit top edge.
            let pressed = base.mixed(with: .black, reduceMotion ? 0.30 : 0.22)
            colors = [pressed.cgColor, pressed.cgColor, base.mixed(with: .black, 0.22).cgColor]
        } else {
            colors = [base.mixed(with: palette.capHighlight.uiColor, latched ? 0.0 : 0.85).cgColor,
                      base.mixed(with: .white, 0.05).cgColor,
                      base.uiColor.cgColor]
        }
        let legend: UIColor
        if latched {
            legend = palette.onAccent.uiColor
        } else if accentLegend {
            legend = palette.accent.uiColor
        } else {
            legend = palette.capLegend.uiColor
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        face.colors = colors + [down ? colors[2] : base.mixed(with: .black, 0.12).cgColor]
        face.locations = [0, 0.06, 0.9, 1]
        lip.colors = [Self.mix(lipColor, .white, 0.05).cgColor, Self.mix(lipColor, .black, 0.22).cgColor]
        lip.isHidden = down && !reduceMotion
        contact.backgroundColor = UIColor.black.withAlphaComponent(0.55).cgColor
        contact.isHidden = lip.isHidden
        pip.isHidden = latch == .notLatching
        pip.backgroundColor = latched ? palette.onAccent.cgColor : base.mixed(with: .black, 0.35).cgColor
        CATransaction.commit()
        label.textColor = legend
        image.tintColor = legend
        layoutLegend()

        let transform = down && !reduceMotion ? CGAffineTransform(translationX: 0, y: Elevation.keyTravel) : .identity
        if animated && !down && !reduceMotion {
            UIView.animate(withDuration: Motion.release, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.cap.transform = transform
            }
        } else {
            UIView.performWithoutAnimation { cap.transform = transform }
        }
    }

    private func updateAccessibility() {
        switch latch {
        case .notLatching: accessibilityValue = nil
        case .off: accessibilityValue = "off"
        case .oneShot: accessibilityValue = "on for the next key"
        case .locked: accessibilityValue = "locked on"
        }
        if latch == .oneShot || latch == .locked {
            accessibilityTraits.insert(.selected)
        } else {
            accessibilityTraits.remove(.selected)
        }
    }

    private static func mix(_ a: UIColor, _ b: UIColor, _ t: CGFloat) -> UIColor {
        var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        a.getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
        b.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        return UIColor(red: ar + (br - ar) * t, green: ag + (bg - ag) * t, blue: ab + (bb - ab) * t, alpha: 1)
    }

    /// The legend text, for debug lookups.
    var legend: String? { legendText ?? accessibilityLabel }
}

extension RGB {
    /// This colour moved `amount` (0...1) of the way towards `other`.
    func mixed(with other: UIColor, _ amount: CGFloat) -> UIColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        other.getRed(&r, green: &g, blue: &b, alpha: &a)
        let t = max(0, min(1, amount))
        return UIColor(red: CGFloat(red) + (r - CGFloat(red)) * t,
                       green: CGFloat(green) + (g - CGFloat(green)) * t,
                       blue: CGFloat(blue) + (b - CGFloat(blue)) * t, alpha: 1)
    }
}
