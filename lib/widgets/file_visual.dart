import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../dsm/models.dart';
import '../theme/app_theme.dart';
import 'ui_kit.dart';

class FileVisual {
  final IconData icon;
  final List<Color> colors;
  final String label;
  const FileVisual(this.icon, this.colors, this.label);
}

FileVisual visualFor(FileKind kind, {String extension = ''}) {
  switch (kind) {
    case FileKind.folder:
      return const FileVisual(Icons.folder_rounded, [Color(0xFF6FB6FF), Color(0xFF2F7CFF)], '文件夹');
    case FileKind.image:
      return const FileVisual(Icons.image_rounded, [Color(0xFFB79BFF), Color(0xFF8A6BFF)], '图片');
    case FileKind.video:
      return const FileVisual(Icons.movie_rounded, [Color(0xFF6EC6FF), Color(0xFF3F8CFF)], '视频');
    case FileKind.audio:
      return const FileVisual(Icons.music_note_rounded, [Color(0xFFFF9FB6), Color(0xFFFF6E93)], '音频');
    case FileKind.document:
      if (extension == 'pdf') {
        return const FileVisual(Icons.picture_as_pdf_rounded, [Color(0xFFFF8A7A), Color(0xFFFF5A44)], 'PDF');
      }
      if (['xls', 'xlsx', 'csv', 'numbers'].contains(extension)) {
        return const FileVisual(Icons.table_chart_rounded, [Color(0xFF5BD8A5), Color(0xFF1FB980)], '表格');
      }
      if (['ppt', 'pptx', 'key'].contains(extension)) {
        return const FileVisual(Icons.slideshow_rounded, [Color(0xFFFFB86B), Color(0xFFFF8F2E)], '演示文稿');
      }
      if (['doc', 'docx', 'pages', 'rtf'].contains(extension)) {
        return const FileVisual(Icons.description_rounded, [Color(0xFF6FA9FF), Color(0xFF3D78F0)], '文档');
      }
      return const FileVisual(Icons.article_rounded, [Color(0xFF9BA9C6), Color(0xFF6D7C9A)], '文件');
    case FileKind.archive:
      return const FileVisual(Icons.folder_zip_rounded, [Color(0xFFFFD46B), Color(0xFFFFAF1F)], '压缩包');
    case FileKind.other:
      return const FileVisual(Icons.insert_drive_file_rounded, [Color(0xFFB4BDD1), Color(0xFF8B96AE)], '文件');
  }
}

class FileEntryTile extends StatelessWidget {
  final FileEntry entry;
  final VoidCallback? onTap;
  final VoidCallback? onMore;
  final bool showMore;
  final Widget? trailing;
  /// 图片 / 视频文件的缩略图地址；为空时显示默认图标。
  final String? thumbnailUrl;
  final Map<String, String> thumbnailHeaders;
  /// 本地已缓存的截图（视频详情页截下来的 20% 帧），优先于 [thumbnailUrl]。
  final Uint8List? thumbnailBytes;

  const FileEntryTile({
    super.key,
    required this.entry,
    this.onTap,
    this.onMore,
    this.showMore = true,
    this.trailing,
    this.thumbnailUrl,
    this.thumbnailHeaders = const {},
    this.thumbnailBytes,
  });

  /// 缩略图优先级：已有封面 / 远端缩略图 > 本地 20% 进度截图 > 类型图标。
  Widget _buildThumb(FileVisual visual) {
    final fallback = Icon(visual.icon, size: 21, color: Colors.white);
    final bytes = thumbnailBytes;
    final cached = (bytes != null && bytes.isNotEmpty)
        ? Image.memory(bytes, fit: BoxFit.cover, cacheWidth: 168, errorBuilder: (_, __, ___) => fallback)
        : fallback;
    final canUseRemote = entry.kind == FileKind.image || entry.kind == FileKind.video;
    if (!canUseRemote || thumbnailUrl == null || thumbnailUrl!.isEmpty) return cached;
    return Image.network(
      thumbnailUrl!,
      headers: thumbnailHeaders,
      fit: BoxFit.cover,
      cacheWidth: 168,
      // 有封面就用封面；封面加载失败才退到本地截图，最后才是类型图标。
      errorBuilder: (_, __, ___) => cached,
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final visual = visualFor(entry.kind, extension: entry.extension);
    final gradientColors = unifiedAccentColors(context, visual.colors);
    final subtitle = entry.isDir
        ? '文件夹'
        : [formatBytes(entry.size), if (entry.mtime != null) formatDate(entry.mtime)].join(' · ');
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(16),
      onLongPress: onMore,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        child: Row(
          children: [
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                gradient: LinearGradient(colors: gradientColors),
                boxShadow: [
                  BoxShadow(color: gradientColors.last.withValues(alpha: 0.24), blurRadius: 12, offset: const Offset(0, 5)),
                ],
              ),
              clipBehavior: Clip.antiAlias,
              child: _buildThumb(visual),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.name,
                    style: context.texts.titleSmall?.copyWith(fontSize: 14.5),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    style: tabular(context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 11)),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            if (trailing != null)
              trailing!
            else if (showMore)
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onMore,
                child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: Icon(Icons.more_horiz_rounded, size: 19, color: c.textTertiary),
                ),
              )
            else if (entry.isDir)
              Icon(Icons.chevron_right_rounded, size: 18, color: c.textTertiary),
          ],
        ),
      ),
    );
  }
}

/// 文件页顶部的分类胶囊。
class CategoryChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const CategoryChip({super.key, required this.label, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: selected ? c.primary : c.surface,
          borderRadius: BorderRadius.circular(13),
          boxShadow: selected
              ? [BoxShadow(color: c.primary.withValues(alpha: 0.28), blurRadius: 14, offset: const Offset(0, 6))]
              : c.cardShadow,
        ),
        child: Text(
          label,
          style: context.texts.labelMedium?.copyWith(
            fontSize: 12,
            color: selected ? Colors.white : c.textSecondary,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          ),
        ),
      ),
    );
  }
}
