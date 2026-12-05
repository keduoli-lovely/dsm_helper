import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../dsm/models.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../widgets/surfaces.dart';
import '../widgets/ui_kit.dart';

/// 极简音乐播放器：打开即自动播放，居中展示封面/歌名/进度，不提供切歌与暂停。
class AudioPlayerPage extends StatefulWidget {
  final List<FileEntry> tracks;
  final int initialIndex;
  const AudioPlayerPage({super.key, required this.tracks, this.initialIndex = 0});

  @override
  State<AudioPlayerPage> createState() => _AudioPlayerPageState();
}

class _AudioPlayerPageState extends State<AudioPlayerPage> with SingleTickerProviderStateMixin {
  final AudioPlayer _player = AudioPlayer();
  final List<StreamSubscription<dynamic>> _subs = [];

  /// 播放时缓慢旋转的唱片封面。
  late final AnimationController _spin = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 14),
  );

  bool _playing = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  String? _error;

  @override
  void initState() {
    super.initState();
    _subs.add(_player.onPositionChanged.listen((d) {
      if (mounted) setState(() => _position = d);
    }));
    _subs.add(_player.onDurationChanged.listen((d) {
      if (mounted) setState(() => _duration = d);
    }));
    _subs.add(_player.onPlayerStateChanged.listen((state) {
      if (!mounted) return;
      final playing = state == PlayerState.playing;
      if (playing == _playing) return;
      setState(() => _playing = playing);
      if (playing) {
        if (!_spin.isAnimating) unawaited(_spin.repeat());
      } else {
        _spin.stop();
      }
    }));
    unawaited(_start());
  }

  @override
  void dispose() {
    for (final sub in _subs) {
      sub.cancel();
    }
    _spin.dispose();
    unawaited(_player.dispose());
    super.dispose();
  }

  Future<void> _start() async {
    if (mounted) {
      setState(() {
        _error = null;
        _position = Duration.zero;
        _duration = Duration.zero;
      });
    }
    final service = context.read<AppState>().service;
    if (service == null) {
      if (mounted) {
        setState(() => _error = '演示模式不加载真实文件');
      }
      return;
    }
    if (widget.tracks.isEmpty) return;
    final entry = widget.tracks[widget.initialIndex];
    try {
      // 先 stop 清掉上一次的播放状态，避免开头叠音/杂音。
      await _player.stop();
      final uri = service.downloadUri(entry.path, open: true);
      await _player.play(
        UrlSource(uri.toString()),
        mode: PlayerMode.mediaPlayer,
        ctx: AudioContext(
          android: const AudioContextAndroid(
            isSpeakerphoneOn: true,
            stayAwake: true,
            contentType: AndroidContentType.music,
            usageType: AndroidUsageType.media,
            audioFocus: AndroidAudioFocus.gain,
          ),
        ),
      );
    } catch (e) {
      if (mounted) setState(() => _error = '播放失败：$e');
    }
  }

  String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final entry = widget.tracks[widget.initialIndex];
    final progress = _duration.inMilliseconds > 0
        ? (_position.inMilliseconds / _duration.inMilliseconds).clamp(0.0, 1.0)
        : 0.0;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: PageScaffold(
        child: Column(
          children: [
            DetailHeader(
              title: entry.name,
              subtitle: '音乐 · ${entry.extension.isEmpty ? '音频' : entry.extension.toUpperCase()}',
              actions: const [],
            ),
            Expanded(
              child: Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _buildCover(c),
                      const SizedBox(height: 26),
                      Text(
                        entry.name,
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: context.texts.titleMedium?.copyWith(fontSize: 17),
                      ),
                      const SizedBox(height: 5),
                      Text(
                        '${formatBytes(entry.size)} · ${entry.extension.isEmpty ? '音频' : entry.extension.toUpperCase()}',
                        style: context.texts.labelSmall?.copyWith(color: c.textTertiary),
                      ),
                      const SizedBox(height: 26),
                      if (_error != null)
                        SoftCard(
                          shadow: false,
                          color: c.surfaceAlt,
                          child: Column(
                            children: [
                              Icon(Icons.error_outline_rounded, size: 26, color: c.danger),
                              const SizedBox(height: 8),
                              Text(_error!, textAlign: TextAlign.center, style: context.texts.bodySmall?.copyWith(color: c.textSecondary)),
                              const SizedBox(height: 10),
                              OutlinedButton(onPressed: _start, child: const Text('重试')),
                            ],
                          ),
                        )
                      else
                        Row(
                          children: [
                            Text(_fmt(_position), style: context.texts.labelSmall?.copyWith(color: c.textTertiary)),
                            Expanded(
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 10),
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(3),
                                  child: LinearProgressIndicator(
                                    value: progress,
                                    minHeight: 5,
                                    backgroundColor: c.border.withValues(alpha: 0.5),
                                    color: c.primary,
                                  ),
                                ),
                              ),
                            ),
                            Text(_fmt(_duration), style: context.texts.labelSmall?.copyWith(color: c.textTertiary)),
                          ],
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCover(AppColors c) {
    final colors = unifiedAccentColors(context, const [Color(0xFFFF9FB6), Color(0xFFFF6E93)]);
    return RotationTransition(
      turns: _spin,
      child: Container(
        width: 196,
        height: 196,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: LinearGradient(colors: colors, begin: Alignment.topLeft, end: Alignment.bottomRight),
          boxShadow: [BoxShadow(color: colors.last.withValues(alpha: 0.3), blurRadius: 26, offset: const Offset(0, 12))],
        ),
        child: Center(
          child: Container(
            width: 60,
            height: 60,
            decoration: const BoxDecoration(shape: BoxShape.circle, color: Colors.white),
            child: Icon(Icons.music_note_rounded, size: 29, color: colors.last),
          ),
        ),
      ),
    );
  }
}
