import Foundation

enum ConnectionState: Equatable {
    case idle
    case connecting
    case connected
    case failed(String)
}
