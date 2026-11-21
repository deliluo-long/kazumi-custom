#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Kazumi 专属版 CLI 客户端
========================
与二开版 Kazumi 内置的本地控制服务（127.0.0.1:18128）通信，
实现"搜索 → 选源 → 播放 → 超分质量档 → 弹幕 → DLNA 投屏"全链路自动化。

协议：TCP 一行一个 JSON 请求 {"cmd": "...", ...args}
      一行一个 JSON 响应 {"ok": bool, "data": ..., "error": ..., "ms": int}

用法：
  python kazumi_cli.py ping
  python kazumi_cli.py status
  python kazumi_cli.py search 进击的巨人
  python kazumi_cli.py bangumi 55770                # 打开详情页并自动触发插件搜索
  python kazumi_cli.py wait_sources                 # 等待各插件搜索完成
  python kazumi_cli.py sources                      # 查看各插件搜索结果
  python kazumi_cli.py roads                        # 预查各插件播放线路（评分用）
  python kazumi_cli.py open_video --plugin 樱都 --road 0   # 指定插件/线路播放
  python kazumi_cli.py auto 进击的巨人 --prefer-device 极米  # 全链路自动
  python kazumi_cli.py play | pause | resume | stop
  python kazumi_cli.py seek 300                     # 快进 5 分钟
  python kazumi_cli.py danmaku on|off|status
  python kazumi_cli.py quality off|efficiency|quality|status
  python kazumi_cli.py volume 80
  python kazumi_cli.py cast --wait 15 --prefer 极米
  python kazumi_cli.py cast_status
  python kazumi_cli.py cast_stop
"""

import argparse
import json
import socket
import sys
import time

HOST = "127.0.0.1"
PORT = 18128

# 插件清晰度优先级（分越高越优先），来源：Kazumi 插件 common quality 字段
QUALITY_WEIGHT = {
    "1080P": 1080, "1080p": 1080, "720P": 720, "720p": 720,
    "蓝光": 1200, "蓝光HD": 1250, "HD": 900, "高清": 850,
    "4K": 2160, "2160P": 2160,
}
DEFAULT_WEIGHT = 500  # 未标注清晰度的线路给个保底分


def request(cmd: str, timeout: float = 30.0, **kwargs) -> dict:
    """发送一条命令并等待响应。"""
    payload = json.dumps({"cmd": cmd, **kwargs}, ensure_ascii=False)
    with socket.create_connection((HOST, PORT), timeout=timeout) as sock:
        sock.settimeout(timeout)
        sock.sendall((payload + "\n").encode("utf-8"))
        buf = b""
        while b"\n" not in buf:
            chunk = sock.recv(65536)
            if not chunk:
                raise ConnectionError("Kazumi 关闭了连接（服务未启动或命令超时）")
            buf += chunk
        line = buf.split(b"\n", 1)[0]
        return json.loads(line.decode("utf-8"))


def must(cmd: str, timeout: float = 30.0, **kwargs):
    resp = request(cmd, timeout=timeout, **kwargs)
    if not resp.get("ok"):
        raise RuntimeError(f"[{cmd}] {resp.get('error', '未知错误')}")
    return resp.get("data")


# ---------------------------------------------------------------- 基础查询

def cmd_ping():
    return must("ping")


def cmd_status():
    return must("status")


def cmd_search(keyword: str):
    return must("search", query=keyword)


def cmd_bangumi(bangumi_id: int, timeout: float = 60.0):
    """打开详情页，触发所有插件并行搜索，等待全部完成。"""
    return must("bangumi", id=bangumi_id)


def cmd_sources():
    return must("sources")


def cmd_roads(timeout: float = 90.0):
    """预查各插件播放线路（不进入视频页），用于清晰度评分选路。"""
    return must("roads", timeout=timeout)


def cmd_wait_sources(timeout: float = 60.0):
    return must("wait_sources", timeout=timeout)


# ---------------------------------------------------------------- 播放控制

def cmd_open_video(plugin_name: str = None, road_index: int = None,
                   timeout: float = 120.0):
    """打开视频页并自动播放。plugin/road 可选；不传则取第一个可用源。"""
    kwargs = {}
    if plugin_name is not None:
        kwargs["plugin"] = plugin_name
    if road_index is not None:
        kwargs["road"] = road_index
    return must("open_video", timeout=timeout, **kwargs)


def cmd_wait_ready(timeout: float = 90.0):
    return must("wait_ready", timeout=timeout)


def cmd_play():    return must("play")
def cmd_pause():   return must("pause")
def cmd_resume():  return must("resume")
def cmd_stop():    return must("stop")


def cmd_seek(seconds: float):
    return must("seek", position=seconds)


def cmd_danmaku(action: str, keyword: str = None):
    kwargs = {}
    if keyword:
        kwargs["keyword"] = keyword
    return must("danmaku", action=action, timeout=60.0, **kwargs)


def cmd_quality(mode: str):
    """mode: off / efficiency / quality / status"""
    return must("quality", mode=mode)


def cmd_volume(v: float):
    return must("volume", volume=v)


# ---------------------------------------------------------------- DLNA 投屏

def cmd_cast(wait_sec: int = 15, prefer: str = None):
    # 服务端约定：url 不传则自动取当前 videoUrl；title 同理
    kwargs = {}
    if prefer:
        kwargs["prefer"] = prefer
    return must("cast", waitSec=wait_sec, **kwargs)


def cmd_cast_status():
    return must("cast_status")


def cmd_cast_seek(time: str):
    """投屏端 seek，time 格式 H:MM:SS（如 0:00:00 从头播）。"""
    return must("cast_seek", time=time, timeout=30.0)


def cmd_cast_stop():
    return must("cast_stop")


# ---------------------------------------------------------------- 全链路自动化

def collect_roads():
    """从 roads 返回值中抽取所有 (plugin, road_index, road_name, weight, eps) 项。

    清晰度权重：road 名称里常见"1080P/蓝光/HD"等字样直接计分；
    无标注的线路给 DEFAULT_WEIGHT 保底。流畅度用集数完整度近似——
    集数越多、编号越连续，源越稳定。
    """
    import re
    data = cmd_roads()
    items = []
    for line in data.get("lines", []):
        for idx, road in enumerate(line.get("roads", [])):
            name = road.get("name", "") or ""
            eps = road.get("episodes", 0) or 0
            weight = DEFAULT_WEIGHT
            # 从线路名提取清晰度
            m = re.search(r"(4K|2160P|2160p|1080P|1080p|720P|720p)", name, re.I)
            if m:
                tag = m.group(1).upper().replace("P", "P")
                try:
                    weight = int(re.sub(r"[^0-9]", "", tag)) or DEFAULT_WEIGHT
                except ValueError:
                    weight = DEFAULT_WEIGHT
            if "蓝光" in name:
                weight = max(weight, 1200)
            if "HD" in name.upper():
                weight = max(weight, 900)
            # 流畅度：集数完整性分（0-200），集数>=12 记满
            smooth = min(eps / 12.0, 1.0) * 200 if eps else 0
            items.append({
                "plugin": line.get("plugin", ""),
                "searchItem": line.get("searchItem", ""),
                "road_index": idx,
                "road_name": name,
                "weight": weight,
                "smooth": smooth,
                "episodes": eps,
            })
    return items


def pick_best_road(items):
    """总评 = 清晰度权重 + 流畅度分，取最高；并列时集数多者优先。"""
    if not items:
        return None
    for i in items:
        i["total"] = i["weight"] + i["smooth"]
    items.sort(key=lambda i: (i["total"], i["episodes"]), reverse=True)
    return items[0]


def auto_pipeline(keyword: str, wait_cast: int = 15,
                  prefer_device: str = None, danmaku_on: bool = True,
                  quality_mode: str = "quality", do_cast: bool = True,
                  episode: int = 1):
    """全链路：搜索 → bangumi → 预查线路评分选路 → 播放 → 质量档 → 弹幕 → 投屏。"""
    log = []

    def step(msg):
        print(f"[*] {msg}")
        log.append(msg)

    step(f"1/7 搜索番剧: {keyword}")
    hits = cmd_search(keyword)
    results = hits.get("results", []) if isinstance(hits, dict) else hits
    if not results:
        raise RuntimeError(f"搜索无结果: {keyword}")
    target = results[0]
    step(f"    选定 [{target['id']}] {target.get('nameCn') or target['name']} (score={target.get('score', '')})")

    step("2/7 打开详情页并触发全部插件源搜索")
    cmd_bangumi(target["id"])
    step("    等待各插件搜索完成...")
    ws = cmd_wait_sources(timeout=60)
    ok_plugins = [k for k, v in (ws.get("status") or {}).items() if v == "success"]
    step(f"    搜索完成: {len(ok_plugins)} 个插件成功 {ok_plugins}")

    step("3/7 预查各插件线路，评估清晰度+流畅度")
    items = collect_roads()
    if not items:
        raise RuntimeError("所有插件均无可用线路")
    chosen = pick_best_road(items)
    step(f"    选定 插件={chosen['plugin']} 线路={chosen['road_name']} "
         f"清晰度权重={chosen['weight']} 集数={chosen['episodes']} 总评={chosen['total']}")

    step(f"4/7 打开视频页播放第 {episode} 集")
    cmd_open_video(chosen["plugin"], chosen["road_index"])
    ready = cmd_wait_ready(timeout=90.0)
    step(f"    播放就绪 url={str(ready.get('videoUrl', ''))[:60]}... duration={ready.get('durationSec')}s")

    if episode > 1:
        step(f"4.5/7 切换到第 {episode} 集")
        from time import sleep
        cmd_seek(0)
        # 切集走视频页 changeEpisode：通过 repeat open_video 不行，先用 seek 占位
        step("    （集数切换当前版本需在 UI 内完成，默认播放第 1 集）")

    step(f"5/7 应用超分质量档: {quality_mode}")
    q = cmd_quality(quality_mode)
    step(f"    {q}")

    if danmaku_on:
        step("6/7 开启弹幕")
        d = cmd_danmaku("on")
        step(f"    {d}")
    else:
        step("6/7 跳过弹幕")

    if do_cast:
        step(f"7/7 DLNA 投屏（等待设备 {wait_cast}s，偏好={prefer_device or '任意'}）")
        c = cmd_cast(wait_sec=wait_cast, prefer=prefer_device)
        step(f"    投屏状态: {json.dumps(c, ensure_ascii=False)}")

    step("全链路完成 ✔")
    return {"bangumi": target, "road": chosen, "log": log}


# ---------------------------------------------------------------- CLI 入口

def main():
    parser = argparse.ArgumentParser(description="Kazumi 专属版 CLI 客户端")
    sub = parser.add_subparsers(dest="action")
    # Python 3.6 compat: add_subparsers(required=True) kwarg unsupported;
    # check manually below.

    sub.add_parser("ping")
    sub.add_parser("status")
    p_search = sub.add_parser("search");     p_search.add_argument("keyword")
    p_bang = sub.add_parser("bangumi");      p_bang.add_argument("id", type=int)
    sub.add_parser("sources")
    sub.add_parser("wait_sources")
    sub.add_parser("roads")

    p_open = sub.add_parser("open_video")
    p_open.add_argument("--plugin", default=None)
    p_open.add_argument("--road", type=int, default=None)

    p_purl = sub.add_parser("play_url")
    p_purl.add_argument("url", help="HTTP(S) 链接或本地文件绝对路径")
    p_purl.add_argument("--title", default=None, help="显示标题")

    sub.add_parser("wait_ready")
    sub.add_parser("play"); sub.add_parser("pause")
    sub.add_parser("resume"); sub.add_parser("stop")
    p_seek = sub.add_parser("seek"); p_seek.add_argument("seconds", type=float)
    # NOTE: 顶层 subparsers dest 是 "action"，子命令的位置参数不能也叫
    # "action"（argparse 会覆盖），否则 args.action 变成子参数值导致
    # main() 走进未知动作分支。这里用 daction 避开冲突。
    p_dan = sub.add_parser("danmaku"); p_dan.add_argument("daction", choices=["on", "off", "status", "reload"]); p_dan.add_argument("--keyword", default=None)
    p_q = sub.add_parser("quality"); p_q.add_argument("mode", choices=["off", "efficiency", "quality", "status"])
    p_vol = sub.add_parser("volume"); p_vol.add_argument("value", type=float)

    p_cast = sub.add_parser("cast")
    p_cast.add_argument("--wait", type=int, default=15)
    p_cast.add_argument("--prefer", default=None)
    sub.add_parser("cast_status")
    p_cseek = sub.add_parser("cast_seek"); p_cseek.add_argument("time", help='H:MM:SS，如 0:00:00')
    sub.add_parser("cast_stop")

    p_auto = sub.add_parser("auto")
    p_auto.add_argument("keyword")
    p_auto.add_argument("--no-cast", action="store_true", help="不执行投屏")
    p_auto.add_argument("--no-danmaku", action="store_true", help="不开启弹幕")
    p_auto.add_argument("--wait-cast", type=int, default=15)
    p_auto.add_argument("--prefer-device", default=None, help="投屏设备名偏好，如: 极米")
    p_auto.add_argument("--quality", default="quality", choices=["off", "efficiency", "quality"])
    p_auto.add_argument("--episode", type=int, default=1)

    args = parser.parse_args()
    if not args.action:
        parser.print_help()
        sys.exit(2)

    try:
        if args.action == "ping":
            out = cmd_ping()
        elif args.action == "status":
            out = cmd_status()
        elif args.action == "search":
            out = cmd_search(args.keyword)
        elif args.action == "bangumi":
            out = cmd_bangumi(args.id)
        elif args.action == "sources":
            out = cmd_sources()
        elif args.action == "wait_sources":
            out = cmd_wait_sources()
        elif args.action == "roads":
            out = cmd_roads()
        elif args.action == "open_video":
            out = cmd_open_video(args.plugin, args.road)
        elif args.action == "play_url":
            kwargs = {"url": args.url, "timeout": 60.0}
            if args.title:
                kwargs["title"] = args.title
            out = must("play_url", **kwargs)
        elif args.action == "wait_ready":
            out = cmd_wait_ready()
        elif args.action == "play":    out = cmd_play()
        elif args.action == "pause":   out = cmd_pause()
        elif args.action == "resume":  out = cmd_resume()
        elif args.action == "stop":    out = cmd_stop()
        elif args.action == "seek":    out = cmd_seek(args.seconds)
        elif args.action == "danmaku": out = cmd_danmaku(args.daction, args.keyword)
        elif args.action == "quality": out = cmd_quality(args.mode)
        elif args.action == "volume":  out = cmd_volume(args.value)
        elif args.action == "cast":
            out = cmd_cast(wait_sec=args.wait, prefer=args.prefer)
        elif args.action == "cast_status":
            out = cmd_cast_status()
        elif args.action == "cast_seek":
            out = cmd_cast_seek(args.time)
        elif args.action == "cast_stop":
            out = cmd_cast_stop()
        elif args.action == "auto":
            out = auto_pipeline(
                args.keyword,
                wait_cast=args.wait_cast,
                prefer_device=args.prefer_device,
                danmaku_on=not args.no_danmaku,
                quality_mode=args.quality,
                do_cast=not args.no_cast,
                episode=args.episode,
            )
        else:
            out = {"error": f"未知动作 {args.action}"}
        print(json.dumps(out, ensure_ascii=False, indent=2, default=str))
    except (ConnectionError, RuntimeError) as e:
        print(f"[失败] {e}", file=sys.stderr)
        sys.exit(1)
    except socket.timeout:
        print("[失败] 连接/响应超时——确认 Kazumi 已启动且 CLI 服务监听 18128", file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()
