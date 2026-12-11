import ActivityKit
import Foundation

/// Shared between the app and the Live Activity widget extension. The backend
/// sends `contentState` updates matching this shape (see contract/fixtures.json).
struct DeliveryActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        var status: String
        var progress: Double
    }

    /// Static, non-changing context for the activity.
    var orderName: String
}
