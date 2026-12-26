import Foundation

/// Represents an Objective-C `NSException` caught across the bridging shim.
/// Carries only the static exception name — never `exception.reason` — so
/// sensitive runtime context can never leak into logs or error messages.
struct ObjCExceptionError: Error, LocalizedError, Sendable, Equatable {
    let exceptionName: String

    var errorDescription: String? {
        "Objective-C exception: \(exceptionName)"
    }
}

/// Converts Objective-C `NSException`s (for example from `AVAudioEngine` /
/// VoiceProcessingIO) into recoverable Swift errors.
enum ObjCExceptionBridge {
    static func catching<T>(_ body: () throws -> T) throws -> T {
        var result: Result<T, Error>?
        var caughtExceptionName: NSString?

        let succeeded = KalamTryCatchObjCException({
            do {
                result = .success(try body())
            } catch {
                result = .failure(error)
            }
        }, &caughtExceptionName)

        if !succeeded {
            throw ObjCExceptionError(exceptionName: (caughtExceptionName as String?) ?? "UnknownNSException")
        }
        return try result!.get()
    }

    #if DEBUG
    static func throwTestExceptionForTesting(name: String) {
        KalamThrowTestObjCException(name)
    }
    #endif
}
