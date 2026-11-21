import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/roads/road_module.dart';
import 'package:kazumi/modules/search/plugin_search_module.dart';
import 'package:kazumi/navigation.dart';
import 'package:kazumi/pages/info/info_controller.dart';
import 'package:kazumi/pages/player/player_controller.dart';
import 'package:kazumi/pages/player/controller/player_super_resolution.dart';
import 'package:kazumi/request/apis/danmaku_api.dart';
import 'package:kazumi/pages/video/video_controller.dart';
import 'package:kazumi/pages/video/video_playback_args.dart';
import 'package:kazumi/pages/video/video_playback_args.dart';
import 'package:kazumi/plugins/plugins.dart';
import 'package:kazumi/plugins/plugins_controller.dart';
import 'package:kazumi/repositories/collect_repository.dart';
import 'package:kazumi/repositories/search_history_repository.dart';
import 'package:kazumi/pages/search/search_controller.dart';
import 'package:kazumi/request/apis/bangumi_api.dart';
import 'package:kazumi/services/cli/cli_command_exception.dart';
import 'package:kazumi/services/player/cli_dlna_service.dart';
import 'package:kazumi/services/deep_links/app_deep_links.dart';
import 'package:kazumi/services/plugin/plugin_search_service.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:flutter_modular/flutter_modular.dart';

/// 本地 CLI 控制服务（二次开发新增）。
///
/// 在 127.0.0.1:18128 监听一行一个 JSON 命令的 TCP 协议，
/// 每个命令返回一行 JSON 结果。仅绑定回环地址，无外部暴露面。
///
/// 设计原则：CLI 不绕过 UI 私造控制器，而是导航真实路由
/// （/info/ → /video/），通过 [attachInfo]/[attachVideo] 钩子捕获
/// 路由作用域里的控制器。播放画面真实显示在 Kazumi 窗口内。
///
/// 协议（请求）：一行 JSON {"cmd": "...", ...args}
/// 协议（响应）：一行 JSON {"ok": bool, "data"/"error": ...}
class CliControlService {
  static final CliControlService instance = CliControlService._internal();
  CliControlService._internal();

  ServerSocket? _server;
  static const int defaultPort = 18128;

  // 路由作用域控制器（由页面 attach；页面 dispose 时清除）
  InfoController? _infoController;
  VideoPageController? _videoPageController;
  PlayerController? _playerController;

  // CLI 侧搜索上下文（search 命令的候选列表）
  SearchPageController? _searchController;
  BangumiItem? _currentBangumi;

  // CLI 侧插件源搜索服务（复用与 source_sheet 相同的实现，结果写入
  // 共享的 InfoController.pluginSearchStatus / pluginSearchResponseList）
  PluginSearchService? _pluginSearchService;

  final CliDlnaService _dlna = CliDlnaService();

  void attachInfo(InfoController? c) => _infoController = c;
  void attachVideo(VideoPageController? vc, PlayerController? pc) {
    _videoPageController = vc;
    _playerController = pc;
  }

  Future<void> start({int port = defaultPort}) async {
    if (_server != null) return;
    try {
      _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
      KazumiLogger().i('CliControl: listening on 127.0.0.1:$port');
      _server!.listen(_onClient, onError: (e) {
        KazumiLogger().w('CliControl: server error', error: e);
      });
    } catch (e) {
      KazumiLogger().w('CliControl: failed to bind port $port', error: e);
    }
  }

  Future<void> stop() async {
    _pluginSearchService?.cancel();
    _pluginSearchService = null;
    await _dlna.dispose();
    final s = _server;
    _server = null;
    await s?.close();
  }

  void _onClient(Socket socket) {
    socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
      (line) async {
        line = line.trim();
        if (line.isEmpty) return;
        Map<String, dynamic> resp;
        try {
          final req = jsonDecode(line) as Map<String, dynamic>;
          resp = await _dispatch(req);
        } catch (e, st) {
          resp = {
            'ok': false,
            'error': '请求解析失败: ${e.toString()}',
            'stack': st.toString().split('\n').take(3).join(' | '),
          };
        }
        try {
          socket.writeln(jsonEncode(resp));
          await socket.flush();
        } catch (_) {}
      },
      onError: (e) {
        KazumiLogger().w('CliControl: client error', error: e);
      },
    );
  }

  Future<Map<String, dynamic>> _dispatch(Map<String, dynamic> req) async {
    final cmd = req['cmd'] as String? ?? '';
    final sw = Stopwatch()..start();
    try {
      final data = await _handle(cmd, req);
      return {
        'ok': true,
        'cmd': cmd,
        'data': data,
        'ms': sw.elapsedMilliseconds,
      };
    } on CliCommandException catch (e) {
      return {'ok': false, 'cmd': cmd, 'error': e.message};
    } catch (e) {
      KazumiLogger().w('CliControl: cmd "$cmd" failed', error: e);
      return {'ok': false, 'cmd': cmd, 'error': e.toString()};
    }
  }

  Future<dynamic> _handle(String cmd, Map<String, dynamic> req) async {
    switch (cmd) {
      case 'ping':
        return {'pong': true, 'service': 'kazumi-cli', 'version': 1};
      case 'status':
        return _status();
      case 'search':
        return _search(req['query'] as String? ?? '');
      case 'bangumi':
        return _bangumi((req['id'] as num?)?.toInt());
      case 'wait_sources':
        return _waitSources(
          timeoutSec: (req['timeout'] as num?)?.toInt() ?? 45,
        );
      case 'sources':
        return _sources();
      case 'roads':
        return _roads();
      case 'open_video':
        return _openVideo(
          plugin: req['plugin'] as String?,
          road: (req['road'] as num?)?.toInt(),
        );
      case 'play_url':
        return _playUrl(
          url: req['url'] as String? ?? '',
          title: req['title'] as String?,
        );
      case 'wait_ready':
        return _waitReady(
          timeoutSec: (req['timeout'] as num?)?.toInt() ?? 60,
        );
      case 'play':
      case 'pause':
      case 'resume':
      case 'stop':
        return _playerOp(cmd);
      case 'seek':
        return _seek((req['position'] as num?)?.toInt() ??
            (req['seconds'] as num?)?.toInt());
      case 'danmaku':
        return _danmaku(
          req['action'] as String? ?? 'status',
          keyword: req['keyword'] as String?,
        );
      case 'quality':
        return _quality(req['mode'] as String? ?? 'quality');
      case 'volume':
        return _volume((req['volume'] as num?)?.toDouble() ??
            (req['value'] as num?)?.toDouble());
      case 'cast':
        return _cast(req);
      case 'cast_status':
        return _dlna.status();
      case 'cast_seek':
        final t = req['time'] as String?;
        if (t == null || t.isEmpty) {
          throw CliCommandException('cast_seek 需要 time 参数（格式 H:MM:SS）');
        }
        return _dlna.seekTo(t);
      case 'cast_stop':
        return _dlna.stopCast();
      default:
        throw CliCommandException(
            '未知命令: $cmd。可用: ping/status/search/bangumi/wait_sources/'
            'sources/roads/open_video/play_url/wait_ready/play/pause/resume/'
            'stop/seek/danmaku/quality/volume/cast/cast_status/cast_seek/'
            'cast_stop');
    }
  }

  // ============ 状态查询 ============

  Map<String, dynamic> _status() {
    final vc = _videoPageController;
    final pc = _playerController;
    // PlayerController 的 late 字段（currentEpisode 等）只在 init() 成功后
    // 赋值；播放还没真正开始时读取会抛 LateInitializationError，需防御。
    String mediaTitle = '';
    int? episode;
    try {
      mediaTitle = pc?.mediaTitle ?? '';
      episode = pc?.currentEpisode;
    } catch (_) {
      // late 字段未初始化：播放尚未开始，属正常状态
    }
    return {
      'app': 'kazumi-cli',
      'searchReady': _searchController != null,
      'bangumi': _currentBangumi == null
          ? null
          : {'id': _currentBangumi!.id, 'nameCn': _currentBangumi!.nameCn},
      'onVideoPage': vc != null,
      'videoPage': vc == null
          ? null
          : {
              'title': vc.title,
              'loading': vc.loading,
              'errorMessage': vc.errorMessage,
              'selectedEpisode': vc.selectedEpisode.episode,
              'selectedRoad': vc.selectedEpisode.road,
              'playingEpisode': vc.playingEpisode?.episode,
              'roadCount': vc.roadList.length,
            },
      'hasPlayback': pc != null && pc.videoUrl.isNotEmpty,
      'playing': pc?.playback.playing ?? false,
      'videoUrl': pc?.videoUrl ?? '',
      'mediaTitle': mediaTitle,
      'episode': episode,
      'positionSec': pc?.playback.currentPosition.inSeconds,
      'durationSec': pc?.playback.duration.inSeconds,
      'danmakuOn': pc?.danmaku.danmakuOn ?? false,
      'danmakuLoading': pc?.danmaku.danmakuLoading ?? false,
      'superResolution': pc?.playback.superResolutionMode.label ?? 'off',
      'cast': _dlna.statusSync(),
    };
  }

  // ============ 搜索番剧 ============

  Future<dynamic> _search(String query) async {
    if (query.trim().isEmpty) throw CliCommandException('query 不能为空');
    _searchController ??= SearchPageController(
      CollectRepository(),
      SearchHistoryRepository(),
    );
    await _searchController!.searchBangumi(query.trim());
    return _searchResultsPayload();
  }

  Map<String, dynamic> _searchResultsPayload() {
    final list = _searchController?.bangumiList ?? [];
    return {
      'count': list.length,
      'results': [
        for (final b in list)
          {
            'id': b.id,
            'name': b.name,
            'nameCn': b.nameCn,
            'score': b.ratingScore,
          }
      ],
    };
  }

  // ============ 打开番剧详情（导航真实路由）============

  Future<dynamic> _bangumi(int? id) async {
    BangumiItem? item;
    // kazumi-custom patch: the details endpoint (next.bgm.tv) can hang for
    // minutes when ECH connects but the origin stalls, so prefer the search
    // results cache first and apply a hard timeout on the network call. The
    // info page enriches summary/rating asynchronously anyway, so a cached
    // item is fully usable for playback automation.
    if (id != null) {
      final cached = _searchController?.bangumiList;
      if (cached != null) {
        for (final b in cached) {
          if (b.id == id) {
            item = b;
            break;
          }
        }
      }
      if (item == null) {
        item = await BangumiApi.getBangumiInfoByID(id)
            .timeout(const Duration(seconds: 20), onTimeout: () => null);
      }
    }
    if (item == null) {
      final list = _searchController?.bangumiList ?? [];
      if (list.isEmpty) {
        throw CliCommandException('无法获取番剧信息（详情接口超时且 search 缓存中无此 id）');
      }
      item = list.first;
    }

    final navigator = rootNavigatorKey.currentState;
    if (navigator == null) {
      throw CliCommandException('导航器未就绪（App 还没启动完成）');
    }
    final resolved = item;
    if (resolved == null) {
      throw CliCommandException('无法获取番剧信息');
    }
    _infoController = null; // 等新页面 attach
    AppDeepLinks().markReady();
    // kazumi-custom patch: pushNamed's Future completes when the pushed page
    // is popped, not when it is shown — awaiting it here would hang the CLI
    // until the user navigates back. Fire-and-forget the navigation and poll
    // for the InfoController attach instead.
    final navFuture =
        navigator.context.pushNamed('/info/', arguments: resolved);
    final attachDeadline = DateTime.now().add(const Duration(seconds: 15));
    while (_infoController == null && DateTime.now().isBefore(attachDeadline)) {
      await Future.delayed(const Duration(milliseconds: 100));
    }
    // The attach poll above is the source of truth; swallow navigation errors.
    unawaited(navFuture.catchError((_) {}));
    _currentBangumi = resolved;
    if (_infoController == null) {
      throw CliCommandException('详情页未挂载（InfoController 未 attach）');
    }
    // kazumi-custom patch: source_sheet 是唯一会触发 queryAllSource 的入口，
    // 而它只在用户手动打开选源面板时创建。CLI 自动化路径直接复用
    // PluginSearchService（结果写入同一个共享 InfoController），让
    // wait_sources / sources / open_video 无需人工干预即可用。
    _startPluginSearch(resolved);
    return {
      'id': resolved.id,
      'name': resolved.name,
      'nameCn': resolved.nameCn,
      'summary': resolved.summary,
      'ratingScore': resolved.ratingScore,
    };
  }

  // ============ 等待插件源搜索完成 ============

  /// 后台启动插件源搜索（与 source_sheet.init 相同的关键词规则：
  /// 优先中文名，回退原名）。fire-and-forget，不阻塞 bangumi 响应。
  void _startPluginSearch(BangumiItem item) {
    _pluginSearchService?.cancel();
    final ic = _infoController;
    if (ic == null) return;
    _pluginSearchService = PluginSearchService(
      infoController: ic,
      pluginsController: inject<PluginsController>(),
    );
    final keyword = item.nameCn.isEmpty ? item.name : item.nameCn;
    unawaited(_pluginSearchService!.queryAllSource(keyword).catchError((_) {}));
    KazumiLogger().i('CliControl: plugin search started for "$keyword"');
  }

  Future<dynamic> _waitSources({required int timeoutSec}) async {
    final ic = _requireInfo();
    // 自愈：如果详情页已挂载但插件搜索还没启动（例如 bangumi 命令来自
    // 旧版本服务），先补一次搜索再等待。
    if (ic.pluginSearchStatus.isEmpty) {
      _startPluginSearch(ic.bangumiItem);
    }
    final deadline = DateTime.now().add(Duration(seconds: timeoutSec));
    while (DateTime.now().isBefore(deadline)) {
      final statuses = ic.pluginSearchStatus;
      if (statuses.isNotEmpty &&
          !statuses.values
              .any((s) => s == PluginSearchStatus.pending)) {
        break;
      }
      await Future.delayed(const Duration(milliseconds: 500));
    }
    return _sourcesPayload();
  }

  InfoController _requireInfo() {
    final ic = _infoController;
    if (ic == null) {
      throw CliCommandException('尚未进入番剧详情页（先调用 bangumi 命令）');
    }
    return ic;
  }

  Future<dynamic> _sources() async {
    _requireInfo();
    return _sourcesPayload();
  }

  Map<String, dynamic> _sourcesPayload() {
    final ic = _requireInfo();
    return {
      'status': {
        for (final e in ic.pluginSearchStatus.entries)
          e.key: e.value.name,
      },
      'sources': [
        for (final r in ic.pluginSearchResponseList)
          {
            'plugin': r.pluginName,
            'items': [
              for (final s in r.data) {'name': s.name, 'src': s.src}
            ],
          }
      ],
    };
  }

  /// 预查各插件的播放线路（不进入视频页），供 CLI 在 open_video 之前
  /// 按"最高清最流畅"评分选路。逐插件串行查询，单个插件失败不影响其他。
  Future<dynamic> _roads() async {
    final ic = _requireInfo();
    final pluginsController = inject<PluginsController>();
    final lines = <Map<String, dynamic>>[];
    for (final resp in ic.pluginSearchResponseList) {
      if (resp.data.isEmpty) continue;
      Plugin plugin;
      try {
        plugin = pluginsController.pluginList
            .firstWhere((p) => p.name == resp.pluginName);
      } catch (_) {
        continue;
      }
      List<Road> roads = [];
      try {
        roads = await plugin
            .queryChapterRoads(resp.data.first.src)
            .timeout(const Duration(seconds: 30), onTimeout: () => []);
      } catch (_) {}
      lines.add({
        'plugin': plugin.name,
        'searchItem': resp.data.first.name,
        'roads': [
          for (final r in roads)
            {
              'name': r.name,
              'episodes': r.data.length,
              'episodeTitles': r.identifier.take(5).toList(),
            }
        ],
      });
    }
    return {'lines': lines};
  }

  // ============ 打开播放页 ============

  /// 打开视频页。选路模型（与 CLI 客户端约定一致）：
  /// - 传 plugin+road：用该插件已搜索到的第一个 SearchItem 换取 roadList，
  ///   再把 roadList[road] 单条线路传入视频页（road 参数重新映射为 0）。
  /// - 都不传：取插件搜索结果里第一个有结果插件的第一个 SearchItem。
  Future<dynamic> _openVideo({
    String? plugin,
    int? road,
  }) async {
    final ic = _requireInfo();
    final pluginsController = inject<PluginsController>();

    // 1) 选插件：显式指定，否则取第一个有搜索结果的插件
    Plugin chosenPlugin;
    if (plugin != null) {
      try {
        chosenPlugin =
            pluginsController.pluginList.firstWhere((p) => p.name == plugin);
      } catch (_) {
        throw CliCommandException('插件 "$plugin" 不存在');
      }
    } else {
      if (ic.pluginSearchResponseList.isEmpty) {
        throw CliCommandException('没有可用的搜索结果（先等 wait_sources 完成）');
      }
      final firstName = ic.pluginSearchResponseList
          .firstWhere((r) => r.data.isNotEmpty,
              orElse: () => ic.pluginSearchResponseList.first)
          .pluginName;
      chosenPlugin = pluginsController.pluginList
          .firstWhere((p) => p.name == firstName);
    }

    // 2) 拿该插件搜索结果里的第一个 SearchItem（换取完整 roadList 用）
    PluginSearchResponse? resp;
    for (final r in ic.pluginSearchResponseList) {
      if (r.pluginName == chosenPlugin.name && r.data.isNotEmpty) {
        resp = r;
        break;
      }
    }
    if (resp == null) {
      throw CliCommandException(
          '插件 "${chosenPlugin.name}" 没有搜索结果（wait_sources 状态=${ic.pluginSearchStatus[chosenPlugin.name]}）');
    }
    final searchItem = resp.data.first;

    // 3) 换取完整播放列表（roadList）。规则引擎可能因目标站点慢而挂起，
    //    加硬超时避免 CLI 无限等待。
    List<Road> roads;
    try {
      roads = await chosenPlugin
          .queryChapterRoads(searchItem.src)
          .timeout(const Duration(seconds: 45), onTimeout: () => []);
    } catch (e) {
      throw CliCommandException('获取播放列表失败: ${e.toString()}');
    }
    if (roads.isEmpty) throw CliCommandException('该源没有播放列表');

    // 4) 选线路：road 索引校验；把选中的单条 road 传给视频页（页内 road=0）
    final roadIdx = (road != null && road >= 0 && road < roads.length)
        ? road
        : 0;
    final chosenRoad = roads[roadIdx];

    _videoPageController = null;
    _playerController = null;
    final navigator = rootNavigatorKey.currentState;
    if (navigator == null) throw CliCommandException('导航器未就绪');

    // kazumi-custom patch: pushNamed's Future completes when the pushed page
    // is popped — fire-and-forget it and poll for the controller attach,
    // same as the bangumi command.
    final navFuture = navigator.context.pushNamed(
      '/video/',
      arguments: OnlineVideoPlaybackArgs(
        bangumiItem: ic.bangumiItem,
        plugin: chosenPlugin,
        title: searchItem.name,
        src: searchItem.src,
        roads: [chosenRoad],
      ),
    );
    final attachDeadline = DateTime.now().add(const Duration(seconds: 15));
    while (_videoPageController == null &&
        DateTime.now().isBefore(attachDeadline)) {
      await Future.delayed(const Duration(milliseconds: 100));
    }
    unawaited(navFuture.catchError((_) {}));
    return {
      'plugin': chosenPlugin.name,
      'searchItem': searchItem.name,
      'roadIndex': roadIdx,
      'roadName': chosenRoad.name,
      'roadEpisodes': chosenRoad.data.length,
      'totalRoads': roads.length,
      'episodesFirstRoad': chosenRoad.data.length,
      'videoPageAttached': _videoPageController != null,
    };
  }

  /// kazumi-custom: 直连播放任意 URL 或本地文件。跳过番剧详情页与
  /// 插件解析，直接打开视频页（DirectVideoPlaybackArgs）。虚拟
  /// BangumiItem 用 id=0，不写入观看历史。
  Future<dynamic> _playUrl({
    required String url,
    String? title,
  }) async {
    if (url.trim().isEmpty) {
      throw CliCommandException('play_url 需要 url 参数（HTTP(S) 链接或本地绝对路径）');
    }
    final trimmed = url.trim();
    final isLocal = !trimmed.startsWith('http://') &&
        !trimmed.startsWith('https://') &&
        !trimmed.startsWith('rtmp://') &&
        !trimmed.startsWith('rtsp://');
    if (isLocal && !File(trimmed).existsSync()) {
      throw CliCommandException('本地文件不存在: $trimmed');
    }
    final navigator = rootNavigatorKey.currentState;
    if (navigator == null) {
      throw CliCommandException('导航器未就绪（App 还没启动完成）');
    }
    final displayTitle = (title != null && title.isNotEmpty)
        ? title
        : (isLocal
            ? trimmed.split(Platform.pathSeparator).last
            : Uri.tryParse(trimmed)?.pathSegments.lastOrNull ?? trimmed);

    final virtualBangumi = BangumiItem(
      id: 0,
      type: 2,
      name: displayTitle,
      nameCn: displayTitle,
      summary: 'CLI 直连播放',
      airDate: '',
      airWeekday: 0,
      rank: 0,
      images: const {},
      tags: const [],
      alias: const [],
      ratingScore: 0,
      votes: 0,
      votesCount: const [],
      info: '',
    );

    _videoPageController = null;
    _playerController = null;
    final navFuture = navigator.context.pushNamed(
      '/video/',
      arguments: DirectVideoPlaybackArgs(
        bangumiItem: virtualBangumi,
        title: displayTitle,
        videoUrl: trimmed,
        isLocal: isLocal,
      ),
    );
    final attachDeadline = DateTime.now().add(const Duration(seconds: 15));
    while (_videoPageController == null &&
        DateTime.now().isBefore(attachDeadline)) {
      await Future.delayed(const Duration(milliseconds: 100));
    }
    unawaited(navFuture.catchError((_) {}));
    return {
      'url': trimmed,
      'isLocal': isLocal,
      'title': displayTitle,
      'videoPageAttached': _videoPageController != null,
    };
  }

  /// 等播放真正开始（videoUrl 非空且 state.playing）。期间通过
  /// videoPage.loading / errorMessage 观察解析状态机的中间态，超时时
  /// 给出具体失败原因而不是笼统报错。
  Future<dynamic> _waitReady({required int timeoutSec}) async {
    final deadline = DateTime.now().add(Duration(seconds: timeoutSec));
    String? lastError;
    while (DateTime.now().isBefore(deadline)) {
      final pc = _playerController;
      if (pc != null && pc.videoUrl.isNotEmpty && pc.playback.playing) {
        return {
          'videoUrl': pc.videoUrl,
          'mediaTitle': pc.mediaTitle,
          'positionSec': pc.playback.currentPosition.inSeconds,
          'durationSec': pc.playback.duration.inSeconds,
        };
      }
      final vc = _videoPageController;
      if (vc != null && vc.errorMessage != null) {
        lastError = vc.errorMessage;
        break; // 解析已明确失败，不必等满超时
      }
      await Future.delayed(const Duration(milliseconds: 500));
    }
    final vc = _videoPageController;
    throw CliCommandException(
        '等待播放超时（${timeoutSec}s）。'
        'videoPage=${vc == null ? "无" : "loading=${vc.loading} error=${vc.errorMessage ?? "无"}"}'
        '${lastError != null ? " 失败原因: $lastError" : ""}，'
        '检查 Kazumi 窗口里是否报错');
  }

  // ============ 播放控制 ============

  PlayerController _requirePlayer() {
    final pc = _playerController;
    if (pc == null || pc.videoUrl.isEmpty) {
      throw CliCommandException('当前没有播放会话（先 open_video）');
    }
    return pc;
  }

  Future<dynamic> _playerOp(String op) async {
    final pc = _requirePlayer();
    switch (op) {
      case 'play':
      case 'resume':
        await pc.play();
        break;
      case 'pause':
        await pc.pause();
        break;
      case 'stop':
        await pc.stop();
        break;
    }
    return {'playing': pc.playback.playing};
  }

  Future<dynamic> _seek(int? seconds) async {
    final pc = _requirePlayer();
    if (seconds == null) throw CliCommandException('需要 seconds 参数');
    await pc.seek(Duration(seconds: seconds));
    return {'positionSec': pc.playback.currentPosition.inSeconds};
  }

  Future<dynamic> _danmaku(String action, {String? keyword}) async {
    final pc = _requirePlayer();
    switch (action) {
      case 'on':
        pc.danmaku.setDanmakuEnabled(true);
        break;
      case 'off':
        pc.danmaku.setDanmakuEnabled(false);
        break;
      case 'status':
        break;
      case 'reload':
        // 主动重载弹幕：按当前集数走一次自动匹配（BgmID→DanDanID→comments）
        if (keyword != null && keyword.isNotEmpty) {
          // 带关键词：先搜索再取第一个匹配的分集弹幕（手动匹配路径）
          final response = await DanmakuApi.searchAnimes(keyword);
          if (response.animes.isEmpty) {
            throw CliCommandException('弹幕源搜索无结果: $keyword');
          }
          final anime = response.animes.first;
          final epResponse = await DanmakuApi
              .getDanDanEpisodesByDanDanBangumiID(anime.animeId);
          if (epResponse.episodes.isEmpty) {
            throw CliCommandException('弹幕源无分集: ${anime.animeTitle}');
          }
          final episodeNo = pc.currentEpisode;
          final idx = (episodeNo >= 1 && episodeNo <= epResponse.episodes.length)
              ? episodeNo - 1
              : 0;
          final episodeId = epResponse.episodes[idx].episodeId;
          final has = await pc.danmaku.getDanDanmakuByEpisodeID(episodeId);
          pc.danmaku.setDanmakuEnabled(has);
          return {
            'action': 'reload',
            'mode': 'search',
            'anime': anime.animeTitle,
            'episodeId': episodeId,
            'danmakuOn': pc.danmaku.danmakuOn,
            'loading': pc.danmaku.danmakuLoading,
          };
        }
        // 无关键词：按 bangumiId 自动匹配当前集数
        final bangumiId = _currentBangumi?.id;
        if (bangumiId == null) {
          throw CliCommandException('无当前番剧上下文，无法自动匹配弹幕');
        }
        final episodeNo = pc.currentEpisode;
        final result = await pc.danmaku.fetchDanmaku(
          bangumiId,
          _videoPageController?.currentPlugin.name ?? '',
          episodeNo,
        );
        if (result.hasDanmakus) {
          pc.danmaku.applyDanmakuLoad(result, enableDanmaku: true);
        } else {
          pc.danmaku.applyUnavailableDanmakuLoad(result);
          pc.danmaku.setDanmakuEnabled(false);
        }
        return {
          'action': 'reload',
          'mode': 'auto',
          'hasDanmakus': result.hasDanmakus,
          'danmakuOn': pc.danmaku.danmakuOn,
          'loading': pc.danmaku.danmakuLoading,
        };
      default:
        throw CliCommandException('danmaku.action 只能是 on/off/status/reload');
    }
    return {
      'danmakuOn': pc.danmaku.danmakuOn,
      'loading': pc.danmaku.danmakuLoading,
    };
  }

  Future<dynamic> _quality(String modeStr) async {
    final pc = _requirePlayer();
    SuperResolutionMode mode;
    switch (modeStr) {
      case 'off':
        mode = SuperResolutionMode.off;
        break;
      case 'efficiency':
        mode = SuperResolutionMode.efficiency;
        break;
      case 'quality':
        mode = SuperResolutionMode.quality;
        break;
      default:
        throw CliCommandException('quality.mode 只能是 off/efficiency/quality');
    }
    await pc.setShader(mode);
    return {'superResolution': pc.playback.superResolutionMode.label};
  }

  Future<dynamic> _volume(double? v) async {
    final pc = _requirePlayer();
    if (v == null) throw CliCommandException('需要 value 参数(0-100)');
    await pc.playback.setVolume(v.clamp(0.0, 100.0));
    return {'volume': pc.playback.volume};
  }

  // ============ 投屏 ============

  Future<dynamic> _cast(Map<String, dynamic> req) async {
    String url = (req['url'] as String?) ?? '';
    if (url.isEmpty) {
      final pc = _playerController;
      if (pc == null || pc.videoUrl.isEmpty) {
        throw CliCommandException('没有正在播放的视频，且未提供 url 参数');
      }
      url = pc.videoUrl;
    }
    final title = (req['title'] as String?) ??
        (_playerController?.mediaTitle) ??
        'Kazumi';
    final device = await _dlna.cast(
      url,
      title: title,
      waitSec: ((req['waitSec'] as num?) ?? (req['wait'] as num?))?.toInt() ??
          10,
      preferName: (req['prefer'] as String?) ?? req['device'] as String?,
    );
    return device;
  }
}
