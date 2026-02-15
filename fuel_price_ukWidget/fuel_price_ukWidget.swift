import WidgetKit
import SwiftUI

private enum WidgetSharedStore {
    static let appGroupID = "group.Z.fuel-price-uk"
    static let payloadKey = "widget.nearbyStationsPayload.v1"
}

private struct WidgetStationSnapshot: Codable, Identifiable {
    let name: String
    let brand: String
    let address: String
    let price: Double
    let distanceMiles: Double

    var id: String { "\(name)|\(price)|\(distanceMiles)" }
}

private struct WidgetNearbyStationsPayload: Codable {
    let generatedAt: Date
    let fuelLabel: String
    let radiusMiles: Double
    let stations: [WidgetStationSnapshot]
}

private struct FuelListEntry: TimelineEntry {
    let date: Date
    let payload: WidgetNearbyStationsPayload
}

private struct FuelListProvider: TimelineProvider {
    func placeholder(in context: Context) -> FuelListEntry {
        FuelListEntry(
            date: Date(),
            payload: WidgetNearbyStationsPayload(
                generatedAt: Date(),
                fuelLabel: "E10",
                radiusMiles: 5,
                stations: [
                    WidgetStationSnapshot(name: "Sample Station", brand: "Fuel Brand", address: "Sample Street", price: 1.489, distanceMiles: 1.2),
                    WidgetStationSnapshot(name: "Budget Fuel", brand: "Local", address: "High Road", price: 1.499, distanceMiles: 2.1)
                ]
            )
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (FuelListEntry) -> Void) {
        completion(currentEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<FuelListEntry>) -> Void) {
        let entry = currentEntry()
        let next = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date().addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(next)))
    }

    private func currentEntry() -> FuelListEntry {
        FuelListEntry(date: Date(), payload: loadPayload())
    }

    private func loadPayload() -> WidgetNearbyStationsPayload {
        guard let defaults = UserDefaults(suiteName: WidgetSharedStore.appGroupID),
              let data = defaults.data(forKey: WidgetSharedStore.payloadKey),
              let payload = try? JSONDecoder().decode(WidgetNearbyStationsPayload.self, from: data) else {
            return WidgetNearbyStationsPayload(generatedAt: Date(), fuelLabel: "Fuel", radiusMiles: 5, stations: [])
        }
        return payload
    }
}

private struct FuelPriceListWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: FuelListEntry

    var body: some View {
        switch family {
        case .accessoryInline:
            inlineView
        case .accessoryCircular:
            circularView
        case .accessoryRectangular:
            rectangularView
        default:
            systemListView
        }
    }

    private var displayStations: [WidgetStationSnapshot] {
        let maxCount: Int
        switch family {
        case .systemSmall:
            maxCount = 3
        case .systemMedium:
            maxCount = 5
        case .systemLarge:
            maxCount = 8
        default:
            maxCount = 5
        }
        return Array(entry.payload.stations.prefix(maxCount))
    }

    private var cheapestStation: WidgetStationSnapshot? {
        entry.payload.stations.first
    }

    private var systemListView: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Cheapest \(entry.payload.fuelLabel)")
                .font(.headline)
            Text("Radius \(entry.payload.radiusMiles, specifier: "%.1f") mi")
                .font(.caption)
                .foregroundStyle(.secondary)

            if entry.payload.stations.isEmpty {
                Spacer(minLength: 0)
                Text("Open the app to refresh nearby stations.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                ForEach(displayStations) { station in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(station.name)
                                .font(.caption)
                                .lineLimit(1)
                            Text("\(station.distanceMiles, specifier: "%.1f") mi")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Text("£\(station.price, specifier: "%.3f")")
                            .font(.caption)
                            .monospacedDigit()
                    }
                }
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }

    private var inlineView: some View {
        Group {
            if let station = cheapestStation {
                Text("\(entry.payload.fuelLabel) £\(station.price, specifier: "%.3f") • \(station.distanceMiles, specifier: "%.1f")mi")
            } else {
                Text("\(entry.payload.fuelLabel) unavailable")
            }
        }
    }

    private var circularView: some View {
        ZStack {
            if let station = cheapestStation {
                VStack(spacing: 1) {
                    Text(entry.payload.fuelLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("£\(station.price, specifier: "%.3f")")
                        .font(.caption2)
                        .monospacedDigit()
                }
            } else {
                Text("--")
                    .font(.caption2)
                    .monospacedDigit()
            }
        }
    }

    private var rectangularView: some View {
        VStack(alignment: .leading, spacing: 2) {
            if entry.payload.stations.isEmpty {
                Text("\(entry.payload.fuelLabel): no data")
                    .font(.caption)
            } else {
                Text("Cheapest \(entry.payload.fuelLabel)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                ForEach(Array(entry.payload.stations.prefix(2))) { station in
                    HStack(spacing: 4) {
                        Text(station.name)
                            .font(.caption)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text("£\(station.price, specifier: "%.3f")")
                            .font(.caption2)
                            .monospacedDigit()
                    }
                }
            }
        }
    }
}

struct FuelPriceListWidget: Widget {
    let kind = "FuelPriceListWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: FuelListProvider()) { entry in
            FuelPriceListWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Fuel Prices Nearby")
        .description("Shows your latest cheapest nearby fuel stations from the app.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryInline, .accessoryCircular, .accessoryRectangular])
    }
}

@main
struct FuelPricesWidgetBundle: WidgetBundle {
    var body: some Widget {
        FuelPriceListWidget()
    }
}
