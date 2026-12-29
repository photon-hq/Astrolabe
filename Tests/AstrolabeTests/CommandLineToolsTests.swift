import Foundation
import Testing
@testable import Astrolabe

// MARK: - Fixtures

private func v(_ string: String) -> CLTVersion { CLTVersion(string)! }

private func product(_ version: String) -> CLTProduct {
    CLTProduct(label: "Command Line Tools for Xcode-\(version)", version: v(version))
}

private let macOS15Listing = """
    Software Update Tool

    Finding available software
    Software Update found the following new or updated software:
    * Label: Command Line Tools for Xcode-16.3
    \tTitle: Command Line Tools for Xcode, Version: 16.3, Size: 750012KiB, Recommended: YES,
    * Label: Command Line Tools for Xcode-16.4
    \tTitle: Command Line Tools for Xcode, Version: 16.4, Size: 751282KiB, Recommended: YES,
    * Label: macOS Sequoia 15.6-24G84
    \tTitle: macOS Sequoia, Version: 15.6, Size: 5242880KiB, Recommended: YES, Action: restart,
    """

/// Newest first, so v1's "last label" would pick 26.3. Includes a beta.
private let macOS26Listing = """
    Software Update Tool

    Finding available software
    Software Update found the following new or updated software:
    * Label: Command Line Tools for Xcode 26.4-26.4.1
    \tTitle: Command Line Tools for Xcode 26.4, Version: 26.4.1, Size: 920104KiB, Recommended: YES,
    * Label: Command Line Tools beta 2 for Xcode 26.5-26.5
    \tTitle: Command Line Tools beta 2 for Xcode 26.5, Version: 26.5, Size: 931840KiB, Recommended: YES,
    * Label: Command Line Tools for Xcode 26.3-26.3
    \tTitle: Command Line Tools for Xcode 26.3, Version: 26.3, Size: 911360KiB, Recommended: YES,
    """

@Suite(.timeLimit(.minutes(1)))
struct CommandLineToolsTests {
    // MARK: - Listing

    @MainActor
    struct Listing {
        @Test func macOS15ProductsAreReadByLabelAndVersion() {
            #expect(SoftwareUpdateListing.commandLineTools(in: macOS15Listing) == [
                CLTProduct(label: "Command Line Tools for Xcode-16.3", version: v("16.3")),
                CLTProduct(label: "Command Line Tools for Xcode-16.4", version: v("16.4")),
            ])
        }

        @Test func macOS26ProductsAreReadByTheirVersionFieldWithoutBetas() {
            let products = SoftwareUpdateListing.commandLineTools(in: macOS26Listing)
            #expect(products == [
                CLTProduct(label: "Command Line Tools for Xcode 26.4-26.4.1", version: v("26.4.1")),
                CLTProduct(label: "Command Line Tools for Xcode 26.3-26.3", version: v("26.3")),
            ])
            #expect(products.map(\.version).max() == v("26.4.1"))
        }

        @Test func noNewSoftwareListsNothing() {
            let listing = "Software Update Tool\n\nFinding available software\nNo new software available.\n"
            #expect(SoftwareUpdateListing.commandLineTools(in: listing).isEmpty)
        }

        @Test func aLabelWithoutATitleIsSkipped() {
            let listing = """
                * Label: Command Line Tools for Xcode-16.2
                * Label: Command Line Tools for Xcode-16.4
                \tTitle: Command Line Tools for Xcode, Version: 16.4, Size: 751282KiB, Recommended: YES,
                """
            #expect(SoftwareUpdateListing.commandLineTools(in: listing) == [product("16.4")])
        }
    }

    // MARK: - CLTVersion

    struct Versions {
        @Test func everySourceNormalizesToMajorMinorPatch() {
            #expect(v("26.4.1.0.1.1745106510") == v("26.4.1"))
            #expect(v("26.4.1.0.1.1745106510").description == "26.4.1")
            #expect(v("16.4") == v("16.4.0"))
            #expect(v("16.4").description == "16.4.0")
            #expect(v("26").description == "26.0.0")
        }

        @Test func versionsCompareNumerically() {
            #expect(v("26.10") > v("26.9"))
            #expect(v("26.4.1") > v("26.4"))
            #expect(v("27.0") > v("26.99.99"))
        }

        @Test func nonNumericPartsAreRejected() {
            for string in ["", "beta", "26.x", "26..1", "-1.0", "+1.2", "26.4b"] {
                #expect(CLTVersion(string) == nil, "\(string)")
            }
        }

        @Test func itIsCodedAsItsDescription() throws {
            let data = try JSONEncoder().encode(v("26.4.1.0.1.1745106510"))
            #expect(String(decoding: data, as: UTF8.self) == "\"26.4.1\"")
            #expect(try JSONDecoder().decode(CLTVersion.self, from: Data("\"16.4\"".utf8)) == v("16.4.0"))
            #expect(throws: DecodingError.self) {
                try JSONDecoder().decode(CLTVersion.self, from: Data("\"beta\"".utf8))
            }
        }

        @Test func theReceiptVersionIsReadFromPkgutil() {
            let pkgInfo = """
                package-id: com.apple.pkg.CLTools_Executables
                version: 26.4.1.0.1.1745106510
                volume: /
                location: /
                install-time: 1745200000
                """
            #expect(SoftwareUpdateCLT.receiptVersion(in: pkgInfo) == v("26.4.1"))
            #expect(SoftwareUpdateCLT.receiptVersion(in: "package-id: com.apple.pkg.CLTools_Executables\n") == nil)
        }
    }
}
