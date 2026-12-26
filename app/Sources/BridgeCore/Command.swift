import Foundation

public enum Command {
    public struct Failure: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    @discardableResult
    public static func output(_ program: String, _ arguments: [String],
                              environment: [String: String] = [:]) throws -> Data {
        let process = Process(), out = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = errors
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let message = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(message: String(decoding: message, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return data
    }

    static func ifconfig(_ arguments: String...) throws {
        do { try output("/sbin/ifconfig", arguments) } catch {
            throw BridgeError("`ifconfig \(arguments.joined(separator: " "))` failed: \(error.localizedDescription)")
        }
    }
}
