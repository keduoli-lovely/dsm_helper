import 'dart:async';
import '../demo/demo_store.dart';
import 'dsm_client.dart';
import 'models.dart';

/// 面向页面的 DSM 业务接口：真实设备走 WebAPI，演示模式走本地数据。
class DsmService {
  final DsmServer server;
  final bool demo;
  final DsmClient? _client;

  DsmService._({required this.server, required this.demo, DsmClient? client}) : _client = client;

  DsmClient get client {
    final c = _client;
    if (c == null) throw const DsmException(-10, '当前为演示模式，未连接设备');
    return c;
  }

  bool get connected => demo || (client.connected);

  /// 登录并建立会话。
  static Future<DsmService> connect(
    DsmServer server, {
    required String password,
    String otpCode = '',
    bool rememberDevice = false,
    String deviceId = '',
    String? sid,
    String? cookie,
  }) async {
    final client = DsmClient(server: server, sid: sid ?? '', cookie: cookie ?? '');
    await client.login(
      account: server.account,
      password: password,
      otpCode: otpCode,
      rememberDevice: rememberDevice,
      deviceId: deviceId,
    );
    await client.loadApiInfo();
    return DsmService._(server: server, demo: false, client: client);
  }

  static DsmService demoMode() => DsmService._(
        server: const DsmServer(host: '192.168.1.10', port: '5000', account: 'keduoli', note: '我的黑群晖'),
        demo: true,
      );

  Future<SystemInfo> systemInfo() async {
    if (demo) return DemoStore.instance.systemInfo;
    final data = await client.callMap(api: 'SYNO.Core.System', method: 'info', version: 1);
    return SystemInfo.fromJson(data);
  }

  Future<Utilization> utilization() async {
    if (demo) return DemoStore.instance.nextUtilization();
    DsmException? lastError;
    final attempts = <Map<String, Object?>>[
      {'version': 2, 'type': 'current', 'resource': ['cpu', 'memory', 'network', 'disk', 'space']},
      {'version': 1, 'type': 'current', 'resource': ['cpu', 'memory', 'network', 'disk', 'space']},
      {'version': 1, 'type': 'current', 'resource': 'cpu,memory,network,disk'},
    ];
    for (final attempt in attempts) {
      try {
        final data = await client.callMap(
          api: 'SYNO.Core.System.Utilization',
          method: 'get',
          version: attempt['version'] as int,
          params: {'type': attempt['type'], 'resource': attempt['resource']},
        );
        if (data.containsKey('cpu') || data.containsKey('memory') || data.containsKey('network') || data.containsKey('disk')) {
          return Utilization.fromJson(data);
        }
      } on DsmException catch (e) {
        lastError = e;
      }
    }
    throw lastError ?? const DsmException(-1, '设备没有返回资源监控数据');
  }

  /// 网络往返延迟（毫秒），用于首页连接状态。
  Future<int> ping() async {
    if (demo) return 4;
    try {
      return await client.ping();
    } on DsmException {
      rethrow;
    }
  }

  Future<StorageSnapshot> storage() async {
    if (demo) return DemoStore.instance.storage;
    final data = await client.callMap(api: 'SYNO.Storage.CGI.Storage', method: 'load_info', version: 1);
    final volumes = <VolumeInfo>[];
    final rawVolumes = data['volumes'] ?? data['volume'];
    if (rawVolumes is List) {
      for (final item in rawVolumes) {
        if (item is Map) volumes.add(VolumeInfo.fromJson(item.cast<String, dynamic>()));
      }
    }
    final disks = <DiskInfo>[];
    final rawDisks = data['disks'];
    if (rawDisks is List) {
      for (final item in rawDisks) {
        if (item is Map) disks.add(DiskInfo.fromJson(item.cast<String, dynamic>()));
      }
    }
    return StorageSnapshot(volumes: volumes, disks: disks);
  }

  Future<List<ShareInfo>> shares() async {
    if (demo) return DemoStore.instance.shares();
    final data = await client.callMap(
      api: 'SYNO.FileStation.List',
      method: 'list_share',
      version: 2,
      params: {
        'additional': ['size', 'owner', 'time', 'perm'],
        'offset': 0,
        'limit': 1000,
        'sort_by': 'name',
        'sort_direction': 'asc',
      },
    );
    final list = (data['shares'] as List?) ?? const [];
    return list.whereType<Map>().map((e) => ShareInfo.fromJson(e.cast<String, dynamic>())).toList();
  }

  Future<List<FileEntry>> files(String path) async {
    if (demo) return DemoStore.instance.list(path);
    final data = await client.callMap(
      api: 'SYNO.FileStation.List',
      method: 'list',
      version: 2,
      params: {
        'folder_path': path,
        'additional': ['size', 'owner', 'time', 'perm', 'type'],
        'offset': 0,
        'limit': 1000,
        'sort_by': 'name',
        'sort_direction': 'asc',
      },
    );
    final list = (data['files'] as List?) ?? const [];
    return list.whereType<Map>().map((e) => FileEntry.fromJson(e.cast<String, dynamic>())).toList();
  }

  Future<void> createFolder(String parentPath, String name) async {
    if (demo) return DemoStore.instance.createFolder(parentPath, name);
    await client.callMap(
      api: 'SYNO.FileStation.CreateFolder',
      method: 'create',
      version: 2,
      params: {'folder_path': parentPath, 'name': name, 'force_parent': false},
    );
  }

  Future<void> rename(String path, String newName) async {
    if (demo) return DemoStore.instance.rename(path, newName);
    await client.callMap(
      api: 'SYNO.FileStation.Rename',
      method: 'rename',
      version: 2,
      params: {'path': path, 'name': newName},
    );
  }

  /// 列出压缩包内部文件（SYNO.FileStation.Extract/list）。
  Future<List<FileEntry>> archiveList(String path, {String password = ''}) async {
    if (demo) return const [];
    final data = await client.callMap(
      api: 'SYNO.FileStation.Extract',
      method: 'list',
      version: 2,
      params: {'file_path': path, 'offset': 0, 'limit': 1000, if (password.isNotEmpty) 'password': password},
    );
    final files = (data['files'] as List?) ?? const [];
    return files.whereType<Map>().map((raw) {
      final m = raw.cast<String, dynamic>();
      return FileEntry(
        name: '${m['name'] ?? ''}',
        path: '${m['path'] ?? ''}',
        isDir: m['isdir'] == true,
        size: (m['size'] as num?)?.toInt() ?? 0,
      );
    }).toList();
  }

  /// 解压到指定目录。overwrite=true 时覆盖同名文件。
  ///
  /// 参数名必须是 `file_path` / `dest_folder_path`；早先用的 `path` / `dest_path`
  /// 是错的，DSM 会直接回 101（参数错误）。目标目录必须已存在，DSM 不会自动创建。
  Future<void> extract(String archivePath, String destPath, {bool overwrite = true, String password = ''}) async {
    if (demo) return;
    await client.callMap(
      api: 'SYNO.FileStation.Extract',
      method: 'start',
      version: 2,
      params: {
        'file_path': archivePath,
        'dest_folder_path': destPath,
        'overwrite': overwrite,
        // 保留包内目录结构，避免解压后文件全部平铺到目标目录。
        'keep_dir': true,
        if (password.isNotEmpty) 'password': password,
      },
    );
  }

  /// 将多个路径压缩为一个文件。format: zip / 7z（DSM 文件站只提供这两种）。
  ///
  /// 压缩接口的参数名是 `path`（JSON 数组）+ `dest_file_path`（含文件名的完整目标路径），
  /// 早先用的 `paths` / `dest_path` + `filename` 会让 DSM 回 101（参数错误）。
  /// [level] 为空时不传，让 DSM 用自己的默认级别（各版本取值枚举不统一，传错也会 101）。
  Future<void> compress(
    List<String> paths,
    String destPath,
    String filename, {
    String format = 'zip',
    String? level,
    String password = '',
  }) async {
    if (demo) return;
    final cleanDest = destPath.replaceAll(RegExp(r'/+$'), '');
    final destFilePath = '$cleanDest/$filename';
    await client.callMap(
      api: 'SYNO.FileStation.Compress',
      method: 'start',
      version: 3,
      params: {
        'path': paths,
        'dest_file_path': destFilePath,
        'format': format,
        if (level != null && level.isNotEmpty) 'level': level,
        if (password.isNotEmpty) 'password': password,
      },
    );
  }

  /// 查找 DSM 为视频预生成的兼容转码版本（Photos / 旧版 Video Station 产物）。
  ///
  /// 通常由套件生成在 `@eaDir/<视频名>/SYNOPHOTO_FILM_*.mp4`。
  /// DSM 7.2.2 起群晖已取消服务端实时转码，只剩这类预生成文件可用；
  /// 找不到时返回空列表，由调用方提示改用 Jellyfin / Emby。
  Future<List<FileEntry>> transcodedVersions(String videoPath) async {
    if (demo || videoPath.isEmpty) return const [];
    final slash = videoPath.lastIndexOf('/');
    if (slash <= 0) return const [];
    final dir = videoPath.substring(0, slash);
    final name = videoPath.substring(slash + 1);
    final probeDirs = <String>{'$dir/@eaDir/$name', '$dir/@eaDir'};
    final result = <FileEntry>[];
    for (final probe in probeDirs) {
      try {
        final entries = await files(probe);
        for (final e in entries) {
          if (e.isDir) continue;
          final lower = e.name.toLowerCase();
          // SYNOPHOTO_FILM_H264_MP4.mp4 / SYNOPHOTO_FILM_M.mp4 等。
          if (lower.startsWith('synophoto_film') && ['mp4', 'm4v'].contains(e.extension)) {
            if (!result.any((r) => r.path == e.path)) result.add(e);
          }
        }
      } catch (_) {
        // @eaDir 通常默认隐藏，部分 DSM 版本 / 权限下取不到，忽略即可。
      }
    }
    // 高画质档优先（文件名含 _H）。
    result.sort((a, b) {
      final ah = a.name.toLowerCase().contains('_h') ? 1 : 0;
      final bh = b.name.toLowerCase().contains('_h') ? 1 : 0;
      return bh.compareTo(ah);
    });
    return result;
  }

  Future<void> delete(List<String> paths) async {
    if (demo) {
      for (final p in paths) {
        DemoStore.instance.delete(p);
      }
      return;
    }
    await client.callMap(
      api: 'SYNO.FileStation.Delete',
      method: 'start',
      version: 2,
      params: {'path': paths},
    );
  }

  Future<void> upload(String localPath, String destDir) async {
    if (demo) return;
    await client.uploadFile(localPath, destDir);
  }

  Future<void> uploadStream({
    required String filename,
    required Stream<List<int>> stream,
    required int length,
    required String destDir,
    void Function(int sent, int total)? onProgress,
  }) async {
    if (demo) return;
    await client.uploadStream(filename: filename, stream: stream, length: length, destDir: destDir, onProgress: onProgress);
  }

  Uri downloadUri(String path, {bool open = false}) {
    return client.downloadUri(path, open: open);
  }

  Uri? thumbnailUri(String path, {String size = 'small'}) {
    if (demo) return null;
    return client.thumbnailUri(path, size: size);
  }

  // ---------- Download Station ----------

  Future<List<DownloadTask>> downloads() async {
    if (demo) return DemoStore.instance.downloads();
    try {
      final data = await client.callMap(
        api: 'SYNO.DownloadStation.Task',
        method: 'list',
        version: 1,
        params: {
          'offset': 0,
          'limit': 200,
          'additional': ['detail', 'transfer', 'file'],
        },
      );
      final tasks = (data['tasks'] as List?) ?? const [];
      return tasks.whereType<Map>().map((e) => DownloadTask.fromJson(e.cast<String, dynamic>())).toList();
    } on DsmException catch (e) {
      if (e.code == 102 || e.code == 103 || e.code == 104 || e.code == 105) {
        return _downloadsV2();
      }
      rethrow;
    }
  }

  Future<List<DownloadTask>> _downloadsV2() async {
    final data = await client.callMap(
      api: 'SYNO.DownloadStation2.Task',
      method: 'list',
      version: 1,
      params: {'offset': 0, 'limit': 200, 'additional': ['detail', 'transfer']},
    );
    final tasks = (data['tasks'] as List?) ?? const [];
    return tasks.whereType<Map>().map((e) {
      final map = e.cast<String, dynamic>();
      final additional = (map['additional'] as Map?)?.cast<String, dynamic>() ?? const {};
      final transfer = (additional['transfer'] as Map?)?.cast<String, dynamic>() ?? const {};
      return DownloadTask(
        id: '${map['id']}',
        title: '${map['title'] ?? '未命名任务'}',
        status: '${map['status'] ?? ''}',
        size: (map['size'] as num?)?.toInt() ?? 0,
        downloaded: (transfer['size_downloaded'] as num?)?.toInt() ?? 0,
        speedDownload: (transfer['speed_download'] as num?)?.toInt() ?? 0,
        destination: '${(additional['detail'] as Map?)?['destination'] ?? ''}',
      );
    }).toList();
  }

  Future<void> addDownload(String uri, {String? destination}) async {
    if (demo) return DemoStore.instance.addDownload(uri);
    try {
      await client.callMap(
        api: 'SYNO.DownloadStation.Task',
        method: 'create',
        version: 3,
        params: {'uri': uri, if (destination != null && destination.isNotEmpty) 'destination': destination},
      );
    } on DsmException catch (e) {
      if (e.code == 102 || e.code == 103 || e.code == 104) {
        await client.callMap(
          api: 'SYNO.DownloadStation2.Task',
          method: 'create',
          version: 1,
          params: {'type': 'url', 'url': [uri], 'destination': destination ?? ''},
        );
        return;
      }
      rethrow;
    }
  }

  Future<void> downloadAction(String action, List<String> ids) async {
    if (demo) {
      for (final id in ids) {
        DemoStore.instance.downloadAction(action, id);
      }
      return;
    }
    try {
      await client.callMap(
        api: 'SYNO.DownloadStation.Task',
        method: action,
        version: 1,
        params: {'id': ids},
      );
    } on DsmException catch (e) {
      if (e.code == 102 || e.code == 103 || e.code == 104) {
        await client.callMap(
          api: 'SYNO.DownloadStation2.Task',
          method: action,
          version: 1,
          params: {'id': ids},
        );
        return;
      }
      rethrow;
    }
  }

  // ---------- 套件 ----------

  Future<List<DsmPackage>> packages() async {
    if (demo) return DemoStore.instance.packages();
    Map<String, dynamic> data;
    try {
      // DSM 6 与部分 DSM 7 在 v1 才会返回 status 字段，优先用 v1。
      data = await client.callMap(
        api: 'SYNO.Core.Package',
        method: 'list',
        version: 1,
        params: {
          'additional': ['description', 'status', 'startable', 'installed_info', 'dsm_apps', 'url'],
          'polling_interval': 15,
        },
      );
    } on DsmException {
      data = await client.callMap(
        api: 'SYNO.Core.Package',
        method: 'list',
        version: 2,
        params: {
          'additional': ['description', 'status', 'startable', 'installed_info', 'dsm_apps', 'url'],
          'polling_interval': 15,
        },
      );
    }
    final list = (data['packages'] as List?) ?? const [];
    var packages = list.whereType<Map>().map((e) => DsmPackage.fromJson(e.cast<String, dynamic>())).toList();
    // v1 在部分 DSM 7 上会把 status 省略或统一返回 stop，再用 v2 校正一次。
    if (packages.isNotEmpty && !packages.any((p) => p.isRunning)) {
      try {
        final data2 = await client.callMap(
          api: 'SYNO.Core.Package',
          method: 'list',
          version: 2,
          params: {
            'additional': ['description', 'status', 'startable', 'installed_info', 'dsm_apps', 'url'],
            'polling_interval': 15,
          },
        );
        final list2 = (data2['packages'] as List?) ?? const [];
        final byId = <String, DsmPackage>{};
        for (final raw in list2.whereType<Map>()) {
          final pkg = DsmPackage.fromJson(raw.cast<String, dynamic>());
          if (pkg.id.isNotEmpty) byId[pkg.id.toLowerCase()] = pkg;
        }
        if (byId.isNotEmpty) {
          packages = packages.map((p) {
            final other = byId[p.id.toLowerCase()];
            return other != null && other.statusKnown ? p.copyWith(status: other.status) : p;
          }).toList();
        }
      } on DsmException {
        // 继续走 Polling.Data 兜底。
      }
    }
    // 仍然全部为停止/未知时，用运行中的进程数据补齐。
    if (packages.isNotEmpty && !packages.any((p) => p.isRunning)) {
      final running = await _runningPackageIds();
      if (running.isNotEmpty) {
        packages = packages.map((p) => p.copyWith(status: running.contains(p.id.toLowerCase()) ? 'running' : 'stopped')).toList();
      }
    }
    return packages;
  }

  Future<Set<String>> _runningPackageIds() async {
    final result = <String>{};
    try {
      final data = await client.callMap(
        api: 'SYNO.Core.Polling.Data',
        method: 'get',
        version: 1,
        params: {'action': 'load', 'load_disabled_port': true},
      );
      void visit(dynamic node) {
        if (node is Map) {
          final status = '${node['status'] ?? node['state'] ?? ''}'.toLowerCase();
          final id = '${node['id'] ?? node['package'] ?? node['pkg'] ?? ''}'.toLowerCase();
          if (id.isNotEmpty && (status == 'running' || status == 'started')) result.add(id);
          node.forEach((_, value) => visit(value));
        } else if (node is List) {
          for (final item in node) {
            visit(item);
          }
        }
      }

      visit(data);
    } catch (_) {}
    return result;
  }

  Future<List<CatalogPackage>> catalogPackages({bool includeCommunity = true}) async {
    if (demo) return DemoStore.instance.catalogPackages();
    final merged = <String, CatalogPackage>{};
    DsmException? lastError;
    final sources = includeCommunity ? const [false, true] : const [false];
    for (final others in sources) {
      try {
        final data = await _catalogRequest(others);
        final raw = data['packages'] ?? data['data'];
        final list = raw is List ? raw : const [];
        final beta = (data['beta_packages'] as List?) ?? const [];
        for (final item in [...list, ...beta]) {
          if (item is! Map) continue;
          final pkg = CatalogPackage.fromJson(item.cast<String, dynamic>());
          if (pkg.id.isEmpty) continue;
          // 官方优先，社区只在缺失时补充。
          merged.putIfAbsent(pkg.id.toLowerCase(), () => pkg);
        }
      } on DsmException catch (e) {
        lastError = e;
      }
    }
    if (merged.isEmpty && lastError != null) throw lastError;
    final result = merged.values.toList();
    result.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return result;
  }

  Future<Map<String, dynamic>> _catalogRequest(bool others) async {
    try {
      return await client.callMap(
        api: 'SYNO.Core.Package.Server',
        method: 'list',
        version: 2,
        params: {'updateSprite': true, 'blforcereload': false, 'blloadothers': others},
      );
    } on DsmException {
      return client.callMap(
        api: 'SYNO.Core.Package.Server',
        method: 'list',
        version: 1,
        params: {'updateSprite': true, 'blforcereload': false, 'blloadothers': others},
      );
    }
  }

  /// 读取 DSM 侧已配置的第三方套件来源（DSM 7「套件中心 → 设置 → 套件来源」）。
  ///
  /// 套件来源由 `SYNO.Core.Package.Source` 读写（内部 API，字段名是 `feed` + `name`）。
  /// 早先误用 `SYNO.Core.Package.Server`——那个接口返回的是「可安装套件目录」，
  /// 里面没有任何用户配置的来源，所以永远读不到 imnks / synocommunity 这类源。
  ///
  /// 该 API 未公开文档，不同 DSM 版本的方法名可能是 list / get / info，
  /// 字段可能是 feed / url / location，这里按组合逐个尝试，取到第一条就返回。
  /// 全部失败时返回空列表，调用方继续使用本地保存的自定义来源。
  Future<List<PackageSource>> configuredPackageSources() async {
    if (demo) return const [];
    for (final api in const ['SYNO.Core.Package.Source', 'SYNO.Core.Package.Feed']) {
      for (final method in const ['list', 'get', 'info']) {
        try {
          final data = await client.call(
            api: api,
            method: method,
            version: 1,
          );
          final sources = _parsePackageSources(data);
          if (sources.isNotEmpty) return sources;
        } on DsmException {
          // 该 API / 方法不可用时继续尝试下一个组合。
        }
      }
    }
    return const [];
  }

  /// 删除 DSM 侧配置的某个第三方套件来源。
  ///
  /// 与读取同属内部 API，方法名各版本可能是 delete / remove；逐个尝试。
  /// 全部失败时抛出最后一个异常，让调用方提示用户（DSM 可能要求管理员权限）。
  Future<void> deleteConfiguredPackageSource(PackageSource source) async {
    if (demo) return;
    DsmException? lastError;
    for (final api in const ['SYNO.Core.Package.Source', 'SYNO.Core.Package.Feed']) {
      for (final method in const ['delete', 'remove']) {
        try {
          await client.call(
            api: api,
            method: method,
            version: 1,
            params: {
              // 不同版本字段名不一：有的按 id 删，有的按 name / feed 删，一并带上。
              'id': source.id,
              'name': source.name,
              'feed': source.url,
              'url': source.url,
            },
          );
          return;
        } on DsmException catch (e) {
          lastError = e;
        }
      }
    }
    throw lastError ?? const DsmException(-1, '删除套件来源失败：DSM 未提供对应接口');
  }

  /// 从接口返回中提取「名称 + 地址」形式的来源列表。
  List<PackageSource> _parsePackageSources(dynamic data) {
    final result = <PackageSource>[];
    final seen = <String>{};
    // 递归查找包含地址字段的对象，兼容 feed / url / location / address 等命名。
    void walk(dynamic node, String fallbackName) {
      if (node is List) {
        for (final item in node) {
          walk(item, fallbackName);
        }
        return;
      }
      if (node is! Map) return;
      final url = _firstString(node, const ['feed', 'Feed', 'url', 'Url', 'URL', 'location', 'address', 'src']);
      if (url.isNotEmpty && (url.startsWith('http://') || url.startsWith('https://'))) {
        // 跳过 DSM 内置官方源，只保留第三方源。
        if (!url.contains('synology.com')) {
          final rawName = _firstString(node, const ['name', 'Name', 'title', 'label']);
          final name = rawName.isNotEmpty ? rawName : (Uri.tryParse(url)?.host ?? fallbackName);
          if (seen.add(url)) {
            result.add(PackageSource(
              id: _firstString(node, const ['id', 'Id', 'ID']).isNotEmpty ? _firstString(node, const ['id', 'Id', 'ID']) : url,
              name: name,
              url: url,
              enabled: node['enabled'] != false && node['enable'] != false,
            ));
          }
        }
      }
      for (final value in node.values) {
        if (value is List || value is Map) walk(value, fallbackName);
      }
    }

    walk(data, '套件源');
    return result;
  }

  String _firstString(Map<dynamic, dynamic> node, List<String> keys) {
    for (final key in keys) {
      final value = node[key];
      if (value is String && value.trim().isNotEmpty) return value.trim();
    }
    return '';
  }

  Future<List<PackageVolume>> packageVolumes() async {
    if (demo) return DemoStore.instance.packageVolumes();
    final data = await client.callMap(
      api: 'SYNO.Core.Storage.Volume',
      method: 'list',
      version: 1,
      params: {'limit': -1, 'offset': 0, 'location': 'internal'},
    );
    final list = (data['volumes'] as List?) ?? const [];
    return list.whereType<Map>().map((e) => PackageVolume.fromJson(e.cast<String, dynamic>())).where((v) => v.path.isNotEmpty).toList();
  }

  Future<String> installPackage(String id, String volumePath, {bool beta = false}) async {
    if (demo) {
      DemoStore.instance.installPackage(id, volumePath);
      return 'demo-task';
    }
    final data = await client.callPostMap(
      api: 'SYNO.Core.Package.Installation',
      method: 'install',
      version: 1,
      params: {
        'name': id,
        'volume_path': volumePath,
        'is_syno': true,
        'beta': beta,
        'installrunpackage': true,
        'blqinst': true,
      },
    );
    final taskId = '${data['taskid'] ?? data['task_id'] ?? ''}';
    if (taskId.isEmpty) throw const DsmException(-1, '安装任务创建失败，请确认账号有管理员权限');
    return taskId;
  }

  Future<Map<String, dynamic>> packageInstallStatus(String taskId) async {
    if (demo) return {'finished': true, 'progress': 100};
    return client.callMap(
      api: 'SYNO.Core.Package.Installation',
      method: 'status',
      version: 1,
      params: {'task_id': taskId},
    );
  }

  Future<void> uninstallPackage(String id) async {
    if (demo) {
      DemoStore.instance.uninstallPackage(id);
      return;
    }
    await client.callPostMap(
      api: 'SYNO.Core.Package.Uninstallation',
      method: 'uninstall',
      version: 1,
      params: {'id': id},
    );
  }
  Future<void> packageControl(String id, bool start) async {
    if (demo) return DemoStore.instance.packageControl(id, start);
    await client.callMap(
      api: 'SYNO.Core.Package.Control',
      method: start ? 'start' : 'stop',
      version: 1,
      params: {'id': id},
    );
  }

  /// DSM 套件图标路径（与 Web 端使用同一套图标文件）。
  List<String> packageIconUrls(String id) {
    if (demo) return const [];
    final encoded = Uri.encodeComponent(id);
    return [
      '${client.baseUrl}/webman/3rdparty/$encoded/images/icon_72.png',
      '${client.baseUrl}/webman/3rdparty/$encoded/images/icon_64.png',
      '${client.baseUrl}/webman/3rdparty/$encoded/images/icon_48.png',
      '${client.baseUrl}/webman/3rdparty/$encoded/images/icon_128.png',
      '${client.baseUrl}/webman/3rdparty/$encoded/images/icon.png',
      '${client.baseUrl}/webman/3rdparty/$encoded/icon_72.png',
      '${client.baseUrl}/webman/3rdparty/$encoded/ui/images/icon_72.png',
    ];
  }

  Map<String, String> get imageHeaders => demo ? const {} : client.imageHeaders;

  // ---------- 账号 / 日志 / 计划任务 ----------

  Future<List<DsmUser>> users() async {
    if (demo) return DemoStore.instance.users();
    final data = await client.callMap(
      api: 'SYNO.Core.User',
      method: 'list',
      version: 1,
      params: {'offset': 0, 'limit': 200, 'additional': ['description', 'email', 'expired', 'groups']},
    );
    final list = (data['users'] as List?) ?? const [];
    return list.whereType<Map>().map((e) => DsmUser.fromJson(e.cast<String, dynamic>())).toList();
  }

  /// 当前用户资料（含头像候选字段与邮箱）。
  Future<Map<String, dynamic>> userProfile(String name) async {
    if (demo) {
      return {'name': name, 'description': '系统管理员', 'email': 'demo@example.com'};
    }
    final data = await client.callMap(
      api: 'SYNO.Core.User',
      method: 'get',
      version: 1,
      params: {
        'name': name,
        'additional': ['description', 'email', 'expired', 'avatar', 'photo', 'profile_photo', 'avatar_url'],
      },
    );
    return data;
  }

  Future<void> updateUser(String name, {required String description, required String email}) async {
    if (demo) {
      DemoStore.instance.updateUser(name, description: description, email: email);
      return;
    }
    await client.callMap(
      api: 'SYNO.Core.User',
      method: 'set',
      version: 1,
      params: {'name': name, 'description': description, 'email': email},
    );
  }

  Future<List<LogEntry>> logs() async {
    if (demo) return DemoStore.instance.logs();
    final data = await client.callMap(
      api: 'SYNO.Core.SyslogClient.Log',
      method: 'list',
      version: 1,
      params: {'start': 0, 'limit': 100, 'dir': 'desc', 'target': 'LOCAL'},
    );
    final list = (data['logs'] as List?) ?? (data['items'] as List?) ?? const [];
    return list.whereType<Map>().map((e) => LogEntry.fromJson(e.cast<String, dynamic>())).toList();
  }

  Future<void> clearLogs() async {
    if (demo) return;
    try {
      await client.callMap(
        api: 'SYNO.Core.SyslogClient.Log',
        method: 'clear',
        version: 1,
        params: {'target': 'LOCAL'},
      );
    } on DsmException catch (e) {
      if (e.code == 102 || e.code == 103 || e.code == 104) {
        throw const DsmException(-1, '当前 DSM 不允许在 App 内清除日志，请在 Log Center 中操作');
      }
      rethrow;
    }
  }

  Future<List<ScheduledTask>> tasks() async {
    if (demo) return DemoStore.instance.tasks();
    final data = await client.callMap(
      api: 'SYNO.Core.TaskScheduler',
      method: 'list',
      version: 1,
      params: {'offset': 0, 'limit': 100, 'sort_by': 'next_trigger_time', 'sort_direction': 'ASC'},
    );
    final list = (data['tasks'] as List?) ?? const [];
    return list.whereType<Map>().map((e) => ScheduledTask.fromJson(e.cast<String, dynamic>())).toList();
  }

  Future<void> toggleTask(String id, bool enabled) async {
    if (demo) return DemoStore.instance.toggleTask(id, enabled);
    await client.callMap(
      api: 'SYNO.Core.TaskScheduler',
      method: 'set_enable',
      version: 1,
      params: {'id': id, 'enable': enabled},
    );
  }

  Future<void> runTask(String id) async {
    if (demo) return;
    await client.callMap(
      api: 'SYNO.Core.TaskScheduler',
      method: 'run',
      version: 1,
      params: {'id': id},
    );
  }

  Future<void> deleteTask(String id) async {
    if (demo) return;
    await client.callMap(
      api: 'SYNO.Core.TaskScheduler',
      method: 'delete',
      version: 1,
      params: {'id': id},
    );
  }

  /// 保存任务配置（重命名 / 修改 cron）。 DSM 不同版本字段略有差异，
  /// 这里把原始配置与要改的字段合并后提交，尽量兼容。
  /// 保存计划任务。
  ///
  /// [cron] 传 5 段表达式「分 时 日 月 周」；[repeat] 为重复周期
  /// （daily / weekly / monthly 等，对应 DSM 的 repeat_* 字段）。
  /// [owner] 为执行用户（DSM 里的「任务设置 → 执行权限」）。
  /// 传 null 的字段保持原值不变。
  Future<void> saveTask(
    ScheduledTask task, {
    String? name,
    String? cron,
    String? cronType,
    bool? enabled,
    String? owner,
    String? repeat,
  }) async {
    if (demo) return;
    final config = Map<String, dynamic>.from(task.raw);
    if (name != null) config['name'] = name;
    if (enabled != null) config['enabled'] = enabled;
    if (owner != null && owner.isNotEmpty) {
      // DSM 用 owner 存执行用户；部分版本字段名为 user。
      config['owner'] = owner;
      config['user'] = owner;
    }
    if (cron != null || cronType != null || repeat != null) {
      final schedule = (config['schedule'] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{};
      if (cronType != null) schedule['type'] = cronType;
      if (repeat != null && repeat.isNotEmpty) schedule['repeat'] = repeat;
      if (cron != null) {
        final cronMap = (schedule['cron'] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{};
        // cron 支持 "分 时 日 月 周" 5 段。
        final parts = cron.trim().split(RegExp(r'\s+'));
        if (parts.length == 5) {
          cronMap.addAll({'minute': parts[0], 'hour': parts[1], 'day_of_month': parts[2], 'month': parts[3], 'day_of_week': parts[4]});
        }
        schedule['cron'] = cronMap;
      }
      config['schedule'] = schedule;
    }
    await client.callPostMap(
      api: 'SYNO.Core.TaskScheduler',
      method: 'save',
      version: 1,
      params: {'id': task.id, ...config},
    );
  }
  // ---------- 系统控制 ----------

  Future<void> power(String action) async {
    if (demo) return;
    await client.callMap(api: 'SYNO.Core.System', method: action, version: 1, params: {'force': true, 'local': true});
  }

  Future<bool> sshEnabled() async {
    if (demo) return true;
    final data = await client.callMap(api: 'SYNO.Core.Terminal', method: 'get', version: 3);
    return data['enable_ssh'] == true;
  }

  Future<void> setSsh(bool enabled) async {
    if (demo) return;
    String sshPort = '22';
    try {
      final info = await client.callMap(api: 'SYNO.Core.Terminal', method: 'get', version: 3);
      sshPort = '${info['ssh_port'] ?? 22}';
    } catch (_) {}
    await client.callMap(
      api: 'SYNO.Core.Terminal',
      method: 'set',
      version: 3,
      params: {'enable_ssh': enabled, 'enable_telnet': false, 'ssh_port': sshPort},
    );
  }

  // ---------- 文件分享 / 相册 / 头像 ----------

  Future<SharedLink> createSharingLink(String path, {String? password, DateTime? expireDate, int? expireTimes}) async {
    if (demo) {
      final expires = expireDate == null ? '永久' : '${expireDate.year}-${expireDate.month.toString().padLeft(2, '0')}-${expireDate.day.toString().padLeft(2, '0')}';
      return SharedLink(id: 'demo', url: 'https://demo.example.com/sharing/demo', expireDate: expires);
    }
    final params = <String, dynamic>{'path': [path]};
    if (password != null && password.isNotEmpty) params['password'] = password;
    if (expireDate != null) {
      params['date_expired'] = '"${expireDate.year}-${expireDate.month.toString().padLeft(2, '0')}-${expireDate.day.toString().padLeft(2, '0')}"';
    }
    if (expireTimes != null && expireTimes > 0) params['expire_times'] = expireTimes;
    final data = await client.callMap(
      api: 'SYNO.FileStation.Sharing',
      method: 'create',
      version: 3,
      params: params,
    );
    final links = (data['links'] as List?) ?? const [];
    if (links.isEmpty || links.first is! Map) {
      throw const DsmException(-1, '创建共享链接失败，请确认账号有分享权限');
    }
    return SharedLink.fromJson((links.first as Map).cast<String, dynamic>());
  }

  Future<List<SharedLink>> sharingLinks() async {
    if (demo) return const [SharedLink(id: 'demo', url: 'https://demo.example.com/sharing/demo', expireDate: '永久')];
    final data = await client.callMap(
      api: 'SYNO.FileStation.Sharing',
      method: 'list',
      version: 3,
      params: {
        'offset': 0,
        'limit': 100,
        'filter_type': 'SYNO.SDS.App.FileStation3.Instance,SYNO.SDS.App.SharingUpload.Application',
      },
    );
    final links = (data['links'] as List?) ?? const [];
    return links.whereType<Map>().map((e) => SharedLink.fromJson(e.cast<String, dynamic>())).toList();
  }

  Future<void> deleteSharingLinks(List<String> ids) async {
    if (demo) return;
    await client.callMap(
      api: 'SYNO.FileStation.Sharing',
      method: 'delete',
      version: 3,
      params: {'id': ids},
    );
  }

  /// 编辑共享链接的有效期、密码与访问次数。
  Future<void> editSharingLink(
    String id, {
    bool clearPassword = false,
    String? password,
    DateTime? expireDate,
    int? expireTimes,
  }) async {
    if (demo) return;
    final params = <String, dynamic>{'id': [id]};
    if (clearPassword) {
      params['password'] = '';
    } else if (password != null && password.isNotEmpty) {
      params['password'] = password;
    }
    if (expireDate != null) {
      params['date_expired'] = '"${expireDate.year}-${expireDate.month.toString().padLeft(2, '0')}-${expireDate.day.toString().padLeft(2, '0')}"';
    }
    if (expireTimes != null) params['expire_times'] = expireTimes;
    await client.callMap(
      api: 'SYNO.FileStation.Sharing',
      method: 'edit',
      version: 3,
      params: params,
    );
  }

  /// Synology Photos 时间线。
  Future<List<PhotoItem>> synologyPhotoItems({int offset = 0, int limit = 100}) async {
    if (demo) return const [];
    final data = await client.callMap(
      api: 'SYNO.Foto.Browse.Item',
      method: 'list',
      version: 1,
      params: {
        'offset': offset,
        'limit': limit,
        'sort_by': 'takentime',
        'sort_direction': 'desc',
      },
    );
    final list = (data['list'] ?? data['items']) as List? ?? const [];
    return list.whereType<Map>().map((raw) {
      final item = raw.cast<String, dynamic>();
      final additional = (item['additional'] as Map?)?.cast<String, dynamic>() ?? const {};
      final thumbnail = (additional['thumbnail'] as Map?)?.cast<String, dynamic>() ?? const {};
      final cacheKey = thumbnail['cache_key']?.toString();
      final time = item['time'] as num?;
      final id = '${item['id']}';
      final size = (item['filesize'] as num?)?.toInt() ?? int.tryParse('${item['filesize'] ?? ''}') ?? 0;
      return PhotoItem(
        id: id,
        name: '${item['filename'] ?? ''}',
        takenAt: time == null ? null : DateTime.fromMillisecondsSinceEpoch(time.toInt() * 1000),
        size: size,
        thumbUrl: _fotoThumbUrl(id, cacheKey, 'm'),
        originalUrl: _fotoThumbUrl(id, cacheKey, 'xl'),
      );
    }).toList();
  }

  /// 按文件名在 Photos 目录中定位真实文件路径。
  ///
  /// Synology Photos 的单张图片没有公开分享接口，这里把它还原成文件路径，
  /// 再复用 FileStation 的共享链接能力（个人空间 /home/Photos、共享空间 /photo）。
  final Map<String, String> _photoPathCache = {};

  Future<String?> resolvePhotoPath(String fileName) async {
    if (fileName.isEmpty) return null;
    final cached = _photoPathCache[fileName];
    if (cached != null) return cached;
    if (demo) return null;
    // 常见照片库位置：个人空间、共享空间、用户自建的 Photos 共享文件夹。
    for (final root in const ['/home/Photos', '/photo', '/Photos']) {
      final hit = await _walkFind(root, fileName);
      if (hit != null) {
        _photoPathCache[fileName] = hit;
        return hit;
      }
    }
    return null;
  }

  /// 顺序遍历目录树查找同名文件（search API 对 home 目录不可用时的兜底）。
  Future<String?> _walkFind(String root, String fileName) async {
    final queue = <String>[root];
    var scanned = 0;
    const maxEntries = 6000;
    final lower = fileName.toLowerCase();
    while (queue.isNotEmpty && scanned < maxEntries) {
      final dir = queue.removeAt(0);
      List<FileEntry> entries;
      try {
        entries = await files(dir);
      } catch (_) {
        continue;
      }
      scanned += entries.length;
      for (final entry in entries) {
        if (entry.isDir) {
          queue.add(entry.path);
          continue;
        }
        if (entry.name.toLowerCase() == lower) return entry.path;
      }
    }
    return null;
  }

  PhotoItem refreshPhotoItem(PhotoItem item) {
    if (item.path.isNotEmpty) {
      return item.copyWith(
        thumbUrl: thumbnailUri(item.path, size: 'small')?.toString() ?? item.thumbUrl,
        originalUrl: downloadUri(item.path, open: true).toString(),
      );
    }
    if (item.id.isNotEmpty && (item.thumbUrl.contains('SYNO.Foto.Thumbnail') || item.originalUrl.contains('SYNO.Foto.Thumbnail'))) {
      return item.copyWith(
        thumbUrl: _fotoThumbUrl(item.id, null, 'm'),
        originalUrl: _fotoThumbUrl(item.id, null, 'xl'),
      );
    }
    return item;
  }
  String _fotoThumbUrl(String id, String? cacheKey, String size) {
    return client
        .rawUri('entry.cgi', {
          'api': 'SYNO.Foto.Thumbnail',
          'method': 'get',
          'version': '2',
          'id': id,
          'size': size,
          'type': '"unit"',
          'cache_key': '"${cacheKey ?? ''}"',
          if (client.sessionId.isNotEmpty) '_sid': client.sessionId,
          if (client.synoToken.isNotEmpty) 'SynoToken': client.synoToken,
        })
        .toString();
  }

  /// 选取一个 DSM 文件夹作为相册（只取图片文件）。
  final Map<String, _FolderPhotoCursor> _folderCursors = {};

  Future<List<PhotoItem>> folderPhotoPage(String path, {int offset = 0, int limit = 80}) async {
    if (demo) {
      final entries = await files(path);
      return entries.where((e) => !e.isDir && e.kind == FileKind.image).map(_photoFromEntry).toList();
    }
    final cursor = _folderCursors.putIfAbsent(path, () => _FolderPhotoCursor(path));
    final target = offset + limit;
    var scanned = 0;
    while (!cursor.done && cursor.images.length < target && scanned < 5000) {
      scanned++;
      await _scanNextFolder(cursor);
    }
    return cursor.images.skip(offset).take(limit).toList();
  }

  bool _isSystemPhotoPath(String path) {
    final isImmich = path.toLowerCase().contains('/immich-app/');
    for (final part in path.split('/')) {
      if (part.isEmpty) continue;
      final lower = part.toLowerCase();
      if (lower == '@eadir' || lower == '@recycle' || lower == '#recycle' || lower == '.@__thumb' || lower == '@tmp') return true;
      if (part.startsWith('@') || part.startsWith('#')) return true;
      if (lower == 'thumbs' || lower == 'thumbnail' || lower == 'thumbnails' || lower == 'encoded-video' || lower == 'backups' || lower == 'profile' || lower == 'postgres' || lower == 'redis' || lower == 'model-cache') return true;
      if (isImmich && lower == 'upload') return true;
    }
    return false;
  }
  int? _dateFolderKey(String path) {
    final name = path.split('/').last;
    final digits = name.replaceAll(RegExp(r'[^0-9]'), '');
    if (digits.length < 4) return null;
    final year = int.tryParse(digits.substring(0, 4));
    if (year == null || year < 1990 || year > 2100) return null;
    final month = digits.length >= 6 ? int.tryParse(digits.substring(4, 6)) ?? 1 : 1;
    final day = digits.length >= 8 ? int.tryParse(digits.substring(6, 8)) ?? 1 : 1;
    return year * 10000 + month.clamp(1, 12) * 100 + day.clamp(1, 31);
  }
  Stream<PhotoItem> folderPhotoStream(String path) {
    final controller = StreamController<PhotoItem>();
    final queue = <String>[path];
    final visited = <String>{};
    // 预编译图片扩展名匹配，避免每个文件都重新构造正则。
    final imageExt = RegExp(r'\.(jpe?g|png|gif|webp|bmp|heic|heif)$', caseSensitive: false);
    var active = 0;
    var closed = false;

    Future<void> scanDir(String dir) async {
      if (!visited.add(dir)) return;
      // 目录之间留出间隔，降低扫描速度以减少 CPU 占用。
      await Future<void>.delayed(const Duration(milliseconds: 90));
      final queueStart = queue.length;
      var offset = 0;
      var processed = 0;
      while (true) {
        Map<String, dynamic> data;
        try {
          data = await client.callMap(
            api: 'SYNO.FileStation.List',
            method: 'list',
            version: 2,
            params: {
              'folder_path': dir,
              'offset': offset,
              'limit': 500,
              'sort_by': 'mtime',
              'sort_direction': 'desc',
              'additional': ['size', 'time', 'type'],
            },
          );
        } catch (_) {
          return;
        }
        final files = (data['files'] as List?) ?? const [];
        for (final raw in files.whereType<Map>()) {
          if (closed) return;
          final map = raw.cast<String, dynamic>();
          final filePath = '${map['path'] ?? ''}';
          if (map['isdir'] == true) {
            if (filePath.isNotEmpty && !_isSystemPhotoPath(filePath)) queue.add(filePath);
            continue;
          }
          final name = '${map['name'] ?? ''}';
          if (!imageExt.hasMatch(name)) continue;
          if (_isSystemPhotoPath(filePath) || !visited.add(filePath)) continue;
          final additional = (map['additional'] as Map?)?.cast<String, dynamic>() ?? const {};
          final time = (additional['time'] as Map?)?.cast<String, dynamic>() ?? const {};
          final mtime = (time['mtime'] as num?)?.toInt();
          final size = (additional['size'] as num?)?.toInt() ?? 0;
          if (!closed) {
            controller.add(PhotoItem(
              id: filePath,
              name: name,
              takenAt: mtime == null ? null : DateTime.fromMillisecondsSinceEpoch(mtime * 1000),
              createdAt: mtime == null ? null : DateTime.fromMillisecondsSinceEpoch(mtime * 1000),
              size: size,
              path: filePath,
              thumbUrl: thumbnailUri(filePath, size: 'small')?.toString() ?? '',
              originalUrl: downloadUri(filePath, open: true).toString(),
            ));
            // 每处理 40 张让出事件循环，避免大目录连续解析长时间占用 CPU。
            if (++processed % 40 == 0) await Future<void>.delayed(const Duration(milliseconds: 1));
          }
        }
        final total = (data['total'] as num?)?.toInt() ?? files.length;
        offset += files.length;
        if (files.isEmpty || files.length < 500 || offset >= total) break;
      }
      if (queue.length > queueStart) {
        final added = queue.sublist(queueStart);
        added.sort((a, b) {
          final ka = _dateFolderKey(a);
          final kb = _dateFolderKey(b);
          if (ka == null && kb == null) return 0;
          if (ka == null) return 1;
          if (kb == null) return -1;
          return kb.compareTo(ka);
        });
        queue.replaceRange(queueStart, queue.length, added);
      }
    }

    void pump() {
      if (closed) return;
      // 并发 3 降到 2，降低扫描峰值 CPU 占用。
      while (active < 2 && queue.isNotEmpty) {
        final dir = queue.removeAt(0);
        active++;
        scanDir(dir).whenComplete(() {
          active--;
          pump();
        });
      }
      if (active == 0 && queue.isEmpty && !closed) {
        closed = true;
        controller.close();
      }
    }

    controller.onListen = pump;
    controller.onCancel = () {
      closed = true;
    };
    return controller.stream;
  }
  Future<void> _scanNextFolder(_FolderPhotoCursor cursor) async {
    if (cursor.queue.isEmpty) {
      cursor.done = true;
      return;
    }
    final dir = cursor.queue.removeAt(0);
    if (!cursor.visited.add(dir)) return;
    var offset = 0;
    while (true) {
      Map<String, dynamic> data;
      try {
        data = await client.callMap(
          api: 'SYNO.FileStation.List',
          method: 'list',
          version: 2,
          params: {
            'folder_path': dir,
            'offset': offset,
            'limit': 500,
            'sort_by': 'mtime',
            'sort_direction': 'desc',
            'additional': ['size', 'time', 'type'],
          },
        );
      } catch (_) {
        return;
      }
      final files = (data['files'] as List?) ?? const [];
      for (final raw in files.whereType<Map>()) {
        final map = raw.cast<String, dynamic>();
        final filePath = '${map['path'] ?? ''}';
        if (map['isdir'] == true) {
          if (filePath.isNotEmpty && !_isSystemPhotoPath(filePath)) cursor.queue.add(filePath);
          continue;
        }
        final name = '${map['name'] ?? ''}';
        if (!RegExp(r'\.(jpe?g|png|gif|webp|bmp|heic|heif)$', caseSensitive: false).hasMatch(name)) continue;
        if (!cursor.visited.add(filePath)) continue;
        final additional = (map['additional'] as Map?)?.cast<String, dynamic>() ?? const {};
        final time = (additional['time'] as Map?)?.cast<String, dynamic>() ?? const {};
        final mtime = (time['mtime'] as num?)?.toInt();
        final size = (additional['size'] as num?)?.toInt() ?? 0;
        cursor.images.add(PhotoItem(
          id: filePath,
          name: name,
          takenAt: mtime == null ? null : DateTime.fromMillisecondsSinceEpoch(mtime * 1000),
          createdAt: mtime == null ? null : DateTime.fromMillisecondsSinceEpoch(mtime * 1000),
          size: size,
          path: filePath,
          thumbUrl: thumbnailUri(filePath, size: 'small')?.toString() ?? '',
          originalUrl: downloadUri(filePath, open: true).toString(),
        ));
      }
      final total = (data['total'] as num?)?.toInt() ?? files.length;
      offset += files.length;
      if (files.isEmpty || files.length < 500 || offset >= total) break;
    }
  }
  PhotoItem _photoFromEntry(FileEntry entry) => PhotoItem(
        id: entry.path,
        name: entry.name,
        takenAt: entry.mtime,
        createdAt: entry.mtime,
        size: entry.size,
        path: entry.path,
        thumbUrl: demo ? '' : (thumbnailUri(entry.path, size: 'small')?.toString() ?? ''),
        originalUrl: demo ? '' : downloadUri(entry.path, open: true).toString(),
      );

  void resetFolderPhotoTask(String path) {
    _folderCursors.remove(path);
  }
  Future<Map<String, dynamic>> fileInfo(String path) async {
    final data = await client.callMap(
      api: 'SYNO.FileStation.List',
      method: 'getinfo',
      version: 2,
      params: {
        'path': [path],
        'additional': ['size', 'time', 'type'],
      },
    );
    final files = (data['files'] as List?) ?? const [];
    return files.isNotEmpty && files.first is Map ? (files.first as Map).cast<String, dynamic>() : const {};
  }
  /// 尝试从 DSM 获取当前登录用户的头像地址。
  Future<String?> avatarUrl(String account) async {
    if (demo) return null;
    try {
      final profile = await userProfile(account);
      for (final key in ['avatar', 'photo', 'profile_photo', 'avatar_url']) {
        final value = profile[key];
        final url = _absoluteUrl(value);
        if (url != null) return url;
      }
      final additional = profile['additional'];
      if (additional is Map) {
        for (final key in ['avatar', 'photo', 'profile_photo']) {
          final url = _absoluteUrl(additional[key]);
          if (url != null) return url;
        }
      }
    } catch (_) {}
    try {
      final data = await client.callMap(api: 'SYNO.Core.PersonalSettings', method: 'get', version: 1);
      for (final key in ['avatar', 'photo', 'profile_photo', 'avatar_url']) {
        final url = _absoluteUrl(data[key]);
        if (url != null) return url;
      }
    } catch (_) {}
    return null;
  }

  String? _absoluteUrl(dynamic value) {
    if (value is! String || value.isEmpty) return null;
    if (value.startsWith('http://') || value.startsWith('https://')) return value;
    if (value.startsWith('/')) return '${client.baseUrl}$value';
    return null;
  }

  // ---------- Docker ----------

  Future<List<DockerContainer>> dockerContainers() async {
    if (demo) return DemoStore.instance.dockerContainers();
    final data = await client.callMap(
      api: 'SYNO.Docker.Container',
      method: 'list',
      version: 1,
      params: {'limit': -1, 'offset': 0, 'type': 'all'},
    );
    final containers = <String, DockerContainer>{};

    void addContainer(dynamic raw, [String? fallbackName]) {
      if (raw is! Map) return;
      final map = raw.cast<String, dynamic>();
      final name = (map['name'] ?? fallbackName ?? '').toString();
      if (name.isEmpty) return;
      containers[name] = DockerContainer(
        name: name,
        status: (map['status'] ?? map['state'] ?? '').toString(),
        image: (map['image'] ?? map['Image'] ?? '').toString(),
        id: (map['id'] ?? '').toString(),
        ports: _dockerPorts(map),
      );
    }

    final raw = data['containers'] ?? data['data'];
    if (raw is List) {
      for (final item in raw) {
        addContainer(item);
      }
    } else if (raw is Map) {
      raw.forEach((key, value) {
        if (value is Map) {
          if (value['containers'] is List) {
            for (final item in value['containers'] as List) {
              addContainer(item, '$key');
            }
          } else {
            addContainer(value, '$key');
          }
        }
      });
    }

    try {
      final resourceData = await client.callMap(api: 'SYNO.Docker.Container.Resource', method: 'get', version: 1);
      final resources = (resourceData['resources'] as List?) ?? const [];
      for (final item in resources) {
        if (item is! Map) continue;
        final name = item['name']?.toString();
        if (name == null || name.isEmpty) continue;
        final existing = containers[name];
        if (existing == null) {
          containers[name] = DockerContainer(name: name, cpu: _asNum(item['cpu']), memory: _asNum(item['memory']).toInt());
        } else {
          containers[name] = existing.copyWith(cpu: _asNum(item['cpu']), memory: _asNum(item['memory']).toInt());
        }
      }
    } catch (_) {}
    final list = containers.values.toList()
      ..sort((a, b) {
        if (a.isRunning != b.isRunning) return a.isRunning ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
    return list;
  }

  double _asNum(dynamic value) => value is num ? value.toDouble() : double.tryParse('$value') ?? 0;

  String _dockerPorts(Map<String, dynamic> map) {
    final raw = map['ports'] ?? map['port_bindings'];
    if (raw is List) {
      final parts = <String>[];
      for (final item in raw) {
        if (item is Map) {
          final host = item['host_port'] ?? item['hostPort'] ?? item['host'];
          final container = item['container_port'] ?? item['containerPort'] ?? item['container'] ?? item['port'];
          if (host != null && container != null) parts.add('$host:$container');
        } else {
          parts.add('$item');
        }
      }
      return parts.take(3).join(', ');
    }
    return raw?.toString() ?? '';
  }

  Future<List<DockerImage>> dockerImages() async {
    if (demo) return DemoStore.instance.dockerImages();
    final data = await client.callMap(
      api: 'SYNO.Docker.Image',
      method: 'list',
      version: 1,
      params: {'limit': -1, 'offset': 0, 'show_dsm': false},
    );
    final list = (data['images'] as List?) ?? const [];
    return list.whereType<Map>().map((raw) {
      final map = raw.cast<String, dynamic>();
      final tags = (map['tags'] as List?) ?? const [];
      return DockerImage(
        repository: '${map['repository'] ?? ''}',
        tag: tags.isEmpty ? '' : '${tags.first}',
        size: (map['size'] as num?)?.toInt() ?? 0,
        id: '${map['id'] ?? ''}',
      );
    }).toList()
      ..sort((a, b) => a.repository.toLowerCase().compareTo(b.repository.toLowerCase()));
  }

  /// 容器详情：DSM 的容器 get 接口返回的是 docker inspect 结构
  /// （`{details: {...}, profile: {...}}`），这里挑出界面需要的字段。
  Future<DockerContainer> dockerContainerDetail(String name) async {
    if (demo) {
      return DockerContainer(
        name: name,
        status: 'running',
        image: 'demo/$name:latest',
        id: 'demo',
        ports: '8080:80',
        mounts: [DockerMount(hostPath: '/volume1/docker/$name', containerPath: '/config')],
      );
    }
    final data = await client.callMap(
      api: 'SYNO.Docker.Container',
      method: 'get',
      version: 1,
      params: {'name': '"$name"'},
    );
    final details = data['details'];
    final root = details is Map ? details.cast<String, dynamic>() : data;
    final state = _asMap(root['State']);
    final config = _asMap(root['Config']);
    final hostConfig = _asMap(root['HostConfig']);
    final network = _asMap(root['NetworkSettings']);

    return DockerContainer(
      name: _asStringOr(root['Name'], name).replaceFirst('/', ''),
      status: _asStringOr(state['Status'], ''),
      image: _asStringOr(config['Image'], ''),
      id: _asStringOr(root['Id'], ''),
      ports: _portsFromInspect(network),
      mounts: _mountsFromInspect(root),
      command: _asStringOr((config['Cmd'] as List?)?.where((e) => e != null).join(' '), ''),
      autoRestart: _asStringOr(_asMap(hostConfig['RestartPolicy'])['Name'], 'no') != 'no',
    );
  }

  Map<String, dynamic> _asMap(dynamic value) =>
      value is Map ? value.cast<String, dynamic>() : const <String, dynamic>{};

  String _asStringOr(dynamic value, String fallback) {
    final text = value?.toString() ?? '';
    return text.isEmpty ? fallback : text;
  }

  /// NetworkSettings.Ports: {"80/tcp": [{"HostIp": "0.0.0.0", "HostPort": "8080"}]}
  String _portsFromInspect(Map<String, dynamic> network) {
    final ports = _asMap(network['Ports']);
    final parts = <String>{};
    ports.forEach((key, value) {
      final containerPort = key.split('/').first;
      if (value is List && value.isNotEmpty) {
        for (final item in value) {
          final hostPort = _asStringOr(_asMap(item)['HostPort'], '');
          // IPv4 / IPv6 会各返回一条，同一映射去重。
          if (hostPort.isNotEmpty) parts.add('$hostPort:$containerPort');
        }
      }
    });
    return parts.take(6).join(', ');
  }

  /// Mounts: [{Type: bind, Source: /volume1/..., Destination: /config, RW: true}]
  List<DockerMount> _mountsFromInspect(Map<String, dynamic> root) {
    final raw = root['Mounts'];
    if (raw is! List) return _dockerMounts(root);
    final result = <DockerMount>[];
    for (final item in raw) {
      final m = _asMap(item);
      final source = _asStringOr(m['Source'], '');
      final destination = _asStringOr(m['Destination'], '');
      if (source.isEmpty && destination.isEmpty) continue;
      result.add(DockerMount(hostPath: source, containerPath: destination, readOnly: m['RW'] == false));
    }
    return result;
  }

  /// 解析 volume_bindings / mounts，兼容字段名差异。
  List<DockerMount> _dockerMounts(Map<String, dynamic> map) {
    final raw = map['volume_bindings'] ?? map['volumes'] ?? map['mounts'];
    if (raw is! List) return const [];
    final result = <DockerMount>[];
    for (final item in raw) {
      if (item is! Map) continue;
      final m = item.cast<String, dynamic>();
      final host = (m['host_volume_file'] ?? m['host_path'] ?? m['source'] ?? m['host'] ?? '').toString();
      final target = (m['mount_point'] ?? m['container_path'] ?? m['destination'] ?? m['target'] ?? '').toString();
      if (host.isEmpty && target.isEmpty) continue;
      final type = (m['type'] ?? '').toString().toLowerCase();
      result.add(DockerMount(hostPath: host, containerPath: target, readOnly: type == 'ro' || m['read_only'] == true));
    }
    return result;
  }

  Future<void> dockerAction(String name, String action) async {
    if (demo) {
      DemoStore.instance.dockerAction(name, action);
      return;
    }
    await client.callMap(
      api: 'SYNO.Docker.Container',
      method: action,
      version: 1,
      params: {'name': '"$name"', if (action == 'delete') 'preserve_profile': false},
    );
  }

  Future<void> dockerPull(String repository, String tag) async {
    if (demo) {
      DemoStore.instance.dockerPull(repository, tag);
      return;
    }
    await client.callMap(
      api: 'SYNO.Docker.Image',
      method: 'pull',
      version: 1,
      params: {'repository': repository, 'tag': tag.isEmpty ? 'latest' : tag},
    );
  }

  Future<void> dockerCreate(Map<String, dynamic> profile) async {
    if (demo) {
      DemoStore.instance.dockerCreate(profile);
      return;
    }
    await client.callMap(
      api: 'SYNO.Docker.Container',
      method: 'create',
      version: 1,
      params: {'profile': profile},
    );
  }

  Future<String> dockerLogs(String name) async {
    if (demo) return DemoStore.instance.dockerLogs(name);
    final data = await client.callMap(
      api: 'SYNO.Docker.Container.Log',
      method: 'get',
      version: 1,
      params: {
        'name': '"$name"',
        'sort_dir': '"ASC"',
        'date': '"${DateTime.now().year}-${DateTime.now().month.toString().padLeft(2, '0')}-${DateTime.now().day.toString().padLeft(2, '0')}"',
        'limit': 200,
        'offset': 0,
      },
    );
    final logs = data['logs'] ?? data['data'];
    if (logs is List) {
      return logs.map((item) {
        if (item is Map) return '${item['msg'] ?? item['log'] ?? item['message'] ?? item}';
        return '$item';
      }).join('\n');
    }
    return logs?.toString() ?? '';
  }

  Future<Map<String, dynamic>> networkInfo() async {
    if (demo) {
      return {
        'interfaces': [
          {'name': 'eth0', 'ip': '192.168.110.10', 'mask': '255.255.255.0', 'gateway': '192.168.110.1', 'mac': '00:11:32:AB:CD:EF', 'speed': '1000 Mbps, Full duplex, MTU 1500'},
          {'name': 'eth1', 'ip': '未连接', 'mask': '', 'gateway': '', 'mac': '00:11:32:AB:CD:F0', 'speed': ''},
        ],
        'dns': '223.5.5.5',
        'hostname': 'HomeCloud',
      };
    }
    return client.callMap(api: 'SYNO.Core.System', method: 'info', version: 1, params: {'type': 'network'});
  }
}

class _FolderPhotoCursor {
  final String root;
  final List<String> queue = [];
  final Set<String> visited = {};
  final List<PhotoItem> images = [];
  bool done = false;
  _FolderPhotoCursor(this.root) {
    queue.add(root);
  }
}