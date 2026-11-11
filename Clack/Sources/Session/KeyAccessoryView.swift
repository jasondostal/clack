import UIKit

/// The row above the keyboard: esc, sticky ctrl, tab on the left; the symbols the
/// iOS keyboard buries in a horizontally scrolling middle; arrows (auto-repeat)
/// and hide-keyboard on the right.
///
/// Replaces SwiftTerm's `TerminalAccessory`, which has a fixed key set (no ` \ * & $
/// < > { } [ ]), spends phone width on F1-F10, and exposes no way to change keys.
final class KeyAccessoryView: UIInputView, UIInputViewAudioFeedback {
    static let height: CGFloat = 46

    weak var terminal: SessionTerminalView?
    private var controlButton: UIButton!
    private var repeatTimer: Timer?
    private var repeatDelay: DispatchWorkItem?

    var enableInputClicksWhenVisible: Bool { true }

    init(terminal: SessionTerminalView) {
        self.terminal = terminal
        super.init(frame: CGRect(x: 0, y: 0, width: 400, height: Self.height), inputViewStyle: .keyboard)
        autoresizingMask = [.flexibleWidth]
        allowsSelfSizing = true
        backgroundColor = UIColor(white: 0.08, alpha: 1)
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: Self.height)
    }

    /// Mirrors the terminal's sticky-ctrl state onto the ctrl key.
    func setControlActive(_ active: Bool) {
        controlButton.isSelected = active
        controlButton.backgroundColor = active ? Self.accent : Self.modifierBackground
    }

    // MARK: Layout

    private func build() {
        let left = stack([
            key(title: "esc", modifier: true) { [weak self] in self?.terminal?.stickyControl = false; self?.send(KeyMapping.escape) },
            controlKey(),
            key(symbol: "arrow.right.to.line", label: "tab", modifier: true) { [weak self] in self?.terminal?.stickyControl = false; self?.send(KeyMapping.tab) },
        ])

        let symbols = stack(KeyMapping.symbols.map { symbol in
            key(title: symbol) { [weak self] in self?.terminal?.typeFromAccessory(symbol) }
        })
        let scroller = FadingScrollView()
        scroller.showsHorizontalScrollIndicator = false
        scroller.alwaysBounceHorizontal = true
        scroller.delaysContentTouches = false
        scroller.translatesAutoresizingMaskIntoConstraints = false
        scroller.addSubview(symbols)

        let right = stack([
            repeatingKey(symbol: "arrow.left", label: "left") { $0.sendKeyLeft() },
            repeatingKey(symbol: "arrow.down", label: "down") { $0.sendKeyDown() },
            repeatingKey(symbol: "arrow.up", label: "up") { $0.sendKeyUp() },
            repeatingKey(symbol: "arrow.right", label: "right") { $0.sendKeyRight() },
            key(symbol: "keyboard.chevron.compact.down", label: "hide keyboard", modifier: true) { [weak self] in
                _ = self?.terminal?.resignFirstResponder()
            },
        ])

        for view in [left, scroller, right] { addSubview(view) }
        let pad: CGFloat = 4
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: pad),
            left.topAnchor.constraint(equalTo: topAnchor, constant: pad),
            left.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -pad),

            scroller.leadingAnchor.constraint(equalTo: left.trailingAnchor, constant: pad),
            scroller.trailingAnchor.constraint(equalTo: right.leadingAnchor, constant: -pad),
            scroller.topAnchor.constraint(equalTo: topAnchor),
            scroller.bottomAnchor.constraint(equalTo: bottomAnchor),

            symbols.leadingAnchor.constraint(equalTo: scroller.contentLayoutGuide.leadingAnchor),
            symbols.trailingAnchor.constraint(equalTo: scroller.contentLayoutGuide.trailingAnchor),
            symbols.topAnchor.constraint(equalTo: scroller.contentLayoutGuide.topAnchor, constant: pad),
            symbols.bottomAnchor.constraint(equalTo: scroller.contentLayoutGuide.bottomAnchor, constant: -pad),
            symbols.heightAnchor.constraint(equalTo: scroller.frameLayoutGuide.heightAnchor, constant: -2 * pad),

            right.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -pad),
            right.topAnchor.constraint(equalTo: topAnchor, constant: pad),
            right.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -pad),
        ])
        setControlActive(false)
    }

    private func stack(_ views: [UIView]) -> UIStackView {
        let stack = UIStackView(arrangedSubviews: views)
        stack.axis = .horizontal
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    // MARK: Keys

    private static let accent = UIColor(red: 0.40, green: 0.85, blue: 0.56, alpha: 1)
    private static let keyBackground = UIColor(white: 0.24, alpha: 1)
    private static let modifierBackground = UIColor(white: 0.16, alpha: 1)

    private func baseButton(modifier: Bool) -> UIButton {
        let button = UIButton(type: .custom)
        button.backgroundColor = modifier ? Self.modifierBackground : Self.keyBackground
        button.layer.cornerRadius = 6
        button.setTitleColor(.white, for: .normal)
        button.setTitleColor(.black, for: .selected)
        button.titleLabel?.font = .monospacedSystemFont(ofSize: 17, weight: .medium)
        button.tintColor = .white
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: modifier ? 40 : 30).isActive = true
        return button
    }

    private func key(title: String, modifier: Bool = false, action: @escaping () -> Void) -> UIButton {
        let button = baseButton(modifier: modifier)
        button.setTitle(title, for: .normal)
        if modifier { button.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold) }
        button.accessibilityLabel = title
        button.addAction(UIAction { [weak self] _ in self?.click(); action() }, for: .touchUpInside)
        return button
    }

    private func key(symbol: String, label: String, modifier: Bool = false, action: @escaping () -> Void) -> UIButton {
        let button = baseButton(modifier: modifier)
        button.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)), for: .normal)
        button.accessibilityLabel = label
        button.addAction(UIAction { [weak self] _ in self?.click(); action() }, for: .touchUpInside)
        return button
    }

    private func controlKey() -> UIButton {
        let button = key(title: "ctrl", modifier: true) { [weak self] in
            guard let terminal = self?.terminal else { return }
            terminal.stickyControl.toggle()
        }
        button.accessibilityHint = "Sends the next key as a control key"
        controlButton = button
        return button
    }

    /// Arrow keys fire on touch-down and repeat while held, like a hardware key.
    private func repeatingKey(symbol: String, label: String, send: @escaping (SessionTerminalView) -> Void) -> UIButton {
        let button = baseButton(modifier: false)
        button.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)), for: .normal)
        button.accessibilityLabel = label
        button.addAction(UIAction { [weak self] _ in
            guard let self, let terminal = self.terminal else { return }
            self.click()
            terminal.stickyControl = false
            send(terminal)
            self.startRepeat { [weak self] in
                guard let terminal = self?.terminal else { return }
                send(terminal)
            }
        }, for: .touchDown)
        for event: UIControl.Event in [.touchUpInside, .touchUpOutside, .touchCancel] {
            button.addAction(UIAction { [weak self] _ in self?.stopRepeat() }, for: event)
        }
        return button
    }

    private func startRepeat(_ action: @escaping () -> Void) {
        stopRepeat()
        let delay = DispatchWorkItem { [weak self] in
            self?.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { _ in action() }
        }
        repeatDelay = delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: delay)
    }

    private func stopRepeat() {
        repeatDelay?.cancel()
        repeatDelay = nil
        repeatTimer?.invalidate()
        repeatTimer = nil
    }

    private func send(_ bytes: [UInt8]) {
        terminal?.send(bytes)
    }

    private func click() {
        UIDevice.current.playInputClick()
    }
}

/// A horizontal scroller whose edges fade out where there is more to scroll to, so
/// a key cut off at the edge reads as "more this way" instead of a broken layout.
final class FadingScrollView: UIScrollView {
    private let fade = CAGradientLayer()
    static let fadeWidth: CGFloat = 28

    override init(frame: CGRect) {
        super.init(frame: frame)
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        layer.mask = fade
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    // Called on every scroll (the bounds origin moves), so the fade tracks the offset.
    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = bounds
        let width = max(bounds.width, 1)
        let edge = min(Self.fadeWidth / width, 0.3)
        let moreLeft = contentOffset.x > 1
        let moreRight = contentOffset.x + bounds.width < contentSize.width - 1
        let solid = UIColor.black.cgColor, clear = UIColor.clear.cgColor
        fade.colors = [moreLeft ? clear : solid, solid, solid, moreRight ? clear : solid]
        fade.locations = [0, NSNumber(value: Double(edge)), NSNumber(value: Double(1 - edge)), 1]
        CATransaction.commit()
    }
}
