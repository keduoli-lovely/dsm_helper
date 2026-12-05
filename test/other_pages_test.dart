import 'package:dsm_helper/docker/docker_icons.dart';
import 'package:dsm_helper/dsm/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('名称候选支持前缀共享图标', () {
    expect(nameCandidates('immich_server'), contains('immich'));
    expect(nameCandidates('immich_redis'), contains('immich'));
    expect(nameCandidates('jellyfin/jellyfin:latest').first, contains('jellyfin'));
  });

  test('镜像短名去掉命名空间与 tag', () {
    expect(shortName('jellyfin/jellyfin:latest'), 'jellyfin');
    expect(shortName('immich-server:v1.2'), 'immich-server');
    expect(shortName('nginx'), 'nginx');
  });

  test('端口解析与 favicon 候选', () {
    expect(parsePorts('0.0.0.0:2283->2283/tcp'), contains(2283));
    final candidates = faviconCandidates('192.168.1.10', '0.0.0.0:8080->8080/tcp');
    expect(candidates.any((u) => u.endsWith('/favicon.svg')), true);
    expect(candidates.any((u) => u.endsWith('/favicon.png')), true);
    expect(candidates.any((u) => u.endsWith('/favicon.ico')), true);
  });

  test('下载工具类型包含 Transmission', () {
    expect(DownloadToolType.values, contains(DownloadToolType.transmission));
    expect(DownloadToolType.values, contains(DownloadToolType.qbittorrent));
    expect(DownloadToolType.values, contains(DownloadToolType.aria2));
  });
}
