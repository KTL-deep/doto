plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val signingEnv = listOf(
    "DOTO_SIGNING_STORE",
    "DOTO_SIGNING_STORE_PASSWORD",
    "DOTO_SIGNING_KEY_ALIAS",
    "DOTO_SIGNING_KEY_PASSWORD"
).associateWith { System.getenv(it) }
val missingSigning = signingEnv.filterValues { it.isNullOrBlank() }.keys.toList()

val checkReleaseSigning = tasks.register("checkReleaseSigning") {
    doLast {
        if (missingSigning.isNotEmpty()) {
            throw GradleException("Missing release signing environment variables: ${missingSigning.joinToString()}")
        }
    }
}

tasks.configureEach {
    if (name in setOf("preReleaseBuild", "packageRelease", "packageReleaseBundle", "signReleaseBundle", "assembleRelease", "bundleRelease")) {
        dependsOn(checkReleaseSigning)
    }
}

android {
    namespace = "com.ktldeep.doto"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.ktldeep.doto"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (missingSigning.isEmpty()) {
            create("release") {
                storeFile = file(signingEnv.getValue("DOTO_SIGNING_STORE")!!)
                storePassword = signingEnv.getValue("DOTO_SIGNING_STORE_PASSWORD")
                keyAlias = signingEnv.getValue("DOTO_SIGNING_KEY_ALIAS")
                keyPassword = signingEnv.getValue("DOTO_SIGNING_KEY_PASSWORD")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.findByName("release")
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
