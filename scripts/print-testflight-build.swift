import Foundation

/// Prints the TestFlight CFBundleVersion. Reads MARKETING_VERSION,
/// HIGHEST_ACCEPTED, and NOW from the environment. Exits non-zero when the
/// marketing version leaves the 0.1.x line or encryption would need an
/// export-compliance answer.
@main
enum PrintTestFlightBuild {
    static func main() {
        let env = ProcessInfo.processInfo.environment
        let marketing = env["MARKETING_VERSION"] ?? ""
        guard TestFlightBuild.isPatchLine(marketing) else {
            fputs("marketing version \(marketing) is not on 0.1.x\n", stderr)
            exit(2)
        }
        if TestFlightBuild.usesNonExemptEncryption {
            fputs("non-exempt encryption must stay off for TestFlight\n", stderr)
            exit(3)
        }
        let highest = Int(env["HIGHEST_ACCEPTED"] ?? "0") ?? 0
        let now = Int(env["NOW"] ?? "") ?? Int(Date().timeIntervalSince1970)
        print(TestFlightBuild.nextBuildNumber(highestAccepted: highest, now: now))
    }
}
