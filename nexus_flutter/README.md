# Nexus Messenger — Flutter P2P prototype

## Requirements
- Flutter SDK (stable)
- Android Studio / Android SDK

## Run
```bash
flutter pub get
flutter run
```

## Manual-link connection flow
1. Device A taps **Create Invite**, then **Share** (or Copy) and sends the invite link to B.
2. Device B pastes the invite link and taps **Accept Invite**. The app creates an answer link and opens the share sheet.
3. B sends the answer link back to A.
4. A pastes it and taps **Apply Answer**. Wait for the status to show the data channel is open, then chat.

This prototype uses WebRTC DataChannel and a public STUN server. It has no signaling server and no TURN relay. Direct connectivity is not guaranteed on every NAT/firewall/network; links may be large. This is a prototype, not production-ready or end-to-end identity-verified messaging.

## Build an Android APK in GitHub Actions (no local Android Studio)

1. Create a GitHub repository and upload the contents of this project.
2. Open the repository's **Actions** tab.
3. Select **Build Android APK** and click **Run workflow**.
4. When it finishes, open the run and download the `nexus-debug-apk` artifact.
5. Extract the ZIP and install `app-debug.apk` on your Android phone. You may need to allow installing apps from your browser/file manager.

This produces a debug APK for testing, not a Play Store release. The first build may take several minutes.
