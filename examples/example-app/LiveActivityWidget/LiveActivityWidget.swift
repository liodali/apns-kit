import ActivityKit
import SwiftUI
import WidgetKit

/// Lock Screen + Dynamic Island presentation for the demo delivery activity.
struct DeliveryLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DeliveryActivityAttributes.self) { context in
            // Lock Screen / banner presentation.
            HStack(spacing: 12) {
                Image(systemName: "shippingbox.fill")
                    .font(.title2)
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.attributes.orderName).font(.headline)
                    Text(context.state.status).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(Int(context.state.progress * 100))%")
                    .font(.title3.monospacedDigit().bold())
            }
            .padding()
            .activityBackgroundTint(Color(.systemBackground))
            .activitySystemActionForegroundColor(Color.blue)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "shippingbox.fill").foregroundStyle(.blue)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("\(Int(context.state.progress * 100))%")
                        .font(.headline.monospacedDigit())
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading) {
                        Text(context.attributes.orderName).font(.headline)
                        ProgressView(value: context.state.progress)
                        Text(context.state.status).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } compactLeading: {
                Image(systemName: "shippingbox.fill").foregroundStyle(.blue)
            } compactTrailing: {
                Text("\(Int(context.state.progress * 100))%").font(.caption.monospacedDigit())
            } minimal: {
                Image(systemName: "shippingbox.fill").foregroundStyle(.blue)
            }
            .keylineTint(Color.blue)
        }
    }
}

@main
struct LiveActivityWidgetBundle: WidgetBundle {
    var body: some Widget {
        DeliveryLiveActivity()
    }
}
