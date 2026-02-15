# UK Fuel Prices (iOS + Widget)

An iOS SwiftUI app that fetches UK forecourt fuel data, finds the cheapest nearby stations for a selected fuel type, and shares results with a WidgetKit extension.

## What this project does

- Fetches the latest fuel/forecourt dataset from the UK Fuel Finder service.
- Parses CSV data into station models (supports both long and wide CSV formats).
- Uses device location to filter stations by configurable search radius.
- Sorts nearby results by lowest price, then shortest distance.
- Displays the top 5 nearby stations in-app.
- Publishes the latest nearby results to a home/lock screen widget via App Group shared storage.

## Features

### App (`fuel_price_uk`)

- Radius slider (`1.0` to `30.0` miles).
- Fuel type picker based on available columns in the downloaded dataset.
- Manual refresh button.
- Location-aware nearby station ranking.

### Widget (`fuel_price_ukWidget`)

- Small/medium/large system widget support.
- Accessory inline/circular/rectangular support.
- Timeline refresh every ~15 minutes.
- Shared data payload from the main app.

### Data loading

- Primary CSV URL discovery from Fuel Finder guidance page.
- Fallback flow for dynamic CSV generation endpoint when page link is placeholder (`#`).
- Decryption of generated URL response (AES + PKCS7 via `CommonCrypto`).
- CSV parser that handles quoted fields and escaped quotes.

## Project structure

```text
fuel_price_uk/
├── fuel_price_uk/
│   ├── ContentView.swift              # Main app UI + service + parser + view model + location service
│   ├── fuel_price_ukApp.swift         # App entry point
│   └── fuel_price_uk.entitlements     # App Group entitlement
├── fuel_price_ukWidget/
│   ├── fuel_price_ukWidget.swift      # Widget timeline/provider/views
│   └── fuel_price_ukWidget.entitlements
├── fuel_price_ukWidget-Info.plist
└── fuel_price_uk.xcodeproj
```

## Tech stack

- Swift 5
- SwiftUI
- WidgetKit
- CoreLocation
- Combine
- Foundation networking (`URLSession`)
- CryptoKit + CommonCrypto

No third-party dependencies are used.

## Requirements

- macOS with Xcode installed.
- iOS SDK matching the project settings.
- Current deployment targets in project settings:
- Main app target: iOS `26.2`
- Widget target: iOS `26.0`

## Data source notes

The app fetches from:

- `https://www.developer.fuel-finder.service.gov.uk/access-latest-fuelprices`
- `https://www.developer.fuel-finder.service.gov.uk/internal-api/download-csv`
- `https://www.fuel-finder.service.gov.uk/internal/v1.0.2/csv/generate-presigned-url`

The app first attempts to extract a direct CSV link from the guidance page. If unavailable, it uses the fallback API flow to obtain a generated URL and decrypts the response payload before downloading the CSV.

## Getting started

1. Open project in Xcode:

```bash
open fuel_price_uk.xcodeproj
```

2. Select scheme:
- `fuel_price_uk` for app development/run.
- `fuel_price_ukWidget` for widget-specific build checks.

3. Select an iOS Simulator destination.

4. Run the app (`Cmd + R`).

5. On first launch, allow Location access (`When In Use`) so nearby filtering works.

## Build from terminal

Build main app + embedded widget:

```bash
xcodebuild \
  -project fuel_price_uk.xcodeproj \
  -scheme fuel_price_uk \
  -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/fuel_price_uk_derived \
  build
```

Build widget scheme directly:

```bash
xcodebuild \
  -project fuel_price_uk.xcodeproj \
  -scheme fuel_price_ukWidget \
  -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/fuel_price_uk_derived \
  build
```

## Testing

### Current automated test status

There are currently no `Unit Tests` or `UI Tests` targets in this project.

Running:

```bash
xcodebuild -project fuel_price_uk.xcodeproj -scheme fuel_price_uk test
```

currently fails with:

`Scheme fuel_price_uk is not currently configured for the test action.`

### What you can run today (CI-friendly checks)

Use build verification as a baseline quality gate:

1. Build `fuel_price_uk` scheme (command above).
2. Build `fuel_price_ukWidget` scheme (command above).

If both pass, code compiles for simulator and app/widget integration is build-valid.

### Manual test checklist

Run this checklist on a simulator/device:

1. App launch and permissions
- Launch app and confirm location permission prompt appears.
- Accept permission and verify coordinates appear under **Location** section.

2. Data refresh
- Tap **Refresh Fuel Data**.
- Confirm loading indicator appears and then list populates.

3. Radius filtering
- Change radius (for example: `2.0`, `5.0`, `15.0` miles).
- Verify station list updates and stays within selected range.

4. Fuel selection
- Change fuel type from picker.
- Verify prices and ordering update accordingly.

5. Sort behavior
- Verify results are sorted by lowest price first.
- For equal prices, verify nearer station appears first.

6. No-location behavior
- Deny location permission (Simulator Settings > Privacy).
- Relaunch app and verify graceful handling (location unavailable/permission required) with no crash.

7. Widget behavior
- Add the widget to simulator home/lock screen.
- Refresh data in app.
- Verify widget content updates (may take a short delay due to timeline policy).

8. Error handling
- Disable network and trigger refresh.
- Verify error message is shown and app remains responsive.

## Shared storage contract (app <-> widget)

- App Group ID: `group.Z.fuel-price-uk`
- Shared `UserDefaults` key: `widget.nearbyStationsPayload.v1`
- Payload includes generation timestamp, selected fuel label, radius, and station snapshots (name, brand, address, price, distance).

## Debugging notes

- In `DEBUG` builds, the fetched CSV is dumped to temporary storage (`fuel_debug_latest.csv`) to help inspect parsing issues.
- Service logs are printed with `[FuelFinderService]` prefix in debug builds.

## Known limitations

- No dedicated automated tests yet.
- Data-fetch flow depends on upstream Fuel Finder HTML/API behavior and may require parser updates if endpoints or markup change.
- Widget refresh timing is controlled by WidgetKit timeline policy and is not instant.

## Recommended next steps

1. Add a unit test target that covers CSV parsing edge cases, price normalization, and coordinate parsing.
2. Extract `FuelFinderService` and parser into standalone files for easier testability and maintainability.
3. Add UI tests for the main happy path (permission + refresh + filter + list rendering).
