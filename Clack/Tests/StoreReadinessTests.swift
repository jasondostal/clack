import ClackTransport
import XCTest
@testable import Clack

// What App Store review and the licences ask of the bundle: acknowledgements with full
// licence texts, the privacy manifest, purpose strings and the version Settings shows.

final class AcknowledgementsTests: XCTestCase {
    private var all: [Acknowledgement] { Acknowledgements.thirdParty + Acknowledgements.own }

    /// Every licence and NOTICE text an entry points at is in the app bundle.
    func testEveryLicenceTextIsBundled() throws {
        for item in all {
            for file in [item.licenceFile, item.noticeFile].compactMap({ $0 }) {
                let text = try XCTUnwrap(Acknowledgement.read(file), "\(item.name): \(file) is not in the app bundle")
                XCTAssertGreaterThan(text.count, 500, "\(item.name): \(file) looks truncated")
            }
            if item.licence != .cc0 {
                XCTAssertNotNil(item.licenceFile, "\(item.name) needs its licence text")
                XCTAssertNotNil(item.text(), item.name)
            }
        }
    }

    /// The texts are the licences they claim to be.
    func testLicenceTextsMatchTheirNames() throws {
        for item in all {
            guard let file = item.licenceFile, let text = Acknowledgement.read(file) else { continue }
            switch item.licence {
            case .apache2:
                XCTAssertTrue(text.contains("Apache License") && text.contains("Version 2.0"), item.name)
            case .apache2RuntimeException:
                XCTAssertTrue(text.contains("Apache License") && text.contains("Runtime Library Exception"), item.name)
            case .mit:
                XCTAssertTrue(text.contains("Permission is hereby granted, free of charge"), item.name)
            case .ofl:
                XCTAssertTrue(text.contains("SIL OPEN FONT LICENSE Version 1.1"), item.name)
            case .cc0:
                XCTFail("\(item.name): CC0 has nothing to reproduce")
            }
        }
        let swiftTerm = try XCTUnwrap(Acknowledgements.thirdParty.first { $0.name == "SwiftTerm" }?.text())
        XCTAssertTrue(swiftTerm.contains("Miguel de Icaza"))
        // Apache 2.0 section 4(d): the NOTICE files go with the licence.
        let nio = try XCTUnwrap(Acknowledgements.thirdParty.first { $0.name == "SwiftNIO" }?.text())
        XCTAssertTrue(nio.contains("The SwiftNIO Project"))
        XCTAssertTrue(nio.contains("Apache License"))
    }

    /// Every package Clack resolves is acknowledged, or is known not to be in the app.
    func testEveryResolvedPackageIsAccountedFor() throws {
        let resolved = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ClackCore/Package.resolved")
        let data = try Data(contentsOf: resolved)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let pins = try XCTUnwrap(json["pins"] as? [[String: Any]]).compactMap { $0["identity"] as? String }
        XCTAssertFalse(pins.isEmpty)
        let acknowledged = Set(Acknowledgements.thirdParty.compactMap(\.package))
        for pin in pins {
            XCTAssertTrue(acknowledged.contains(pin) || Acknowledgements.notInApp[pin] != nil,
                          "\(pin) is in Package.resolved but neither acknowledged nor listed as not in the app")
        }
        for package in acknowledged {
            XCTAssertTrue(pins.contains(package), "\(package) is acknowledged but no longer resolved")
        }
    }

    /// NOTICE at the repo root names every acknowledged component too.
    func testNoticeFileNamesEveryComponent() throws {
        let notice = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("NOTICE")
        let text = try String(contentsOf: notice, encoding: .utf8)
        for item in Acknowledgements.thirdParty {
            XCTAssertTrue(text.contains(item.name), "NOTICE doesn't mention \(item.name)")
            XCTAssertTrue(text.contains(item.licence.rawValue), "NOTICE doesn't give \(item.name)'s licence")
        }
    }
}

final class BundleForReviewTests: XCTestCase {
    private var info: [String: Any] { Bundle.main.infoDictionary ?? [:] }

    func testPurposeStringsArePresent() {
        for key in ["NSLocalNetworkUsageDescription", "NSFaceIDUsageDescription", "NSPhotoLibraryAddUsageDescription"] {
            let text = info[key] as? String ?? ""
            XCTAssertGreaterThan(text.count, 20, "\(key) is missing or too short to explain anything")
            XCTAssertTrue(text.hasPrefix("Clack"), "\(key) should say what Clack does with it")
        }
    }

    func testPrivacyManifestDeclaresNoTrackingNoCollection() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"),
                                "PrivacyInfo.xcprivacy is not in the app bundle")
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false)
        XCTAssertEqual((plist["NSPrivacyTrackingDomains"] as? [Any])?.count, 0)
        XCTAssertEqual((plist["NSPrivacyCollectedDataTypes"] as? [Any])?.count, 0)
        let accessed = try XCTUnwrap(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        var reasons: [String: [String]] = [:]
        for entry in accessed {
            reasons[entry["NSPrivacyAccessedAPIType"] as? String ?? ""] = entry["NSPrivacyAccessedAPITypeReasons"] as? [String]
        }
        XCTAssertEqual(reasons["NSPrivacyAccessedAPICategoryUserDefaults"], ["CA92.1"])
        XCTAssertEqual(reasons["NSPrivacyAccessedAPICategorySystemBootTime"], ["35F9.1"])
        XCTAssertEqual(reasons["NSPrivacyAccessedAPICategoryFileTimestamp"], ["C617.1", "3B52.1"])
    }

    func testVersionShowsMarketingAndBuild() {
        XCTAssertEqual(AppVersion(marketing: "1.0", build: "1").description, "1.0 (1)")
        XCTAssertEqual(AppVersion(info: ["CFBundleShortVersionString": "1.2", "CFBundleVersion": "7"]),
                       AppVersion(marketing: "1.2", build: "7"))
        XCTAssertEqual(AppVersion(info: [:]).description, "? (?)")
        XCTAssertEqual(AppVersion.current, AppVersion(marketing: "1.2", build: "6"))
    }
}
