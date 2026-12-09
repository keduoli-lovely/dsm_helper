import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../dsm/models.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import 'audio_player_page.dart';
import 'mini_bar_layout.dart';
import 'music_controller.dart';

/// 音乐悬浮小按钮：有歌曲在播时显示，提供歌名、暂停/播放与关闭。
class MiniMusicBar extends StatefulWidget {
  /// 点击后回到播放页所需的曲目列表（为空时只控制不跳转）。
  final VoidCallback? onOpen;
  const MiniMusicBar({super.key, this.onOpen});

  @override
  State<MiniMusicBar> createState() => _MiniMusicBarState();
}

class _MiniMusicBarState extends State<MiniMusicBar> {
  Timer? _syncTimer;

  @override
  void initState() {
    super.initState();
    // 轮询播放器的真实状态：通知栏按钮、耳机线控都可能改变播放状态，
    // 只靠监听通知栏状态会出现「显示暂停但实际在播」的不一致。
    _syncTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (MusicController.instance.track != null) {
        unawaited(MusicController.instance.syncFromPlayer());
      }
    });
  }

  @override
  void dispose() {
    _syncTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return ListenableBuilder(
      // 同时监听音乐状态与布局状态（导航栏/全屏/弹层）。
      listenable:
          Listenable.merge([MusicController.instance, MiniBarLayout.instance]),
      builder: (context, _) {
        final music = MusicController.instance;
        final layout = MiniBarLayout.instance;
        final track = music.track;
        // 播放页在前台、全屏查看器中（图片/视频详情/视频播放）都隐藏。
        if (track == null || music.pageOpen || layout.hidden) {
          return const SizedBox.shrink();
        }
        // 有弹窗（对话框 / 底部弹窗 / 菜单）打开时淡出并禁用点击，
        // 否则悬浮条会压在弹窗内容上面。
        final avoid = layout.sheetOpen;
        return IgnorePointer(
          ignoring: avoid,
          child: AnimatedOpacity(
            opacity: avoid ? 0 : 1,
            duration: const Duration(milliseconds: 160),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
              child: Material(
                color: c.surface,
                borderRadius: BorderRadius.circular(16),
                elevation: 6,
                shadowColor: Colors.black.withValues(alpha: 0.18),
                child: InkWell(
                  borderRadius: BorderRadius.circular(16),
                  onTap: widget.onOpen,
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                    child: Row(
                      children: [
                        // 封面：内嵌字节优先，其次网络封面，最后是音符占位。
                        _MiniCover(music: music, color: c.primary),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(track.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: context.texts.bodyMedium
                                      ?.copyWith(fontSize: 13)),
                              const SizedBox(height: 3),
                              LinearProgressIndicator(
                                value: music.duration.inMilliseconds > 0
                                    ? (music.position.inMilliseconds /
                                            music.duration.inMilliseconds)
                                        .clamp(0.0, 1.0)
                                    : 0,
                                minHeight: 2.5,
                                backgroundColor:
                                    c.border.withValues(alpha: 0.5),
                                color: c.primary,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 2),
                        // 这里不能用 IconButton 的 tooltip：悬浮条挂在 Navigator 之上，
                        // 没有 Overlay 祖先，调试模式下 Tooltip 的断言会失败，
                        // 占位错误块会把整条撑到上万像素、铺满整屏（红黄条纹）。
                        if (music.playlist.length > 1)
                          _barButton(
                            icon: Icons.skip_previous_rounded,
                            color: c.textSecondary,
                            label: '上一首',
                            small: true,
                            onTap: music.hasPrevious ? () => unawaited(music.previous()) : null,
                          ),
                        _barButton(
                          icon: music.playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                          color: c.primary,
                          label: music.playing ? '暂停' : '播放',
                          onTap: () => unawaited(music.togglePlay()),
                        ),
                        if (music.playlist.length > 1)
                          _barButton(
                            icon: Icons.skip_next_rounded,
                            color: c.textSecondary,
                            label: '下一首',
                            small: true,
                            onTap: music.hasNext ? () => unawaited(music.next()) : null,
                          ),
                        _barButton(
                          icon: Icons.close_rounded,
                          color: c.textTertiary,
                          label: '关闭播放',
                          onTap: () => unawaited(music.stopAndClear()),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  /// 悬浮条上的按钮：用 Semantics 提供无障碍说明，不依赖 Overlay。
  Widget _barButton({
    required IconData icon,
    required Color color,
    required String label,
    VoidCallback? onTap,
    bool small = false,
  }) {
    return Semantics(
      button: true,
      label: label,
      child: SizedBox(
        width: small ? 32 : 40,
        height: 40,
        child: IconButton(
          padding: EdgeInsets.zero,
          visualDensity: VisualDensity.compact,
          icon: Icon(icon, color: color, size: small ? 20 : 23),
          onPressed: onTap,
        ),
      ),
    );
  }
}

/// 迷你条上的专辑封面：内嵌字节 / 网络地址 / 音符占位。
class _MiniCover extends StatelessWidget {
  final MusicController music;
  final Color color;
  const _MiniCover({required this.music, required this.color});

  @override
  Widget build(BuildContext context) {
    final bytes = music.coverBytes;
    final url = music.coverUrl;
    Widget child;
    if (bytes != null && bytes.isNotEmpty) {
      child = Image.memory(bytes, fit: BoxFit.cover, width: 34, height: 34, gaplessPlayback: true);
    } else if (url != null && url.isNotEmpty) {
      child = Image.network(
        url,
        fit: BoxFit.cover,
        width: 34,
        height: 34,
        // 外部地址（Navidrome）不能带 DSM 会话头。
        headers: url.contains('/rest/getCoverArt') ? const {} : context.read<AppState>().imageHeaders,
        gaplessPlayback: true,
        errorBuilder: (_, __, ___) => _placeholder(),
      );
    } else {
      child = _placeholder();
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(11),
      child: SizedBox(width: 34, height: 34, child: child),
    );
  }

  Widget _placeholder() => Container(
        width: 34,
        height: 34,
        color: color.withValues(alpha: 0.14),
        child: Icon(Icons.music_note_rounded, size: 18, color: color),
      );
}

/// 打开音乐播放页。
Future<void> openAudioPlayer(
    BuildContext context, List<FileEntry> tracks, int index) {
  return Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) => AudioPlayerPage(tracks: tracks, initialIndex: index),
    ),
  );
}
