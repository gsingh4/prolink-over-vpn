import Foundation

/// What the app can ask of the helper.
@objc public protocol HelperRequests {
    /// Starts a bridge that reads its request from `connection` and reports back there.
    func start(_ connection: FileHandle, reply: @escaping (Bool) -> Void)
}

/// Listens to one app of one user, and starts a bridge for each request.
///
/// Checking who connected isn't enough: a program could connect and then turn
/// into the real app with exec. XPC checks the sender of every message.
public final class HelperServer: NSObject, NSXPCListenerDelegate, HelperRequests {
    private let listener: NSXPCListener
    private let user: uid_t
    private let program: URL

    /// `app` is a code signing requirement; see CodeIdentity.
    public init(_ listener: NSXPCListener, user: uid_t, app: String, program: URL) throws {
        try CodeIdentity.check(app) // An invalid one would raise an exception.
        self.listener = listener
        self.user = user
        self.program = program
        super.init()
        listener.setConnectionCodeSigningRequirement(app)
        listener.delegate = self
        listener.resume()
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == user else { return false }
        connection.exportedInterface = NSXPCInterface(with: HelperRequests.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    public func start(_ connection: FileHandle, reply: @escaping (Bool) -> Void) {
        let process = Process()
        process.executableURL = program
        process.arguments = ["answer"]
        process.standardInput = connection
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let started = (try? process.run()) != nil
        try? connection.close() // Or the app's end would stay open after the bridge has gone.
        reply(started)
    }
}
