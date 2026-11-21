import 'dart:async';

import 'package:dlna_dart/dlna.dart';
import 'package:kazumi/services/cli/cli_command_exception.dart';
import 'package:kazumi/services/logging/logger.dart';

/// CLI 投屏服务：封装 dlna_dart 的发现与控制。
class CliDlnaService {
  DLNAManager? _manager;
  DeviceManager? _deviceManager;
  DLNADevice? _currentDevice;
  StreamSubscription<Map<String, DLNADevice>>? _subscription;
  String? _lastUrl;
  String? _lastTitle;

  Future<void> _ensureSearching() async {
    if (_manager != null) return;
    final m = DLNAManager();
    final dm = await m.start();
    _manager = m;
    _deviceManager = dm;
    _subscription = dm.devices.stream.listen((devices) {
      for (final d in devices.values) {
        KazumiLogger().i(
            'CliDlna: device ${d.info.friendlyName} @ ${d.info.URLBase}');
      }
    });
  }

  /// 等待设备出现。返回 (device, infoJson)。
  Future<DLNADevice> _waitForDevice({
    required int waitSec,
    String? preferName,
  }) async {
    await _ensureSearching();
    final deadline = DateTime.now().add(Duration(seconds: waitSec));
    while (DateTime.now().isBefore(deadline)) {
      final list = _deviceManager?.deviceList ?? const {};
      // 过滤支持 AVTransport 的设备
      final castable = list.values.where((d) {
        try {
          d.controlURL('AVTransport');
          return true;
        } catch (_) {
          return false;
        }
      }).toList();
      if (castable.isNotEmpty) {
        DLNADevice? pick;
        if (preferName != null && preferName.isNotEmpty) {
          for (final d in castable) {
            final n = d.info.friendlyName;
            if (n.contains(preferName) || preferName.contains(n)) {
              pick = d;
              break;
            }
          }
        }
        pick ??= castable.first;
        return pick;
      }
      await Future.delayed(const Duration(milliseconds: 400));
    }
    throw CliCommandException('未发现 DLNA 设备（等待 ${waitSec}s），'
        '请确认极米与电脑在同一局域网');
  }

  Future<Map<String, dynamic>> cast(
    String url, {
    required String title,
    int waitSec = 8,
    String? preferName,
  }) async {
    await stopCast();
    final device = await _waitForDevice(
      waitSec: waitSec,
      preferName: preferName,
    );
    await device.setUrl(url, title: title);
    await device.play();
    _currentDevice = device;
    _lastUrl = url;
    _lastTitle = title;
    // 轮询位置确认真实播放（参考 cast.py 的 RelTime 验证方法）
    await Future.delayed(const Duration(seconds: 3));
    final pos = await _safePosition(device);
    return {
      'device': device.info.friendlyName,
      'urlBase': device.info.URLBase,
      'url': url,
      'title': title,
      'position': pos['RelTime'],
      'duration': pos['TrackDuration'],
    };
  }

  Map<String, dynamic> statusSync() {
    final d = _currentDevice;
    if (d == null) return {'casting': false};
    return {'casting': true, 'device': d.info.friendlyName};
  }

  /// 投屏端 seek。极米（Platinum renderer）的 REL_TIME Seek 会 200 但不生效，
  /// 且同 URL 的 SetAVTransportURI 会被跳过导致断点续播。实测有效的做法是
  /// Stop → SetAVTransportURI（置空 metadata 强制刷新）→ Play，
  /// 播放位置从 0 开始。time 参数保留兼容（当前忽略）。
  Future<Map<String, dynamic>> seekTo(String time) async {
    final d = _currentDevice;
    if (d == null) throw CliCommandException('当前没有投屏会话（先 cast）');
    final url = _lastUrl;
    if (url == null || url.isEmpty) {
      throw CliCommandException('无投屏 URL 记录，无法重新拉起');
    }
    final title = _lastTitle;
    try {
      await d.stop();
    } catch (_) {}
    await Future.delayed(const Duration(milliseconds: 500));
    await d.setUrl(url, title: title ?? '');
    await Future.delayed(const Duration(milliseconds: 500));
    await d.play();
    await Future.delayed(const Duration(seconds: 3));
    final pos = await _safePosition(d);
    return {'seekTo': time, 'position': pos['RelTime']};
  }

  Future<Map<String, dynamic>> status() async {
    final d = _currentDevice;
    if (d == null) return {'casting': false};
    Map<String, String> pos;
    try {
      pos = await _safePosition(d);
    } catch (_) {
      pos = const {};
    }
    String state = 'UNKNOWN';
    try {
      final xml = await d.getTransportInfo();
      final m = RegExp(r'<CurrentTransportState>([^<]+)</')
          .firstMatch(xml);
      state = m?.group(1) ?? 'UNKNOWN';
    } catch (_) {}
    return {
      'casting': true,
      'device': d.info.friendlyName,
      'state': state,
      'position': pos['RelTime'],
      'duration': pos['TrackDuration'],
    };
  }

  Future<Map<String, String>> _safePosition(DLNADevice d) async {
    try {
      final xml = await d.position();
      final rel = RegExp(r'<RelTime>([^<]+)</').firstMatch(xml);
      final dur = RegExp(r'<TrackDuration>([^<]+)</').firstMatch(xml);
      return {
        'RelTime': rel?.group(1) ?? '00:00:00',
        'TrackDuration': dur?.group(1) ?? '00:00:00',
      };
    } catch (_) {
      return const {};
    }
  }

  Future<Map<String, dynamic>> stopCast() async {
    final d = _currentDevice;
    _currentDevice = null;
    if (d != null) {
      try {
        await d.stop();
      } catch (_) {}
    }
    return {'casting': false};
  }

  Future<void> dispose() async {
    await _subscription?.cancel();
    _subscription = null;
    try {
      _manager?.stop();
    } catch (_) {}
    _manager = null;
    _deviceManager = null;
    _currentDevice = null;
  }
}
