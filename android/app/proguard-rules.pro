# R8 缺失类警告：这些是 AndroidX Window 的可选系统扩展类，运行在设备上时由系统提供，
# 不需要打进 APK。抑制警告让 release 构建通过。
-dontwarn androidx.window.extensions.**
-dontwarn androidx.window.sidecar.**
