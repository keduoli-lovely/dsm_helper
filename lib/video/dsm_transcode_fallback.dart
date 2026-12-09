import 'package:flutter/material.dart';

import '../dsm/dsm_service.dart';
import '../theme/app_theme.dart';
import '../widgets/feedback.dart';
import '../widgets/surfaces.dart';
import '../widgets/ui_kit.dart';
import 'video_page.dart';
import 'media_server_client.dart';
import 'video_probe.dart';

/// DSM 文件夹来源的「转码兜底」。
///
/// 背景：群晖从 DSM 7.2.2 起取消了服务端视频转码（Video Station 下架、
/// Media Server / Photos / File Station 的转码能力也一并移除），
/// 因此无法像 Jellyfin / Emby 那样按需生成转码流。
///
/// 这里提供 B + C 组合：
/// - B：探测 Photos / 旧版 Video Station 预生成在 `@eaDir` 里的 H.264 版本，
///   若本机可播就直接用它（画质通常低于原片，会提示用户）。
/// - C：找不到或仍不可播时，明确告知服务端无法转码，并给出可行替代方案。
class DsmTranscodeFallback {
  DsmTranscodeFallback._();

  /// 尝试找一个可播的预生成转码版本；找不到返回 null。
  static Future<VideoItem?> findPlayable(VideoItem item, DsmService service) async {
    final files = await service.transcodedVersions(item.path);
    for (final file in files) {
      final candidate = VideoItem(
        id: file.path,
        name: item.name,
        streamUrl: service.downloadUri(file.path, open: true).toString(),
        path: file.path,
        size: file.size,
      );
      final outcome = await VideoProbe.check(candidate);
      if (outcome.playable) return candidate;
    }
    return null;
  }

  /// C：弹出说明，列出服务端转码不可用时用户可选择的方案。
  static Future<void> explain(BuildContext context) async {
    await showAppSheet(
      context,
      title: '当前视频无法播放',
      subtitle: '设备不支持该编码，且这台 DSM 无法提供转码',
      children: [
        SoftCard(
          shadow: false,
          color: context.colors.surfaceAlt,
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '群晖从 DSM 7.2.2 起移除了服务端视频转码（含 Video Station、'
                'Media Server、Photos 与 File Station）。app 无法要求的 DSM 现场转码，'
                '也没有找到可用的预生成转码版本。',
                style: context.texts.bodySmall?.copyWith(height: 1.6),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Text('可行的替代方案', style: context.texts.titleSmall),
        const SizedBox(height: 8),
        _option(
          context,
          icon: Icons.video_library_outlined,
          title: '接入 Jellyfin / Emby（推荐）',
          subtitle: '在视频页切换来源，服务端按设备能力实时转码，码率也可切换。',
        ),
        _option(
          context,
          icon: Icons.build_circle_outlined,
          title: '在 NAS 上预生成兼容版本',
          subtitle: '用 Docker 里的 ffmpeg 把视频预先转成 H.264 MP4；'
              'Photos 生成的 @eaDir 转码档本 app 会自动识别。',
        ),
        _option(
          context,
          icon: Icons.phone_iphone_rounded,
          title: '换一台支持硬解的设备',
          subtitle: 'HEVC / AV1 等编码可在支持的手机上直接播放，无需服务端转码。',
        ),
        const SizedBox(height: 4),
        FilledButton.icon(
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(44)),
          icon: const Icon(Icons.settings_input_component_rounded, size: 18),
          label: const Text('去设置视频来源'),
          onPressed: () {
            // 先拿到导航器再关弹窗：pop 之后 context 可能已失效。
            final nav = Navigator.of(context);
            nav.pop();
            nav.push(appRoute(const VideoPage()));
          },
        ),
      ],
    );
  }

  static Widget _option(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String subtitle,
  }) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(color: c.primary.withValues(alpha: 0.10), borderRadius: BorderRadius.circular(11)),
            child: Icon(icon, size: 18, color: c.primary),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: context.texts.bodyMedium?.copyWith(fontSize: 13.5)),
                const SizedBox(height: 2),
                Text(subtitle, style: context.texts.labelSmall?.copyWith(color: c.textTertiary, height: 1.5)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
