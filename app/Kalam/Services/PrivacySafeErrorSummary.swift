import Foundation

/// Returns the error domain and code for public diagnostics.
func privacySafeErrorSummary(_ error: Error) -> String {
    let nsError = error as NSError
    return "\(nsError.domain)#\(nsError.code)"
}
