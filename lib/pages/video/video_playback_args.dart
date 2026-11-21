import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/download/download_module.dart';
import 'package:kazumi/modules/roads/road_module.dart';
import 'package:kazumi/plugins/plugins.dart';

/// Route arguments for '/video/'. Entry points hand playback context over
/// through the route instead of pre-filling a shared controller, which lets
/// [VideoPageController] live and die with the route.
sealed class VideoPlaybackArgs {
  const VideoPlaybackArgs({required this.bangumiItem});

  final BangumiItem bangumiItem;
}

class OnlineVideoPlaybackArgs extends VideoPlaybackArgs {
  const OnlineVideoPlaybackArgs({
    required super.bangumiItem,
    required this.plugin,
    required this.title,
    required this.src,
    required this.roads,
  });

  final Plugin plugin;
  final String title;
  final String src;
  final List<Road> roads;
}

class OfflineVideoPlaybackArgs extends VideoPlaybackArgs {
  const OfflineVideoPlaybackArgs({
    required super.bangumiItem,
    required this.pluginName,
    required this.episodeNumber,
    required this.road,
    required this.downloadedEpisodes,
  });

  final String pluginName;
  final int episodeNumber;
  final int road;
  final List<DownloadEpisode> downloadedEpisodes;
}

/// kazumi-custom: 直连播放参数（CLI play_url 通道）。
/// 跳过插件/WebView 解析，直接把 HTTP(S) URL 或本地文件路径交给
/// 播放器内核（media_kit 支持渐进式下载与 m3u8/mp4 直链）。
class DirectVideoPlaybackArgs extends VideoPlaybackArgs {
  const DirectVideoPlaybackArgs({
    required super.bangumiItem,
    required this.title,
    required this.videoUrl,
    this.isLocal = false,
  });

  final String title;
  final String videoUrl;
  final bool isLocal;
}
