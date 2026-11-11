import AudioToolbox
import UIKit

/// The accessory row's key sound.
///
/// With the "Key sound" setting on, Clack's own click (Resources/Sounds/key-click.wav,
/// synthesised by tools/sounds/make_click.py, CC0). Played as a system sound, which the
/// ring/silent switch mutes, with no audio session to set up and low latency.
///
/// With it off (the default), the system keyboard click, as before: it follows
/// Settings > Sounds & Haptics > Keyboard Clicks and the silent switch.
@MainActor
enum KeySound {
    private static let clickID: SystemSoundID? = {
        guard let url = Bundle.main.url(forResource: "key-click", withExtension: "wav") else { return nil }
        var id: SystemSoundID = 0
        guard AudioServicesCreateSystemSoundID(url as CFURL, &id) == kAudioServicesNoError else { return nil }
        return id
    }()

    static func play() {
        if AppSettings.keySound(), let clickID {
            AudioServicesPlaySystemSound(clickID)
        } else {
            UIDevice.current.playInputClick()
        }
    }

    /// Plays Clack's click once (the settings screen's preview), regardless of the setting.
    static func preview() {
        if let clickID { AudioServicesPlaySystemSound(clickID) }
    }
}
