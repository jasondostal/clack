import SwiftUI

/// The app's theme, observable: picking one in Settings changes it in place, with
/// every SwiftUI view that reads `@Environment(\.palette)` redrawn and nothing
/// dismissed. Saved under `AppSettings.paletteKey`.
///
/// UIKit views (the key row, the terminal) read `Palette.current` when they are
/// built. They outlive the session screen (open sessions keep their terminal while the
/// hosts screen and Settings are up), so `TerminalHost` rebuilds them in the new
/// colours when its session comes back on screen.
@MainActor
final class ThemeStore: ObservableObject {
    @Published private(set) var palette: Palette
    private let defaults: UserDefaults
    private var observer: NSObjectProtocol?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = Palette.named(defaults.string(forKey: AppSettings.paletteKey))
        palette = saved
        Palette.selected = saved
        // A theme picked on another device arrives through iCloud sync as a defaults
        // write: follow it in place, like a pick in Settings.
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
                                                          object: defaults, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.followSaved() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func followSaved() {
        let saved = Palette.named(defaults.string(forKey: AppSettings.paletteKey))
        guard saved != palette else { return }
        Palette.selected = saved
        palette = saved
    }

    func select(_ palette: Palette) {
        guard palette != self.palette else { return }
        Palette.selected = palette
        self.palette = palette
        // Saved last: the defaults notification then finds the palette already in place.
        defaults.set(palette.name, forKey: AppSettings.paletteKey)
    }
}

private struct PaletteKey: EnvironmentKey {
    static var defaultValue: Palette { Palette.current }
}

extension EnvironmentValues {
    /// The theme's colours. Views read this (not `Palette.current`) so that a theme
    /// change redraws them.
    var palette: Palette {
        get { self[PaletteKey.self] }
        set { self[PaletteKey.self] = newValue }
    }
}
