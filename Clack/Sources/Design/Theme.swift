import SwiftUI

/// The app's theme, observable: picking one in Settings changes it in place, with
/// every SwiftUI view that reads `@Environment(\.palette)` redrawn and nothing
/// dismissed. Saved under `AppSettings.paletteKey`.
///
/// UIKit views (the key row, the terminal) read `Palette.current` when they are
/// built. They only exist inside a session, and the theme can only be changed from
/// Settings (outside a session), so they never hold a stale palette.
@MainActor
final class ThemeStore: ObservableObject {
    @Published private(set) var palette: Palette
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = Palette.named(defaults.string(forKey: AppSettings.paletteKey))
        palette = saved
        Palette.selected = saved
    }

    func select(_ palette: Palette) {
        guard palette != self.palette else { return }
        defaults.set(palette.name, forKey: AppSettings.paletteKey)
        Palette.selected = palette
        self.palette = palette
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
