import AppKit

let arguments = Array(CommandLine.arguments.dropFirst())
let invokedName = Classifier.baseName(CommandLine.arguments.first ?? "")

if arguments.contains("--dump") {
    Dump.run()
    exit(0)
}

// `pit …` (symlink), a known subcommand, or started from an interactive terminal → CLI / TUI.
let wantsCLI = ["pit", "pitstop"].contains(invokedName)
    || arguments.first.map(CLI.commands.contains) == true
    || (arguments.isEmpty && isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0)

if wantsCLI && !arguments.contains("--app") {
    exit(CLI.run(arguments))
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
