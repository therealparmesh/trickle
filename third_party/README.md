# Native Flutter dependencies

trickle uses local copies of these pub releases for Android and iOS compatibility fixes. Each package retains its upstream license.

- [audio_service 0.18.19](https://pub.dev/packages/audio_service/versions/0.18.19)
- [audio_session 0.2.4](https://pub.dev/packages/audio_session/versions/0.2.4)
- [background_downloader 9.5.5](https://pub.dev/packages/background_downloader/versions/9.5.5)
- [flutter_local_notifications 23.0.4](https://pub.dev/packages/flutter_local_notifications/versions/23.0.4)
- [workmanager_android 0.10.9](https://pub.dev/packages/workmanager_android/versions/0.10.9)
- [workmanager_apple 0.9.11](https://pub.dev/packages/workmanager_apple/versions/0.9.11)

The audio service uses trickle’s artwork loader, sends local artwork paths to the system player, ignores late artwork after a selection change and allows retry after native setup fails. The downloader checks the app’s `canReschedule` callback before timed retries and startup recovery so removed transfers and outdated sign-ins cannot be queued again. The other patches update interruption and notification handling, download scheduling and background task completion. Workmanager on Android uses AGP’s built-in Kotlin support. When updating a package, compare it with the linked release and recheck the app’s native builds and tests before removing its override.

The iOS downloader manifest declares the APIs used by trickle’s private audio downloads. The previously unused photo-library declaration is omitted in the package itself.

The Android build applies the small SDK patch in `android/flutter-gradle.patch` to a project-local copy of Flutter 3.50.3’s Gradle plugin. It preserves Kotlin annotation targets, uses Gradle’s project-dependency and property lookup APIs, and injects the execution service into the Flutter build task. A different Flutter SDK revision uses its own unmodified plugin.
