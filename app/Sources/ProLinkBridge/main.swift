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
    let bridge = Bridge(helper: { Helper().state(current: program) == .ready ? Helper().socket : nil }) { launcher($0, done: $1) }
    let model = AppModel(bridge: bridge, history: SetHistory(file: history))
    model.launcher = launcher
    let delegate = AppDelegate(model: model)
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
