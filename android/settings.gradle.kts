pluginManagement {
    val flutterSdkPath =
        run {
            val properties = java.util.Properties()
            file("local.properties").inputStream().use { properties.load(it) }
            val flutterSdkPath = properties.getProperty("flutter.sdk")
            require(flutterSdkPath != null) { "flutter.sdk not set in local.properties" }
            flutterSdkPath
        }

    val sdk = file(flutterSdkPath)
    val originalPlugin = sdk.resolve("packages/flutter_tools/gradle")
    val sdkVersion = sdk.resolve("bin/cache/flutter.version.json")
    val patch = file("flutter-gradle.patch")
    // Apply the small build-tool fixes only to the SDK release they were verified with.
    val plugin = if (sdkVersion.isFile && sdkVersion.readText().contains("493b58a7f990b9f69491a0116208c713946ece77")) {
        val digest = java.security.MessageDigest.getInstance("SHA-256")
            .digest(patch.readBytes()).joinToString("") { "%02x".format(it) }
        val cache = file(".gradle/trickle-flutter-plugin").apply { mkdirs() }
        val destination = cache.resolve(digest)
        if (!destination.isDirectory) {
            val staging = java.nio.file.Files.createTempDirectory(cache.toPath(), "prepare-").toFile()
            try {
                for (name in listOf("build.gradle.kts", "settings.gradle.kts", "src/main")) {
                    originalPlugin.resolve(name).copyRecursively(staging.resolve(name))
                }
                providers.exec {
                    workingDir(staging)
                    environment("GIT_CEILING_DIRECTORIES", cache.absolutePath)
                    commandLine("git", "apply", "--no-index", "--whitespace=error", patch.absolutePath)
                }.result.get().assertNormalExitValue()
                check(staging.renameTo(destination) || destination.isDirectory)
            } finally {
                staging.deleteRecursively()
            }
        }
        destination
    } else {
        originalPlugin
    }
    includeBuild(plugin.absolutePath) { name = "gradle" }

    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

plugins {
    id("dev.flutter.flutter-plugin-loader") version "1.0.0"
    id("com.android.application") version "9.5.3" apply false
    id("org.jetbrains.kotlin.android") version "2.4.20" apply false
}

include(":app")
