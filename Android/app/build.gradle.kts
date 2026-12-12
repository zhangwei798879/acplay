// ACPlay 安卓版（手机 / 平板 / 电视盒子一个 App）。计划见 docs/ANDROID_PLAN.md
import java.util.Properties

val localProps = Properties().apply {
    rootProject.file("local.properties").takeIf { it.exists() }?.inputStream()?.use { load(it) }
}

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
    id("org.jetbrains.kotlin.plugin.parcelize")
}

android {
    namespace = "com.anyplay"
    // 首页内置背景图和苹果版共用一份（App/Shared/Resources/Backgrounds）
    sourceSets["main"].assets.srcDir("../../App/Shared/Resources/Backgrounds")
    compileSdk = 36
    // 12-11 定：Play 包名 com.zhangwei.acplay（与苹果 com.zhangwei.acplay.ios 同前缀），上传后不能再改
    defaultConfig {
        applicationId = "com.zhangwei.acplay"
        minSdk = 23  // 店里小米电视是 Android 6.0（11-12 实测）
        targetSdk = 36
        versionCode = 1
        versionName = "1.0"
        externalNativeBuild {
            cmake {
                // 和上游安卓版相同的 chiaki 编译选项
                arguments += listOf(
                    "-DCHIAKI_ENABLE_TESTS=OFF",
                    "-DCHIAKI_ENABLE_CLI=OFF",
                    "-DCHIAKI_ENABLE_GUI=OFF",
                    "-DCHIAKI_ENABLE_SETSU=OFF",
                    "-DCHIAKI_ENABLE_ANDROID=ON",
                    "-DCHIAKI_ENABLE_FFMPEG_DECODER=OFF",
                    "-DCHIAKI_ENABLE_PI_DECODER=OFF",
                    "-DCHIAKI_LIB_ENABLE_OPUS=OFF",
                    "-DCHIAKI_LIB_OPENSSL_EXTERNAL_PROJECT=ON",
                    "-DCHIAKI_LIB_JSONC_EXTERNAL_PROJECT=ON",
                    "-DCHIAKI_LIB_MINIUPNPC_EXTERNAL_PROJECT=ON",
                    "-DCHIAKI_ENABLE_STEAM_SHORTCUT=OFF",
                    "-DCHIAKI_ENABLE_STEAMDECK_NATIVE=OFF",
                    "-DANDROID_STL=c++_shared",
                )
                targets += "acplay-jni"
            }
        }
        ndk {
            // 模拟器在 Apple 芯片 Mac 上是 arm64，x86 系列不打包，安装包小一半
            abiFilters += listOf("arm64-v8a", "armeabi-v7a")
        }
    }
    ndkVersion = "27.2.12479018"
    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }
    buildFeatures {
        compose = true
        prefab = true
        buildConfig = true
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions {
        jvmTarget = "17"
    }
    // 正式签名：从 Android/local.properties 读（不进仓库）。店里 TCL 电视会拦调试版安装包（11-12）
    signingConfigs {
        if (localProps.getProperty("acplay.storeFile") != null) create("release") {
            storeFile = file(localProps.getProperty("acplay.storeFile"))
            storePassword = localProps.getProperty("acplay.storePassword")
            keyAlias = localProps.getProperty("acplay.keyAlias")
            keyPassword = localProps.getProperty("acplay.keyPassword")
        }
    }
    buildTypes {
        release {
            signingConfigs.findByName("release")?.let { signingConfig = it }
            isMinifyEnabled = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
        }
    }
}

dependencies {
    val composeBom = platform("androidx.compose:compose-bom:2025.05.01")
    implementation(composeBom)
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.foundation:foundation")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-core")
    implementation("androidx.activity:activity-compose:1.10.1")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.9.0")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.9.0")
    implementation("androidx.core:core-ktx:1.16.0")
    implementation("com.google.oboe:oboe:1.9.3")
    // 扫码添加网关：zxing 扫码界面 + 生成二维码，不依赖谷歌服务（华为等也能用）。
    // minSdk 23 要按它的说明关掉传递依赖、配 core 3.3.0（core 3.4+ 需要 API 24）
    implementation("com.journeyapps:zxing-android-embedded:4.3.0") { isTransitive = false }
    implementation("com.google.zxing:core:3.3.0")
    debugImplementation("androidx.compose.ui:ui-tooling")
}
