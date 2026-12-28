/// The bridge's errors in Swift.
///
/// ## Public API
/// - `TrideFilamentError` — what `FilamentMetalView.onLoadError` receives, as an enum.

import Foundation

#if canImport(TrideKitFilamentBridge)
import TrideKitFilamentBridge

/// The bridge's errors as a Swift enum instead of a raw `NSError` — e.g. to match the error
/// `FilamentMetalView.onLoadError` receives.
public enum TrideFilamentError: Error, Equatable {
    case bridgeDisposed
    case resourceLoadFailed
    case assetAlreadyLoaded
    case unknown(code: Int, description: String)

    /// Maps the `NSError` the ObjC bridge throws.
    public init(_ error: Error) {
        let nsErr = error as NSError
        guard nsErr.domain == FilamentBridgeErrorDomain else {
            self = .unknown(code: nsErr.code, description: nsErr.localizedDescription)
            return
        }
        switch nsErr.code {
        case Int(FilamentBridgeErrorCode.disposed.rawValue):
            self = .bridgeDisposed
        case Int(FilamentBridgeErrorCode.resourceLoadFailed.rawValue):
            self = .resourceLoadFailed
        case Int(FilamentBridgeErrorCode.assetAlreadyLoaded.rawValue):
            self = .assetAlreadyLoaded
        default:
            self = .unknown(code: nsErr.code, description: nsErr.localizedDescription)
        }
    }
}

#endif  // canImport(TrideKitFilamentBridge): a host without the bridge (macOS) gets TrideCore only
