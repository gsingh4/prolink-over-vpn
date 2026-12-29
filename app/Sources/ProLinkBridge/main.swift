import AppKit
import BridgeCore
import BridgeKit

let app = NSApplication.shared
let arguments = CommandLine.arguments

if arguments.count == 3, arguments[1] == "--render-gallery" {
    try Gallery.render(to: URL(fileURLWithPath: arguments[2]))
} else if arguments.count == 3, arguments[1] == "--render-icon" {
    try Gallery.renderIcon(to: URL(fileURLWithPath: arguments[2]))
} else {
    guard let program = Bundle.main.url(forAuxiliaryExecutable: "prolink-bridge") else {
        fatalError("prolink-bridge is missing. Build the app with build.sh.")
    }
    let launcher = AdminLauncher(program: program)
    let history = URL.applicationSupportDirectory.appending(path: "com.gsingh4.prolink-bridge/history.json")
    let delegate = AppDelegate(model: AppModel(bridge: Bridge { launcher($0, done: $1) }, history: SetHistory(file: history)))
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
