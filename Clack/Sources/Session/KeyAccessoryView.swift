import UIKit

/// The row above the keyboard, drawn as keycaps: esc, sticky ctrl and tab on the left;
/// the symbols the iOS keyboard buries, in a scrolling strip that rests on whole keys;
/// arrows (auto-repeat) on the right, and hide-keyboard after them unless the session
/// bar has the keyboard key (the default, which gives 44 pt keys in portrait).
///
/// Replaces SwiftTerm's `TerminalAccessory`, which has a fixed key set (no ` \ * & $
/// < > { } [ ]), spends phone width on F1-F10, and exposes no way to change keys.
///
/// Timing: every cap goes down on touch-down. Arrows fire on touch-down and repeat while
/// held. esc, ctrl and tab click (haptic, sound) on touch-down and fire on release
/// inside, like the iOS keyboard underneath. Symbol keys click and fire on release, so
/// a drag that scrolls the strip never types.
final class KeyAccessoryView: UIInputView, UIInputViewAudioFeedback, UIScrollViewDelegate {
    static let height: CGFloat = 48

    weak var terminal: SessionTerminalView?
    /// The hide-keyboard key on the right (false: the session bar has a keyboard key).
    let includesHideKey: Bool
    var fixedKeyCount: Int { 7 + (includesHideKey ? 1 : 0) }
    private let palette = Palette.current

    private var leftKeys: [KeycapView] = []
    private var rightKeys: [KeycapView] = []
    private var symbolKeys: [KeycapView] = []
    private var controlKey: KeycapView!
    private let strip = SymbolStripView()
    private lazy var leftEdge = StripEdgeView(pointsLeft: true, palette: palette)
    private lazy var rightEdge = StripEdgeView(pointsLeft: false, palette: palette)
    private let well = UIView()
    private(set) var layout = KeyRowLayout(slot: 44, visibleSymbols: 0, margin: 0)

    private var keyRepeat = KeyRepeat()
    private var repeatLink: CADisplayLink?
    private var repeatAction: (() -> Void)?

    var enableInputClicksWhenVisible: Bool { true }

    init(terminal: SessionTerminalView, includesHideKey: Bool = false) {
        self.terminal = terminal
        self.includesHideKey = includesHideKey
        super.init(frame: CGRect(x: 0, y: 0, width: 400, height: Self.height), inputViewStyle: .keyboard)
        autoresizingMask = [.flexibleWidth]
        allowsSelfSizing = true
        backgroundColor = palette.plate.uiColor
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: Self.height)
    }

    /// Mirrors the terminal's ctrl latch onto the ctrl key.
    func setControlState(_ state: ControlLatch.State) {
        switch state {
        case .off: controlKey.latch = .off
        case .oneShot: controlKey.latch = .oneShot
        case .locked: controlKey.latch = .locked
        }
    }

    // MARK: Build

    private func build() {
        let esc = fixedKey(title: "esc", label: "escape") { [weak self] in
            self?.terminal?.controlLatch.consumed()
            self?.terminal?.send(KeyMapping.escape)
        }
        esc.accentLegend = true
        controlKey = fixedKey(title: "ctrl", label: "control") { [weak self] in
            self?.terminal?.controlLatch.tap(at: CACurrentMediaTime())
        }
        controlKey.latch = .off
        controlKey.accessibilityHint = "Sends the next key as a control key. Tap twice to lock."
        let tab = fixedKey(symbol: "arrow.right.to.line", label: "tab") { [weak self] in
            self?.terminal?.controlLatch.consumed()
            self?.terminal?.send(KeyMapping.tab)
        }
        leftKeys = [esc, controlKey, tab]

        symbolKeys = KeyMapping.symbols.map { symbol in
            let key = KeycapView(kind: .character, title: symbol, accessibilityLabel: Self.spokenName(symbol))
            key.addAction(UIAction { _ in Haptics.prepare() }, for: .touchDown)
            key.addAction(UIAction { [weak self] _ in
                Haptics.key()
                KeySound.play()
                self?.terminal?.typeFromAccessory(symbol)
            }, for: .touchUpInside)
            return key
        }

        let hide = KeycapView(kind: .modifier, symbol: "keyboard.chevron.compact.down", accessibilityLabel: "hide keyboard")
        hide.addAction(UIAction { _ in Haptics.prepare() }, for: .touchDown)
        hide.addAction(UIAction { [weak self] _ in
            Haptics.key()
            _ = self?.terminal?.resignFirstResponder()
        }, for: .touchUpInside)
        rightKeys = [
            repeatingKey(symbol: "arrow.left", label: "left") { $0.sendKeyLeft() },
            repeatingKey(symbol: "arrow.down", label: "down") { $0.sendKeyDown() },
            repeatingKey(symbol: "arrow.up", label: "up") { $0.sendKeyUp() },
            repeatingKey(symbol: "arrow.right", label: "right") { $0.sendKeyRight() },
        ] + (includesHideKey ? [hide] : [])

        well.backgroundColor = palette.well.uiColor
        well.layer.cornerRadius = Radius.key + 3
        well.layer.borderWidth = 1 / UIScreen.main.scale
        well.layer.borderColor = palette.stroke.mixed(with: .black, 0.35).cgColor
        well.isUserInteractionEnabled = false
        addSubview(well)

        strip.showsHorizontalScrollIndicator = false
        strip.alwaysBounceHorizontal = true
        strip.delaysContentTouches = false
        strip.decelerationRate = .fast
        strip.delegate = self
        strip.isAccessibilityElement = false
        for key in symbolKeys { strip.addSubview(key) }
        addSubview(strip)
        leftEdge.isHidden = true
        addSubview(leftEdge)
        addSubview(rightEdge)
        strip.onEdgesChange = { [weak self] moreLeft, moreRight in
            self?.leftEdge.isHidden = !moreLeft
            self?.rightEdge.isHidden = !moreRight
        }
        for key in leftKeys + rightKeys { addSubview(key) }

        #if DEBUG
        applyDebugState()
        #endif
    }

    /// esc, ctrl, tab: click on touch-down, fire on release inside.
    private func fixedKey(title: String? = nil, symbol: String? = nil, label: String,
                          action: @escaping () -> Void) -> KeycapView {
        let key = KeycapView(kind: .modifier, title: title, symbol: symbol, accessibilityLabel: label)
        key.addAction(UIAction { [weak self, weak key] _ in
            self?.click(latching: key != nil && key === self?.controlKey)
        }, for: .touchDown)
        key.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return key
    }

    /// Arrows fire on touch-down and repeat while held, like a hardware key; a haptic on
    /// the press and once more when repeating starts.
    private func repeatingKey(symbol: String, label: String, send: @escaping (SessionTerminalView) -> Void) -> KeycapView {
        let key = KeycapView(kind: .character, symbol: symbol, accessibilityLabel: label)
        key.addAction(UIAction { [weak self] _ in
            guard let self, let terminal = self.terminal else { return }
            self.click(latching: false)
            terminal.controlLatch.consumed()
            send(terminal)
            self.startRepeat { [weak self] in
                guard let terminal = self?.terminal else { return }
                send(terminal)
            }
        }, for: .touchDown)
        for event: UIControl.Event in [.touchUpInside, .touchUpOutside, .touchCancel] {
            key.addAction(UIAction { [weak self] _ in self?.stopRepeat() }, for: event)
        }
        return key
    }

    private func click(latching: Bool) {
        if latching { Haptics.latch() } else { Haptics.key() }
        KeySound.play()
    }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        let area = bounds.inset(by: UIEdgeInsets(top: 0, left: safeAreaInsets.left, bottom: 0, right: safeAreaInsets.right))
        let newLayout = KeyRowLayout.make(width: area.width, fixedKeys: fixedKeyCount, symbolCount: symbolKeys.count)
        let slot = newLayout.slot
        var x = area.minX + newLayout.margin
        for key in leftKeys {
            key.frame = CGRect(x: x, y: 0, width: slot, height: bounds.height)
            x += slot
        }
        strip.frame = CGRect(x: x, y: 0, width: newLayout.stripWidth, height: bounds.height)
        well.frame = strip.frame.insetBy(dx: 1, dy: 2)
        for (index, key) in symbolKeys.enumerated() {
            key.frame = CGRect(x: CGFloat(index) * slot, y: 0, width: slot, height: bounds.height)
        }
        let edgeWidth: CGFloat = 12
        leftEdge.frame = CGRect(x: well.frame.minX, y: well.frame.minY, width: edgeWidth, height: well.frame.height)
        rightEdge.frame = CGRect(x: well.frame.maxX - edgeWidth, y: well.frame.minY, width: edgeWidth, height: well.frame.height)
        strip.contentSize = CGSize(width: CGFloat(symbolKeys.count) * slot, height: bounds.height)
        x += newLayout.stripWidth
        for key in rightKeys {
            key.frame = CGRect(x: x, y: 0, width: slot, height: bounds.height)
            x += slot
        }
        if newLayout != layout {
            // Keep resting on a whole key after a rotation changed the slot size.
            let keyIndex = layout.slot > 0 ? (strip.contentOffset.x / layout.slot).rounded() : 0
            layout = newLayout
            strip.contentOffset.x = newLayout.restingOffset(proposed: keyIndex * slot, symbolCount: symbolKeys.count)
        }
    }

    // MARK: Strip paging

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        targetContentOffset.pointee.x = layout.restingOffset(proposed: targetContentOffset.pointee.x,
                                                             symbolCount: symbolKeys.count)
    }

    // MARK: Repeat

    private func startRepeat(_ action: @escaping () -> Void) {
        stopRepeat()
        repeatAction = action
        keyRepeat.press(at: CACurrentMediaTime())
        let link = CADisplayLink(target: self, selector: #selector(repeatTick))
        link.add(to: .main, forMode: .common)
        repeatLink = link
    }

    @objc private func repeatTick(_ link: CADisplayLink) {
        let due = keyRepeat.tick(at: CACurrentMediaTime())
        guard due.count > 0 else { return }
        if due.includesFirst { Haptics.repeatStarted() }
        for _ in 0..<due.count { repeatAction?() }
    }

    private func stopRepeat() {
        repeatLink?.invalidate()
        repeatLink = nil
        repeatAction = nil
        keyRepeat.release()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { stopRepeat() }
    }

    // MARK: Accessibility

    override var accessibilityElements: [Any]? {
        get { leftKeys + symbolKeys + rightKeys }
        set {}
    }

    /// What VoiceOver says for a symbol key.
    static func spokenName(_ symbol: String) -> String {
        switch symbol {
        case "|": return "pipe"
        case "/": return "slash"
        case "\\": return "backslash"
        case "~": return "tilde"
        case "-": return "dash"
        case "_": return "underscore"
        case "`": return "backtick"
        case "*": return "asterisk"
        case "&": return "ampersand"
        case "$": return "dollar"
        case "<": return "less than"
        case ">": return "greater than"
        case "{": return "left brace"
        case "}": return "right brace"
        case "[": return "left bracket"
        case "]": return "right bracket"
        case "(": return "left parenthesis"
        case ")": return "right parenthesis"
        case ";": return "semicolon"
        case ":": return "colon"
        case "'": return "apostrophe"
        case "\"": return "quote"
        case "=": return "equals"
        case "#": return "hash"
        case "!": return "exclamation mark"
        case "%": return "percent"
        case "^": return "caret"
        default: return symbol
        }
    }

    // MARK: Debug

    #if DEBUG
    /// Screenshot states: -debugKeyPress <legend>, -debugCtrl oneShot|locked,
    /// -debugStripOffset <keys>.
    private func applyDebugState() {
        if let legend = LaunchOptions.debugKeyPress {
            for key in leftKeys + symbolKeys + rightKeys where key.legend == legend {
                key.forcePressed = true
            }
        }
        if let offset = LaunchOptions.debugStripOffset {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.layoutIfNeeded()
                self.strip.contentOffset.x = self.layout.restingOffset(
                    proposed: CGFloat(offset) * self.layout.slot, symbolCount: self.symbolKeys.count)
            }
        }
    }
    #endif
}

/// The symbol strip's scroller: clips crisply at its edges (no fade, which read as
/// shading on the edge keys) and reports which ends have more keys beyond them, for
/// the chevron tabs. Touches that turn into a drag scroll (and cancel the key under
/// the finger) even when they start on a key.
final class SymbolStripView: UIScrollView {
    /// (more to the left, more to the right), on every change.
    var onEdgesChange: ((Bool, Bool) -> Void)?
    private var lastEdges: (Bool, Bool)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        canCancelContentTouches = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    override func touchesShouldCancel(in view: UIView) -> Bool { true }

    // Called on every scroll (the bounds origin moves).
    override func layoutSubviews() {
        super.layoutSubviews()
        let edges = (contentOffset.x > 1, contentOffset.x + bounds.width < contentSize.width - 1)
        if lastEdges == nil || lastEdges! != edges {
            lastEdges = edges
            onEdgesChange?(edges.0, edges.1)
        }
    }
}

/// A tab over one end of the strip when there are more keys that way: the well's
/// colour with a chevron, cutting the edge key off cleanly, like a key half under a
/// case lip. Not interactive (touches reach the key under it).
final class StripEdgeView: UIView {
    private let chevron = UIImageView()
    private let rule = CALayer()
    let pointsLeft: Bool

    init(pointsLeft: Bool, palette: Palette) {
        self.pointsLeft = pointsLeft
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        backgroundColor = palette.well.uiColor
        layer.cornerRadius = Radius.key + 2
        layer.maskedCorners = pointsLeft ? [.layerMinXMinYCorner, .layerMinXMaxYCorner]
                                         : [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        chevron.image = UIImage(systemName: pointsLeft ? "chevron.compact.left" : "chevron.compact.right",
                                withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .bold))
        chevron.tintColor = palette.capLegend.uiColor.withAlphaComponent(0.6)
        chevron.contentMode = .center
        addSubview(chevron)
        rule.backgroundColor = palette.stroke.mixed(with: .black, 0.2).cgColor
        layer.addSublayer(rule)
        rule.actions = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull()]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        chevron.frame = bounds
        let px = 1 / (window?.screen.scale ?? 3)
        rule.frame = CGRect(x: pointsLeft ? bounds.width - px : 0, y: 3, width: px, height: bounds.height - 6)
    }
}
