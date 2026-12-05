import 'package:dsm_helper/dsm/models.dart';
import 'package:dsm_helper/pages/photos_page.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('相册来源切换确认', () {
    test('已有来源切换到不同类型需要确认', () {
      expect(
        needsSourceSwitchConfirm(
          const PhotoSource(type: PhotoSourceType.folder, folderPath: '/photo'),
          const PhotoSource(type: PhotoSourceType.immich, immichUrl: 'http://x'),
        ),
        true,
      );
    });

    test('首次配置或切换同类来源无需确认', () {
      expect(
        needsSourceSwitchConfirm(
          const PhotoSource(),
          const PhotoSource(type: PhotoSourceType.folder, folderPath: '/photo'),
        ),
        false,
      );
      expect(
        needsSourceSwitchConfirm(
          const PhotoSource(type: PhotoSourceType.folder, folderPath: '/photo'),
          const PhotoSource(type: PhotoSourceType.folder, folderPath: '/backup'),
        ),
        false,
      );
    });

    test('清除来源无需确认', () {
      expect(
        needsSourceSwitchConfirm(
          const PhotoSource(type: PhotoSourceType.immich, immichUrl: 'http://x'),
          const PhotoSource(),
        ),
        false,
      );
    });
  });

  testWidgets('Immich 与 Synology Photos 本地图标可加载', (tester) async {
    for (final asset in ['assets/icons/immich.png', 'assets/icons/synology_photos.png']) {
      final data = await rootBundle.load(asset);
      expect(data.lengthInBytes, greaterThan(0), reason: '$asset 应有内容');
    }
  });
}
