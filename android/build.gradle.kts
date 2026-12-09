allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

// C 盘空间紧张，所有构建产物统一输出到 D 盘。
val newBuildDir: Directory =
    rootProject.layout.projectDirectory.dir("D:/dsm_build")
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
