import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Plain descriptions of network problems, which Foundation only provides on Apple systems.
package enum ErrorText {
    package static func describe(_ error: any Error) -> String {
        guard let code = (error as? URLError)?.code else { return error.localizedDescription }
        return switch code {
        case .notConnectedToInternet, .networkConnectionLost, .dnsLookupFailed: "The network connection was lost."
        case .cannotFindHost: "The server could not be found."
        case .cannotConnectToHost: "The server could not be reached."
        case .timedOut: "The server took too long to answer."
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot: "A secure connection to the server was not possible."
        case .badServerResponse, .cannotParseResponse: "The server sent an unexpected answer."
        default: "The network request failed (\(code.rawValue))."
        }
    }
}
