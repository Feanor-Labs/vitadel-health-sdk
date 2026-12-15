# VitadelHealth for iOS

VitadelHealth is a Swift package. Add it to your iPhone app, and your app's users can send their Apple Health data to the [Vitadel Data API](https://www.vitadel.com/developers). Vitadel turns that data into sleep, recovery and activity scores that you read through the API.

The package has no screens. It asks Health for access when you tell it to, reads the data and workouts, and uploads them. It keeps uploads in a file queue, so a dropped network or a killed app loses nothing.

## Requirements

- iOS 16 or later, on iPhone
- Xcode 16 or later (Swift 6 toolchain)
- A Vitadel application with a server API key that has the `link:write` scope. Make one at [app.vitadel.com/developers](https://app.vitadel.com/developers); the free Developer plan has 10 test users.
- A server of your own. The server asks Vitadel for a token and hands it to the app. The API key never goes in the app.
- A HealthKit entitlement with Background Delivery, if you want uploads while the app is closed.
- No third-party dependencies. The package uses only Apple frameworks.

## Install

In Xcode, choose **File > Add Package Dependencies**, enter `https://github.com/Feanor-Labs/vitadel-health-sdk`, and add the `VitadelHealth` library to your app target.

In a `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/Feanor-Labs/vitadel-health-sdk", from: "0.1.0"),
],
targets: [
    .target(name: "YourApp", dependencies: [
        .product(name: "VitadelHealth", package: "vitadel-health-sdk"),
    ]),
]
```

Commit your `Package.resolved` file, so local and CI builds use the same release.

## Set up your app

Three changes to the app target. The package cannot make them for you.

1. **HealthKit capability.** In Xcode, open the target, then **Signing & Capabilities**, then **+ Capability**, then **HealthKit**. Check **Background Delivery**. Leave **Clinical Health Records** off.
2. **Usage description.** Add `NSHealthShareUsageDescription` to your Info.plist. Say what your app does with the data in one or two plain sentences. The text shows in the Health permission sheet. App Review reads it.
3. **Background modes.** None. Health wakes your app for background delivery with the HealthKit entitlement alone. Do not add Background Modes you do not use.

The package carries its own `PrivacyInfo.xcprivacy`. It declares health and fitness data, linked to the user, not used for tracking. It uses no required-reason APIs. You still fill in your own App Privacy answers (see App Review notes).

## Connect a user

### 1. Your server mints a token

Your server calls Vitadel with your API key and gets a token for one app user. Each app user needs a Vitadel user id. Vitadel returns it when you create the user (`POST /api/v1/users`).

```bash
curl -X POST "https://app.vitadel.com/api/v1/users/usr_123/sdk-token" \
  -H "Authorization: Bearer vtd_sk_your_server_key"
```

```json
{ "token": "…", "expiresAt": "2027-01-13T18:20:00.000Z" }
```

Send only `token` to the signed-in user's app, over your own authenticated API. It is a refresh token for that one user. Give the app a new one only when the person signs in or `onTokenExpired` asks.

### 2. Your app uses it

```swift
import VitadelHealth

// At launch. Set onTokenExpired. Add the last line if you want background delivery.
VitadelHealth.shared.configure()
VitadelHealth.shared.onTokenExpired = { await myServer.newVitadelToken() }   // returns String?, set this
VitadelHealth.shared.enableBackgroundDelivery()

// After the person signs in:
try await VitadelHealth.shared.connect(token: tokenFromMyServer)
try await VitadelHealth.shared.requestAuthorization()
let result = try await VitadelHealth.shared.sync()
```

What each call does:

| Call | What it does |
| --- | --- |
| `configure(baseURL:logger:)` | Optional. Sends the package's log lines to your logger, or points it at another server. Call it once, before anything else. The default is `https://app.vitadel.com`. |
| `onTokenExpired` | Set it. It is how a lost session comes back. The package calls it when Vitadel no longer knows the session. Return a new token from your server (the same kind you give `connect`), or `nil`. With `nil`, the call that needed a session throws `tokenExpired`. Queued data stays and goes out after a new token arrives. |
| `connect(token:)` | Trades the token for a session at once and stores the session in the Keychain (this device only, readable after first unlock). Call it once after sign-in, not at every launch. Throws `tokenExpired` if Vitadel refuses the token and `noNetwork` if it cannot be reached. Both leave nothing stored, so you can try the same token again. If the token is for a different person than the one connected before, the first person's queue, sync state and read positions are deleted first. |
| `requestAuthorization(_:)` | Shows the Health permission sheet. Pass a set of `HealthDataKind` to read fewer kinds. The default is all of them. iOS shows the sheet once. The person changes the answer later in Settings. |
| `sync()` | Reads Health and uploads it. The first run sends the last 90 days, in several requests of at most 31 days. Later runs send the days since the last sync, never fewer than the last four. Returns a `SyncResult`. |
| `enableBackgroundDelivery()` | Asks Health to wake your app when sleep, heart or activity data changes, and uploads the change. Call it at every launch, for example in `application(_:didFinishLaunchingWithOptions:)` or your `App` initializer. It does nothing until the package is connected. |
| `disconnect()` | Ends the session on Vitadel (best effort), deletes the session, the queue and the sync state from the device, and stops background delivery. Call it when the person signs out. |
| `status` | `isConnected`, `lastSyncAt` (when Vitadel last accepted an upload) and `pendingUploads` (requests waiting in the queue). |

The session renews itself. A session lasts 180 days without use. Each renewal starts the 180 days again, so a session stays alive while the app opens at least twice a year. The package renews when the access token has less than an hour left, or when Vitadel refuses it. Each renewal replaces both tokens, and the package saves the new pair before it uses it. If the session is gone (the app was unused for 180 days, or your server revoked it), the package calls `onTokenExpired`. If you leave it unset, the person has to sign in again.

A small working app is in [`Example/VitadelHealthExampleApp.swift`](Example/VitadelHealthExampleApp.swift).

### Choose what to read

```swift
try await VitadelHealth.shared.requestAuthorization([.sleep, .steps, .heartRateVariability])
```

Ask for what you need. Reading less makes App Review easier. The package reads nothing you did not ask for. `heartRateVariability` and `restingHeartRate` also read sleep, because the package finds the night first and then reads the heart signal from it. The package asks for sleep access in that case, but it only uploads sleep if you chose `.sleep`.

## What the package reads

| Health type | `HealthDataKind` | What Vitadel gets |
| --- | --- | --- |
| Sleep analysis | `.sleep` | Each night's total sleep and its deep, REM and core minutes, sleep efficiency, and every sleep session (night or nap) with start, end and stage seconds. Feeds Vitadel's sleep score. |
| Heart rate variability (SDNN) | `.heartRateVariability` | The median of the night's readings, how many readings and in how many hours, and where they came from. Feeds Vitadel's recovery score. |
| Resting heart rate | `.restingHeartRate` | The night's average, rounded to whole beats a minute. Feeds Vitadel's recovery score. |
| Steps | `.steps` | Daily total. |
| Active energy | `.activeEnergy` | Daily total in kilocalories. |
| Exercise time | `.exerciseMinutes` | Daily total in minutes. |
| VO2 max | `.vo2Max` | Today's latest value. |
| Respiratory rate | `.respiratoryRate` | Daily average, breaths a minute. |
| Blood oxygen | `.bloodOxygen` | Daily average, percent. |
| Sleeping wrist temperature | `.sleepingWristTemperature` | Daily average in degrees Celsius, on the day the night ends. |
| Body mass | `.bodyWeight` | Daily average in kilograms. |
| Body fat percentage | `.bodyFat` | Daily average, percent. |
| Workouts | `.workouts` | Each workout: its id, type (running, walking, hiking, cycling, swimming, strength, hiit, yoga, rowing, elliptical or other), start, time zone, duration, elapsed time, distance, active energy, average and maximum heart rate, and whether it was indoors. It travels in the request of the day it starts in. To measure a workout, the package also reads heart rate, active energy and distance. It sends those only as the workout's numbers. |

Routes, splits, location, heart rate samples outside workouts and clinical records are not read.

A day is a calendar day in the device's time zone. A night belongs to the day it ends on. The upload names the time zone it used.

## Uploads and the queue

- `sync()` reads Health, writes the requests to a queue of files, then sends them oldest first. A file leaves the queue when Vitadel accepts it.
- The queue holds at most one read's requests. A `sync()` that starts with requests still waiting reads back to the oldest waiting day (90 days at most), drops the waiting files, and queues the new read in their place. Ten failed syncs leave the same few files as one. Nothing inside 90 days is lost.
- Sending a request twice is safe. Vitadel stores each day and each sleep session by id and date, so a repeat replaces the same record.
- With no network, `sync()` throws `noNetwork`. The requests stay in the queue and go out on the next `sync()`.
- If Vitadel refuses a request for good (HTTP 400, 413 or 422), the package removes that request from the queue, because sending it again cannot work. It then throws `serverRefused`.
- A reinstall removes the queue. The Keychain keeps the session. The first sync after a reinstall sends the last 90 days again.

## Errors

Every call throws a `VitadelHealthError`.

| Case | When | What to do |
| --- | --- | --- |
| `notConnected` | `sync()` before `connect(token:)`, or after `disconnect()` | Connect. |
| `tokenExpired` | The session is gone and `onTokenExpired` returned `nil` or is not set. Also `connect(token:)` with a token Vitadel refuses. | Get a new token from your server and call `connect(token:)`. |
| `healthDataUnavailable` | Health data does not exist on this device | Hide the feature. |
| `accessNotRequested` | The person has not seen the Health permission sheet | Call `requestAuthorization()`. |
| `noNetwork` | The request did not reach Vitadel | Nothing. The data is queued. Call `sync()` again later. |
| `planFull` | Your Vitadel plan has no room for this user (HTTP 402, `plan_limit_exceeded`) | Upgrade the plan. The data stays queued. |
| `serverRefused(status:code:)` | Vitadel answered with another error. `code` is the `code` field of its answer. | Read the status and code. A 5xx or 429 passes: try again later. |
| `unexpected(String)` | A file write or a Health query failed | Log it. |

Health does not tell an app whether the person allowed reading. If they said no, `sync()` succeeds and sends nothing.

## Background delivery

`enableBackgroundDelivery()` registers a Health observer for sleep, heart rate variability, resting heart rate, active energy, steps, exercise time and workouts, with the `immediate` frequency. When one changes, the package records what changed and waits about 3 seconds for more changes, since one event often brings several. Then it runs one sync for all of them.

Health gives each wake a completion handler, and iOS may suspend the app once the handler runs. So the package holds each handler until that sync ends, and calls it once. A slow sync does not hold it past about 20 seconds. Then the handler runs, and the sync goes on while iOS lets it. If the sync fails because of the network or a server fault, it tries again after 60 seconds while the process lives. Otherwise the queue goes out on the next launch or the next `sync()`.

iOS decides how often to wake your app. Do not rely on a fixed schedule. Also call `sync()` when the app opens.

Types outside that list (VO2 max, respiratory rate, blood oxygen, wrist temperature, weight, body fat) travel with the next sync of any kind.

## Test in the simulator

The simulator's Health app starts empty. To test:

1. Run the app in the simulator and call `requestAuthorization()`. Allow the types.
2. Open the Health app. Choose **Browse**, pick a type such as Steps or Weight, and choose **Add Data**.
3. Return to your app and call `sync()`. `status.lastSyncAt` changes when Vitadel accepts the upload.

The simulator has no Apple Watch, so it makes no sleep stages and no overnight heart rate variability. Test those, and background delivery, on a real iPhone with a watch. The free Developer plan's 10 test users are for this.

## App Review notes

Apple reviews apps that read Health data closely. Prepare these:

- **Purpose string.** Say what the app does with the data. Match what the app does.
- **Ask for what you use.** Pass only the kinds you need to `requestAuthorization`.
- **No advertising.** App Store Review Guideline 5.1.3 bars using Health data for advertising, marketing or data mining that does not improve health management. Your use must fit it.
- **Disclose the sharing.** Your app sends Health data to Vitadel. Say so in your privacy policy. Tell the person before the permission sheet, in your own screen, what leaves the device and why.
- **App Privacy answers.** Declare Health and Fitness data, collected, linked to the user, used for app functionality, not used for tracking. Add other data your app collects.
- **Review notes.** Tell the reviewer where Health access starts in the app and what it does. Name Vitadel as a service provider that stores the data on your behalf.
- **Work without it.** The app must work if the person denies access.
- **Do not store Health data in iCloud**, and do not write false data to Health. The package writes nothing to Health.
- **Entitlement.** Keep the HealthKit capability and Background Delivery on the App ID. A build without them cannot register for background delivery.

The package is not legal advice. Read the current guidelines before you submit.

## Privacy

On the device, the package keeps the session (both tokens) in the Keychain (this device only) and the queue, the sync state and Health query anchors in `Application Support/VitadelHealth`. That folder stays out of device backups. Files stay readable while the phone is locked, after the first unlock, so background delivery works.

To Vitadel, the package sends the upload requests above to `https://app.vitadel.com` over HTTPS. It sends nothing to any other host. It has no analytics.

## License

Apache License 2.0. See [`LICENSE`](LICENSE).
