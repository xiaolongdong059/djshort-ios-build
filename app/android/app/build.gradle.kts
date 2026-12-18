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
        applicationId = "app.coral8757.pisces1195"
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

        // 只打真机架构：x86_64 是电脑模拟器专用，真机根本用不上，纯占体积。
        // 注意：必须 clear() 后再 addAll() —— 之前用 `+=` 是「追加」，
        // Flutter 插件已预填全架构，追加等于没过滤，x86_64 还是进了包。
        // 2026-12-17（T155 续，用户点头）：**只留 arm64-v8a**。
        // `ops/build.ps1` 一直是 `--target-platform android-arm64` ⇒ 包里本来就没有
        // v7a 的 libflutter.so / libapp.so，这 10.3 MB 的 v7a 原生库（mdk/ffmpeg/
        // ass/fvp/c++）是纯陪跑，32 位手机本来也装不上这个包。实测 64.3 → ~54 MB。
        // 回滚 = 把 "armeabi-v7a" 加回这个 list。
        ndk {
            abiFilters.clear()
            abiFilters.addAll(listOf("arm64-v8a"))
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
    // 2026-12-04：**MDK 已回滚成默认排除**。
    //
    // 13:0x 试过「默认打包 + 安卓网盘源走 MdkBackend」：包体 64.7→87.3MB，
    // 结果 MDK 与 mpv 现象完全一致（都只发 `bytes=0-`，都读不到 moov 尾部），
    // 证明问题不在播放内核。回滚以省 22.6MB，详情见
    // `docs/EXEC-剧场改造-20261203.md` 阶段 6。
    //
    // 要在安卓验证 MDK：`MDK_POC=1`。
    //
    // ★ 2026-12-10：**本轮为安卓切 MDK 临时放开，正式策略待定。**
    //
    // 排除逻辑已反转：libmdk / libffmpeg / libass / libfvp / libc++_shared
    // 这五个 .so 默认**进**安卓包（原来 `if (!mdkPoc) excludes += …`，
    // 现在一律不排除）。于是 `MDK_POC` 这个环境变量作废 —— 设不设都进包。
    //
    // 代价（沿用 2026-12-02 的实测口径）：arm64 约 +13.0MB、v7a 约 +9.5MB，
    // 合计 ~22.6MB（1.0.32 → 1.0.33 的 66MB → 86.4MB 就是这一段）。
    // 回滚 = 把下面注释掉的 `excludes` 五条原样贴回 `jniLibs { }` 里，
    // 值一个不改；贴回去后安卓进 MDK 会 UnsatisfiedLinkError（这是预期的）。
    packaging {
        jniLibs {
            // excludes += listOf(
            //     "lib/*/libmdk.so",
            //     "lib/*/libffmpeg.so",
            //     "lib/*/libass.so",
            //     "lib/*/libfvp.so",
            //     "lib/*/libc++_shared.so",
            // )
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
