import Foundation
import VeilScanCore

// Differential-test driver. Mirrors the JSON output of the reference command line.
// Each area registers its subcommands in its own file.

let registries: [[String: CLICommand]] = [
    devCommands, jpegCommands, formatCommands, codecCommands, qrCommands, scanCommands, scanNumericCommands,
    decodeCommands, huntCommands, huntImageCommands, audioCommands, pdfCommands, deepCommands,
]

let arguments = Array(CommandLine.arguments.dropFirst())
guard let name = arguments.first else {
    var names: [String] = []
    for registry in registries { names.append(contentsOf: registry.keys) }
    fail("usage: veilscan-swift <command> [options]\ncommands: " + names.sorted().joined(separator: " "))
}
for registry in registries {
    if let command = registry[name] {
        command(Array(arguments.dropFirst()))
        exit(0)
    }
}
fail("unknown command \(name)")
