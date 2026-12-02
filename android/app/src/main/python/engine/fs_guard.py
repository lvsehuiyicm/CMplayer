# -*- coding: utf-8 -*-
"""py 源文件系统守卫（docs/plugin/PY-FS-GUARD-DESIGN.md §三·P1/P2）。

定位：纵深防御层——真正的安全边界是插件零存储权限（uid 级 OS 强制）+ 独立
进程（docs/plugin/PY-PLUGIN-DESIGN.md §二），本模块把插件自身私有目录也管住：
写/删只允许落在白名单根内，读零开销放行；ctypes/subprocess/Java 桥/os 进程
族一律封堵。非对抗性沙箱：防误伤、防越界，不防存心绕过（设计 §五）。

模式（批次 #4 回归修复定稿，默认 audit）：
    hard  = 全量拦截（_check 抛 PermissionError + import/进程/ctypes 封堵）
    audit = 只记 logcat 放行（默认；import/进程/ctypes 封堵**不装**——
            v1.0.5~1.0.7 的恒装曾致 java 桥/pycryptodome 类源加载即挂）
    off   = 全放行且不记日志（写入开关开）
严格层（import/进程/ctypes）随 install 固化，set_mode 运行时只切换 _check
行为（文件写删层）；切 hard 需重启插件进程（宿主重绑时 onCreate 重装）。

install() 由 PySpiderService.onCreate 在任何业务模块与源脚本加载前调用一次：
    fs_guard.install([cacheDir, codeCacheDir, filesDir/chaquopy, sourcesDir], mode, tmpDir, sourcesDir)
原函数全部闭包持有，不在模块级暴露（防 from fs_guard 拿原版引用恢复）。
"""
import builtins
import importlib.util
import io
import json
import os
import shutil
import sys
import tempfile

TAG = "PY-FS-GUARD"
_ALLOWED_ROOTS = []
_MODE = "audit"
_PROTECTED_PY = ""   # 引擎源管理区（filesDir/sources）：区内 .py 文件写/删一律拒（防源间互删）
_INSTALLED = False

# 逃逸面封堵：import 即拒绝（sys.modules None 哨兵 + meta_path finder 双保险）。
# 仅 hard 模式生效（audit 下 pycryptodome 的 Crypto.Util._raw_api 无条件
# import ctypes、Chaquopy java 桥类源 import java，恒装曾整批杀源）。
_DENY = {"java", "subprocess", "multiprocessing"}
# 防重导入钉住：del sys.modules[name] 后重 import 也拿到已打补丁的模块
_PINNED = {}


def _log(msg):
    print(f"[{TAG}] {msg}")


def _allowed(p) -> bool:
    try:
        # realpath：归一化 + 解析已存在各级符号链接（白名单内 symlink 指向禁区也会解到禁区）
        rp = os.path.realpath(os.fsdecode(p))
    except Exception:
        return False
    return any(rp == root or rp.startswith(root + os.sep) for root in _ALLOWED_ROOTS)


def _check(action, *paths, dir_fd=None):
    if _MODE == "off":  # 写入开关打开：全放行不记日志
        return
    bad = None
    for p in paths:
        if not isinstance(p, (str, bytes, os.PathLike)):
            continue
        full = p
        # fd 相对路径（CPython fd 版 rmtree 内部是 os.unlink(name, dir_fd=fd) 形态）：
        # 反查目录 fd 的绝对路径再校验，否则按 cwd 解析必误拦
        if dir_fd is not None and not os.path.isabs(os.fsdecode(p)):
            try:
                base = os.readlink(f"/proc/self/fd/{int(dir_fd)}")
                full = os.path.join(base, os.fsdecode(p))
            except Exception:
                full = None  # fd 反查失败 → 无法证明在白名单内，按拒绝处理
        if full is None or not _allowed(full):
            bad = p
            break
        # sources 区 .py 特例保护：源可写脚本目录的缓存数据（ts/m3u8/mp4 等，
        # localProxy 生态惯例），但执行副本 .py 不可写/删（防源间互删；重灌自愈
        # 由宿主 unknown-key 驱动，见 docs/plugin/PY-PLUGIN-DESIGN.md §6.6）。
        # realpath 归一后比较——/data/data 与 /data/user/0 形态不一致会漏判
        #（模拟器实锤：Kotlin 传 /data/user/0 形态，_PROTECTED_PY 已归一 /data/data）
        if _PROTECTED_PY and os.fsdecode(p).endswith(".py"):
            rp = os.path.realpath(os.fsdecode(full))
            if rp == _PROTECTED_PY or rp.startswith(_PROTECTED_PY + os.sep):
                bad = p
                break
    if bad is None:
        return
    _log(f"拦截 {action}: {bad}（白名单 {_ALLOWED_ROOTS} / 模式 {_MODE}）")
    # audit = 只记日志放行（默认档）；hard = 拦截态
    if _MODE == "hard":
        raise PermissionError(f"{action} 被拒绝: {bad}")


def _check_fd(action, fd):
    # /proc/self/fd 反查真实路径；pipe/socket 类无路径语义，写侧一并拒绝
    try:
        target = os.readlink(f"/proc/self/fd/{int(fd)}")
    except Exception:
        target = ""
    if target.startswith("/"):
        _check(action, target)
        return
    _log(f"拦截 {action}: fd {fd} 非常规文件（{target or '未知'}）")
    if _MODE == "hard":
        raise PermissionError(f"{action}: fd {fd} 非常规文件")
def _wrap(module, name, decide):
    if not hasattr(module, name):
        return
    orig = getattr(module, name)

    def wrapped(*args, **kwargs):
        targets = decide(args)
        if targets:
            _check(f"{module.__name__}.{name}", *targets, dir_fd=kwargs.get("dir_fd"))
        return orig(*args, **kwargs)

    wrapped.__name__ = name
    setattr(module, name, wrapped)


class _PinnedLoader:
    def __init__(self, mod):
        self._mod = mod

    def create_module(self, spec):
        return self._mod

    def exec_module(self, module):
        pass


class _GuardFinder:
    """meta_path 常驻：黑名单兜底拒绝（仅 hard）+ 钉住已打补丁的模块
    （封「del sys.modules['os'] 后重 import 拿原版函数」的逃逸）。"""

    def find_spec(self, fullname, path=None, target=None):
        # audit/off 不拒 import（v1.0.5~1.0.7 恒拒曾致 java 桥类源加载即挂，
        # 批次 #4 回归修复）——钉住逻辑不受模式影响
        if _MODE == "hard" and fullname in _DENY:
            raise ImportError(f"py 源禁止 import {fullname}（fs_guard）")
        mod = _PINNED.get(fullname)
        if mod is not None:
            return importlib.util.spec_from_loader(fullname, _PinnedLoader(mod))
        return None


def install(roots_json, mode="audit", tmp_dir="", protected_py_dir=""):
    """roots_json：白名单根的 JSON 数组字符串（Kotlin 侧经 org.json 生成——
    Chaquopy 的 Java 数组跨语言转换在 R8 minify 下不可靠，release 实锤）。
    protected_py_dir：引擎源管理区（filesDir/sources）——区内非 .py 文件可写
    （源缓存 ts/m3u8 等），.py 执行副本保护。
    严格层（import/进程/ctypes 封堵）仅在 hard 安装；audit/off 只装写删
    _check 体系（audit 记日志放行、off 静默放行）。"""
    global _ALLOWED_ROOTS, _MODE, _PROTECTED_PY, _INSTALLED
    if _INSTALLED:
        _log("install 重复调用，忽略")
        return
    roots = json.loads(roots_json)
    _ALLOWED_ROOTS = [os.path.realpath(r) for r in roots]
    _PROTECTED_PY = os.path.realpath(protected_py_dir) if protected_py_dir else ""
    _MODE = mode
    if tmp_dir:
        try:
            os.makedirs(tmp_dir, exist_ok=True)
            tempfile.tempdir = tmp_dir
            os.environ["TMPDIR"] = tmp_dir
        except Exception as e:
            _log(f"tempdir 重定向失败: {e}")

    # ---- open（写 mode 才校验；读路径零开销直通）----
    _orig_open = builtins.open

    def _open(file, mode="r", *args, **kwargs):
        if isinstance(mode, str) and any(c in mode for c in "wax+"):
            if isinstance(file, int):
                _check_fd("open", file)
            else:
                _check("open", file)
        return _orig_open(file, mode, *args, **kwargs)

    builtins.open = io.open = _open

    # ---- os 删除/改名/建目录/元数据 ----
    _1 = lambda a: a[:1]
    _2 = lambda a: a[:2]
    for name, decide in (
        ("remove", _1), ("unlink", _1), ("rmdir", _1), ("removedirs", _1),
        ("truncate", _1), ("utime", _1), ("chmod", _1), ("chown", _1),
        ("lchmod", _1), ("lchown", _1), ("mkfifo", _1), ("mknod", _1),
        ("rename", _2), ("replace", _2), ("renames", _2),
        ("link", _2), ("symlink", lambda a: a[1:2]),  # symlink(src, dst)：写入点是 dst
    ):
        _wrap(os, name, decide)

    # ---- os.open（按 flags 判定写语义，覆盖 pathlib.Path.touch 等低层路径）----
    if hasattr(os, "open"):
        _orig_os_open = os.open
        _WRITE_FLAGS = (getattr(os, "O_WRONLY", 1) | getattr(os, "O_RDWR", 2)
                        | getattr(os, "O_CREAT", 64) | getattr(os, "O_TRUNC", 512)
                        | getattr(os, "O_APPEND", 1024))

        def _os_open(path, flags, mode=0o777, **kwargs):
            if flags & _WRITE_FLAGS:
                _check("os.open", path)
            return _orig_os_open(path, flags, mode, **kwargs)

        os.open = _os_open

    if hasattr(os, "fdopen"):
        _orig_fdopen = os.fdopen

        def _fdopen(fd, mode="r", *args, **kwargs):
            if any(c in mode for c in "wax+"):
                _check_fd("os.fdopen", fd)
            return _orig_fdopen(fd, mode, *args, **kwargs)

        os.fdopen = _fdopen

    # ---- shutil 顶层入口（内部走 os/open 已被覆盖，入口双保险防实现变化）----
    # move 的 src 也检（跨设备 rename 语义 = 复制后删源）；copy 系只检 dst（src 是读）
    for name, decide in (
        ("rmtree", _1), ("move", _2),
        ("copy", lambda a: a[1:2]), ("copy2", lambda a: a[1:2]),
        ("copyfile", lambda a: a[1:2]), ("copytree", lambda a: a[1:2]),
        ("make_archive", _1), ("unpack_archive", lambda a: a[1:2]),
    ):
        _wrap(shutil, name, decide)

    # ---- 进程逃逸面封堵（§三·P2）：仅 hard 安装（audit/off 全放行，
    # 恒装曾致 os.system/exec 系源直接 PermissionError，批次 #4）----
    if _MODE == "hard":
        def _deny_fn(mod, fn_name):
            if mod is None or not hasattr(mod, fn_name):
                return

            def denied(*args, **kwargs):
                _log(f"拦截 {mod.__name__}.{fn_name}（进程逃逸面）")
                raise PermissionError(f"{mod.__name__}.{fn_name} 被禁止（fs_guard）")

            setattr(mod, fn_name, denied)

        for n in ("system", "popen", "fork", "forkpty", "vfork",
                  "execv", "execve", "execvp", "execvpe",
                  "execl", "execle", "execlp", "execlpe",
                  "spawnv", "spawnve", "spawnvp", "spawnvpe",
                  "spawnl", "spawnle", "spawnlp", "spawnlpe",
                  "posix_spawn", "posix_spawnp"):
            _deny_fn(os, n)

        try:
            import subprocess
            _deny_fn(subprocess, "Popen")  # run/call/check_* 全部经 Popen
        except ImportError:
            pass

    # ---- ctypes 精细防护（v3，真机两轮实锤收敛；仅 hard 安装）----
    # ① import 必须放行：Crypto.Util._raw_api 顶层无条件 import ctypes，全禁挂 AES/RSA；
    # ② CDLL 不能全拦：Chaquopy 用它加载 wheel 原生依赖（lxml 的 libxml2/libxslt → etree.so，
    #    全拦报 'libxslt.so not found'）；改为系统核心库黑名单——能导出 unlink/system 的
    #    只有 libc，挡住 CDLL('libc.so') 即挡住 C 层文件操作的主入口；
    # ③ pythonapi（=PyDLL(None)，进程全局符号表）是完整逃逸口，但不能全禁：
    #    pycryptodome 运行时经它调 PyObject_GetBuffer——用危险符号黑名单。
    # 残余面声明：黑名单非完备（如经 syscall 间接调用），本层是抬门槛非边界（设计 §五）。
    if _MODE == "hard":
        try:
            import ctypes

            _SYS_LIB_DENY = {"libc.so", "libc", "libdl.so", "libm.so", "liblog.so",
                             "ld-android.so", "linker", "linker64",
                             "msvcrt.dll", "msvcrt", "ucrtbase.dll", "ucrtbase"}

            def _load_guarded(label, orig_fn, name, *args, **kwargs):
                base = os.path.basename(str(name)).lower() if name is not None else ""
                if name is None or base in _SYS_LIB_DENY:
                    _log(f"拦截 ctypes.{label}({name!r})")
                    raise PermissionError(f"禁止加载 {label}({name})（fs_guard）")
                return orig_fn(name, *args, **kwargs)

            if hasattr(ctypes, "CDLL"):
                _orig_CDLL = ctypes.CDLL
                ctypes.CDLL = lambda name, *a, **kw: _load_guarded("CDLL", _orig_CDLL, name, *a, **kw)
            if hasattr(ctypes, "PyDLL"):
                _orig_PyDLL = ctypes.PyDLL
                ctypes.PyDLL = lambda name, *a, **kw: _load_guarded("PyDLL", _orig_PyDLL, name, *a, **kw)

            _DANGEROUS_SYMBOLS = {
                # libc 文件/目录操作
                "unlink", "unlinkat", "remove", "rename", "renameat", "rmdir", "mkdir",
                "mkdirat", "creat", "open", "open64", "openat", "fopen", "fopen64",
                "freopen", "truncate", "ftruncate", "chmod", "fchmod", "chown", "lchown",
                "link", "linkat", "symlink", "symlinkat", "mkfifo", "mknod",
                "mount", "umount", "umount2",
                # 进程/执行/动态加载
                "system", "popen", "fork", "vfork", "daemon", "syscall",
                "execl", "execle", "execlp", "execv", "execve", "execvp", "execvpe",
                "posix_spawn", "posix_spawnp", "dlopen", "dlsym",
                # CPython 任意代码执行入口
                "Py_Main", "PyEval_EvalCode",
            }

            class _GuardedApi:
                def __init__(self, api):
                    object.__setattr__(self, "_api", api)

                def __getattr__(self, name):
                    if name in _DANGEROUS_SYMBOLS or name.startswith("PyRun"):
                        _log(f"拦截 ctypes.pythonapi.{name}")
                        raise PermissionError(f"ctypes.pythonapi.{name} 被禁止（fs_guard）")
                    return getattr(object.__getattribute__(self, "_api"), name)

            _real_api = getattr(ctypes, "pythonapi", None)
            if _real_api is not None:
                ctypes.pythonapi = _GuardedApi(_real_api)

            # 已实例化的 loader（LibraryLoader 绑定的是原始 CDLL 类引用）整体替换
            class _GuardedLoader:
                def __init__(self, fn):
                    object.__setattr__(self, "_fn", fn)

                def __getattr__(self, name):
                    return object.__getattribute__(self, "_fn")(name)

                def LoadLibrary(self, name):
                    return object.__getattribute__(self, "_fn")(name)

            if hasattr(ctypes, "CDLL"):
                for _inst in ("cdll", "windll", "oledll", "pydll"):
                    if hasattr(ctypes, _inst):
                        setattr(ctypes, _inst, _GuardedLoader(ctypes.CDLL))
            try:
                import _ctypes
                if hasattr(_ctypes, "dlopen"):
                    _deny_fn(_ctypes, "dlopen")  # 外部底层绕过口（ctypes 内部绑定引用不受影响）
            except ImportError:
                pass
        except ImportError:
            pass

    # ---- 黑名单 None 哨兵（仅 hard：audit/off 下 import 一律放行）+ 钉住 + finder ----
    if _MODE == "hard":
        for name in _DENY:
            sys.modules[name] = None
    _PINNED.update({"os": os, "io": io, "shutil": shutil, "tempfile": tempfile})
    self_mod = sys.modules.get(__name__)  # 标准 import 链路下才在 sys.modules（Android 恒有）
    if self_mod is not None:
        _PINNED[__name__] = self_mod
    if not any(isinstance(f, _GuardFinder) for f in sys.meta_path):
        sys.meta_path.insert(0, _GuardFinder())

    _INSTALLED = True
    _log(f"已安装 mode={mode} 白名单={_ALLOWED_ROOTS} tmp={tmp_dir or '默认'} "
         f"保护区={_PROTECTED_PY or '无'}")


def set_mode(mode):
    """运行时切换模式（宿主写入开关经 AIDL setFsGuardMode 传入）：
    off=全放行不记日志（开关开）/ audit=写删只记日志放行（默认档）/
    hard=拦截越界写删（严格诊断；import/进程/ctypes 严格层随 install
    固化，audit 安装后切 hard 只影响写删层，完整 hard 需重启插件进程）。"""
    global _MODE
    if mode not in ("hard", "audit", "off"):
        mode = "audit"
    _MODE = mode
    _log(f"模式切换 → {mode}")
    return _MODE
