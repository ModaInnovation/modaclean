import AppKit
import ModaDesign

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "scan" {
    runCommandLineScan(arguments)
} else {
    ModaTheme.registerBrandFont()
    let application = NSApplication.shared
    let controller = MainActor.assumeIsolated { AppController() }
    application.delegate = controller
    application.run()
}
