import 'package:flutter_test/flutter_test.dart';

import 'package:dsm_helper/video/device_codec.dart';
import 'package:dsm_helper/video/media_server_client.dart';

void main() {
  group('设备解码能力 - 编码到 mime 映射', () {
    test('H.264 / AVC 映射到 video/avc', () {
      expect(DeviceCodecSupport.mimeFor('h264'), 'video/avc');
      expect(DeviceCodecSupport.mimeFor('avc'), 'video/avc');
    });

    test('HEVC 映射到 video/hevc', () {
      expect(DeviceCodecSupport.mimeFor('hevc'), 'video/hevc');
      expect(DeviceCodecSupport.mimeFor('h265'), 'video/hevc');
    });

    test('AV1 / VP9 映射到各自 mime', () {
      expect(DeviceCodecSupport.mimeFor('av1'), 'video/av01');
      expect(DeviceCodecSupport.mimeFor('vp9'), 'video/x-vnd.on2.vp9');
    });

    test('10bit 或 HDR 的 HEVC/VP9 标记为需要转码的 -10bit 变体', () {
      expect(DeviceCodecSupport.mimeFor('hevc', bitDepth: 10), 'video/hevc-10bit');
      expect(DeviceCodecSupport.mimeFor('hevc', videoRange: 'HDR10'), 'video/hevc-10bit');
      expect(DeviceCodecSupport.mimeFor('vp9', bitDepth: 10), 'video/vp9-10bit');
    });

    test('未知编码返回空串', () {
      expect(DeviceCodecSupport.mimeFor('something-else'), '');
    });
  });

  group('转码决策', () {
    test('服务端不支持转码时一律不转码', () async {
      final detail = PlaybackDetail(
        canTranscode: false,
        videoCodec: 'hevc',
        bitDepth: 10,
      );
      expect(await DeviceCodecSupport.needsTranscode(detail), isFalse);
    });

    test('无编码信息时保守当作解不了，交由服务端转码', () async {
      // 拿不到编码信息就无法确认本机能解码，保守走转码；
      // 转码也失败时调用方仍会回退原始流探测，不会误伤能播的视频。
      final detail = PlaybackDetail(canTranscode: true, videoCodec: '');
      expect(await DeviceCodecSupport.canPlayNatively(detail), isFalse);
      expect(await DeviceCodecSupport.needsTranscode(detail), isTrue);
    });
  });
}
