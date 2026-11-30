plugins {
    id("com.android.application")
}

android {
    namespace = "com.simoens.sidetab"
    compileSdk = 35

    defaultConfig {
        applicationId = "com.simoens.sidetab"
        minSdk = 30          // Android 11: low-latency decoding and per-surface frame rates
        targetSdk = 35
        versionCode = 1
        versionName = "0.3"
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            signingConfig = signingConfigs.getByName("debug")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}
