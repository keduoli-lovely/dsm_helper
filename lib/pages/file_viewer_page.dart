import 'dart:convert';

import 'package:excel/excel.dart' hide Border;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_highlight/flutter_highlight.dart';
import 'package:flutter_highlight/themes/github.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../dsm/dsm_client.dart';
import '../dsm/models.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../widgets/feedback.dart';
import '../widgets/surfaces.dart';
import '../widgets/ui_kit.dart';
import 'pdf_viewer.dart';

/// 可直接在应用内以纯文本查看的扩展名。
const textExts = {
  'txt', 'log', 'md', 'markdown', 'env', 'yaml', 'yml', 'json', 'xml', 'ini', 'conf', 'cfg',
  'dart', 'py', 'js', 'ts', 'jsx', 'tsx', 'java', 'kt', 'c', 'cpp', 'h', 'hpp', 'cs', 'go',
  'rs', 'php', 'rb', 'sh', 'bat', 'sql', 'html', 'htm', 'css', 'scss', 'toml', 'properties',
  'gitignore', 'dockerfile', 'csv',
};

const codeExts = {
  'json': 'json', 'yaml': 'yaml', 'yml': 'yaml', 'dart': 'dart', 'py': 'python', 'js': 'javascript',
  'ts': 'typescript', 'jsx': 'javascript', 'tsx': 'typescript', 'java': 'java', 'kt': 'kotlin',
  'c': 'c', 'cpp': 'cpp', 'h': 'c', 'hpp': 'cpp', 'cs': 'csharp', 'go': 'go', 'rs': 'rust',
  'php': 'php', 'rb': 'ruby', 'sh': 'bash', 'sql': 'sql', 'html': 'xml', 'htm': 'xml',
  'css': 'css', 'xml': 'xml', 'toml': 'toml',
};

const markdownExts = {'md', 'markdown'};
const pdfExts = {'pdf'};
const excelExts = {'xls', 'xlsx', 'csv'};

bool isViewableByDefault(String extension) =>
    textExts.contains(extension) || pdfExts.contains(extension) || excelExts.contains(extension);

/// 文件内容内存缓存：同一文件在会话内二次打开不再重新下载与解码。
class _CachedFile {
  final Uint8List bytes;
  final String? text;
  const _CachedFile(this.bytes, this.text);
}

final Map<String, _CachedFile> _fileCache = {};

/// 表格解码放到后台 isolate，避免大表在主线程解码造成明显卡顿。
List<List<String>> _decodeExcelRows(Uint8List bytes) {
  final rows = <List<String>>[];
  final excel = Excel.decodeBytes(bytes);
  for (final table in excel.tables.values) {
    for (final row in table.rows) {
      rows.add(row.map((cell) => cell?.value?.toString() ?? '').toList());
    }
  }
  return rows;
}

/// 通用文件查看页：文本/代码高亮/Markdown/PDF/Excel。
class FileViewerPage extends StatefulWidget {
  final FileEntry entry;
  const FileViewerPage({super.key, required this.entry});

  @override
  State<FileViewerPage> createState() => _FileViewerPageState();
}

class _FileViewerPageState extends State<FileViewerPage> {
  String? _text;
  Uint8List? _bytes;
  List<List<String>>? _rows;
  String? _error;
  bool _loading = true;

  /// 数据已到达、正在构建（Markdown 解析 / PDF 解析 / 表格解码）的阶段。
  /// 期间展示加载动画，避免画面在重活里“冻住”。
  bool _preparing = false;
  bool _mdRendered = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final state = context.read<AppState>();
    final e = widget.entry.extension;
    final cacheKey = '${widget.entry.path}|${widget.entry.size}|${widget.entry.mtime}';

    final cached = _fileCache[cacheKey];
    if (cached != null) {
      _text = cached.text;
      _bytes = cached.bytes;
      _loading = false;
      _preparing = true;
      if (mounted) setState(() {});
      await _prepare(e);
      return;
    }

    final uri = state.service?.downloadUri(widget.entry.path, open: true);
    if (uri == null) {
      setState(() {
        _loading = false;
        _error = '演示模式不加载真实文件';
      });
      return;
    }
    try {
      final response = await http.get(uri).timeout(const Duration(seconds: 40));
      if (response.statusCode != 200) throw DsmException(-1, '读取失败（HTTP ${response.statusCode}）');
      final bytes = response.bodyBytes;
      String? decoded;
      if (textExts.contains(e) || excelExts.contains(e)) {
        try {
          decoded = utf8.decode(bytes);
        } catch (_) {
          decoded = latin1.decode(bytes);
        }
      }
      _fileCache[cacheKey] = _CachedFile(bytes, decoded);
      if (!mounted) return;
      setState(() {
        _text = decoded;
        _bytes = bytes;
        _loading = false;
        _preparing = true;
      });
      await _prepare(e);
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _error = '$err';
        _loading = false;
        _preparing = false;
      });
    }
  }

  /// 先让「加载中」这一帧真正画出来，再做重活（Markdown 解析 / 表格解码）。
  Future<void> _prepare(String e) async {
    // 等当前帧结束，保证用户能先看到加载动画。
    await SchedulerBinding.instance.endOfFrame;
    if (!mounted) return;

    if (excelExts.contains(e) && _bytes != null) {
      try {
        final rows = await compute(_decodeExcelRows, _bytes!);
        if (!mounted) return;
        setState(() => _rows = rows);
      } catch (_) {
        // 解析失败时回退到 CSV 文本解析。
      }
    }
    if (!mounted) return;
    setState(() => _preparing = false);
  }

  Future<void> _openExternally() async {
    final uri = context.read<AppState>().service?.downloadUri(widget.entry.path, open: true);
    if (uri == null) {
      showToast(context, '演示模式无法打开', icon: Icons.info_outline_rounded);
      return;
    }
    final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!ok && mounted) showToast(context, '无法打开文件', icon: Icons.error_outline_rounded);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final e = widget.entry.extension;
    final subtitle = markdownExts.contains(e)
        ? 'Markdown'
        : codeExts.containsKey(e)
            ? '代码 · ${e.toUpperCase()}'
            : pdfExts.contains(e)
                ? 'PDF'
                : excelExts.contains(e)
                    ? '表格'
                    : textExts.contains(e)
                        ? '文本'
                        : e.isEmpty
                            ? '文件'
                            : '${e.toUpperCase()} 文档';

    final busy = _loading || _preparing;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: PageScaffold(
        child: Column(
          children: [
            DetailHeader(
              title: widget.entry.name,
              subtitle: subtitle,
              actions: [
                if (markdownExts.contains(e) && _text != null && !busy)
                  IconButton(
                    icon: Icon(_mdRendered ? Icons.code_rounded : Icons.article_rounded, size: 20),
                    tooltip: _mdRendered ? '查看源文件' : '查看渲染',
                    onPressed: () => setState(() => _mdRendered = !_mdRendered),
                    color: c.textSecondary,
                  ),
                IconButton(icon: const Icon(Icons.open_in_new_rounded, size: 20), onPressed: _openExternally, color: c.textSecondary),
              ],
            ),
            Expanded(
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 220),
                switchInCurve: Curves.easeOutCubic,
                transitionBuilder: (child, anim) => FadeTransition(opacity: anim, child: child),
                // 默认的 layoutBuilder 是居中 Stack，内容不撑满时会被垂直居中
                // （TXT 顶部出现大片空白）。改成顶部对齐，让各查看器自己决定布局。
                layoutBuilder: (currentChild, previousChildren) => Stack(
                  alignment: Alignment.topLeft,
                  fit: StackFit.passthrough,
                  children: [...previousChildren, if (currentChild != null) currentChild],
                ),
                child: KeyedSubtree(
                  key: ValueKey('${widget.entry.path}-$busy-${_error != null}-$_mdRendered'),
                  child: busy
                      ? _ViewerLoading(
                          label: _loading
                              ? '正在读取文件…'
                              : markdownExts.contains(e)
                                  ? '正在渲染 Markdown…'
                                  : pdfExts.contains(e)
                                      ? '正在解析 PDF…'
                                      : excelExts.contains(e)
                                          ? '正在解析表格…'
                                          : '正在准备…',
                        )
                      : _error != null
                          ? Center(child: EmptyHint(icon: Icons.error_outline_rounded, title: '无法读取', subtitle: _error, action: FilledButton(onPressed: _load, child: const Text('重试'))))
                          : _buildBody(e, c),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(String e, AppColors c) {
    if (pdfExts.contains(e)) {
      return PdfViewerPage(bytes: _bytes!, fileName: widget.entry.name);
    }
    if (excelExts.contains(e)) {
      return _ExcelViewer(rows: _rows, text: _text ?? '');
    }
    if (markdownExts.contains(e) && _mdRendered) {
      return Markdown(
        data: _text ?? '',
        padding: const EdgeInsets.fromLTRB(18, 10, 18, 40),
        styleSheet: MarkdownStyleSheet(
          p: context.texts.bodyMedium?.copyWith(height: 1.6),
          code: context.texts.bodySmall?.copyWith(fontFamily: 'monospace', color: c.primary),
        ),
      );
    }
    if (codeExts.containsKey(e)) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        child: Container(
          decoration: BoxDecoration(
            color: c.surface,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: c.border.withValues(alpha: 0.6)),
          ),
          clipBehavior: Clip.antiAlias,
          child: HighlightView(
            _text ?? '',
            language: codeExts[e] ?? 'plaintext',
            theme: githubTheme,
            padding: const EdgeInsets.all(14),
            textStyle: const TextStyle(fontFamily: 'monospace', fontSize: 12.5, height: 1.5),
          ),
        ),
      );
    }
    return _buildPlainText(c);
  }

  Widget _buildPlainText(AppColors c) {
    final text = (_text == null || _text!.isEmpty) ? '（空文件）' : _text!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 22),
      child: Container(
        // 撑满可用区域，配合 AnimatedSwitcher 的顶部对齐，内容从第一行开始显示。
        width: double.infinity,
        height: double.infinity,
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: c.border.withValues(alpha: 0.6)),
        ),
        clipBehavior: Clip.antiAlias,
        child: Scrollbar(
          // 始终显示滚动条，避免用户看不出下面还有内容。
          thumbVisibility: true,
          radius: const Radius.circular(8),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(14),
            // 去掉横向滚动 + minWidth：长行直接自动换行，手机上不用左右拖也能读全。
            // SelectableText 仍保留原有缩进与回车。
            child: SelectableText(
              text,
              textAlign: TextAlign.left,
              style: context.texts.bodySmall?.copyWith(
                fontFamily: 'monospace',
                fontSize: 13,
                height: 1.55,
                color: c.textPrimary,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 打开文件时的骨架动画，替代纯 spinner，避免重活期间画面“冻住”。
class _ViewerLoading extends StatefulWidget {
  final String label;
  const _ViewerLoading({required this.label});

  @override
  State<_ViewerLoading> createState() => _ViewerLoadingState();
}

class _ViewerLoadingState extends State<_ViewerLoading> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2, color: c.primary),
              ),
              const SizedBox(width: 10),
              Text(widget.label, style: context.texts.labelMedium?.copyWith(color: c.textSecondary)),
            ],
          ),
          const SizedBox(height: 16),
          Expanded(
            child: AnimatedBuilder(
              animation: _controller,
              builder: (context, _) {
                final t = 0.35 + _controller.value * 0.35;
                final widths = [0.92, 0.78, 0.85, 0.6, 0.88, 0.7, 0.45];
                return ListView.separated(
                  physics: const NeverScrollableScrollPhysics(),
                  itemCount: widths.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 12),
                  itemBuilder: (context, i) => FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: widths[i],
                    child: Container(
                      height: 12,
                      decoration: BoxDecoration(
                        color: c.textTertiary.withValues(alpha: 0.10 + t * 0.10),
                        borderRadius: BorderRadius.circular(6),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Excel/CSV 查看：表格按需渲染（Excel 已在后台 isolate 解码）。
class _ExcelViewer extends StatelessWidget {
  final List<List<String>>? rows;
  final String text;
  const _ExcelViewer({required this.rows, required this.text});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    var data = rows ?? const <List<String>>[];
    if (data.isEmpty) data = _parseCsv(text);
    if (data.isEmpty) {
      return const Center(child: EmptyHint(icon: Icons.table_chart_outlined, title: '表格为空', subtitle: '没有可显示的数据'));
    }
    final maxCols = data.map((r) => r.length).reduce((a, b) => a > b ? a : b);
    return Scrollbar(
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: DataTable(
          columns: List.generate(maxCols, (i) => DataColumn(label: Text('列 ${i + 1}'))),
          rows: data
              .map((row) => DataRow(
                    cells: List.generate(
                      maxCols,
                      (i) => DataCell(Text(i < row.length ? row[i] : '', style: context.texts.labelSmall?.copyWith(color: c.textPrimary))),
                    ),
                  ))
              .toList(),
        ),
      ),
    );
  }
}

List<List<String>> _parseCsv(String source) => source
    .split(RegExp(r'\r?\n'))
    .where((line) => line.trim().isNotEmpty)
    .map((line) => line.split(',').map((cell) => cell.trim()).toList())
    .toList();
