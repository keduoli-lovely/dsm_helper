import 'package:dsm_helper/dsm/models.dart';
import 'package:dsm_helper/photos/immich_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Immich 自定义 slug 生成', () {
    test('用日期与文件名拼出易读短链接', () {
      final slug = ImmichClient.buildSlug('IMG_2024 wedding.jpg', DateTime(2024, 6, 15));
      expect(slug, '2024-06-img-2024-wedding');
    });

    test('清理扩展名、特殊字符与多余连字符', () {
      final slug = ImmichClient.buildSlug('Family Trip!! 2023.png', null);
      expect(slug, 'family-trip-2023');
    });

    test('仅特殊字符时返回 null（交给服务端自动生成）', () {
      expect(ImmichClient.buildSlug('!!!', null), isNull);
      expect(ImmichClient.buildSlug('', null), isNull);
    });

    test('支持中文文件名', () {
      final slug = ImmichClient.buildSlug('旅行照片.jpg', DateTime(2024, 1, 2));
      expect(slug, '2024-01-旅行照片');
    });

    test('slug 长度受限且结尾不留连字符', () {
      final slug = ImmichClient.buildSlug('${'a' * 100}.jpg', null)!;
      expect(slug.length, lessThanOrEqualTo(60));
      expect(slug.endsWith('-'), isFalse);
    });
  });

  group('SharedLink 来源标签序列化', () {
    test('默认来源为 DSM 文件', () {
      final link = SharedLink(id: '1', url: 'http://nas/share/abc');
      expect(link.source, ShareSource.dsmFile);
      expect(link.source.label, 'DSM 文件');
    });

    test('来源标签可往返序列化', () {
      for (final source in ShareSource.values) {
        final link = SharedLink(
          id: 'x',
          url: 'http://x',
          source: source,
          title: '照片',
          immichUrl: 'http://immich',
          immichKey: 'key',
        );
        final restored = SharedLink.fromJson(link.toJson());
        expect(restored.source, source);
        expect(restored.title, '照片');
        expect(restored.immichKey, 'key');
      }
    });

    test('兼容旧数据（无 source 字段）', () {
      final link = SharedLink.fromJson({'id': '1', 'url': 'http://x'});
      expect(link.source, ShareSource.dsmFile);
    });

    test('缩略图所需字段可往返序列化（assetId / filePath / fileExt）', () {
      final link = SharedLink(
        id: 'imm-1',
        url: 'http://immich/share/key',
        source: ShareSource.immich,
        title: 'photo.png',
        immichUrl: 'http://immich',
        immichKey: 'api-key',
        immichAssetId: 'asset-xyz',
        fileExt: 'png',
        createdAt: 1700000000000,
      );
      final restored = SharedLink.fromJson(link.toJson());
      expect(restored.immichAssetId, 'asset-xyz');
      expect(restored.fileExt, 'png');
      expect(restored.createdAt, 1700000000000);
      expect(restored.source, ShareSource.immich);
    });

    test('旧台账缺 assetId 时保持为空，等待服务端补全', () {
      final restored = SharedLink.fromJson({
        'id': 'old-1',
        'url': 'http://immich/share/abc',
        'source': 'immich',
        'immich_url': 'http://immich',
        'immich_key': 'api-key',
      });
      expect(restored.immichAssetId, isEmpty);
    });
  });

  group('Immich 缩略图地址', () {
    test('用资源 id 拼出 thumbnail 地址', () {
      expect(
        ImmichClient.thumbnailUrlStatic('http://192.168.110.3:2283', 'asset-xyz'),
        'http://192.168.110.3:2283/api/assets/asset-xyz/thumbnail?size=thumbnail',
      );
    });

    test('从分享 URL 解析 baseUrl 与 key', () {
      final info = ImmichClient.parseShareUrl('http://192.168.110.3:2283/share/J6abc_xyz');
      expect(info, isNotNull);
      expect(info!.baseUrl, 'http://192.168.110.3:2283');
      expect(info.key, 'J6abc_xyz');
      expect(ImmichClient.parseShareUrl('http://x/not-a-share'), isNull);
    });

    test('公开缩略图用分享 key 授权，不依赖 API key', () {
      final url = ImmichClient.publicThumbnailUrl(
        'http://192.168.110.3:2283/share/J6abc_xyz',
        'asset-xyz',
      );
      expect(url, 'http://192.168.110.3:2283/api/assets/asset-xyz/thumbnail?size=thumbnail&key=J6abc_xyz');
    });
  });
}
