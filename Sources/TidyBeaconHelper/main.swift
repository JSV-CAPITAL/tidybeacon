import CoveCore
import Foundation

// launchd schedules one pass. This executable cannot register or enable itself.
guard Array(CommandLine.arguments.dropFirst()) == ["--background-check"] else { exit(64) }
do {
    try await BackgroundProtection().run()
} catch is CancellationError {
    // The GUI took ownership, the user paused checks or the time budget expired.
} catch {
    exit(1)
}
