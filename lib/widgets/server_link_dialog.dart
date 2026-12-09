import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// 连接测试回调：返回 null 表示成功，返回字符串表示失败原因。
///
/// [extra] 是可选的第三个字段值（如 Navidrome 的用户名）；未启用额外字段时为空。
typedef ServerLinkTester = Future<String?> Function(String url, String key, bool trustSelfSigned, {String extra});

/// 服务器接入弹窗的返回值。
class ServerLinkResult {
  final String url;
  final String key;
  final bool trustSelfSigned;

  /// 可选的额外字段值（如用户名）。
  final String extra;
  const ServerLinkResult({required this.url, required this.key, required this.trustSelfSigned, this.extra = ''});
}

/// 统一风格的「接入外部服务」弹窗（Immich / Emby / Jellyfin / Navidrome 等共用）。
///
/// 只负责 UI 与表单状态；连接测试的具体实现由 [onTest] 注入，
/// 保存后如何处理由调用方决定（相册写入 PhotoSource、视频写入 VideoSource）。
class ServerLinkDialog extends StatefulWidget {
  final String title;
  final String urlHint;
  final String keyHint;
  final String helpText;
  final String emptyUrlMessage;
  final String successMessage;
  final String initialUrl;
  final String initialKey;
  final bool initialTrust;
  final ServerLinkTester? onTest;

  /// 可选的额外输入框（留空则不显示），用于 Navidrome 的用户名等场景。
  final String? extraFieldLabel;
  final String? extraFieldHint;
  final String initialExtra;

  /// 密钥输入框的标签（默认沿用 hint 作为占位）。
  final String? keyLabel;

  const ServerLinkDialog({
    super.key,
    required this.title,
    required this.urlHint,
    required this.keyHint,
    required this.helpText,
    required this.emptyUrlMessage,
    this.successMessage = '连接成功',
    this.initialUrl = '',
    this.initialKey = '',
    this.initialTrust = true,
    this.onTest,
    this.extraFieldLabel,
    this.extraFieldHint,
    this.initialExtra = '',
    this.keyLabel,
  });

  @override
  State<ServerLinkDialog> createState() => _ServerLinkDialogState();
}

class _ServerLinkDialogState extends State<ServerLinkDialog> {
  late final TextEditingController _url = TextEditingController(text: widget.initialUrl);
  late final TextEditingController _key = TextEditingController(text: widget.initialKey);
  late final TextEditingController _extra = TextEditingController(text: widget.initialExtra);
  late bool _trust = widget.initialTrust;
  bool _testing = false;
  String? _error;
  String? _ok;

  @override
  void dispose() {
    _url.dispose();
    _key.dispose();
    _extra.dispose();
    super.dispose();
  }

  Future<void> _test() async {
    // 先收起输入法，避免键盘遮挡弹窗内容与测试结果。
    FocusScope.of(context).unfocus();
    final url = _url.text.trim();
    if (url.isEmpty) {
      setState(() {
        _error = widget.emptyUrlMessage;
        _ok = null;
      });
      return;
    }
    setState(() {
      _testing = true;
      _error = null;
      _ok = null;
    });
    try {
      final err = await widget.onTest?.call(url, _key.text.trim(), _trust, extra: _extra.text.trim());
      if (!mounted) return;
      setState(() {
        _error = err;
        _ok = err == null ? widget.successMessage : null;
      });
      // 结果统一在弹窗内容区显示（_error / _ok），不再用 SnackBar：
      // SnackBar 位于 dialog 的黑色 barrier 下层，会被遮罩与输入法盖住。
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  void _save() {
    final url = _url.text.trim();
    if (url.isEmpty) {
      setState(() {
        _error = widget.emptyUrlMessage;
        _ok = null;
      });
      return;
    }
    Navigator.pop(context, ServerLinkResult(
      url: url,
      key: _key.text.trim(),
      trustSelfSigned: _trust,
      extra: _extra.text.trim(),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return AlertDialog(
      title: Text(widget.title, style: context.texts.titleMedium),
      content: SizedBox(
        width: 300,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _url,
                keyboardType: TextInputType.url,
                autocorrect: false,
                decoration: InputDecoration(hintText: widget.urlHint),
              ),
              // 可选的额外输入框（用户名等），未配置时不渲染。
              if (widget.extraFieldLabel != null) ...[
                const SizedBox(height: 10),
                TextField(
                  controller: _extra,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: widget.extraFieldLabel,
                    hintText: widget.extraFieldHint,
                  ),
                ),
              ],
              const SizedBox(height: 10),
              TextField(
                controller: _key,
                obscureText: true,
                autocorrect: false,
                decoration: InputDecoration(
                  labelText: widget.keyLabel,
                  hintText: widget.keyHint,
                ),
              ),
              const SizedBox(height: 4),
              // 测试连接固定放在输入项下方左侧，两个入口位置一致。
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: _testing ? null : _test,
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    minimumSize: const Size(0, 34),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  icon: _testing
                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.wifi_tethering_rounded, size: 16),
                  label: Text(_testing ? '测试中…' : '测试连接'),
                ),
              ),
              SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: Text('忽略证书校验', style: context.texts.bodyMedium?.copyWith(fontSize: 13)),
                value: _trust,
                onChanged: (v) => setState(() => _trust = v),
              ),
              if (_error != null)
                Container(
                  margin: const EdgeInsets.only(top: 2),
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  decoration: BoxDecoration(
                    color: c.danger.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.error_outline_rounded, size: 15, color: c.danger),
                      const SizedBox(width: 7),
                      Expanded(child: Text(_error!, style: context.texts.labelSmall?.copyWith(color: c.danger, height: 1.4))),
                    ],
                  ),
                ),
              if (_ok != null)
                Container(
                  margin: const EdgeInsets.only(top: 2),
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  decoration: BoxDecoration(
                    color: c.primary.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.check_circle_rounded, size: 15, color: c.primary),
                      const SizedBox(width: 7),
                      Text(_ok!, style: context.texts.labelSmall?.copyWith(color: c.primary, height: 1.4)),
                    ],
                  ),
                ),
              const SizedBox(height: 4),
              Text(
                widget.helpText,
                style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5, height: 1.4),
              ),
              const SizedBox(height: 16),
              // 按钮等宽并排放在内容区，避免 actions 受主题最小尺寸影响。
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(44)),
                      onPressed: () => Navigator.pop(context),
                      child: const Text('取消'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton(
                      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(44)),
                      onPressed: _save,
                      child: const Text('保存'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
      contentPadding: const EdgeInsets.fromLTRB(22, 18, 22, 18),
    );
  }
}
