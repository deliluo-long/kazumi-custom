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

  /// 投屏端 seek。实测结论（极米 Z6X / Platinum renderer）：
  /// - 设备处于稳定 PLAYING 态且 TrackDuration 已上报时，REL_TIME Seek
  ///   返回 200 且真实生效（SOAP 实测 01:06:00 精确命中）。
  /// - 刚 SetAVTransportURI / 暂停态下发 Seek 会 200 但不生效——
  ///   此时先 Stop → SetAVTransportURI → Play 拉起，等 3s 进入稳定
  ///   播放态后再补一次 REL_TIME Seek。
  /// 策略：先直接 Seek 并验证位置推进；无效则重拉媒体后补 Seek。
  Future<Map<String, dynamic>> seekTo(String time) async {
    final d = _currentDevice;
    if (d == null) throw CliCommandException('当前没有投屏会话（先 cast）');
    final target = _normalizeTime(time);

    // 策略 1：直接 REL_TIME Seek + 位置验证
    try {
      await d.seek(target);
    } catch (_) {}
    await Future.delayed(const Duration(seconds: 3));
    final pos1 = await _safePosition(d);
    final rel1 = pos1['RelTime'] ?? '';
    if (_timeDiffSec(rel1, target).abs() <= 5) {
      return {'seekTo': target, 'position': rel1, 'method': 'REL_TIME_seek'};
    }

    // Seek 200 但未生效 → 等待设备进入稳定播放态再补一次
    await Future.delayed(const Duration(seconds: 3));
    final pos2 = await _safePosition(d);
    final rel2 = pos2['RelTime'] ?? '';
    if (_timeDiffSec(rel2, target).abs() <= 5) {
      return {'seekTo': target, 'position': rel2, 'method': 'REL_TIME_seek_retry'};
    }

    // 策略 2：回退重拉媒体（Stop → SetURI → Play），进入稳定态后补 Seek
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
    try {
      await d.seek(target);
    } catch (_) {}
    await Future.delayed(const Duration(seconds: 3));
    final pos3 = await _safePosition(d);
    return {
      'seekTo': target,
      'position': pos3['RelTime'],
      'method': 'relaunch_seek',
    };
  }

  /// 把 "H:MM:SS" / "HH:MM:SS" / 秒数 归一化为极米接受的 HH:MM:SS。
  String _normalizeTime(String time) {
    final t = time.trim();
    if (t.contains(':')) {
      final parts = t.split(':').map((p) => int.tryParse(p) ?? 0).toList();
      while (parts.length < 3) {
        parts.insert(0, 0);
      }
      final h = parts[0], m = parts[1], s = parts[2];
      String two(int v) => v.toString().padLeft(2, '0');
      return '${two(h)}:${two(m)}:${two(s)}';
    }
    final total = int.tryParse(t) ?? 0;
    final h = total ~/ 3600, m = (total % 3600) ~/ 60, s = total % 60;
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(h)}:${two(m)}:${two(s)}';
  }

  /// 解析 HH:MM:SS 为秒；解析失败返回 -99999（视为不匹配）。
  int _timeDiffSec(String a, String b) {
    int parse(String t) {
      final m = RegExp(r'(\d+):(\d+):(\d+)').firstMatch(t);
      if (m == null) return -99999;
      return int.parse(m.group(1)!) * 3600 +
          int.parse(m.group(2)!) * 60 +
          int.parse(m.group(3)!);
    }
    return parse(a) - parse(b);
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
