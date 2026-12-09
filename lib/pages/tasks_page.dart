import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../dsm/dsm_client.dart';
import '../dsm/models.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../widgets/feedback.dart';
import '../widgets/app_icon_tile.dart';
import '../widgets/surfaces.dart';
import '../widgets/ui_kit.dart';

class TasksPage extends StatefulWidget {
  const TasksPage({super.key});

  @override
  State<TasksPage> createState() => _TasksPageState();
}

class _TasksPageState extends State<TasksPage> {
  List<ScheduledTask> _tasks = [];
  bool _loading = true;
  String? _error;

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
      final tasks = await service.tasks();
      if (!mounted) return;
      setState(() {
        _tasks = tasks;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  Future<void> _toggle(ScheduledTask task, bool enabled) async {
    try {
      await context.read<AppState>().service!.toggleTask(task.id, enabled);
      if (!mounted) return;
      showToast(context, enabled ? '已启用「${task.name}」' : '已停用「${task.name}」');
      await _load();
    } on DsmException catch (e) {
      if (mounted) showErrorToast(context, e.message);
    }
  }

  Future<void> _run(ScheduledTask task) async {
    try {
      await context.read<AppState>().service!.runTask(task.id);
      if (mounted) showToast(context, '已执行「${task.name}」');
    } on DsmException catch (e) {
      if (mounted) showErrorToast(context, e.message);
    }
  }

  Future<void> _delete(ScheduledTask task) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除计划任务'),
        content: Text('确定删除「${task.name}」？'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('删除')),
        ],
      ),
    );
    if (ok != true) return;
    if (!mounted) return;
    try {
      await context.read<AppState>().service!.deleteTask(task.id);
      if (!mounted) return;
      showToast(context, '已删除「${task.name}」');
      await _load();
    } on DsmException catch (e) {
      if (mounted) showErrorToast(context, e.message);
    }
  }

  /// 编辑计划任务：参考 DSM 网页版的「常规 / 计划 / 任务设置」三标签。
  ///
  /// 早先只有一个名称 + cron 输入框，执行权限、启用状态、重复方式都改不了。
  Future<void> _edit(ScheduledTask task) async {
    final service = context.read<AppState>().service;
    if (service == null) return;
    // 执行用户列表：读取失败不阻断编辑，只是不提供下拉选项。
    List<DsmUser> users = const [];
    try {
      users = await service.users();
    } catch (_) {}
    if (!mounted) return;

    final nameCtrl = TextEditingController(text: task.name);
    final schedule = (task.raw['schedule'] as Map?)?.cast<String, dynamic>() ?? const {};
    final cron = (schedule['cron'] as Map?)?.cast<String, dynamic>() ?? const {};
    final initialCron = cron.isNotEmpty
        ? '${cron['minute'] ?? '*'} ${cron['hour'] ?? '*'} ${cron['day_of_month'] ?? '*'} ${cron['month'] ?? '*'} ${cron['day_of_week'] ?? '*'}'
        : '';
    final cronCtrl = TextEditingController(text: initialCron);
    var enabled = task.enabled;
    var owner = '${task.raw['owner'] ?? task.raw['user'] ?? ''}';
    // 若当前 owner 不在用户列表里，仍保留为可选项，避免保存时被悄悄改掉。
    final ownerOptions = <String>[
      if (owner.isNotEmpty && !users.any((u) => u.name == owner)) owner,
      ...users.map((u) => u.name),
    ];
    var tab = 0;
    String? inlineError;

    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final c = ctx.colors;
        return StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            title: Text('编辑计划任务', style: ctx.texts.titleMedium),
            contentPadding: const EdgeInsets.fromLTRB(20, 14, 20, 6),
            content: SizedBox(
              width: 330,
              // 三标签：常规 / 计划 / 任务设置。
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      for (var i = 0; i < 3; i++)
                        Expanded(
                          child: GestureDetector(
                            onTap: () => setDialogState(() => tab = i),
                            child: Container(
                              height: 34,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: tab == i ? c.primary.withValues(alpha: 0.12) : Colors.transparent,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Text(
                                const ['常规', '计划', '任务设置'][i],
                                style: ctx.texts.labelLarge?.copyWith(
                                  color: tab == i ? c.primary : c.textSecondary,
                                  fontWeight: tab == i ? FontWeight.w600 : FontWeight.w500,
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  if (tab == 0) ...[
                    TextField(
                      controller: nameCtrl,
                      decoration: const InputDecoration(labelText: '任务名称', hintText: '例如：stop_down'),
                    ),
                    const SizedBox(height: 14),
                    // 任务类型只读展示：DSM 的任务类型创建后不可更改。
                    Text('任务类型', style: ctx.texts.labelSmall?.copyWith(color: c.textTertiary)),
                    const SizedBox(height: 4),
                    Text(_taskTypeLabel(task), style: ctx.texts.bodyMedium),
                  ] else if (tab == 1) ...[
                    TextField(
                      controller: cronCtrl,
                      decoration: const InputDecoration(
                        labelText: '执行时间 (cron)',
                        hintText: '分 时 日 月 周，例如 0 3 * * *',
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '五段依次为：分 时 日 月 周。「0 3 * * *」表示每天 03:00 执行；'
                      '「0 3 * * 1」表示每周一 03:00 执行。留空则不修改执行时间。',
                      style: ctx.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5, height: 1.5),
                    ),
                  ] else ...[
                    // 执行权限：DSM 里对应「任务设置」里的执行用户。
                    if (ownerOptions.isEmpty)
                      Text('未能读取用户列表，可稍后在 DSM 中修改执行权限。',
                          style: ctx.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5, height: 1.4))
                    else
                      DropdownButtonFormField<String>(
                        initialValue: ownerOptions.contains(owner) ? owner : null,
                        isExpanded: true,
                        decoration: const InputDecoration(labelText: '执行权限（用户）'),
                        hint: const Text('选择执行该任务的用户'),
                        items: [
                          for (final u in ownerOptions)
                            DropdownMenuItem(value: u, child: Text(u, overflow: TextOverflow.ellipsis)),
                        ],
                        onChanged: (v) => setDialogState(() => owner = v ?? ''),
                      ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(child: Text('启用该任务', style: ctx.texts.bodyMedium)),
                        Switch(value: enabled, onChanged: (v) => setDialogState(() => enabled = v)),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text('停用后任务保留，但不会按计划自动执行。',
                        style: ctx.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5, height: 1.4)),
                  ],
                  if (inlineError != null) ...[
                    const SizedBox(height: 8),
                    Text(inlineError!, style: ctx.texts.labelSmall?.copyWith(color: c.danger)),
                  ],
                ],
              ),
            ),
            actionsPadding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
            actions: [
              SizedBox(width: 96, child: TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消'))),
              const SizedBox(width: 8),
              SizedBox(width: 96, child: FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(40), padding: EdgeInsets.zero),
                onPressed: () {
                  final cronText = cronCtrl.text.trim();
                  // cron 必须是 5 段，否则 DSM 会回参数错误。
                  if (cronText.isNotEmpty && cronText.split(RegExp(r'\s+')).length != 5) {
                    setDialogState(() => inlineError = 'cron 需为 5 段：分 时 日 月 周');
                    return;
                  }
                  Navigator.pop(ctx, true);
                },
                child: const Text('保存'),
              )),
            ],
          ),
        );
      },
    );
    if (result != true) {
      nameCtrl.dispose();
      cronCtrl.dispose();
      return;
    }
    final newName = nameCtrl.text.trim();
    final newCron = cronCtrl.text.trim();
    nameCtrl.dispose();
    cronCtrl.dispose();
    await _performSave(() async {
      await service.saveTask(
        task,
        name: newName.isEmpty ? null : newName,
        cron: newCron.isEmpty ? null : newCron,
        enabled: enabled,
        owner: owner.isEmpty ? null : owner,
      );
      if (mounted) showToast(context, '已保存「${newName.isEmpty ? task.name : newName}」');
      await _load();
    });
  }

  /// 任务类型的中文说明（只读展示）。
  static String _taskTypeLabel(ScheduledTask task) {
    final type = '${task.raw['type'] ?? ''}'.toLowerCase();
    if (type.isEmpty) return '未指定';
    if (type.contains('script')) return '脚本';
    if (type.contains('recycle') || type.contains('bin')) return '回收站清理';
    if (type.contains('beep')) return '蜂鸣器控制';
    if (type.contains('service')) return '服务控制';
    return task.raw['type'].toString();
  }

  Future<void> _performSave(Future<void> Function() action) async {
    try {
      await action();
    } on DsmException catch (e) {
      if (mounted) showErrorToast(context, e.message);
    } catch (e) {
      if (mounted) showToast(context, '$e', icon: Icons.error_outline_rounded);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: PageScaffold(
        child: Column(
          children: [
            DetailHeader(
              title: '计划任务',
              subtitle: _tasks.isEmpty ? null : '共 ${_tasks.length} 个任务',
              actions: [CircleIconButton(icon: Icons.refresh_rounded, onTap: _load, size: 20)],
            ),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator(strokeWidth: 2.4))
                  : _error != null
                      ? Center(child: EmptyHint(icon: Icons.cloud_off_rounded, title: '读取任务失败', subtitle: _error, action: FilledButton(onPressed: _load, child: const Text('重试'))))
                      : _tasks.isEmpty
                          ? const Center(child: EmptyHint(icon: Icons.schedule_rounded, title: '还没有计划任务', subtitle: '可在 DSM 控制面板中创建'))
                          : ListView.separated(
                              physics: const BouncingScrollPhysics(),
                              padding: const EdgeInsets.fromLTRB(20, 8, 20, 40),
                              itemCount: _tasks.length,
                              separatorBuilder: (_, __) => const SizedBox(height: 10),
                              itemBuilder: (context, index) {
                                final task = _tasks[index];
                                return SoftCard(
                                  padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
                                  radius: 20,
                                  child: Row(
                                    children: [
                                      Container(
                                        width: 40,
                                        height: 40,
                                        decoration: BoxDecoration(
                                          color: c.primary.withValues(alpha: 0.10),
                                          borderRadius: BorderRadius.circular(13),
                                        ),
                                        child: Icon(Icons.schedule_rounded, size: 19, color: c.primary),
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Text(task.name, style: context.texts.titleSmall?.copyWith(fontSize: 14), maxLines: 1, overflow: TextOverflow.ellipsis),
                                            const SizedBox(height: 3),
                                            Text(
                                              task.nextRun.isEmpty ? '未设置下次运行时间' : '下次运行 ${task.nextRun}',
                                              style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ],
                                        ),
                                      ),
                                      Switch(value: task.enabled, onChanged: (v) => _toggle(task, v)),
                                      PopupMenuButton<String>(
                                        icon: Icon(Icons.more_vert_rounded, color: c.textTertiary, size: 20),
                                        onSelected: (value) {
                                          if (value == 'edit') _edit(task);
                                          if (value == 'run') _run(task);
                                          if (value == 'delete') _delete(task);
                                        },
                                        itemBuilder: (_) => const [
                                          PopupMenuItem(value: 'edit', child: Text('编辑')),
                                          PopupMenuItem(value: 'run', child: Text('立即执行')),
                                          PopupMenuItem(value: 'delete', child: Text('删除任务')),
                                        ],
                                      ),
                                    ],
                                  ),
                                );
                              },
                            ),
            ),
          ],
        ),
      ),
    );
  }
}
