import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:pdfx/pdfx.dart';

import '../theme/app_theme.dart';
import '../widgets/surfaces.dart';

/// 简单 PDF 查看器：逐页渲染为图片，支持翻页与页码跳转。
class PdfViewerPage extends StatefulWidget {
  final Uint8List bytes;
  final String fileName;
  const PdfViewerPage({super.key, required this.bytes, required this.fileName});

  @override
  State<PdfViewerPage> createState() => _PdfViewerPageState();
}

class _PdfViewerPageState extends State<PdfViewerPage> {
  PdfDocument? _document;
  int _page = 1;
  Uint8List? _image;
  Size _size = Size.zero;
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _open();
  }

  Future<void> _open() async {
    try {
      final doc = await PdfDocument.openData(widget.bytes);
      if (!mounted) {
        await doc.close();
        return;
      }
      setState(() => _document = doc);
      await _render();
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '无法打开 PDF：$e';
          _loading = false;
        });
      }
    }
  }

  Future<void> _render() async {
    final doc = _document;
    if (doc == null || doc.pagesCount < 1) return;
    setState(() => _loading = true);
    try {
      final page = await doc.getPage(_page);
      final rendered = await page.render(width: 1100, height: 1500, backgroundColor: '#FFFFFF');
      if (!mounted) return;
      setState(() {
        _image = rendered?.bytes;
        _size = rendered == null ? Size.zero : Size(rendered.width?.toDouble() ?? 0, rendered.height?.toDouble() ?? 0);
        _loading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '渲染第 $_page 页失败：$e';
          _loading = false;
        });
      }
    }
  }

  void _go(int delta) {
    final count = _document?.pagesCount ?? 1;
    final next = (_page + delta).clamp(1, count);
    if (next == _page) return;
    setState(() => _page = next);
    _render();
  }

  @override
  void dispose() {
    _document?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final count = _document?.pagesCount ?? 0;
    if (_error != null) {
      return Center(child: EmptyHint(icon: Icons.error_outline_rounded, title: 'PDF 读取失败', subtitle: _error));
    }
    return Column(
      children: [
        if (count > 0)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                IconButton(onPressed: _page > 1 ? () => _go(-1) : null, icon: const Icon(Icons.chevron_left_rounded), color: c.primary),
                Expanded(child: Text('第 $_page / $count 页', textAlign: TextAlign.center, style: context.texts.labelMedium)),
                IconButton(onPressed: _page < count ? () => _go(1) : null, icon: const Icon(Icons.chevron_right_rounded), color: c.primary),
              ],
            ),
          ),
        Expanded(
          child: _loading || _image == null
              ? const Center(child: CircularProgressIndicator(strokeWidth: 2.4))
              : InteractiveViewer(
                  minScale: 0.8,
                  maxScale: 4,
                  child: Image.memory(_image!, fit: BoxFit.contain, width: _size.width > 0 ? _size.width : null, height: _size.height > 0 ? _size.height : null),
                ),
        ),
      ],
    );
  }
}
