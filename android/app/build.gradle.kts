import java.util.Properties
import java.io.FileInputStream

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

val releaseBuildRequested = gradle.startParameter.taskNames.any {
    it.contains("release", ignoreCase = true)
}

fun requireReleaseSigningProperty(name: String): String {
    return keystoreProperties[name] as? String
        ?: error(
            "Release signing requires '$name' in android/key.properties. " +
                "Release builds must not fall back to the debug key. See android/SIGNING.md."
        )
}

fun validateReleaseSigningConfig() {
    if (!keystorePropertiesFile.exists()) {
        error(
            "Release signing requires android/key.properties. " +
                "Release builds must not fall back to the debug key. See android/SIGNING.md."
        )
    }
    requireReleaseSigningProperty("storeFile")
    requireReleaseSigningProperty("storePassword")
    requireReleaseSigningProperty("keyAlias")
    requireReleaseSigningProperty("keyPassword")
}

android {
    namespace = "com.mostafaazab.estimation"
    compileSdk = 36
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    buildFeatures {
        resValues = true
    }

    defaultConfig {
        applicationId = "com.mostafaazab.estimation"
        minSdk = flutter.minSdkVersion
        targetSdk = 36
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    flavorDimensions += "environment"
    productFlavors {
        create("dev") {
            dimension = "environment"
            applicationIdSuffix = ".dev"
            versionNameSuffix = "-dev"
            resValue("string", "app_name", "سهرة ورق Dev")
        }
        create("staging") {
            dimension = "environment"
            applicationIdSuffix = ".staging"
            versionNameSuffix = "-staging"
            resValue("string", "app_name", "سهرة ورق Staging")
        }
        create("prod") {
            dimension = "environment"
            resValue("string", "app_name", "سهرة ورق")
        }
    }

    signingConfigs {
        create("release") {
            if (keystorePropertiesFile.exists()) {
                keyAlias = requireReleaseSigningProperty("keyAlias")
                keyPassword = requireReleaseSigningProperty("keyPassword")
                storeFile = file(requireReleaseSigningProperty("storeFile"))
                storePassword = requireReleaseSigningProperty("storePassword")
            }
        }
    }

    buildTypes {
        // Google Sign-In (Credential Manager) matches package + SHA-1. Using
        // the upload key for debug avoids a second OAuth Android client for
        // debug.keystore when key.properties is present. Play Store still
        // needs the Play App Signing SHA-1 registered separately.
        getByName("debug") {
            val releaseSigning = signingConfigs.getByName("release")
            if (keystorePropertiesFile.exists() && releaseSigning.storeFile?.exists() == true) {
                signingConfig = releaseSigning
            }
        }
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            // Keep native symbols as a separate Play Console symbol archive.
            // Never package the unstripped Flutter engine in the release APK;
            // doing so adds roughly 400 MB to a universal build.
            ndk {
                debugSymbolLevel = "SYMBOL_TABLE"
            }
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
            if (releaseBuildRequested) {
                validateReleaseSigningConfig()
            }
            signingConfig = signingConfigs.getByName("release")
        }
    }

    // Sideloaded release APKs are shared directly, so favor transfer size.
    // Android extracts the compressed native libraries during installation.
    packaging {
        jniLibs {
            useLegacyPackaging = true
        }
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
