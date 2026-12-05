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

  Future<void> _edit(ScheduledTask task) async {
    final nameCtrl = TextEditingController(text: task.name);
    // 从原始配置里尽力还原 cron 表达式。
    final schedule = (task.raw['schedule'] as Map?)?.cast<String, dynamic>() ?? const {};
    final cron = (schedule['cron'] as Map?)?.cast<String, dynamic>() ?? const {};
    final initialCron = cron.isNotEmpty
        ? '${cron['minute'] ?? '*'} ${cron['hour'] ?? '*'} ${cron['day_of_month'] ?? '*'} ${cron['month'] ?? '*'} ${cron['day_of_week'] ?? '*'}'
        : '';
    final cronCtrl = TextEditingController(text: initialCron);
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('编辑计划任务'),
        content: SizedBox(
          width: 300,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(controller: nameCtrl, decoration: const InputDecoration(labelText: '任务名称')),
              const SizedBox(height: 12),
              TextField(controller: cronCtrl, decoration: const InputDecoration(labelText: '执行时间 (cron)', hintText: '分 时 日 月 周，例如 0 3 * * *')),
              const SizedBox(height: 8),
              Text('留空则不修改执行时间；具体字段兼容性取决于 DSM 版本。', style: context.texts.labelSmall?.copyWith(color: context.colors.textTertiary, fontSize: 10.5, height: 1.4)),
            ],
          ),
        ),
        actions: [
          SizedBox(width: 92, child: TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消'))),
          const SizedBox(width: 8),
          SizedBox(width: 92, child: FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(40), padding: EdgeInsets.zero),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('保存'),
          )),
        ],
      ),
    );
    if (result != true) return;
    final newName = nameCtrl.text.trim();
    final newCron = cronCtrl.text.trim();
    await _performSave(() async {
      await context.read<AppState>().service!.saveTask(task, name: newName.isEmpty ? null : newName, cron: newCron.isEmpty ? null : newCron);
      if (mounted) showToast(context, '已保存「${newName.isEmpty ? task.name : newName}」');
      await _load();
    });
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
