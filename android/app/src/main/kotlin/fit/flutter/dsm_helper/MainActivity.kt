package fit.flutter.dsm_helper

import android.Manifest
import android.app.AppOpsManager
import android.app.PictureInPictureParams
import android.content.Context
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.media.MediaCodecList
import android.os.Build
import android.util.Rational
import androidx.core.app.NotificationManagerCompat
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : AudioServiceActivity() {
    private val channelName = "dsm_helper/permissions"
    private val codecChannelName = "dsm_helper/codec"
    private val pipChannelName = "dsm_helper/pip"

    /// 画中画通道：进入/退出小窗时原生侧回调 Dart，Dart 据此收起或恢复控件。
    private var pipChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName).setMethodCallHandler { call, result ->
            when (call.method) {
                "requestNotifications" -> requestNotifications(result)
                "cancelPlaybackNotification" -> {
                    // 「关闭播放」后兜底清掉媒体通知。
                    // audio_service 只在 Service.onDestroy 里停前台+取消通知，而服务被
                    // 系统的媒体恢复（media resumption）绑定着不会销毁；再加上停播后
                    // 仍可能有元数据刷新把通知重新贴回来，所以这里再显式取消一次。
                    NotificationManagerCompat.from(this)
                        .cancel(call.argument<Int>("id") ?: 1124)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, codecChannelName).setMethodCallHandler { call, result ->
            when (call.method) {
                // 查询本机是否具备某视频编码的硬件/软件解码能力。
                // 入参 mime 形如 video/hevc、video/avc、video/x-vnd.on2.vp9、video/av01。
                "canDecode" -> {
                    val mime = call.argument<String>("mime") ?: ""
                    result.success(canDecode(mime))
                }
                else -> result.notImplemented()
            }
        }
        pipChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, pipChannelName).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    // 设备是否支持画中画：Android 8.0+ 且系统未禁用该功能。
                    "isSupported" -> result.success(isPipSupported())
                    // 进入画中画，aspectRatio 为视频宽高比（宽/高）。
                    "enter" -> {
                        val ratio = call.argument<Double>("aspectRatio") ?: (16.0 / 9.0)
                        result.success(enterPip(ratio))
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    /// 画中画是否可用：API 26+ 且 AppOps 未禁用。
    private fun isPipSupported(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false
        return try {
            val ops = getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
            val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                ops.unsafeCheckOpNoThrow(
                    AppOpsManager.OPSTR_PICTURE_IN_PICTURE,
                    android.os.Process.myUid(),
                    packageName,
                )
            } else {
                @Suppress("DEPRECATION")
                ops.checkOpNoThrow(
                    AppOpsManager.OPSTR_PICTURE_IN_PICTURE,
                    android.os.Process.myUid(),
                    packageName,
                )
            }
            mode == AppOpsManager.MODE_ALLOWED
        } catch (_: Exception) {
            false
        }
    }

    /// 进入画中画小窗。失败时返回 false，Dart 侧据此提示用户。
    private fun enterPip(aspectRatio: Double): Boolean {
        if (!isPipSupported()) return false
        return try {
            // 小窗比例需落在系统允许范围内（过窄或过扁都会被系统拒绝）。
            val safe = aspectRatio.coerceIn(0.42, 2.39)
            val params = PictureInPictureParams.Builder()
                .setAspectRatio(Rational((safe * 1000).toInt(), 1000))
                .build()
            enterPictureInPictureMode(params)
        } catch (_: Exception) {
            false
        }
    }

    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration,
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        // 小窗里只留视频画面：通知 Dart 收起全部控件；退出小窗时再恢复。
        pipChannel?.invokeMethod("onPipModeChanged", isInPictureInPictureMode)
    }

    /// Android 官方解码器列表里是否有支持该 mime 的解码器（排除只有编码能力的）。
    /// 模拟器通常只带 H.264/AAC，缺 HEVC/AV1/10bit 解码器，据此可提前要求服务端转码。
    private fun canDecode(mime: String): Boolean {
        if (mime.isEmpty()) return false
        try {
            val list = MediaCodecList(MediaCodecList.REGULAR_CODECS)
            for (info in list.codecInfos) {
                if (info.isEncoder) continue
                if (info.supportedTypes.any { it.equals(mime, ignoreCase = true) }) return true
            }
        } catch (_: Exception) {
            // 查询失败时保守返回 false，交由上层走「先探测再转码」的兜底。
        }
        return false
    }

    private fun requestNotifications(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            result.success(true)
            return
        }
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) {
            result.success(true)
            return
        }
        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1001)
        result.success(false)
    }
}
