import 'dart:async';

import 'package:flutter/services.dart';

/// 画中画（PiP）桥接。
///
/// Android 的画中画是 Activity 级的：进入小窗后整个 Flutter 界面会被压缩到小窗里，
/// 所以进入时必须主动收起全部控件，只留视频画面。这里通过 MethodChannel 与
/// `MainActivity` 通信，并监听原生侧的模式变化回调。
class VideoPip {
  VideoPip._();
  static final VideoPip instance = VideoPip._();

  static const _channel = MethodChannel('dsm_helper/pip');

  /// 是否已进入小窗。
  bool _inPip = false;
  bool get inPip => _inPip;

  /// 小窗状态变化回调（进入 / 退出）。
  void Function(bool inPip)? onChanged;

  bool _listening = false;

  /// 设备是否支持画中画。
  Future<bool> isSupported() async {
    try {
      return await _channel.invokeMethod<bool>('isSupported') ?? false;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }

  /// 开始监听小窗状态变化（进入播放页时调用）。
  void startListening() {
    if (_listening) return;
    _listening = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onPipModeChanged') {
        final next = call.arguments == true;
        if (next == _inPip) return null;
        _inPip = next;
        onChanged?.call(next);
      }
      return null;
    });
  }

  /// 停止监听（离开播放页时调用）。
  void stopListening() {
    if (!_listening) return;
    _listening = false;
    _channel.setMethodCallHandler(null);
    _inPip = false;
  }

  /// 进入画中画小窗。[aspectRatio] 为视频宽高比（宽/高）。
  /// 返回是否成功进入；失败时调用方应提示用户。
  Future<bool> enter(double aspectRatio) async {
    if (!await isSupported()) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('enter', {
        'aspectRatio': aspectRatio,
      });
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }
}
