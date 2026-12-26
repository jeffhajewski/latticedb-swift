import CLattice
import Foundation

/// Error codes returned by the LatticeDB engine.
public enum LatticeErrorCode: Int32, Sendable, Equatable {
    case ok = 0
    case generic = -1
    case io = -2
    case corruption = -3
    case notFound = -4
    case alreadyExists = -5
    case invalidArgument = -6
    case transactionAborted = -7
    case lockTimeout = -8
    case readOnly = -9
    case full = -10
    case versionMismatch = -11
    case checksum = -12
    case outOfMemory = -13
    case unsupported = -14
    case valueTooLarge = -15
    case databaseLocked = -16
    case hasRelationships = -17
    case configMismatch = -18
    case needsNewerWriter = -19
}

/// Diagnostic pipeline stage when a Cypher query fails.
public enum QueryErrorStage: Int32, Sendable, Equatable {
    case none = 0
    case parse = 1
    case semantic = 2
    case plan = 3
    case execution = 4
}

/// Source span location for a Cypher query diagnostic.
public struct QueryErrorLocation: Sendable, Equatable {
    public let line: UInt32
    public let column: UInt32
    public let length: UInt32

    public init(line: UInt32, column: UInt32, length: UInt32) {
        self.line = line
        self.column = column
        self.length = length
    }
}

/// Errors thrown by LatticeDB operations.
public enum LatticeError: Error, Sendable, Equatable, CustomStringConvertible {
    case databaseClosed
    case transactionClosed
    case engine(code: LatticeErrorCode, message: String)
    case changesTrimmed(message: String)
    case query(
        code: LatticeErrorCode,
        stage: QueryErrorStage,
        message: String,
        diagnosticCode: String?,
        location: QueryErrorLocation?
    )

    public var description: String {
        switch self {
        case .databaseClosed:
            return "Database is closed"
        case .transactionClosed:
            return "Transaction is closed"
        case let .engine(code, message):
            return "LatticeError(\(code)): \(message)"
        case let .changesTrimmed(message):
            return "LatticeError(changesTrimmed): \(message)"
        case let .query(_, stage, message, diagnosticCode, location):
            var parts = ["Cypher \(stage) error"]
            if let diag = diagnosticCode, !diag.isEmpty {
                parts.append("[\(diag)]")
            }
            if let loc = location {
                parts.append("at \(loc.line):\(loc.column)")
            }
            return "\(parts.joined(separator: " ")): \(message)"
        }
    }
}

@inline(__always)
func checkLatticeError(_ rc: lattice_error, isChangefeedRead: Bool = false) throws {
    if rc == LATTICE_OK {
        return
    }
    let code = LatticeErrorCode(rawValue: rc.rawValue) ?? .generic
    let msgPtr = lattice_error_message(rc)
    let msg = msgPtr.map { String(cString: $0) } ?? "Lattice error \(rc.rawValue)"
    if isChangefeedRead && code == .notFound {
        throw LatticeError.changesTrimmed(message: msg)
    }
    throw LatticeError.engine(code: code, message: msg)
}
