import Foundation

/// Verifies a file round trip between the app and its extension using random markers.
public struct AppGroupProbe {
    public static let identifier = "group.com.keeppassword.app"

    public enum Status: Equatable {
        case notStarted
        case waitingForExtension
        case confirmed
    }

    public enum ProbeError: Error {
        case unavailable
        case testNotStarted
    }

    private let directory: URL

    public init() throws {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: Self.identifier
        ) else {
            throw ProbeError.unavailable
        }
        self.init(container: container)
    }

    init(container: URL) {
        directory = container.appending(path: "Diagnostics", directoryHint: .isDirectory)
    }

    public func start() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(UUID().uuidString.utf8).write(to: requestURL, options: .atomic)
    }

    public func status() throws -> Status {
        guard let request = try readIfPresent(requestURL) else { return .notStarted }
        return try readIfPresent(responseURL) == request ? .confirmed : .waitingForExtension
    }

    public func acknowledge() throws {
        guard let request = try readIfPresent(requestURL) else {
            throw ProbeError.testNotStarted
        }
        try request.write(to: responseURL, options: .atomic)
    }

    private var requestURL: URL { directory.appending(path: "request") }
    private var responseURL: URL { directory.appending(path: "response") }

    private func readIfPresent(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }
}
