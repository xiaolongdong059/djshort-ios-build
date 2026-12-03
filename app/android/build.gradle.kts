allprojects {
    repositories {
        maven(url = "https://maven.aliyun.com/repository/google")
        maven(url = "https://maven.aliyun.com/repository/public")
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    // 2026-11-26：jni 的 CMake 在中文路径下把「短剧」编码成乱码，
    // 产物链接到 D:\???APP\... 而 AGP 在真实路径找不到 libdartjni.so，
    // 报 "Expected output file ... but there was none"。
    //
    // 只把这一个子项目的输出挪到纯 ASCII 路径。app 保持原路径 ——
    // 否则 ops/build.ps1 里拷 app-release.apk 的路径会失效。
    if (project.name == "jni") {
        project.layout.buildDirectory.set(java.io.File("D:/djbuild/jni"))
    } else {
        val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
        project.layout.buildDirectory.value(newSubprojectBuildDir)
    }
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}

// 2026-11-28：flutter_js 0.8.7 的 Kotlin 编译目标和 AGP 给的 Java target 对不齐，
// 会让 `:flutter_js:compileDebugKotlin` 直接失败（Inconsistent JVM Target
// Compatibility）。app 模块是 17（见 app/build.gradle.kts 的 compileOptions），
// 插件这边就统一到 17，别让它自己挑 11/1.8。
subprojects {
    if (project.name == "flutter_js") {
        // 2026-11-28：release 下报「Java 11 / Kotlin 17 不一致」。
        // 只配 Kotlin 或只在 subprojects 阶段配 Java 都不生效（AGP 之后会覆盖），
        // 所以放进 afterEvaluate，把两边一起钉到 17。
        afterEvaluate {
            // Java 侧被 AGP 钉在 11（compileOptions 由插件自己声明，改不动），
            // 2026-11-30 修正：AGP 现在把 Java 侧钉在 17（报错变为 Java17/Kotlin11），// 跟着升到 17 对齐。
            // 2026-12-01：Java 侧的目标**按变体不同**——
            //   debug   → Java 17（要 17 对齐）
            //   release → Java 11（要 11 对齐）
            // 一刀切成 17 会修好 debug、弄坏 release（反之亦然）。
            // 按任务名里的变体分别钉，两边各随各的。
            tasks.withType<org.jetbrains.kotlin.gradle.tasks.KotlinCompile>()
                .configureEach {
                    compilerOptions.jvmTarget.set(
                        if (name.contains("Release")) {
                            org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_11
                        } else {
                            org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
                        },
                    )
                }
        }
    }
}
