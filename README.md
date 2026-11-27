<div align=center>

<h1>Kazumi（二开定制版）</h1>

<img src="assets/images/logo/logo_rounded.png" width=200></img>

<img src="https://img.shields.io/badge/Flutter-03A9F4?style=for-the-badge&logo=flutter&logoColor=white"></img>
<img src="https://img.shields.io/badge/Dart-00B4AB?style=for-the-badge&logo=Dart&logoColor=white"></img>
<img src="https://img.shields.io/badge/基于上游_2.4.4-二次开发-blue"></img>

</div>

> **本仓库是 [Predidit/Kazumi](https://github.com/Predidit/Kazumi) 的二次开发版**，在上游基础上增加了**本地 CLI 控制服务**，实现"搜索 → 选源 → 播放 → 超分 → 弹幕 → DLNA 投屏"**全链路自动化**，可用脚本/语音助手/遥控场景驱动 Kazumi 播放。上游全部功能保留，以下两节是二开内容与 CLI 使用手册，上游原 README（功能列表 / 下载 / Q&A）在本文件后半部分。

---

## 二次开发内容

基于上游 `2.4.4`（`version: 2.4.4+20404`），共 5 个定制提交：

| 提交 | 内容 |
|---|---|
| `6b1f7c3` | **内置本地 CLI 控制服务**：新增 `lib/services/cli/cli_control_service.dart`，在 `127.0.0.1:18128` 监听一行一个 JSON 命令的 TCP 协议（仅回环地址，不对局域网暴露），覆盖搜索/选源/播放/超分/弹幕/音量/DLNA 投屏全部核心操作 |
| `169e135` | **cast_seek 断点续播**：投屏 seek 支持重置断点续播，福音战士Q 全链路实测通过 |
| `e8aca26` | **弹幕投屏能力边界说明**：DLNA 协议本身不支持弹幕叠加，投屏看弹幕的替代方案（Miracast）写入 `docs/danmaku-cast-limitation.md` |
| `87a922e` | **cast_seek 改为 REL_TIME Seek 优先**：验证位置推进，兼容更多 DLNA 设备 |
| `52f08c3` | **play_url 直连播放通道**：任意 HTTP(S) 链接或本地文件直接在 Kazumi 播放器打开（绕过插件搜索），`cli/kazumi_cli.py`、播放器页面 (`lib/pages/player/`、`lib/pages/video/`) 同步扩展 |

**二开改动文件清单**：

```
cli/kazumi_cli.py                          # Python CLI 客户端（新增，408 行）
lib/services/cli/cli_control_service.dart  # 本地 TCP 控制服务（新增）
lib/services/player/cli_dlna_service.dart  # DLNA 投屏服务扩展（cast_seek/断点）
lib/pages/player/player_item.dart          # 播放器接入控制服务
lib/pages/video/video_controller.dart      # play_url 直连通道
lib/pages/video/video_page.dart            # 播放页接入
lib/pages/video/video_playback_args.dart   # 播放参数扩展
docs/danmaku-cast-limitation.md            # 弹幕投屏边界文档（新增）
```

**架构一览**：

```
kazumi_cli.py (任意脚本/终端)
      │ TCP 127.0.0.1:18128，一行一个 JSON
      ▼
CliControlService (Kazumi App 内，仅监听回环)
      │ 直接调用 App 内部控制器
      ▼
搜索/选源 → 播放器 → Anime4K 超分 → 弹幕引擎 → DLNA 投屏(可选)
```

---

## CLI 使用手册

客户端：`cli/kazumi_cli.py`（Python 3.6+ 兼容，无第三方依赖，仅标准库）。

**前提**：二开版 Kazumi App 已启动（控制服务随 App 启动，监听 `127.0.0.1:18128`）。

### 基础

```bash
python cli/kazumi_cli.py ping          # 存活检测（App 未启动时连接被拒）
python cli/kazumi_cli.py status        # 当前播放状态（番剧/剧集/进度/投屏状态）
```

### 搜索与选源

```bash
python cli/kazumi_cli.py search 进击的巨人        # 触发全部插件搜索
python cli/kazumi_cli.py wait_sources            # 等待各插件搜索完成
python cli/kazumi_cli.py sources                 # 查看各插件搜索结果
python cli/kazumi_cli.py bangumi 55770           # 打开详情页并自动触发插件搜索
python cli/kazumi_cli.py roads                   # 预查各插件播放线路（按清晰度评分）
python cli/kazumi_cli.py open_video --plugin 樱都 --road 0   # 指定插件/线路播放
```

### 一键全链路

```bash
# 搜索 → 自动选最优源 → 播放 → 开超分(质量档) → 开弹幕 → 投屏到"极米"
python cli/kazumi_cli.py auto 进击的巨人 --prefer-device 极米

# 可选参数：
#   --no-cast          不投屏，仅本机播放
#   --no-danmaku       不开弹幕
#   --quality off|efficiency|quality   超分档位（默认 quality）
#   --episode 2        选第 2 集（默认第 1 集）
#   --wait-cast 20     投屏发现等待秒数（默认 15）
```

### 播放控制

```bash
python cli/kazumi_cli.py play        # 播放
python cli/kazumi_cli.py pause       # 暂停
python cli/kazumi_cli.py resume      # 继续
python cli/kazumi_cli.py stop        # 停止
python cli/kazumi_cli.py seek 300    # 快进 300 秒
python cli/kazumi_cli.py volume 80   # 音量 0-100
```

### 直连播放（play_url，二开新增）

```bash
# 任意 HTTP(S) 视频链接直接投进 Kazumi 播放器（无需插件匹配）
python cli/kazumi_cli.py play_url "https://example.com/video.m3u8" --title "演示"

# 本地文件（绝对路径）
python cli/kazumi_cli.py play_url "D:\\movies\\movie.mp4" --title "本地电影"
```

### 弹幕 / 超分

```bash
python cli/kazumi_cli.py danmaku on|off|status|reload
python cli/kazumi_cli.py quality off|efficiency|quality|status   # Anime4K 超分档位
```

### DLNA 投屏（二开增强）

```bash
python cli/kazumi_cli.py cast --wait 15 --prefer 极米   # 发现设备并投屏（--prefer 按名称偏好）
python cli/kazumi_cli.py cast_status                    # 投屏状态
python cli/kazumi_cli.py cast_seek 0:25:30              # 投屏端 seek 到 25分30秒（REL_TIME 优先，支持断点续播）
python cli/kazumi_cli.py cast_stop                      # 停止投屏
```

> **弹幕与投屏的边界**：DLNA 协议不支持弹幕叠加，投屏画面无弹幕。需要弹幕+大屏时用 Miracast（系统级投屏），详见 `docs/danmaku-cast-limitation.md`。

### 协议细节（供二次开发）

- 传输：TCP `127.0.0.1:18128`，一行一个 JSON 请求，一行一个 JSON 响应
- 请求格式：`{"cmd": "search", "keyword": "..."}`（参数直接平铺在顶层）
- 响应格式：`{"ok": true, "data": ..., "error": null, "ms": 耗时毫秒}`
- `play_url` 的 `url` 参数同时接受 `http(s)://` 与本地绝对路径

---

## 与上游的关系

- **上游仓库**：https://github.com/Predidit/Kazumi （功能列表、规则生态、Q&A 见下文与上游文档）
- **同步上游**：`git fetch upstream && git merge upstream/main`（本仓库已配好 upstream remote；当前上游最新 2.4.7，合并时注意 CLI 服务相关文件的冲突）
- **Gitee 镜像**：https://gitee.com/dai-lilong/kazumi-custom （与 GitHub 同步推送）
- 上游的规则生态（[KazumiRules](https://github.com/Predidit/KazumiRules)）与规则编写文档完全适用本仓库

---

<div align=center>

<h2>以下为上游原 README</h2>

</div>

<h1>Kazumi（上游）</h1>

<a href="https://t.me/kazumi_app"><img src="https://img.shields.io/badge/Telegram-2CA5E0?style=for-the-badge&logo=telegram&logoColor=white"></img></a>

<a href="https://trendshift.io/repositories/11432"><img src="https://trendshift.io/api/badge/trendshift/repositories/11432/yearly?language=Dart"></img></a>
<a href="https://hellogithub.com/repository/Predidit/Kazumi" target="_blank"><img src="https://abroad.hellogithub.com/v1/widgets/recommend.svg?rid=68d824ea55ee4b07aba6fe1dd61ac939&claim_uid=J9Qu6aDd8LT1nU0"/></img></a>

<p>使用 Flutter 开发的基于自定义规则的番剧采集与在线观看程序。使用最多五行基于 <code>Xpath</code> 语法的选择器构建自己的规则。支持规则导入与规则分享。支持基于 <code>Anime4K</code> 的实时超分辨率。绝赞开发中 (～￣▽￣)～</p>
</div>

## 支持平台

- Android 10 及以上
- Windows 10 及以上
- MacOS 10.15 及以上
- Linux (实验性)
- iOS 13 及以上 (需要 [侧载](https://kazumi.app/docs/misc/how-to-install-in-ios))
- HarmonyOS 5.0 及以上 (位于 [分支仓库](https://github.com/ErBWs/Kazumi/releases/latest)，需要 [侧载](https://kazumi.app/docs/misc/how-to-install-in-ohos))
- Web 浏览器 (位于 [分支仓库](https://github.com/0Chencc/KazumiWeb/releases/latest)，需要在 Windows / Linux / MacOS 电脑或通过 Docker 运行服务端，同一局域网内的设备通过浏览器访问)

## 屏幕截图

<table>
  <tr>
    <td><img alt="homepage" src="static/screenshot/img_1.png"></td>
    <td><img alt="timetable" src="static/screenshot/img_2.png"></td>
    <td><img alt="details" src="static/screenshot/img_3.png"></td>
  <tr>
  <tr>
    <td><img alt="selection-page" src="static/screenshot/img_4.png"></td>
    <td><img alt="rules-mange" src="static/screenshot/img_5.png"></td>
    <td><img alt="rules-edit" src="static/screenshot/img_6.png"></td>
  <tr>
</table>

## 功能 / 开发计划

- [X]  规则编辑器
- [X]  番剧目录
- [X]  番剧搜索
- [X]  番剧时间表
- [X]  番剧字幕
- [X]  分集播放
- [X]  视频播放器
- [X]  多视频源支持
- [X]  规则分享
- [X]  硬件加速
- [X]  高刷适配
- [X]  追番列表
- [X]  番剧弹幕
- [X]  在线更新
- [X]  历史记录
- [X]  倍速播放
- [X]  配色方案
- [X]  跨设备同步
- [X]  无线投屏 (DLNA)
- [X]  外部播放器播放
- [X]  超分辨率
- [X]  一起看
- [X]  番剧下载
- [ ]  番剧更新提醒
- [ ]  还有更多 (/・ω・＼)

## 下载

通过本页面 [Releases](https://github.com/Predidit/Kazumi/releases/latest) 选项卡下载：

<a href="https://github.com/Predidit/Kazumi/releases">
  <img src="static/svg/get_it_on_github.svg" alt="Get it on Github" width="200"/>
</a>

### Android

<a href="https://f-droid.org/packages/com.predidit.kazumi">
  <img src="https://fdroid.gitlab.io/artwork/badge/get-it-on-zh-hans.svg"
  alt="Get it on F-Droid" width="200">
</a>

### GNU/Linux

<a href="https://flathub.org/apps/io.github.Predidit.Kazumi">
  <img src="https://flathub.org/api/badge?svg&locale=zh-Hans" alt="Get it on Flathub" width="175"/>
</a>

#### Arch Linux

可以从 [AUR](http://aur.archlinux.org) 安装。

##### AUR

```bash
[yay/paru] -S kazumi # 从源码构建
[yay/paru] -S kazumi-bin # 二进制包
```

## 贡献

欢迎向我们的 [规则仓库](https://github.com/Predidit/KazumiRules) 提交您的自定义规则。您可以自由选择是否在规则中留下您的ID。详细的规则编写教程可以参考 [规则开发文档](https://kazumi.app/docs/rules/develop-rules)

## Q&A

<details>
<summary>使用者 Q&A</summary>

#### Q: 为什么少数番剧中有广告？

A: 本项目未插入任何广告。广告来自视频源, 请不要相信广告中的任何内容, 并尽量选择没有广告的视频源观看。

#### Q: 为什么我启用超分辨率功能后播放卡顿？

A: 超分辨率功能对 GPU 性能要求较高, 如果没有在高性能独立显卡上运行 Kazumi, 尽量选择效率档而非质量档。对低分辨率视频源而非高分辨率视频源使用超分也可以降低性能消耗。

#### Q: 为什么播放视频时内存占用较高？

A: 本程序在视频播放时, 会尽可能多地缓存视频到内存, 以提供较好的观看体验。如果您的内存较为紧张, 可以在播放设置选项卡启用低内存模式, 这将限制缓存。

#### Q: 为什么少数番剧无法通过外部播放器观看？

A: 部分视频源的番剧使用了反盗链措施, 这可以被 Kazumi 解决, 但无法被外部播放器解决。

#### Q: 为什么下载的 Linux 版本缺少图标和托盘功能？

A: 使用 .deb 版本进行安装, tar.gz 版本仅为方便二次打包, 这一格式先天缺乏图标和托盘功能支持。

</details>

<details>
<summary>规则编写者 Q&A</summary>

#### Q: 为什么我的自定义规则无法实现检索？

A: 目前我们对 `Xpath` 语法的支持并不完整, 我们目前只支持以 `//` 开头的选择器。建议参照我们给出的示例规则构建自定义规则。

#### Q: 为什么我的自定义规则可以实现检索, 但不能实现观看？

A: 尝试关闭自定义规则的使用内置播放器选项, 这将尝试使用 `webview` 进行播放, 提高兼容性。但在内置播放器可用时, 建议启用内置播放器, 以获得更加流畅并带有弹幕的观看体验。

</details>

<details>
<summary>开发者 Q&A</summary>

#### Q: 我在尝试自行编译该项目, 但编译没有成功。

A: 本项目编译需要良好的网络环境, 除了由 Google 托管的 Flutter 相关依赖外, 本项目同样依赖托管在 MavenCentral/Github/SourceForge 上的资源。如果您位于中国大陆, 可能需要设置恰当的镜像地址。

</details>

## 开发

欢迎您提交 PR！在开始之前, 请阅读 [贡献指引](static/doc/CONTRIBUTING.md) 以了解我们对 PR 和 AI 参与辅助开发的规定。

## 美术资源

本项目图标来自 [Yuquanaaa](https://www.pixiv.net/users/66219277) 发表在 [Pixiv](https://www.pixiv.net/artworks/116666979) 上的作品。

此图标由其原作者 [Yuquanaaa](https://www.pixiv.net/users/66219277) 拥有版权。我们已获得原作者的授权和许可, 可以在本项目中使用这一图标。这一图标不是自由使用的, 未经原作者明确授权, 任何人不得擅自使用、复制、修改或分发这一图标。

本项目内嵌字体为 [Mi Sans](https://hyperos.mi.com/font/zh/details/sc/) 字体, 由 [Xiaomi](https://www.mi.com/index.html) 开发和拥有版权。

## 免责声明

本项目基于 GNU 通用公共许可证第 3 版（GPL-3.0）授权。我们不对其适用性、可靠性或准确性作出任何明示或暗示的保证。在法律允许的最大范围内, 作者和贡献者不承担任何因使用本软件而产生的直接、间接、偶然、特殊或后果性的损害赔偿责任。

使用本项目需遵守所在地法律法规, 不得进行任何侵犯第三方知识产权的行为。因使用本项目而产生的数据和缓存应在24小时内清除, 超出 24 小时的使用需获得相关权利人的授权。

## 隐私政策

我们不收集任何用户数据, 不使用任何遥测组件。

## 代码签名策略

提交者: [贡献者](https://github.com/Predidit/Kazumi/graphs/contributors)
审阅者: [所有者](https://github.com/Predidit)

## 赞助


| ![signpath](https://signpath.org/assets/favicon-50x50.png)                                                                                                                      | Free code signing on Windows provided by[SignPath.io](https://about.signpath.io/), certficate by [SignPath Foundation](https://signpath.org/) |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------- |
| <img src="https://kilo.ai/favicon/favicon.svg" width="50">                                                                                                                      | **Automatic PR review provided by [Kilo Code](https://kilo.ai/), sponsored by the [Kilo OSS Program](https://kilo.ai/oss)**                   |
| <a href="https://m.do.co/c/0062035db3e4"><img src="https://opensource.nyc3.cdn.digitaloceanspaces.com/attribution/assets/SVG/DO_Logo_icon_blue.svg" width="50" height="50"></a> | **Cloud infrastructure is supported by [DigitalOcean](https://m.do.co/c/0062035db3e4)**                                                       |
| <a href="https://fyrastack.com"><img src="https://fyrastack.com/logo.svg" width="50" height="50"></a>                                                                           | **Virtual machines provided by [Fyra Stack](https://fyrastack.com/)**                        |

## 致谢

特别感谢 [XpathSelector](https://github.com/simonkimi/xpath_selector) 这个优秀的项目是本项目的基石。

特别感谢 [弹弹play](https://www.dandanplay.com/) 本项目使用了 弹弹play开放平台 以提供弹幕交互。

特别感谢 [Bangumi](https://bangumi.tv/) 本项目使用了 Bangumi 开放 API 以提供番剧元数据。

特别感谢 [Anime4K](https://github.com/bloc97/Anime4K) 本项目使用 Anime4K 进行实时超分。

特别感谢 [SyncPlay](https://github.com/Syncplay/syncplay) 本项目使用 SyncPlay 协议并通过 SyncPlay 公共服务器实现一起看功能。

特别感谢 [所有贡献者](https://github.com/Predidit/Kazumi/graphs/contributors) 本项目因为你们变得更好。

特别感谢 [trace.moe](https://trace.moe) 本项目使用了 trace.moe 提供的图片识别番剧功能。

感谢 [media-kit](https://github.com/media-kit/media-kit) 本项目跨平台媒体播放能力来自 media-kit。

感谢 [avbuild](https://github.com/wang-bin/avbuild) 本项目使用了来自 avbuild 的树外补丁实现非标准视频流播放。

感谢 [hive](https://github.com/isar/hive) 本项目持久化储存能力来自 hive。
