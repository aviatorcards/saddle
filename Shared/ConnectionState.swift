import Foundation

/// What the menu, and the iPhone connection list, show for a connection.
enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case connected
    case syncing
    case error(String)
}
