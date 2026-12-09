import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:provider/provider.dart';

import '../dsm/dsm_client.dart';
import '../docker/docker_icons.dart';
import '../dsm/models.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../widgets/app_icon_tile.dart';
import '../widgets/feedback.dart';
import '../widgets/surfaces.dart';
import '../widgets/ui_kit.dart';

class DockerPage extends StatefulWidget {
  const DockerPage({super.key});

  @override
  State<DockerPage> createState() => _DockerPageState();
}

class _DockerPageState extends State<DockerPage> {
  List<DockerContainer> _containers = [];
  List<DockerImage> _images = [];
  bool _loading = true;
  String? _error;
  int _tab = 0;
  final Set<String> _busy = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    final service = context.read<AppState>().service;
    if (service == null) return;
    setState(() => _loading = true);
    try {
      final results = await Future.wait([
        service.dockerContainers(),
        service.dockerImages(),
      ]);
      if (!mounted) return;
      setState(() {
        _containers = results[0] as List<DockerContainer>;
        _images = results[1] as List<DockerImage>;
        _loading = false;
        _error = null;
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

  Future<void> _action(DockerContainer container, String action) async {
    final service = context.read<AppState>().service!;
    setState(() => _busy.add(container.name));
    try {
      await service.dockerAction(container.name, action);
      if (!mounted) return;
      showToast(context, switch (action) {
        'start' => '${container.name} 已启动',
        'stop' => '${container.name} 已停止',
        'restart' => '${container.name} 已重启',
        'delete' => '${container.name} 已删除',
        _ => '操作完成',
      });
      await _load();
    } on DsmException catch (e) {
      if (mounted) showErrorToast(context, e.message);
    } finally {
      if (mounted) setState(() => _busy.remove(container.name));
    }
  }

  Future<void> _pull() async {
    final state = context.read<AppState>();
    final repository = TextEditingController();
    final tag = TextEditingController(text: 'latest');
    final mirror = TextEditingController(text: state.dockerMirror);
    await showAppSheet(
      context,
      title: '拉取镜像',
      subtitle: '从当前 Docker 仓库拉取镜像',
      children: [
        TextField(controller: repository, decoration: const InputDecoration(hintText: '镜像名称，例如 nginx 或 grafana/grafana')),
        const SizedBox(height: 10),
        TextField(controller: tag, decoration: const InputDecoration(hintText: '标签，默认 latest')),
        const SizedBox(height: 10),
        TextField(
          controller: mirror,
          decoration: const InputDecoration(hintText: '镜像加速站（可选），如 docker.m.daocloud.io'),
        ),
        const SizedBox(height: 4),
        Text('Docker Hub 镜像会自动拼接加速站前缀；带域名的镜像保持原样。', style: context.texts.labelSmall?.copyWith(color: context.colors.textTertiary, fontSize: 10.5)),
        const SizedBox(height: 16),
        FilledButton(
          onPressed: () async {
            var repo = repository.text.trim();
            final imageTag = tag.text.trim().isEmpty ? 'latest' : tag.text.trim();
            final prefix = mirror.text.trim().replaceAll(RegExp(r'/+$'), '');
            if (repo.isEmpty) return;
            await state.setDockerMirror(prefix);
            if (!mounted) return;
            if (prefix.isNotEmpty && !repo.split('/').first.contains('.')) {
              repo = '$prefix/$repo';
            }
            Navigator.pop(context);
            try {
              await context.read<AppState>().service!.dockerPull(repo, imageTag);
              if (mounted) showToast(context, '已开始拉取 $repo:$imageTag');
              await _load();
            } on DsmException catch (e) {
              if (mounted) showErrorToast(context, e.message);
            }
          },
          child: const Text('开始拉取'),
        ),
      ],
    );
    repository.dispose();
    tag.dispose();
    mirror.dispose();
  }

  Future<DockerImage?> _pickDockerImage() {
    return showModalBottomSheet<DockerImage>(
      context: context,
      backgroundColor: context.colors.surface,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 10),
              child: Row(
                children: [
                  Text('选择已有镜像', style: context.texts.titleMedium),
                  const Spacer(),
                  Text('${_images.length} 个', style: context.texts.labelSmall?.copyWith(color: context.colors.textTertiary)),
                ],
              ),
            ),
            Flexible(
              child: ListView.separated(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                itemCount: _images.length,
                separatorBuilder: (_, __) => const Divider(height: 1),
                itemBuilder: (context, index) {
                  final image = _images[index];
                  return ListTile(
                    leading: DockerIconWidget(name: image.displayName, image: image.displayName, active: true),
                    title: Text(image.displayName, maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text(formatBytes(image.size), style: context.texts.labelSmall),
                    onTap: () => Navigator.pop(context, image),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _create() async {
    if (_images.isEmpty) {
      showToast(context, '还没有镜像，请先拉取镜像', icon: Icons.info_outline_rounded);
      return;
    }
    final selected = await _pickDockerImage();
    if (selected == null || !mounted) return;
    final name = TextEditingController();
    final hostPort = TextEditingController();
    final containerPort = TextEditingController();
    final hostPath = TextEditingController();
    final containerPath = TextEditingController();
    final env = TextEditingController();
    var autoRestart = true;

    await showAppSheet(
      context,
      title: '创建容器',
      subtitle: '使用 DSM Container Manager 的配置接口',
      children: [
        TextField(controller: name, decoration: const InputDecoration(hintText: '容器名称')),
        const SizedBox(height: 10),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
          decoration: BoxDecoration(color: context.colors.surfaceAlt, borderRadius: BorderRadius.circular(14)),
          child: Row(
            children: [
              Icon(Icons.inventory_2_rounded, size: 18, color: context.colors.primary),
              const SizedBox(width: 8),
              Expanded(child: Text(selected.displayName, style: context.texts.bodyMedium)),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(child: TextField(controller: hostPort, keyboardType: TextInputType.number, decoration: const InputDecoration(hintText: '主机端口'))),
            const SizedBox(width: 8),
            Expanded(child: TextField(controller: containerPort, keyboardType: TextInputType.number, decoration: const InputDecoration(hintText: '容器端口'))),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(child: TextField(controller: hostPath, decoration: const InputDecoration(hintText: '主机目录，例如 /volume1/docker/app'))),
            const SizedBox(width: 8),
            Expanded(child: TextField(controller: containerPath, decoration: const InputDecoration(hintText: '容器目录，例如 /data'))),
          ],
        ),
        const SizedBox(height: 10),
        TextField(controller: env, maxLines: 3, minLines: 2, decoration: const InputDecoration(hintText: '环境变量，每行一个 KEY=VALUE（可选）')),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text('自动重启', style: context.texts.bodyMedium?.copyWith(color: context.colors.textPrimary, fontSize: 13)),
          value: autoRestart,
          onChanged: (v) => setState(() => autoRestart = v),
        ),
        const SizedBox(height: 8),
        FilledButton(
          onPressed: () async {
            final containerName = name.text.trim();
            final imageName = selected.displayName;
            if (containerName.isEmpty) {
              showToast(context, '请填写容器名称', icon: Icons.info_outline_rounded);
              return;
            }
            final profile = <String, dynamic>{
              'name': containerName,
              'image': imageName,
              'network': 'bridge',
              'restart': autoRestart ? 'unless-stopped' : 'no',
              'enable_auto_restart': autoRestart,
            };
            if (hostPort.text.trim().isNotEmpty && containerPort.text.trim().isNotEmpty) {
              profile['ports'] = [
                {'host_port': int.tryParse(hostPort.text.trim()) ?? hostPort.text.trim(), 'container_port': int.tryParse(containerPort.text.trim()) ?? containerPort.text.trim(), 'type': 'tcp'},
              ];
            }
            if (hostPath.text.trim().isNotEmpty && containerPath.text.trim().isNotEmpty) {
              profile['volumes'] = [
                {'host_dir': hostPath.text.trim(), 'container_dir': containerPath.text.trim(), 'type': 'bind'},
              ];
            }
            final envLines = env.text.split('\n').where((line) => line.contains('=')).toList();
            if (envLines.isNotEmpty) {
              profile['env'] = envLines.map((line) {
                final index = line.indexOf('=');
                return {'key': line.substring(0, index).trim(), 'value': line.substring(index + 1).trim()};
              }).toList();
            }
            Navigator.pop(context);
            try {
              await context.read<AppState>().service!.dockerCreate(profile);
              if (mounted) showToast(context, '已创建 $containerName');
              await _load();
            } on DsmException catch (e) {
              if (mounted) showErrorToast(context, e.message);
            }
          },
          child: const Text('创建容器'),
        ),
        const SizedBox(height: 8),
        Text(
          '创建失败通常表示镜像未拉取、端口/目录不可用，或当前 DSM 的 Container Manager 需要不同的参数格式。',
          style: context.texts.labelSmall?.copyWith(color: context.colors.textTertiary, height: 1.5),
        ),
      ],
    );
    name.dispose();
    hostPort.dispose();
    containerPort.dispose();
    hostPath.dispose();
    containerPath.dispose();
    env.dispose();
  }

  /// 容器详情：从 get 接口补全挂载、命令等信息后展示。
  Future<void> _showDetail(DockerContainer container) async {
    final service = context.read<AppState>().service;
    if (service == null) return;
    showAppSheet(
      context,
      title: '容器详情',
      subtitle: container.name,
      children: [
        FutureBuilder<DockerContainer>(
          future: service.dockerContainerDetail(container.name),
          builder: (ctx, snapshot) {
            final c = ctx.colors;
            if (snapshot.connectionState != ConnectionState.done) {
              return const Padding(
                padding: EdgeInsets.symmetric(vertical: 30),
                child: Center(child: CircularProgressIndicator(strokeWidth: 2.4)),
              );
            }
            final detail = snapshot.data ?? container;
            final mounts = detail.mounts;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SoftCard(
                  shadow: false,
                  color: c.surfaceAlt,
                  child: Column(
                    children: [
                      InfoRow(label: '状态', value: detail.status.isEmpty ? '未知' : detail.status),
                      const SizedBox(height: 8),
                      InfoRow(label: '镜像', value: detail.image.isEmpty ? '—' : detail.image),
                      const SizedBox(height: 8),
                      InfoRow(label: '端口映射', value: detail.ports.isEmpty ? '—' : detail.ports),
                      const SizedBox(height: 8),
                      InfoRow(label: '自动重启', value: detail.autoRestart ? '已开启' : '未开启'),
                      if (detail.id.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        InfoRow(label: '容器 ID', value: detail.id.length > 12 ? detail.id.substring(0, 12) : detail.id),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text('目录映射 · ${mounts.length}', style: ctx.texts.titleSmall),
                ),
                const SizedBox(height: 8),
                if (mounts.isEmpty)
                  SoftCard(
                    shadow: false,
                    color: c.surfaceAlt,
                    child: Text('没有挂载目录', style: ctx.texts.bodySmall?.copyWith(color: c.textTertiary)),
                  )
                else
                  for (final mount in mounts)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: SoftCard(
                        shadow: false,
                        color: c.surfaceAlt,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.folder_outlined, size: 16, color: c.primary),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: SelectableText(
                                    mount.hostPath.isEmpty ? '（匿名卷）' : mount.hostPath,
                                    style: ctx.texts.labelMedium?.copyWith(fontFamily: 'monospace'),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Row(
                              children: [
                                Icon(Icons.subdirectory_arrow_right_rounded, size: 16, color: c.textTertiary),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: SelectableText(
                                    mount.containerPath,
                                    style: ctx.texts.labelSmall?.copyWith(fontFamily: 'monospace', color: c.textSecondary),
                                  ),
                                ),
                                Text(mount.readOnly ? '只读' : '读写', style: ctx.texts.labelSmall?.copyWith(color: c.textTertiary)),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                if (detail.command.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  SoftCard(
                    shadow: false,
                    color: c.surfaceAlt,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('启动命令', style: ctx.texts.titleSmall),
                        const SizedBox(height: 6),
                        SelectableText(detail.command, style: ctx.texts.bodySmall?.copyWith(fontFamily: 'monospace', height: 1.4)),
                      ],
                    ),
                  ),
                ],
              ],
            );
          },
        ),
      ],
    );
  }

  Future<void> _showLogs(DockerContainer container) async {
    showAppSheet(
      context,
      title: '容器日志',
      subtitle: container.name,
      children: [
        FutureBuilder<String>(
          future: context.read<AppState>().service!.dockerLogs(container.name),
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const Padding(
                padding: EdgeInsets.symmetric(vertical: 30),
                child: Center(child: CircularProgressIndicator(strokeWidth: 2.4)),
              );
            }
            final logs = snapshot.data ?? '无法读取日志';
            return SoftCard(
              shadow: false,
              color: context.colors.surfaceAlt,
              child: SizedBox(
                height: 360,
                child: SingleChildScrollView(
                  child: SelectableText(
                    logs.isEmpty ? '暂无日志' : logs,
                    style: context.texts.bodySmall?.copyWith(fontFamily: 'Consolas', fontSize: 11, height: 1.5),
                  ),
                ),
              ),
            );
          },
        ),
      ],
    );
  }

  Future<void> _setIcon(String key) async {
    final state = context.read<AppState>();
    final mode = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('设置容器图标'),
        content: const Text('选择图标来源方式。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(onPressed: () => Navigator.pop(ctx, 'file'), child: const Text('从文件选择')),
          FilledButton(onPressed: () => Navigator.pop(ctx, 'url'), child: const Text('输入网址')),
        ],
      ),
    );
    if (mode == null) return;
    if (!mounted) return;
    String? value;
    if (mode == 'url') {
      value = await showInputDialog(context, title: '图标网址', hint: 'https://…/icon.png（留空还原）', initial: state.dockerIcons[key] ?? '');
    } else {
      final picked = await FilePicker.pickFiles(type: FileType.image);
      if (picked.isNotEmpty) value = picked.first.path;
    }
    if (value == null) return;
    await state.setDockerIcon(key, value.trim());
    if (mounted) showToast(context, value.trim().isEmpty ? '已还原默认图标' : '图标已更新');
  }

  void _showContainerActions(DockerContainer container) {
    showAppSheet(
      context,
      title: container.name,
      subtitle: '${container.image}${container.ports.isEmpty ? '' : ' · ${container.ports}'}',
      children: [
        if (!container.isRunning)
          SheetAction(icon: Icons.play_arrow_rounded, label: '启动容器', onTap: () {
            Navigator.pop(context);
            _action(container, 'start');
          }),
        if (container.isRunning)
          SheetAction(icon: Icons.stop_rounded, label: '停止容器', onTap: () {
            Navigator.pop(context);
            _action(container, 'stop');
          }),
        SheetAction(icon: Icons.restart_alt_rounded, label: '重启容器', onTap: () {
          Navigator.pop(context);
          _action(container, 'restart');
        }),
        SheetAction(icon: Icons.info_outline_rounded, label: '容器详情', subtitle: '镜像、端口、目录映射等', onTap: () {
          Navigator.pop(context);
          _showDetail(container);
        }),
        SheetAction(icon: Icons.article_outlined, label: '查看日志', onTap: () {
          Navigator.pop(context);
          _showLogs(container);
        }),
        SheetAction(icon: Icons.image_outlined, label: '设置容器图标', subtitle: '从文件选择，或输入图标网址', onTap: () {
          Navigator.pop(context);
          _setIcon(container.name);
        }),
        SheetAction(
          icon: Icons.delete_outline_rounded,
          label: '删除容器',
          danger: true,
          onTap: () async {
            Navigator.pop(context);
            final ok = await showConfirm(context, title: '删除 ${container.name}？', message: '仅删除容器，不会删除挂载的数据卷。', confirmText: '删除', danger: true);
            if (ok) _action(container, 'delete');
          },
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final running = _containers.where((c) => c.isRunning).length;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: PageScaffold(
        child: Column(
          children: [
            DetailHeader(
              title: 'Docker',
              subtitle: _loading ? '正在读取容器' : '$running 个运行中 · ${_containers.length} 个容器 · ${_images.length} 个镜像',
              actions: [
                CircleIconButton(icon: Icons.download_rounded, onTap: _pull, size: 20),
                const SizedBox(width: 2),
                CircleIconButton(icon: Icons.add_rounded, onTap: _create, size: 21),
                const SizedBox(width: 2),
                CircleIconButton(icon: Icons.refresh_rounded, onTap: _load, size: 20),
              ],
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 2, 20, 8),
              child: Row(
                children: [
                  _TabPill(label: '容器 ${_containers.length}', selected: _tab == 0, onTap: () => setState(() => _tab = 0)),
                  const SizedBox(width: 8),
                  _TabPill(label: '镜像 ${_images.length}', selected: _tab == 1, onTap: () => setState(() => _tab = 1)),
                ],
              ),
            ),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator(strokeWidth: 2.4))
                  : _error != null
                      ? Center(
                          child: EmptyHint(
                            icon: Icons.cloud_off_rounded,
                            title: '无法读取 Docker',
                            subtitle: _error,
                            action: FilledButton(onPressed: _load, child: const Text('重试')),
                          ),
                        )
                      : _tab == 0
                          ? _buildContainers(c)
                          : _buildImages(c),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildContainers(AppColors c) {
    if (_containers.isEmpty) {
      return EmptyHint(
        icon: Icons.widgets_rounded,
        title: '还没有容器',
        subtitle: '可以拉取镜像后创建容器',
        action: FilledButton(onPressed: _create, child: const Text('创建容器')),
      );
    }
    return RefreshIndicator(
      onRefresh: _load,
      color: c.primary,
      child: ListView.separated(
        physics: const AlwaysScrollableScrollPhysics(parent: BouncingScrollPhysics()),
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 40),
        itemCount: _containers.length,
        separatorBuilder: (_, __) => const SizedBox(height: 10),
        itemBuilder: (context, index) {
          final container = _containers[index];
          final statusColor = container.isRunning ? c.success : (container.isError ? c.danger : c.textTertiary);
          return SoftCard(
            padding: const EdgeInsets.fromLTRB(14, 13, 10, 13),
            radius: 20,
            onTap: () => _showContainerActions(container),
            child: Row(
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: (container.isRunning ? c.primary : c.textTertiary).withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: DockerIconWidget(
                    name: container.name,
                    image: container.image,
                    host: context.read<AppState>().server?.host ?? '',
                    ports: container.ports,
                    active: container.isRunning,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(container.name, style: context.texts.titleSmall?.copyWith(fontSize: 14.5), maxLines: 1, overflow: TextOverflow.ellipsis),
                      const SizedBox(height: 3),
                      Text(container.image, style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5), maxLines: 1, overflow: TextOverflow.ellipsis),
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Container(width: 6, height: 6, decoration: BoxDecoration(color: statusColor, shape: BoxShape.circle)),
                          const SizedBox(width: 5),
                          Text(container.statusLabel, style: context.texts.labelSmall?.copyWith(color: statusColor, fontSize: 10.5)),
                          if (container.ports.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(container.ports, style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5), maxLines: 1, overflow: TextOverflow.ellipsis),
                            ),
                          ] else if (container.memory > 0) ...[
                            const SizedBox(width: 8),
                            Text('${formatBytes(container.memory)} · ${container.cpu.toStringAsFixed(1)}%', style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5)),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
                if (_busy.contains(container.name))
                  const SizedBox(width: 24, height: 24, child: Padding(padding: EdgeInsets.all(3), child: CircularProgressIndicator(strokeWidth: 2)))
                else
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _action(container, container.isRunning ? 'stop' : 'start'),
                    icon: Icon(
                      container.isRunning ? Icons.pause_circle_outline_rounded : Icons.play_circle_outline_rounded,
                      size: 24,
                      color: container.isRunning ? c.textSecondary : c.primary,
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _buildImages(AppColors c) {
    if (_images.isEmpty) {
      return const EmptyHint(icon: Icons.image_rounded, title: '还没有镜像', subtitle: '点击右上角下载按钮拉取镜像');
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 40),
      itemCount: _images.length,
      separatorBuilder: (_, __) => const SizedBox(height: 10),
      itemBuilder: (context, index) {
        final image = _images[index];
        return SoftCard(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          radius: 18,
          child: Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(color: c.primary.withValues(alpha: 0.10), borderRadius: BorderRadius.circular(12)),
                child: DockerIconWidget(
                  name: image.displayName,
                  image: image.displayName,
                  host: context.read<AppState>().server?.host ?? '',
                  active: true,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(image.displayName, style: context.texts.titleSmall?.copyWith(fontSize: 13.5), maxLines: 1, overflow: TextOverflow.ellipsis),
                    const SizedBox(height: 3),
                    Text(formatBytes(image.size), style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5)),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _TabPill extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const _TabPill({required this.label, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? c.primary : c.surface,
          borderRadius: BorderRadius.circular(12),
          boxShadow: selected ? [BoxShadow(color: c.primary.withValues(alpha: 0.25), blurRadius: 10, offset: const Offset(0, 4))] : c.cardShadow,
        ),
        child: Text(label, style: context.texts.labelMedium?.copyWith(fontSize: 12, color: selected ? Colors.white : c.textSecondary)),
      ),
    );
  }
}

/// 容器/镜像图标：用户自定义 > 常见服务推断 > 默认 Docker 图标。

/// 容器/镜像图标：用户自定义 > 缓存 > favicon 嗅探 > CDN 推断 > 默认。
class DockerIconWidget extends StatefulWidget {
  final String name;
  final String image;
  final String host;
  final String ports;
  final bool active;
  const DockerIconWidget({
    super.key,
    required this.name,
    this.image = '',
    this.host = '',
    this.ports = '',
    required this.active,
  });

  @override
  State<DockerIconWidget> createState() => _DockerIconState();
}

class _DockerIconState extends State<DockerIconWidget> {
  String? _url;

  /// 图片加载失败后的重试次数。
  /// CDN（jsDelivr 等）偶发不可达，失败一次就永久停在默认图标体验很差。
  int _retries = 0;
  static const _maxRetries = 2;
  Timer? _retryTimer;

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(DockerIconWidget old) {
    super.didUpdateWidget(old);
    if (old.name != widget.name || old.image != widget.image || old.ports != widget.ports) {
      _retryTimer?.cancel();
      _retries = 0;
      _url = null;
      _resolve();
    }
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    super.dispose();
  }

  Future<void> _resolve() async {
    final state = context.read<AppState>();
    final custom = state.dockerIcons[widget.name] ?? (widget.image.isEmpty ? null : state.dockerIcons[widget.image]);
    if (custom != null && custom.isNotEmpty) {
      if (mounted) setState(() => _url = custom);
      return;
    }
    // 先看持久化缓存（同步可就绪），再走完整解析（favicon 嗅探 + 多 CDN）。
    final cachedUrl = DockerIconStore.cached(widget.image.isNotEmpty ? widget.image : widget.name);
    if (cachedUrl != null && cachedUrl != noneMarker && mounted) setState(() => _url = cachedUrl);
    final url = await DockerIconStore.resolve(
      name: widget.name,
      image: widget.image,
      host: widget.host,
      ports: widget.ports,
    );
    if (url != null && mounted) setState(() => _url = url);
  }

  /// 图片加载失败：稍后换掉 URL 再试，避免命中失败缓存。
  void _scheduleRetry() {
    if (_retries >= _maxRetries) return;
    _retries++;
    _retryTimer?.cancel();
    _retryTimer = Timer(Duration(milliseconds: 600 * _retries), () {
      if (!mounted) return;
      final url = _url;
      if (url == null || url.startsWith('/')) return;
      // 附加扰动参数，绕开 Image.network 对失败结果的缓存。
      final uri = Uri.tryParse(url);
      if (uri == null) return;
      setState(() {
        _url = uri.replace(queryParameters: {...uri.queryParameters, '_r': '$_retries'}).toString();
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fallback = Icon(Icons.widgets_rounded, size: 21, color: widget.active ? c.primary : c.textTertiary);
    final url = _url;
    if (url == null || url.isEmpty) return fallback;
    final image = url.startsWith('/')
        ? Image.file(File(url), width: 24, height: 24, fit: BoxFit.contain, errorBuilder: (_, __, ___) => fallback)
        : Image.network(
            url,
            width: 24,
            height: 24,
            fit: BoxFit.contain,
            cacheWidth: 96,
            errorBuilder: (_, __, ___) {
              _scheduleRetry();
              return fallback;
            },
          );
    return ClipRRect(borderRadius: BorderRadius.circular(6), child: image);
  }
}
