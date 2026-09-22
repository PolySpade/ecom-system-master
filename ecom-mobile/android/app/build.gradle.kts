plugins {
    id("com.android.application")
    // Declared (apply false) in settings.gradle.kts; the module has to apply
    // it explicitly because android.builtInKotlin=false, and without it the
    // `kotlin { compilerOptions { ... } }` block below fails to resolve.
    id("org.jetbrains.kotlin.android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.ecom.ecom_mobile"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.ecom.ecom_mobile"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        // ffmpeg_kit_flutter_new ships API-24+ native libraries.
        minSdk = maxOf(24, flutter.minSdkVersion)
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

// The `integration_test` dev dependency drags in espresso 3.2.0, which
// predates AGP's namespace requirement: espresso-core and
// espresso-idling-resource both declare `androidx.test.espresso`, and the
// manifest merger rejects that as a duplicate namespace, failing
// `processDebugMainManifest` before any of our code is compiled. Forcing the
// namespaced 3.5+ line resolves the collision; nothing in the app calls
// espresso directly.
configurations.all {
    resolutionStrategy {
        force("androidx.test.espresso:espresso-core:3.5.1")
        force("androidx.test.espresso:espresso-idling-resource:3.5.1")
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
