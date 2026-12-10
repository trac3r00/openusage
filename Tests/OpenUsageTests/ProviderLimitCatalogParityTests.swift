import XCTest
@testable import OpenUsage
import OpenUsageLimits

@MainActor
final class ProviderLimitCatalogParityTests: XCTestCase {
    func testCatalogMatchesEveryProviderKindAndExportedResourceDescriptor() {
        XCTAssertEqual(
            Set(ProviderLimitCatalog.allSpecs.map(\.kind)),
            Set(ProviderKind.allCases.map(\.rawValue))
        )

        for kind in ProviderKind.allCases {
            let spec = ProviderLimitCatalog.spec(for: kind.rawValue)
            XCTAssertNotNil(spec, "Missing ProviderLimitCatalog spec for \(kind.rawValue)")
            XCTAssertEqual(spec?.displayName, kind.displayName, "Display name mismatch for \(kind.rawValue)")
            XCTAssertEqual(spec?.formerName, kind.formerName, "Former name mismatch for \(kind.rawValue)")
            XCTAssertEqual(spec?.defaultAccountName, kind.defaultAccountName, "Default account name mismatch for \(kind.rawValue)")

            let account = Account(kind: kind, label: kind.displayName)
            let expected = account.provider.widgetDescriptors.compactMap { descriptor -> ProviderResourceMapping? in
                guard let limit = descriptor.limitResource else { return nil }
                return ProviderResourceMapping(metricLabel: descriptor.metricLabel, descriptor: limit)
            }
            let actual = ProviderLimitCatalog.resources(for: kind.rawValue, isOrganization: false)
            XCTAssertEqual(actual, expected, "Resource mappings mismatch for \(kind.rawValue)")

            for label in ["", kind.displayName, kind.defaultAccountName, "Work"] {
                let provider = Account(kind: kind, label: label).provider
                XCTAssertEqual(
                    spec?.storedFullName(accountLabel: label),
                    provider.storedFullName,
                    "storedFullName mismatch for \(kind.rawValue) label=\(label)"
                )
            }
            if let former = kind.formerName {
                let legacyLabel = "\(former) Account"
                let provider = Account(kind: kind, label: legacyLabel).provider
                XCTAssertEqual(
                    spec?.storedFullName(accountLabel: legacyLabel),
                    provider.storedFullName,
                    "Legacy storedFullName mismatch for \(kind.rawValue)"
                )
            }
        }

        let copilotOrg = Account(kind: .copilot, label: "acme", organization: "acme").provider
        let expectedOrg = copilotOrg.widgetDescriptors.compactMap { descriptor -> ProviderResourceMapping? in
            guard let limit = descriptor.limitResource else { return nil }
            return ProviderResourceMapping(metricLabel: descriptor.metricLabel, descriptor: limit)
        }
        let actualOrg = ProviderLimitCatalog.resources(for: ProviderKind.copilot.rawValue, isOrganization: true)
        XCTAssertEqual(actualOrg, expectedOrg, "Resource mappings mismatch for Copilot organization")
    }
}
