plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.heihei.djshort"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.heihei.djshort"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        // 只打真机架构：libmpv 每个 ABI 约 12M，x86_64 是电脑模拟器专用，
        // 真机根本用不上，纯占体积。arm64-v8a + armeabi-v7a 覆盖所有真机。
        // 注意：必须 clear() 后再 addAll() —— 之前用 `+=` 是「追加」，
        // Flutter 插件已预填全架构，追加等于没过滤，x86_64 还是进了包。
        ndk {
            abiFilters.clear()
            abiFilters.addAll(listOf("arm64-v8a", "armeabi-v7a"))
        }
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }

    // 2026-12-02：把 fvp/MDK 的原生库挡在安卓包外（iOS 不受影响）。
    //
    // 背景：`fvp: ^0.40.0` 是 12-01 的 iOS 硬解 POC 引入的，它的 AAR 自带
    // libmdk / libffmpeg / libass / libfvp / libc++_shared，不排就是白塞：
    // 实测 1.0.32 → 1.0.33 包体 66MB → 86.4MB，arm64 13.0MB + v7a 9.5MB。
    // 但安卓侧一行代码都不用 MDK（唯一入口 lib/poc/mdk_poc_page.dart 由
    // `_kMdkPoc` 编译期开关控制，默认不走）。
    //
    // 为什么排了不会崩：
    //   · `FvpPlugin.onAttachedToEngine` 只注册 MethodChannel + ViewFactory，
    //     不碰 native（android/src/main/java/com/mediadevkit/fvp/FvpPlugin.java:43）；
    //   · `static { System.loadLibrary("mdk") }` 外层有 try-catch，
    //     失败只打 `Log.w`，不抛（同文件 165 行）；
    //   · native 只在 `onMethodCall`（CreateRT 等）里用 —— 只有真进 POC 页
    //     点播放才会触发，而安卓默认进不去。
    //
    // 代价：安卓上 POC 页即使被打开也播不了（UnsatisfiedLinkError）。这个 POC
    // 本身就是 IOS-only 验证页，可以接受；真要在安卓上跑 MDK，删掉这一段即可。
    // 2026-12-02：POC 构建开关。
    // `set MDK_POC=1` 时**不排除** MDK 原生库（安卓 MDK 验证包要用）。
    // 正式包不设这个环境变量，20MB 的 libmdk/libffmpeg/libass 一律不进包。
    val mdkPoc = System.getenv("MDK_POC") == "1"
    packaging {
        jniLibs {
            if (!mdkPoc) {
                excludes += listOf(
                    "lib/*/libmdk.so",
                    "lib/*/libffmpeg.so",
                    "lib/*/libass.so",
                    "lib/*/libfvp.so",
                    "lib/*/libc++_shared.so",
                )
            }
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
