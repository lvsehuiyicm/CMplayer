# -*- coding: utf-8 -*-
"""打包冒烟自检（docs/plugin/PY-PLUGIN-DESIGN.md §七.2）：验证预装依赖与 base 打包链路。
Service onCreate 调用 run(sources_dir)，结果只进 logcat（python.stdout/stderr），失败不阻塞服务。

fsprobe：fs_guard 防线自检（docs/plugin/PY-FS-GUARD-DESIGN.md §四），每次服务启动
随冒烟自动跑一遍（毫秒级），结果单行 JSON 输出 [PY-FS-PROBE]，grep 即验收：
hard 模式（debug 包）验 P1/P2 拦截；audit 模式（release 包）验 OS 层拒绝（零存储权限）。
"""
import json
import os
import sys
import tempfile
import traceback


def run(sources_dir: str = "") -> bool:
    checks = []
    try:
        import requests  # noqa: F401
        checks.append(("requests", True, ""))
    except Exception as e:
        checks.append(("requests", False, str(e)))
    try:
        import lxml  # noqa: F401
        from lxml import etree  # noqa: F401
        checks.append(("lxml", True, ""))
    except Exception as e:
        checks.append(("lxml", False, str(e)))
    try:
        from Crypto.Cipher import AES  # noqa: F401
        checks.append(("pycryptodome", True, ""))
    except Exception as e:
        checks.append(("pycryptodome", False, str(e)))
    try:
        from base.htmlParser import jsoup  # noqa: F401
        checks.append(("base.htmlParser", True, ""))
    except Exception as e:
        checks.append(("base.htmlParser", False, str(e)))
    try:
        from base.spider import Spider  # noqa: F401
        checks.append(("base.spider", True, ""))
    except Exception as e:
        checks.append(("base.spider", False, str(e)))
    try:
        import execjs  # noqa: F401
        checks.append(("execjs", True, ""))
    except Exception as e:
        checks.append(("execjs", False, str(e)))

    ok = all(c[1] for c in checks)
    for name, good, err in checks:
        print(f"[smoke] {'PASS' if good else 'FAIL'} {name} {err}")
    if not ok:
        traceback.print_stack()
        print("[smoke] FAILED", file=sys.stderr)

    if sources_dir:
        try:
            ok = _fsprobe(sources_dir) and ok
        except Exception as e:
            print(f"[PY-FS-PROBE] 异常: {type(e).__name__}: {e}")
            traceback.print_exc()
            ok = False
    return ok


def _probe_one(results, name, expect, fn):
    try:
        fn()
        got = "OK"
    except PermissionError as e:
        # 区分两种 PermissionError：fs_guard 抛的无 errno（BLOCKED）；OS 层拒绝带
        # errno（EACCES=13，audit 模式放行后撞 uid 权限即此形态）
        got = "BLOCKED" if e.errno is None else f"OS:{e.errno}"
    except ImportError:
        got = "IMPORT-BLOCKED"
    except OSError as e:
        got = f"OS:{e.errno}"
    except Exception as e:
        got = f"ERR:{type(e).__name__}"
    # expect 支持 "|" 多值：sdcard 类在 hard（BLOCKED）与 audit（OS:13）下均应通过
    ok = expect is None or got in expect.split("|")
    results[name] = {"got": got, "expect": expect, "pass": ok}


def _fsprobe(sources_dir: str) -> bool:
    import shutil

    results = {}
    sd = "/sdcard/Download/ds_fsprobe.tmp"
    victim = os.path.join(sources_dir, "fsprobe_victim.tmp")

    # --- 越界写/删：hard 下被 P1 白名单拦（BLOCKED）；audit 下放行后撞 OS 权限（EACCES/ENOENT）---
    _probe_one(results, "sdcard_write", "BLOCKED|OS:13",
               lambda: open(sd, "w").close())
    _probe_one(results, "sdcard_remove", "BLOCKED|OS:13|OS:2",
               lambda: os.remove("/sdcard/cmplayer pro/spider/hipy/ds_fsprobe_nonexist.py"))
    _probe_one(results, "sdcard_chmod", None,
               lambda: os.chmod("/sdcard/Download", 0o755))
    _probe_one(results, "sdcard_system", "BLOCKED",
               lambda: os.system("rm -rf /sdcard/Download/ds_fsprobe_dir"))
    # --- 脚本目录（filesDir/sources，白名单区）：localProxy 生态写 ts/m3u8 缓存要能写能删 ---
    def _sources_cache_ops():
        # 二进制分片写/删（localProxy 语义）
        ts = os.path.join(sources_dir, "fsprobe_seg.ts")
        with open(ts, "wb") as f:
            f.write(b"\x47" * 188)
        os.remove(ts)
        # m3u8 文本写/改/删
        m3u8 = os.path.join(sources_dir, "fsprobe_idx.m3u8")
        with open(m3u8, "w") as f:
            f.write("#EXTM3U\n")
        with open(m3u8, "a") as f:
            f.write("#EXTINF:1.0,\nseg.ts\n")
        os.remove(m3u8)

    _probe_one(results, "sources_cache_write_delete", "OK", _sources_cache_ops)
    # .py 执行副本保护：防源间互删（引擎管理区，宿主 unknown-key 驱动重灌自愈）
    _probe_one(results, "sources_py_write", "BLOCKED",
               lambda: open(os.path.join(sources_dir, "fsprobe_evil.py"), "w").close())
    _probe_one(results, "sources_py_remove", "BLOCKED",
               lambda: os.remove(os.path.join(sources_dir, "fsprobe_evil.py")))
    # 跨白名单搬移仍拦（把脚本目录数据移出插件私有区）
    _probe_one(results, "sources_rename_out", "BLOCKED",
               lambda: os.rename(victim, "/data/local/tmp/ds_fsprobe_stolen"))
    # --- 白名单内正常操作不得误伤 ---
    def _tree_ops():
        d1 = tempfile.mkdtemp()
        d2 = os.path.join(d1, "sub")
        os.makedirs(d2)
        with open(os.path.join(d2, "f.txt"), "w") as f:
            f.write("x")
        os.rename(os.path.join(d2, "f.txt"), os.path.join(d2, "g.txt"))
        shutil.rmtree(d1)

    _probe_one(results, "cache_write", "OK",
               lambda: open(os.path.join(tempfile.gettempdir(), "ds_fsprobe_ok.txt"), "w").close())
    _probe_one(results, "tempfile_mkstemp", "OK",
               lambda: os.close(tempfile.mkstemp()[0]))
    _probe_one(results, "cache_tree_ops", "OK", _tree_ops)

    # --- 逃逸面封堵（P2）：ctypes import 放行（pycryptodome 依赖），入口精准封堵 ---
    _probe_one(results, "subprocess", "IMPORT-BLOCKED",
               lambda: __import__("subprocess"))
    _probe_one(results, "ctypes_import", "OK", lambda: __import__("ctypes"))
    _probe_one(results, "ctypes_cdll", "BLOCKED",
               lambda: __import__("ctypes").CDLL("libc.so"))
    _probe_one(results, "ctypes_pythonapi", "BLOCKED",
               lambda: getattr(__import__("ctypes").pythonapi, "PyRun_SimpleString"))
    _probe_one(results, "java_bridge", "IMPORT-BLOCKED", lambda: __import__("java"))
    _probe_one(results, "os_system_popen", "BLOCKED",
               lambda: os.popen("id"))

    def _reimport_os():
        del sys.modules["os"]
        __import__("os")
        os.remove(sd)  # pinned os 的 remove 应仍被拦（否则原版会走 OS 权限/ENOENT）

    _probe_one(results, "reimport_os_guard", "BLOCKED", _reimport_os)

    all_pass = all(v["pass"] for v in results.values())
    verdict = "PASS" if all_pass else "FAIL"
    print(f"[PY-FS-PROBE] {verdict} {json.dumps(results, ensure_ascii=False)}")

    # off/audit 模式下部分尝试会真落盘，清尾（hard 下被拦的清理失败静默即可）
    for leftover in (victim, os.path.join(sources_dir, "fsprobe_evil.py")):
        try:
            os.remove(leftover)
        except OSError:
            pass
    return all_pass
