import SwiftUI
import WidgetKit

struct HermesWatchQuickRecordEntry: TimelineEntry {
    let date: Date
}

struct HermesWatchQuickRecordProvider: TimelineProvider {
    func placeholder(in context: Context) -> HermesWatchQuickRecordEntry {
        HermesWatchQuickRecordEntry(date: .now)
    }

    func getSnapshot(in context: Context, completion: @escaping (HermesWatchQuickRecordEntry) -> Void) {
        completion(HermesWatchQuickRecordEntry(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<HermesWatchQuickRecordEntry>) -> Void) {
        completion(Timeline(entries: [HermesWatchQuickRecordEntry(date: .now)], policy: .never))
    }
}

struct HermesWatchQuickRecordView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    Image(systemName: "mic.fill")
                        .font(.title3.weight(.semibold))
                }
            case .accessoryCorner:
                Image(systemName: "mic.fill")
                    .font(.title3.weight(.semibold))
                    .widgetLabel {
                        Text("Hermex")
                    }
            case .accessoryRectangular:
                HStack(spacing: 8) {
                    ZStack {
                        Circle()
                            .fill(.tint.opacity(0.22))
                            .frame(width: 32, height: 32)
                        Image(systemName: "mic.fill")
                            .font(.body.weight(.semibold))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Hermex")
                            .font(.headline)
                            .lineLimit(1)
                        Text("Voice Note")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            case .accessoryInline:
                Label("Hermex Voice", systemImage: "mic.fill")
            default:
                Image(systemName: "mic.fill")
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
        .widgetURL(WatchRelayProtocol.recordDeepLinkURL)
    }
}

struct HermesWatchQuickRecordWidget: Widget {
    static let kind = "HermesWatchQuickRecord"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: HermesWatchQuickRecordProvider()) { _ in
            HermesWatchQuickRecordView()
        }
        .configurationDisplayName("Voice Note")
        .description("Open straight into hold-to-talk for Hermes.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular, .accessoryInline])
    }
}

@main
struct HermesWatchWidgetBundle: WidgetBundle {
    var body: some Widget {
        HermesWatchQuickRecordWidget()
    }
}
