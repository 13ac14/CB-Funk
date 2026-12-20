import java.util.Properties

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Fester Release-Schluessel: android/key.properties (GitHub-Build, aus den
// Secrets erzeugt) oder ../secrets/android-key.properties (lokal). Fehlt beides,
// wird wie bisher mit dem Debug-Schluessel signiert.
val releaseKey = listOf(
    rootProject.file("key.properties"),
    rootProject.file("../secrets/android-key.properties"),
).firstOrNull { it.exists() }?.let { file ->
    Properties().apply { file.inputStream().use { load(it) } }
        .also { it["baseDir"] = file.parentFile.absolutePath }
}

android {
    namespace = "de.cbfunk.cb_funk"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "de.cbfunk.cb_funk"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 24
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    packaging {
        jniLibs {
            pickFirsts += "**/libc++_shared.so"
        }
    }

    signingConfigs {
        if (releaseKey != null) {
            create("release") {
                val store = File(releaseKey.getProperty("storeFile"))
                storeFile = if (store.isAbsolute) store
                    else File(releaseKey.getProperty("baseDir"), store.path)
                storePassword = releaseKey.getProperty("storePassword")
                keyAlias = releaseKey.getProperty("keyAlias")
                keyPassword = releaseKey.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (releaseKey != null) signingConfigs.getByName("release")
                else signingConfigs.getByName("debug")
        }
    }

    // Der Lint-Lauf beim Release-Bau stuerzt mit AGP 9.3 in image_picker_android
    // ab (Fehler im Lint selbst, nicht im Code). Fuer das APK nicht noetig.
    lint {
        checkReleaseBuilds = false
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
