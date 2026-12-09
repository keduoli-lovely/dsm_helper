import 'package:flutter/services.dart';

import 'media_server_client.dart';

/// 设备解码能力检测 + 转码决策。
///
/// 模拟器（MuMu / Android Studio AVD）只带 H.264/AAC 软硬解，缺 HEVC（尤其 10bit）、
/// AV1、VP9 等解码器。与其等播放失败再兜底，不如提前用 Android 的 MediaCodecList
/// 判断本机能否解码源视频编码；不能解且服务端支持转码时，直接请求服务端转成 H.264/AAC。
class DeviceCodecSupport {
  static const _channel = MethodChannel('dsm_helper/codec');

  /// mime 查询结果缓存（同一 mime 只问一次原生）。
  static final Map<String, bool> _cache = {};

  /// 查本机是否能解码某个 mime（video/hevc、video/avc 等）。
  /// 查询失败时保守返回 false，让上层走服务端转码，避免黑屏/Source error。
  static Future<bool> canDecode(String mime) async {
    if (mime.isEmpty) return false;
    final cached = _cache[mime];
    if (cached != null) return cached;
    bool result;
    try {
      result = await _channel.invokeMethod<bool>('canDecode', {'mime': mime}) ?? false;
    } on MissingPluginException {
      result = false;
    } catch (_) {
      result = false;
    }
    _cache[mime] = result;
    return result;
  }

  /// 把 Jellyfin / Emby 的 Codec 字段映射到 Android MediaCodec mime。
  /// 返回空串表示未知编码（保守当作需要转码）。
  static String mimeFor(String codec, {int bitDepth = 0, String videoRange = ''}) {
    final c = codec.toLowerCase();
    final range = videoRange.toLowerCase();
    final tenBit = bitDepth > 8 || range.contains('hdr') || range.contains('dovi');
    switch (c) {
      case 'h264':
      case 'avc':
        // 一般设备都支持 H.264 8bit；10bit H.264 极少见，也按 avc 处理。
        return 'video/avc';
      case 'hevc':
      case 'h265':
        if (tenBit) return 'video/hevc-10bit'; // 单独标记，见 _canDecodeMime
        return 'video/hevc';
      case 'av1':
        return 'video/av01';
      case 'vp9':
        if (tenBit) return 'video/vp9-10bit';
        return 'video/x-vnd.on2.vp9';
      case 'mpeg4':
      case 'mp4v':
        return 'video/mp4v-es';
      case 'mpeg2':
        return 'video/mpeg2';
      case 'vc1':
        return 'video/vc1';
      default:
        return '';
    }
  }

  /// 带 10bit 变体的 mime 查询：Android 的 MediaCodecList 对 10bit 仍报同 mime，
  /// 无法区分位深，因此 10bit 直接判定为「需要转码」（模拟器几乎都不支持，
  /// 而真机转码也只是多耗一点服务端 CPU，换来一定能播）。
  static Future<bool> _canDecodeMime(String mime) async {
    if (mime.endsWith('-10bit')) return false;
    return canDecode(mime);
  }

  /// 本机能否直接播放这条视频（不转码）。
  ///
  /// 编码信息缺失（mime 为空）时保守返回 false：拿不到编码就当作解不了，
  /// 让上层优先走服务端转码，转码也失败时调用方仍会回退原始流探测。
  /// 早先这里返回 true，会让服务端明明支持转码的视频直接用原始流去撞解码器，
  /// 结果就是「设备不支持该编码」而转码兜底根本没被触发。
  static Future<bool> canPlayNatively(PlaybackDetail detail) async {
    final mime = mimeFor(
      detail.videoCodec,
      bitDepth: detail.bitDepth,
      videoRange: detail.videoRange,
    );
    if (mime.isEmpty) return false;
    return _canDecodeMime(mime);
  }

  /// 是否需要服务端转码：源编码本机解不了，且服务端支持转码。
  static Future<bool> needsTranscode(PlaybackDetail detail) async {
    if (!detail.canTranscode) return false;
    return !await canPlayNatively(detail);
  }
}
