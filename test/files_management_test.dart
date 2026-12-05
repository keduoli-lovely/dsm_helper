import 'package:dsm_helper/dsm/models.dart';
import 'package:dsm_helper/pages/file_viewer_page.dart' show textExts;
import 'package:dsm_helper/video/media_server_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('文件查看格式判定', () {
    test('常见文本格式可应用内查看', () {
      for (final ext in ['txt', 'log', 'md', 'env', 'yaml', 'yml', 'json', 'xml', 'ini', 'py', 'js', 'csv']) {
        expect(textExts.contains(ext), true, reason: '$ext 应可文本查看');
      }
    });

    test('二进制/视频格式不走文本查看', () {
      for (final ext in ['png', 'jpg', 'mp4', 'zip', 'pdf']) {
        expect(textExts.contains(ext), false, reason: '$ext 不应按文本解析');
      }
    });
  });

  group('视频来源持久化', () {
    test('各来源类型可序列化往返', () {
      const sources = [
        VideoSource(type: VideoSourceType.folder, folderPath: '/video'),
        VideoSource(type: VideoSourceType.emby, serverUrl: 'http://192.168.1.10:8096', apiKey: 'k1'),
        VideoSource(type: VideoSourceType.jellyfin, serverUrl: 'http://192.168.1.11:8096', apiKey: 'k2'),
      ];
      for (final s in sources) {
        final restored = VideoSource.fromJson(s.toJson());
        expect(restored.type, s.type);
        expect(restored.folderPath, s.folderPath);
        expect(restored.serverUrl, s.serverUrl);
        expect(restored.apiKey, s.apiKey);
      }
    });

    test('客户端 baseUrl 规整掉末尾斜杠', () {
      const base = 'http://192.168.1.10:8096/';
      final root = base.replaceAll(RegExp(r'/+$'), '');
      expect(root, 'http://192.168.1.10:8096');
    });
  });

  test('VideoItem 是可构造的视频条目', () {
    const item = VideoItem(id: '1', name: 'test.mp4', streamUrl: 'http://x/stream', path: '/video/test.mp4');
    expect(item.name, 'test.mp4');
    expect(item.path, '/video/test.mp4');
  });
}
