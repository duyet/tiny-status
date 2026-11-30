import Foundation

/// Build identity for the TestFlight upload. Marketing stays on the 0.1.x
/// line that release-please already bumps. The upload's CFBundleVersion is a
/// separate integer so App Store Connect will accept another build of the
/// same marketing version.
enum TestFlightBuild {
    /// HTTPS only. Declaring this keeps TestFlight from waiting on the
    /// export-compliance question.
    static let usesNonExemptEncryption = false

    /// True when `version` is a canonical `0.1.<patch>` marketing version.
    static func isPatchLine(_ version: String) -> Bool {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "0", parts[1] == "1" else { return false }
        guard let patch = Int(parts[2]), patch >= 0, String(patch) == parts[2] else { return false }
        return true
    }

    /// Next CFBundleVersion. Greater than every build App Store Connect has
    /// already accepted, and at least `now` (unix seconds) when that is higher.
    static func nextBuildNumber(highestAccepted: Int, now: Int) -> Int {
        let accepted = max(highestAccepted, 0)
        let afterAccepted = accepted == Int.max ? Int.max : accepted + 1
        let stamp = now > 0 ? now : 1
        return max(afterAccepted, stamp)
    }
}
