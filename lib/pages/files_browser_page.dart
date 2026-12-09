
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../audio/mini_bar_layout.dart';
import '../dsm/dsm_client.dart';
import '../dsm/models.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../pages/file_viewer_page.dart';
import '../pages/folder_picker_page.dart';
import '../pages/photos_page.dart';
import '../video/media_server_client.dart';
import '../video/video_player_page.dart';
import '../video/video_probe.dart';
import '../video/dsm_transcode_fallback.dart';
import '../audio/audio_player_page.dart';
import '../widgets/app_icon_tile.dart';
import '../widgets/feedback.dart';
import '../widgets/file_visual.dart';
import '../widgets/nav_bar.dart';
import '../widgets/surfaces.dart';
import '../widgets/share_sheet.dart';
import '../widgets/ui_kit.dart';

class FilesBrowserPage extends StatefulWidget {
  final String initialPath;
  final String? initialTitle;
  const FilesBrowserPage({super.key, required this.initialPath, this.initialTitle});

  @override
  State<FilesBrowserPage> createState() => _FilesBrowserPageState();
}

class _FilesBrowserPageState extends State<FilesBrowserPage> {
  late String _path = widget.initialPath;
  late String _title = widget.initialTitle ?? _nameOf(widget.initialPath);
  List<FileEntry> _entries = [];
  bool _loading = true;
  String? _error;
  String _query = '';
  bool _previewMode = false;
  final _searchController = TextEditingController();

  /// 正在探测可播放性的文件路径（用于禁用重复点击）。
  String? _probingPath;

  /// 视频封面缓存读取结果（同一路径只读一次磁盘）。
  final Map<String, Future<Uint8List?>> _frameCache = {};

  static String _nameOf(String path) {
    if (path.isEmpty || path == '/') return '全部文件';
    final parts = path.split('/').where((e) => e.isNotEmpty).toList();
    return parts.isEmpty ? '全部文件' : parts.last;
  }

  @override
  void initState() {
    super.initState();
    // 进入文件夹后不显示音乐悬浮窗（避免遮挡文件列表操作）。
    MiniBarLayout.instance.pushFullscreen();
    _load();
  }

  @override
  void dispose() {
    MiniBarLayout.instance.popFullscreen();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final service = context.read<AppState>().service;
    if (service == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final entries = await service.files(_path);
      if (!mounted) return;
      setState(() {
        _entries = entries;
        _loading = false;
      });
    } on DsmException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.message;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  List<FileEntry> get _visible {
    if (_query.isEmpty) return _entries;
    final q = _query.toLowerCase();
    return _entries.where((e) => e.name.toLowerCase().contains(q)).toList();
  }

  Future<void> _enterFolder(FileEntry entry) async {
    setState(() {
      _path = entry.path;
      _title = entry.name;
      _query = '';
      _searchController.clear();
    });
    await _load();
  }

  Future<void> _goUp() async {
    if (_path == widget.initialPath) {
      Navigator.of(context).maybePop();
      return;
    }
    final index = _path.lastIndexOf('/');
    final parent = index <= 0 ? '/' : _path.substring(0, index);
    setState(() {
      _path = parent == '/' ? widget.initialPath : parent;
      _title = _nameOf(_path);
    });
    await _load();
  }

  Future<void> _newFolder() async {
    final name = await showInputDialog(context, title: '新建文件夹', hint: '文件夹名称');
    if (name == null) return;
    await _perform(() async {
      await context.read<AppState>().service!.createFolder(_path, name);
      if (!mounted) return;
      showToast(context, '已创建「$name」');
      await _load();
    });
  }

  /// 新建空文件：通过上传 0 字节内容实现（DSM WebAPI 无直接建空文件接口）。
  Future<void> _newFile() async {
    final name = await showInputDialog(context, title: '新建文件', hint: '文件名，例如 notes.txt');
    if (name == null || name.trim().isEmpty) return;
    await _perform(() async {
      await context.read<AppState>().service!.client.uploadStream(
            filename: name.trim(),
            stream: Stream.value(<int>[]),
            length: 0,
            destDir: _path,
          );
      if (!mounted) return;
      showToast(context, '已创建「${name.trim()}」');
      await _load();
    });
  }

  /// 解压：让用户选目标位置，并确认解压后的文件夹名。
  ///
  /// 文件夹名默认取压缩包名（去掉扩展名）；目标目录已存在同名文件夹时，
  /// 不直接覆盖，而是提示用户改名——避免解压内容混进已有目录。
  /// 三个按钮都放在内容区里等宽竖排，避免 AlertDialog actions 因主题最小尺寸导致大小不一。
  Future<void> _extract(FileEntry entry) async {
    // 默认文件夹名 = 压缩包名去掉扩展名（多层扩展如 .tar.gz 也一并去掉）。
    var defaultName = entry.name;
    final lower = defaultName.toLowerCase();
    for (final ext in const ['.tar.gz', '.tar.bz2', '.tar.xz', '.tar.zst']) {
      if (lower.endsWith(ext)) {
        defaultName = defaultName.substring(0, defaultName.length - ext.length);
        break;
      }
    }
    if (defaultName == entry.name) {
      final dot = defaultName.lastIndexOf('.');
      if (dot > 0) defaultName = defaultName.substring(0, dot);
    }

    String dest = _path;
    final nameController = TextEditingController(text: defaultName);
    final nameFocus = FocusNode();
    // 在 await 之前取出 service，避免跨异步使用 BuildContext。
    final service = context.read<AppState>().service!;
    // 目标目录里已有的同名条目名（用于冲突提示）。
    Set<String> existingNames = const {};
    try {
      final siblings = await service.files(dest);
      existingNames = siblings.map((e) => e.name.toLowerCase()).toSet();
    } catch (_) {
      // 读不到目录内容时不阻断流程，解压时由 DSM 报错。
    }
    if (!mounted) {
      nameController.dispose();
      nameFocus.dispose();
      return;
    }

    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final c = ctx.colors;
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final current = nameController.text.trim();
            final conflict = current.isNotEmpty && existingNames.contains(current.toLowerCase());
            return AlertDialog(
              title: Text('解压「${entry.name}」', style: ctx.texts.titleMedium),
              content: SizedBox(
                width: 300,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('请选择解压后的目标位置。', style: ctx.texts.bodySmall?.copyWith(color: c.textTertiary)),
                    const SizedBox(height: 12),
                    TextField(
                      controller: nameController,
                      focusNode: nameFocus,
                      decoration: InputDecoration(
                        labelText: '解压后的文件夹名',
                        hintText: defaultName,
                        errorText: conflict ? '「$current」已存在，请换个名称' : null,
                      ),
                      onChanged: (_) => setDialogState(() {}),
                    ),
                    const SizedBox(height: 16),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(44)),
                      // 名称为空或与已有目录冲突时不允许继续。
                      onPressed: (current.isEmpty || conflict) ? null : () => Navigator.pop(ctx, 'current'),
                      icon: const Icon(Icons.folder_open_rounded, size: 18),
                      label: const Text('解压到当前文件夹'),
                    ),
                    const SizedBox(height: 8),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(44)),
                      onPressed: (current.isEmpty || conflict) ? null : () => Navigator.pop(ctx, 'pick'),
                      icon: const Icon(Icons.drive_folder_upload_outlined, size: 18),
                      label: const Text('选择其他位置'),
                    ),
                    const SizedBox(height: 8),
                    TextButton(
                      style: TextButton.styleFrom(minimumSize: const Size.fromHeight(44)),
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('取消'),
                    ),
                  ],
                ),
              ),
              contentPadding: const EdgeInsets.fromLTRB(22, 18, 22, 20),
            );
          },
        );
      },
    );
    final folderName = nameController.text.trim();
    nameController.dispose();
    nameFocus.dispose();
    if (choice == null || !mounted) return;
    if (choice == 'pick') {
      // 从当前目录开始选择，返回键在起点直接退出。
      final picked = await Navigator.of(context).push<String>(appRoute(FolderPickerPage(initialPath: _path, title: '选择解压位置')));
      if (picked == null) return;
      dest = picked;
      // 换了目标目录，之前查的同名列表作废，需要重新确认一次。
      try {
        final siblings = await service.files(dest);
        if (siblings.any((e) => e.name.toLowerCase() == folderName.toLowerCase())) {
          if (!mounted) return;
          showErrorToast(context, '「$folderName」已存在，请重新选择位置或更改名称');
          return;
        }
      } catch (_) {
        // 读不到就交给 DSM 报错。
      }
      if (!mounted) return;
    }
    final target = dest.endsWith('/') ? '$dest$folderName' : '$dest/$folderName';
    await _perform(() async {
      // 先建出目标文件夹，再解压到里面：DSM 的 Extract 不会自动创建目录。
      await service.createFolder(dest, folderName);
      await service.extract(entry.path, target, overwrite: true);
      if (!mounted) return;
      showToast(context, '已解压到 $target');
      await _load();
    });
  }

  /// 右下角主按钮：展开上传 / 新建文件夹 / 新建文件 / 预览开关。
  void _showActions() {
    showAppSheet(
      context,
      title: '文件操作',
      subtitle: '当前位置：$_path',
      children: [
        SheetAction(icon: Icons.upload_rounded, label: '上传文件', subtitle: '从本机选择文件上传', onTap: () {
          Navigator.pop(context);
          _upload();
        }),
        SheetAction(icon: Icons.create_new_folder_outlined, label: '新建文件夹', onTap: () {
          Navigator.pop(context);
          _newFolder();
        }),
        SheetAction(icon: Icons.note_add_outlined, label: '新建文件', subtitle: '创建一个空文件', onTap: () {
          Navigator.pop(context);
          _newFile();
        }),
        SheetAction(
          icon: _previewMode ? Icons.view_list_rounded : Icons.grid_view_rounded,
          label: _previewMode ? '列表视图' : '九宫格视图',
          subtitle: _previewMode ? '切换为逐行列表' : '切换为缩略图九宫格',
          onTap: () {
            Navigator.pop(context);
            setState(() => _previewMode = !_previewMode);
          },
        ),
      ],
    );
  }

  Future<void> _upload() async {
    final files = await FilePicker.pickFiles();
    if (files.isEmpty) return;
    if (!mounted) return;
    final service = context.read<AppState>().service!;
    final progress = ValueNotifier<double>(0);
    final status = ValueNotifier<String>('准备上传…');
    BuildContext? dialogContext;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        dialogContext = ctx;
        return AlertDialog(
          title: const Text('上传文件'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ValueListenableBuilder<double>(
                valueListenable: progress,
                builder: (_, value, __) => LinearProgressIndicator(value: value.clamp(0, 1)),
              ),
              const SizedBox(height: 12),
              ValueListenableBuilder<String>(
                valueListenable: status,
                builder: (_, value, __) => Text(value, style: context.texts.bodySmall),
              ),
            ],
          ),
        );
      },
    );
    final started = DateTime.now();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    var success = 0;
    var failed = 0;
    var firstError = '';
    final failedNames = <String>[];
    for (var i = 0; i < files.length; i++) {
      final file = files[i];
      status.value = '正在上传 ${i + 1}/${files.length}：${file.name}';
      try {
        await service.uploadStream(
          filename: file.name,
          stream: file.xFile.openRead(),
          length: await file.xFile.length(),
          destDir: _path,
          onProgress: (sent, total) {
            final fileFraction = total <= 0 ? 1.0 : (sent / total).clamp(0.0, 1.0);
            progress.value = ((i + fileFraction) / files.length).clamp(0.0, 1.0);
          },
        );
        success++;
      } catch (e) {
        failed++;
        failedNames.add(file.name);
        if (firstError.isEmpty) firstError = '$e';
      }
    }
    if (failed > 0) status.value = '上传失败：$firstError';
    final elapsed = DateTime.now().difference(started);
    if (elapsed < const Duration(milliseconds: 700)) {
      await Future<void>.delayed(const Duration(milliseconds: 700) - elapsed);
    }
    if (dialogContext != null && dialogContext!.mounted && Navigator.of(dialogContext!).canPop()) {
      Navigator.of(dialogContext!).pop();
    }
    progress.dispose();
    status.dispose();
    if (!mounted) return;
    if (failed == 0) {
      showToast(context, '已上传 $success 个文件');
    } else {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('上传失败'),
          content: SelectableText(
            '目标：$_path\n文件：${failedNames.join('、')}\n\n错误：$firstError',
            style: context.texts.bodySmall,
          ),
          actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭'))],
        ),
      );
    }
    if (success > 0) await _load();
  }

  Future<void> _perform(Future<void> Function() action) async {
    try {
      await action();
    } on DsmException catch (e) {
      if (mounted) showErrorToast(context, e.message);
    } catch (e) {
      if (mounted) showToast(context, '$e', icon: Icons.error_outline_rounded);
    }
  }

  /// 用相册的通用查看页打开图片，支持同目录左右滑动、分享/生成链接/保存。
  void _openImage(FileEntry entry) {
    final service = context.read<AppState>().service;
    final images = _visible.where((e) => !e.isDir && e.kind == FileKind.image).toList();
    PhotoItem toItem(FileEntry e) => PhotoItem(
          id: e.path,
          name: e.name,
          size: e.size,
          takenAt: e.mtime,
          createdAt: e.mtime,
          path: e.path,
          thumbUrl: service?.thumbnailUri(e.path, size: 'small').toString() ?? '',
          originalUrl: service?.downloadUri(e.path, open: true).toString() ?? '',
        );
    final index = images.indexWhere((e) => e.path == entry.path);
    Navigator.of(context).push(appRoute(PhotoViewerPage(
      items: images.map(toItem).toList(),
      initialIndex: index < 0 ? 0 : index,
      sourceType: PhotoSourceType.folder,
    )));
  }

  Future<void> _open(FileEntry entry) async {
    if (entry.isDir) return _enterFolder(entry);
    if (entry.kind == FileKind.image) {
      _openImage(entry);
      return;
    }
    if (entry.kind == FileKind.video) {
      _openVideo(entry);
      return;
    }
    if (entry.kind == FileKind.audio) {
      _openAudio(entry);
      return;
    }
    if (entry.kind == FileKind.document) {
      Navigator.of(context).push(appRoute(FileViewerPage(entry: entry)));
      return;
    }
    if (entry.kind == FileKind.archive) {
      // 压缩包不做预览（大包解析会卡顿），直接让用户选择解压方式。
      _extract(entry);
      return;
    }
    _showFileActions(entry);
  }

  VideoItem _videoItemOf(FileEntry entry, dynamic service) => VideoItem(
        id: entry.path,
        name: entry.name,
        streamUrl: service.downloadUri(entry.path, open: true).toString(),
        path: entry.path,
        size: entry.size,
      );

  /// 视频封面：详情页截下来的 20% 帧（本地缓存）优先，其次 DSM 缩略图，都没有就回落类型图标。
  Future<Uint8List?> _frameOf(FileEntry entry) => _frameCache.putIfAbsent(
        entry.path,
        () => VideoProbe.readCache(VideoItem(
          id: entry.path,
          name: entry.name,
          streamUrl: '',
          path: entry.path,
          size: entry.size,
        )),
      );

  /// 视频封面读不到时的回落图标（与其它文件类型的图标风格保持一致）。
  Widget _videoIcon(FileEntry e, dynamic c) => Center(
        child: Icon(visualFor(e.kind, extension: e.extension).icon, size: 34, color: c.primary),
      );

  /// 进入播放页前先探测能否播放：未下载完成、格式不支持、文件损坏都会在这里被拦下，
  /// 只提示不进去，避免用户看到黑屏或报错。
  Future<void> _openVideo(FileEntry entry) async {
    final service = context.read<AppState>().service;
    if (service == null || _probingPath != null) return;
    final item = _videoItemOf(entry, service);
    setState(() => _probingPath = entry.path);
    showToast(context, '正在检查视频…', icon: Icons.hourglass_empty_rounded);
    final outcome = await VideoProbe.check(item);
    if (!mounted) return;
    setState(() => _probingPath = null);
    VideoItem resolved = item;
    if (!outcome.playable) {
      // DSM 7.2.2+ 无服务端转码：尝试 Photos / 旧版 Video Station 预生成的版本。
      final fallback = await DsmTranscodeFallback.findPlayable(item, service);
      if (!mounted) return;
      if (fallback != null) {
        resolved = fallback;
        showToast(context, '已使用 DSM 预生成的兼容版本（画质可能较低）');
      } else {
        ScaffoldMessenger.of(context).clearSnackBars();
        await DsmTranscodeFallback.explain(context);
        return;
      }
    }
    ScaffoldMessenger.of(context).clearSnackBars();
    // 选集 = 当前目录里的全部视频，顺序沿用列表排序。
    final videos = _visible.where((e) => !e.isDir && e.kind == FileKind.video).toList();
    final index = videos.indexWhere((e) => e.path == entry.path);
    await Navigator.of(context).push(appRoute(VideoPlayerPage(
      item: resolved,
      episodes: videos.map((e) => _videoItemOf(e, service)).toList(),
      initialIndex: index < 0 ? 0 : index,
    )));
  }  void _openAudio(FileEntry entry) {
    final tracks = _visible.where((e) => !e.isDir && e.kind == FileKind.audio).toList();
    if (tracks.isEmpty) return;
    final index = tracks.indexWhere((e) => e.path == entry.path);
    Navigator.of(context).push(appRoute(AudioPlayerPage(
      tracks: tracks,
      initialIndex: index < 0 ? 0 : index,
    )));
  }

  void _showFileActions(FileEntry entry) {
    showAppSheet(
      context,
      title: entry.name,
      subtitle: entry.isDir ? '文件夹' : formatBytes(entry.size),
      children: [
        SheetAction(
          icon: Icons.share_rounded,
          label: '创建共享链接',
          subtitle: '生成群晖共享链接，可发给朋友',
          onTap: () {
            Navigator.pop(context);
            _shareLink(entry);
          },
        ),
        if (!entry.isDir && entry.kind == FileKind.archive)
          SheetAction(icon: Icons.unarchive_rounded, label: '解压', subtitle: '选择解压目标位置', onTap: () {
            Navigator.pop(context);
            _extract(entry);
          }),
        if (!entry.isDir)
          SheetAction(
            icon: Icons.download_rounded,
            label: '下载到本机',
            onTap: () async {
              Navigator.pop(context);
              await _download(entry);
            },
          ),
        SheetAction(
          icon: Icons.drive_file_rename_outline_rounded,
          label: '重命名',
          onTap: () async {
            Navigator.pop(context);
            final name = await showInputDialog(context, title: '重命名', initial: entry.name, hint: '新名称');
            if (name == null) return;
            await _perform(() async {
              await context.read<AppState>().service!.rename(entry.path, name);
              if (!mounted) return;
              showToast(context, '已重命名');
              await _load();
            });
          },
        ),
        SheetAction(
          icon: Icons.info_outline_rounded,
          label: '详细信息',
          onTap: () {
            Navigator.pop(context);
            showAppSheet(
              context,
              title: entry.name,
              children: [
                SoftCard(
                  shadow: false,
                  color: context.colors.surfaceAlt,
                  child: Column(
                    children: [
                      InfoRow(label: '路径', value: entry.path),
                      InfoRow(label: '类型', value: visualFor(entry.kind, extension: entry.extension).label),
                      InfoRow(label: '大小', value: entry.isDir ? '—' : formatBytes(entry.size)),
                      InfoRow(label: '修改时间', value: entry.mtime == null ? '—' : '${entry.mtime!.year}-${entry.mtime!.month}-${entry.mtime!.day} ${entry.mtime!.hour.toString().padLeft(2, '0')}:${entry.mtime!.minute.toString().padLeft(2, '0')}'),
                      InfoRow(label: '所有者', value: entry.owner.isEmpty ? '—' : entry.owner),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
        SheetAction(
          icon: Icons.delete_outline_rounded,
          label: '删除',
          danger: true,
          onTap: () async {
            Navigator.pop(context);
            final ok = await showConfirm(context, title: '删除「${entry.name}」？', message: '删除后可在 DSM 的回收站中找回（如已启用）。', confirmText: '删除', danger: true);
            if (!ok) return;
            await _perform(() async {
              await context.read<AppState>().service!.delete([entry.path]);
              if (!mounted) return;
              showToast(context, '已删除');
              await _load();
            });
          },
        ),
      ],
    );
  }

  Future<void> _download(FileEntry entry) async {
    final state = context.read<AppState>();
    if (state.demo) {
      showToast(context, '演示模式不会真正下载文件', icon: Icons.info_outline_rounded);
      return;
    }
    final uri = state.service!.downloadUri(entry.path);
    final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!ok && mounted) showToast(context, '无法打开下载链接', icon: Icons.error_outline_rounded);
  }

  Future<void> _shareLink(FileEntry entry) async {
    final service = context.read<AppState>().service;
    if (service == null) return;
    final options = await showShareOptions(context, fileName: entry.name);

    if (options == null) return;
    final expireDate = options.days <= 0 ? null : DateTime.now().add(Duration(days: options.days));
    try {
      final link = await service.createSharingLink(
        entry.path,
        password: options.password,
        expireDate: expireDate,
        expireTimes: options.times,
      );
      if (!mounted) return;
      await showAppSheet(
        context,
        title: '共享链接已创建',
        subtitle: entry.name,
        children: [
          SoftCard(
            shadow: false,
            color: context.colors.surfaceAlt,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(link.url, style: context.texts.bodySmall?.copyWith(color: context.colors.textPrimary, height: 1.5)),
                const SizedBox(height: 8),
                Text(
                  [
                    if (expireDate != null) '有效期至 ${expireDate.year}-${expireDate.month.toString().padLeft(2, '0')}-${expireDate.day.toString().padLeft(2, '0')}' else '有效期：永久',
                    if (options.password != null) '密码保护已开启',
                    if (options.times != null) '限制访问 ${options.times} 次',
                  ].join(' · '),
                  style: context.texts.labelSmall?.copyWith(color: context.colors.textTertiary, height: 1.5),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: link.url));
                    if (mounted) showToast(context, '链接已复制');
                  },
                  icon: const Icon(Icons.copy_rounded, size: 18),
                  label: const Text('复制链接'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: FilledButton.icon(
                  onPressed: () => launchUrl(Uri.parse(link.url), mode: LaunchMode.externalApplication),
                  icon: const Icon(Icons.open_in_new_rounded, size: 18),
                  label: const Text('打开链接'),
                ),
              ),
            ],
          ),
        ],
      );
    } on DsmException catch (e) {
      if (mounted) showErrorToast(context, e.message);
    }
  }
  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final entries = _visible;
    final folders = entries.where((e) => e.isDir).length;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: PageScaffold(
        child: Column(
          children: [
            DetailHeader(
              title: _title,
              subtitle: _path.isEmpty ? '共享文件夹' : '$_path · $folders 个文件夹，${entries.length - folders} 个文件',
              onBack: _goUp,
              actions: [
                CircleIconButton(icon: Icons.refresh_rounded, onTap: _load, size: 20),
              ],
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
              child: SearchPill(
                controller: _searchController,
                hint: '搜索当前文件夹',
                onChanged: (v) => setState(() => _query = v.trim()),
              ),
            ),
            Expanded(child: _buildBody(entries)),
          ],
        ),
      ),
      floatingActionButton: Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: FloatingActionButton.extended(
          onPressed: _showActions,
          backgroundColor: c.primary,
          foregroundColor: Colors.white,
          elevation: 3,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          icon: const Icon(Icons.add_rounded, size: 22),
          label: Text('新建', style: context.texts.titleSmall?.copyWith(color: Colors.white)),
        ),
      ),
    );
  }

  Widget _buildBody(List<FileEntry> entries) {
    final c = context.colors;
    final service = context.read<AppState>().service;
    final thumbHeaders = service?.imageHeaders ?? const <String, String>{};
    if (_loading) {
      return Center(child: SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.4, color: c.primary)));
    }
    if (_error != null) {
      return Center(
        child: EmptyHint(
          icon: Icons.cloud_off_rounded,
          title: '无法读取此文件夹',
          subtitle: _error,
          action: FilledButton(
            onPressed: _load,
            style: FilledButton.styleFrom(minimumSize: const Size(120, 42)),
            child: const Text('重试'),
          ),
        ),
      );
    }
    if (entries.isEmpty) {
      return const Center(child: EmptyHint(icon: Icons.folder_open_rounded, title: '这里还是空的', subtitle: '上传文件或新建文件夹开始使用'));
    }
    return RefreshIndicator(
      onRefresh: _load,
      color: c.primary,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(parent: BouncingScrollPhysics()),
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 110),
        children: [
          _PathChips(path: _path, onTap: (target) async {
            setState(() {
              _path = target.isEmpty ? widget.initialPath : target;
              _title = _nameOf(_path);
            });
            await _load();
          }),
          const SizedBox(height: 6),
          if (_previewMode)
            GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 3, mainAxisSpacing: 10, crossAxisSpacing: 10, childAspectRatio: 0.82),
              itemCount: entries.length > 400 ? 400 : entries.length,
              itemBuilder: (context, i) {
                final e = entries[i];
                final isVideo = e.kind == FileKind.video;
                final thumbUri = e.kind == FileKind.image || isVideo
                    ? service?.thumbnailUri(e.path, size: 'small')
                    : null;
                final thumb = GestureDetector(
                  onTap: _probingPath == e.path ? null : () => _open(e),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: Container(
                      decoration: BoxDecoration(color: c.surfaceAlt, borderRadius: BorderRadius.circular(14)),
                      child: Column(
                        children: [
                          Expanded(
                            child: thumbUri != null
                                ? (isVideo
                                    ? FutureBuilder<Uint8List?>(
                                        future: _frameOf(e),
                                        builder: (context, snap) {
                                          final bytes = snap.data;
                                          final cached = (bytes != null && bytes.isNotEmpty)
                                              ? Image.memory(bytes, fit: BoxFit.cover, width: double.infinity, cacheWidth: 360,
                                                  errorBuilder: (_, __, ___) => _videoIcon(e, c))
                                              : _videoIcon(e, c);
                                          // 有 DSM 封面优先，加载失败才用本地 20% 截图，最后才是默认图标。
                                          return Image.network(thumbUri.toString(), headers: thumbHeaders, fit: BoxFit.cover, width: double.infinity, cacheWidth: 360,
                                              errorBuilder: (_, __, ___) => cached);
                                        },
                                      )
                                    : Image.network(thumbUri.toString(), headers: thumbHeaders, fit: BoxFit.cover, width: double.infinity, cacheWidth: 360,
                                        errorBuilder: (_, __, ___) => Icon(visualFor(e.kind, extension: e.extension).icon, size: 34, color: c.textTertiary)))
                                : Center(child: Icon(visualFor(e.kind, extension: e.extension).icon, size: 34, color: e.kind == FileKind.image ? c.textTertiary : c.primary)),
                          ),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                            child: Text(e.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.texts.labelSmall?.copyWith(fontSize: 10.5)),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
                return thumb;
              },
            )
          else
            SoftCard(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Column(
                children: [
                  for (var i = 0; i < entries.length && i < 400; i++) ...[
                    if (i > 0) Divider(height: 1, indent: 68, color: c.border.withValues(alpha: 0.55)),
                    if (entries[i].kind == FileKind.video)
                      FutureBuilder<Uint8List?>(
                        future: _frameOf(entries[i]),
                        builder: (context, snap) => FileEntryTile(
                          entry: entries[i],
                          onTap: _probingPath == entries[i].path ? null : () => _open(entries[i]),
                          onMore: () => _showFileActions(entries[i]),
                          showMore: false,
                          thumbnailUrl: service?.thumbnailUri(entries[i].path, size: 'small').toString(),
                          thumbnailHeaders: thumbHeaders,
                          thumbnailBytes: snap.data,
                          trailing: Icon(Icons.chevron_right_rounded, size: 17, color: c.textTertiary.withValues(alpha: 0.7)),
                        ),
                      )
                    else
                      FileEntryTile(
                        entry: entries[i],
                        onTap: () => _open(entries[i]),
                        onMore: () => _showFileActions(entries[i]),
                        showMore: false,
                        thumbnailUrl: entries[i].kind == FileKind.image ? service?.thumbnailUri(entries[i].path, size: 'small').toString() : null,
                        thumbnailHeaders: thumbHeaders,
                        trailing: Icon(Icons.chevron_right_rounded, size: 17, color: c.textTertiary.withValues(alpha: 0.7)),
                      ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _PathChips extends StatelessWidget {
  final String path;
  final ValueChanged<String> onTap;
  const _PathChips({required this.path, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final parts = path.split('/').where((e) => e.isNotEmpty).toList();
    final chips = <Widget>[];
    for (var i = 0; i < parts.length; i++) {
      final target = '/${parts.take(i + 1).join('/')}';
      final isLast = i == parts.length - 1;
      chips.add(
        GestureDetector(
          onTap: () => onTap(target),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
            child: Text(
              parts[i],
              style: context.texts.labelMedium?.copyWith(
                color: isLast ? c.textPrimary : c.textTertiary,
                fontWeight: isLast ? FontWeight.w600 : FontWeight.w500,
                fontSize: 11.5,
              ),
            ),
          ),
        ),
      );
      if (!isLast) {
        chips.add(Icon(Icons.chevron_right_rounded, size: 14, color: c.textTertiary.withValues(alpha: 0.6)));
      }
    }
    return SizedBox(
      height: 30,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        children: chips,
      ),
    );
  }
}
