import Foundation
import ClackMosh
import ClackSSH

// What the carriers offer beyond `TerminalTransport`, in the app's own terms, so the
// terminal screen never names a carrier.

extension MoshTransport: PredictiveTransport, RoamingTransport {
    func predictionUpdates() -> AsyncStream<EchoPrediction> {
        let source = predictions
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                for await overlay in source { continuation.yield(EchoPrediction(overlay)) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func setPredictionMode(_ mode: PredictionMode) async {
        await setPredictionDisplay(PredictionDisplay(mode))
    }
}

extension EchoPrediction {
    init(_ overlay: PredictionOverlay) {
        self.init(cells: overlay.cells.map {
                      Cell(row: $0.row, col: $0.col, text: $0.text, flagged: $0.flagged,
                           styleFrom: $0.styleFrom.map { Position(row: $0.row, col: $0.col) })
                  },
                  cursor: overlay.cursor.map { Position(row: $0.row, col: $0.col) },
                  afterOutput: overlay.afterOutput,
                  afterResizes: overlay.afterResizes)
    }
}

extension PredictionDisplay {
    init(_ mode: PredictionMode) {
        switch mode {
        case .adaptive: self = .adaptive
        case .always: self = .always
        case .never: self = .never
        }
    }
}

/// The environment an SSH session starts with. iOS apps have no LANG/LC_* of their own,
/// so ClackSSH's default (this process's locale variables) would send none and the
/// remote shell would fall back to the POSIX locale (no UTF-8).
enum SessionLocale {
    static let fallback = "en_US.UTF-8"

    /// `language_REGION.UTF-8` from the device's language and region, else en_US.UTF-8.
    static func lang(locale: Locale = .current) -> String {
        lang(languageCode: locale.language.languageCode?.identifier, regionCode: locale.region?.identifier)
    }

    static func lang(languageCode: String?, regionCode: String?) -> String {
        guard let language = languageCode?.lowercased(), (2...3).contains(language.count),
              language.allSatisfy({ $0.isASCII && $0.isLetter }),
              let region = regionCode?.uppercased(), region.count == 2,
              region.allSatisfy({ $0.isASCII && $0.isLetter })
        else { return fallback }
        return "\(language)_\(region).UTF-8"
    }

    static func sshOptions(locale: Locale = .current) -> SSHOptions {
        SSHOptions(environment: ["LANG": lang(locale: locale)])
    }
}
