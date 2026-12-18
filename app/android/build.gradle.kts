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
// 会让 `:flutter_js:compileReleaseKotlin` 直接失败（Inconsistent JVM Target
// Compatibility）。app 模块是 17（见 app/build.gradle.kts 的 compileOptions），
// 但 :flutter_js 这个库自己没声明 Java 目标，AGP 给它 11 ⇒ 对齐点必须是 11，不是 17。
// 只影响这一个子工程，app 模块仍是 17。
subprojects {
    if (project.name == "flutter_js") {
        // 历史（别再重复踩）：flutter_js 0.8.7 的 Kotlin 目标前后钉过 11→17→按变体分叉→17，
        // 每一轮都是拿「当时这台机器上 Java 侧显示的值」去对齐，换台机器/换一份 pub-cache 副本就翻面。
        // 2026-12-08 用 Gradle 探针对事实做了实测，结论写下面 afterEvaluate 里。
        afterEvaluate {
            // 只配 Kotlin/+只在 subprojects 阶段配 Java 都不生效（AGP 之后会覆盖），
            // 所以必须放进 afterEvaluate，把两边**都**显式钉住。
            // 2026-12-08 02:5x 探针实测（AGP 9.1.0 / KGP 2.4.0，PUB_CACHE=D:\dev\pub-cache）：
            //   :flutter_js 的 Java 侧 compileOptions = 11 —— **debug/release 都是 11**。
            // 原因：flutter_js 0.8.7 的 android/build.gradle 里根本没有声明 compileOptions，
            // AGP 用默认 11；它自己只写了 kotlinOptions.jvmTarget=1.8。
            // 所以「一律 17」（12-06）和「Release→11 / 其余→17」（12-01）都不对：
            //   前者 release+debug 全挂（Java11/Kotlin17）；后者只救 release、debug 仍挂。
            // 唯一稳定对齐点就是 Java 侧的 11，不分变体。
            // （12-06 当时看到 Java 侧是 17，是因为那台机器用的是另一个被手改过的
            //   pub cache 副本，见 docs/FIX-gradle-jvmtarget-20261208.md 的查证部分。）
            tasks.withType<org.jetbrains.kotlin.gradle.tasks.KotlinCompile>()
                .configureEach {
                    compilerOptions.jvmTarget.set(
                        org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_11,
                    )
                }
            // 同时把 Java 侧显式钉到 11：不依赖插件文件里有没有 compileOptions、
            // 也不依赖 pub-cache 副本被谁改过（否则换台机器又变成 Java17/Kotlin11）。
            tasks.withType<JavaCompile>().configureEach {
                sourceCompatibility = JavaVersion.VERSION_11.toString()
                targetCompatibility = JavaVersion.VERSION_11.toString()
            }
        }
    }
}
