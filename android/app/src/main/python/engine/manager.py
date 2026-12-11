# -*- coding: utf-8 -*-
"""SpiderManager 移植版（无 socket）。

移植基准：drpy-node spider/py/core/t4_daemon.py（完备版）——
只砍 socketserver/pickle/长度前缀传输层，实例管理层逻辑逐行保留
（实例缓存/inflight init 协调含 timed_out 僵尸防护/并发 init 信号量/
OrderedDict LRU/实例资源回收/模块状态隔离/严格 _parse_env/metrics），
保证与 drpy-node 服务端行为一致。docs/plugin/PY-PLUGIN-DESIGN.md §四。

Kotlin 侧经 Chaquopy PyObject 直调：
    manager = Python.getInstance().getModule("engine.manager").getattr("get_manager")()
    manager.call(script_key, method_name, env, args_json)  # 全 JSON 字符串入出
"""

import contextlib
import hashlib
import importlib
import importlib.util
import io
import json
import base64
import logging
import os
import sys
import threading
import time
import traceback
import uuid
from collections import OrderedDict
from pathlib import Path
from urllib.parse import quote

# pympler 未预装（docs/plugin/PY-PLUGIN-DESIGN.md §1.3），退化 sys.getsizeof——与原版 try/except 一致
try:
    from pympler import asizeof as _asizeof  # type: ignore

    def _deep_sizeof(obj) -> int:
        try:
            return int(_asizeof.asizeof(obj))
        except Exception:
            return int(sys.getsizeof(obj))
except Exception:
    def _deep_sizeof(obj) -> int:
        return int(sys.getsizeof(obj))

# =========================
# 配置常量（移动端取值，docs/plugin/PY-PLUGIN-DESIGN.md §四 常量表）
# =========================
INIT_TIMEOUT = 30            # init 超时（秒）；与本体 AIDL 调用 30s 超时对齐（原 100）
MAX_CACHED_INSTANCES = 30    # 手机上同时装的 py 源数量级小（原 100）
IDLE_EXPIRE = 30 * 60        # 实例空闲过期（秒）不变
CLEAN_INTERVAL = 5 * 60      # 清理间隔（秒）不变
MAX_CONCURRENT_INITS = 3     # 控制移动端内存峰值（原 8）
LOCK_WAIT_TIMEOUT = 3        # 实例锁等待上限（秒）：仅写敏感方法（play/proxy/
                             # action/init）走锁，等待窗口大幅缩小（1.2.0 读
                             # 方法已绕锁，几乎不会互等）；超上限快速报忙，
                             # 不在锁上排长队堆积

# =========================
# T3 兼容桩：com.github.tvbox.osc.util（PyUtil 预注册）
# =========================
# docs/infra/PY-QJS-DR3-PROXY-INJECTION-AUDIT.md §P2：少数 T3 源**不经
# try/except** 直接 `from com.github.tvbox.osc.util import PyUtil`，在 T4
# （Chaquopy，无 Java 桥）环境模块加载即 ImportError 崩掉整个源。
# 这里在装载源之前把整条包链预注册进 sys.modules，把这类源的崩溃面兜住：
# - LOG.e/w/i → print（源内日志照常可见）
# - PyUtil.getProxy(flag) → 注入的 proxyUrl（等价 base.spider T4 分支的 t4_api）
# - PyUtil.load/call → 明确报错（jar 内 Java 类在 T4 无法执行，但**不让 import 阶段崩**）
_PYUTIL_PROXY = {"url": ""}


class _StubLogger:
    """com.github.tvbox.osc.util.LOG 桩：级别方法全部落 print"""

    @staticmethod
    def e(*a, **k):
        print("[T3桩]", *a)

    @staticmethod
    def w(*a, **k):
        print("[T3桩]", *a)

    @staticmethod
    def i(*a, **k):
        print("[T3桩]", *a)

    @staticmethod
    def d(*a, **k):
        print("[T3桩]", *a)


class _StubPyUtil:
    """PyUtil 桩：getProxy 返回注入的代理地址；jar 相关能力显式不支持"""

    @staticmethod
    def getProxy(flag=False):
        return _PYUTIL_PROXY["url"]

    @staticmethod
    def load(*a, **k):
        raise RuntimeError("PyUtil.load 在 T4 环境不可用（需 jar 内 Java 类）")

    @staticmethod
    def call(*a, **k):
        raise RuntimeError("PyUtil.call 在 T4 环境不可用（需 jar 内 Java 类）")

    # 源内常见的其他属性访问兜底（不存在时返回 None 而非 AttributeError 崩源）
    def __getattr__(self, name):
        print(f"[T3桩] PyUtil.{name} 未实现，返回 None")
        return None


def install_t3_stub():
    """把 com.github.tvbox.osc.util 包链预注册进 sys.modules（幂等）。"""
    parts = ["com", "com.github", "com.github.tvbox", "com.github.tvbox.osc"]
    for p in parts:
        if p not in sys.modules:
            mod = type(sys)(p)
            mod.__path__ = []  # 标记为包，支持子模块 import
            sys.modules[p] = mod
    util_name = "com.github.tvbox.osc.util"
    if util_name not in sys.modules:
        util = type(sys)(util_name)
        util.LOG = _StubLogger
        util.PyUtil = _StubPyUtil
        sys.modules[util_name] = util
        # 也挂到父包属性上（`from com.github.tvbox.osc import util` 形态）
        setattr(sys.modules["com.github.tvbox.osc"], "util", util)
        logger.info("[t3-stub] com.github.tvbox.osc.util 已预注册（PyUtil.getProxy→proxyUrl）")


# =========================
# 日志：Chaquopy 把 stderr 重定向到 logcat（tag python.stderr）
# =========================
logger = logging.getLogger("py_plugin.manager")
if not logger.handlers:
    logger.setLevel(logging.INFO)
    _sh = logging.StreamHandler()
    _sh.setFormatter(logging.Formatter("%(asctime)s | %(levelname)s | %(message)s"))
    logger.addHandler(_sh)

# =========================
# 方法映射（保持与 t4_daemon.py 兼容）
# =========================
METHOD_MAP = {
    'init': 'init',
    'home': 'homeContent',
    'homeVod': 'homeVideoContent',
    'category': 'categoryContent',
    'detail': 'detailContent',
    'search': 'searchContent',
    'play': 'playerContent',
    'proxy': 'localProxy',
    'action': 'action',
}


def _format_bytes(n: int) -> str:
    units = ['B', 'KiB', 'MiB', 'GiB', 'TiB']
    size = float(n)
    for u in units:
        if size < 1024.0 or u == units[-1]:
            return f"{size:.2f} {u}"
        size /= 1024.0


# =========================
# Spider 管理数据结构（与原版一致）
# =========================
class SpiderInstance:
    """缓存中的健康实例（仅在 init 成功后才会创建并加入缓存）"""
    __slots__ = ("spider", "module_name", "estimated_size", "initialized", "init_event", "last_used", "lock", "proxy_url")

    def __init__(self, spider, module_name=None, proxy_url=""):
        self.spider = spider
        self.module_name = module_name
        self.estimated_size = 0
        self.initialized = True
        self.init_event = threading.Event()
        self.init_event.set()
        self.last_used = time.time()
        self.lock = threading.RLock()
        # 实例创建时的 proxyUrl：T3 桩全局（_PYUTIL_PROXY）按「当前调用
        # 实例」在 _invoke 刷新——base.spider 的 T3 分支 getProxyUrl 走
        # PyUtil.getProxy() 读全局，若只在 _create_spider 写一次，任何一次
        # 空 proxyUrl 的源创建（如本体网关未就绪窗口的调用）会清空全局，
        # 污染此后**所有源**的代理地址（PC 动作代理测试源只剩 &flag=live
        # 实锤，Android 网关起得早没踩到——双端共同隐患）
        self.proxy_url = proxy_url


class _InflightInit:
    """初始化占位符（timed_out 防护：主线程等待超时放弃后，后台 init 完成时放弃 commit）"""
    __slots__ = ("spider", "event", "error", "start_ts", "timed_out", "module_name")

    def __init__(self, spider, module_name=None):
        self.spider = spider
        self.event = threading.Event()
        self.error = None
        self.start_ts = time.time()
        self.timed_out = False
        self.module_name = module_name


# =========================
# SpiderManager（核心，与原版逻辑一致）
# =========================
class SpiderManager:
    def __init__(self, logger_=None):
        self.logger = logger_ or logger
        self._instances = OrderedDict()   # str -> SpiderInstance，LRU：最近使用移末尾
        self._inflight = {}               # str -> _InflightInit
        # 脚本路径 -> 实例键集合的反查索引（unloadSource 按路径逐出；实例键是哈希不可逆）
        self._path_index = {}
        self._lock = threading.RLock()
        self._init_semaphore = threading.Semaphore(MAX_CONCURRENT_INITS)
        self._estimated_total_bytes = 0
        self.metrics = {
            "commits": 0,
            "evictions": 0,
            "init_failures": 0,
            "inflight_count": 0,
            "calls": 0,  # 1.2.1：替代删掉的每调用 INFO 日志的可观测性
        }
        self._running = True
        self._cleaner = threading.Thread(target=self._cleanup_loop, daemon=True)
        self._cleaner.start()

    # ---------- 后台清理线程：过期实例 ----------
    def _cleanup_loop(self):
        while self._running:
            time.sleep(CLEAN_INTERVAL)
            now = time.time()
            to_evict = []
            with self._lock:
                for k, inst in list(self._instances.items()):
                    if (now - inst.last_used) > IDLE_EXPIRE:
                        to_evict.append(k)
                for k in to_evict:
                    inst = self._instances.pop(k, None)
                    if inst:
                        self.logger.info("Cleaned idle instance: %s", k[:16])
                        self._evict_instance_resources(k, inst)

    def stop(self):
        """停止 manager：停 cleaner + 全量回收（Service onDestroy 调用）"""
        self._running = False
        with self._lock:
            keys = list(self._instances.keys())
        for k in keys:
            with self._lock:
                inst = self._instances.pop(k, None)
            if inst:
                self._evict_instance_resources(k, inst)

    # ---------- Env 解析（严格：仅从 JSON 的 ext 字段读取 ext） ----------
    @staticmethod
    def _parse_env(env_str):
        if not env_str:
            return "", ""
        if isinstance(env_str, str):
            try:
                data = json.loads(env_str)
            except (json.JSONDecodeError, TypeError):
                return "", ""
        elif isinstance(env_str, dict):
            data = env_str
        else:
            return "", ""

        proxy_url = str(data.get("proxyUrl") or "")
        ext = data.get("ext", "")
        if isinstance(ext, (dict, list)):
            ext = json.dumps(ext, ensure_ascii=False)
        if proxy_url and '&extend=' not in proxy_url:
            proxy_url += f'&extend={quote(ext)}'
        return proxy_url, str(ext or "")

    # ---------- 生成唯一实例 key ----------
    def _instance_key(self, script_path: str, env_str: str) -> str:
        proxy_url, ext = self._parse_env(env_str)
        key_data = f"{Path(script_path).resolve()}|{proxy_url}|{ext}"
        return hashlib.sha256(key_data.encode("utf-8")).hexdigest()

    # 热路径缓存（1.2.1）：key/env 计算含 Path.resolve（文件系统 stat）+
    # sha256 + json.loads，每调用重算是纯浪费——(path, env) 组合随源数
    # 有界（每源恒定 env 字符串），dict 缓存 GIL 原子读写免锁，无上限风险
    _key_cache: dict = {}

    def _instance_key_cached(self, script_path: str, env_str: str) -> str:
        ck = (script_path, env_str)
        key = self._key_cache.get(ck)
        if key is None:
            key = self._instance_key(script_path, env_str)
            self._key_cache[ck] = key
        return key

    _env_cache: dict = {}

    def _parse_env_cached(self, env_str: str):
        v = self._env_cache.get(env_str)
        if v is None:
            v = self._parse_env(env_str)
            self._env_cache[env_str] = v
        return v

    # ---------- 动态导入：每次实时导入，模块状态隔离（不注册 sys.modules） ----------
    def _load_module_from_file(self, file_path: Path):
        abs_path = str(file_path.resolve())

        # 文件所在目录入 sys.path，支持 import base.* 之类包导入
        project_root = file_path.parent
        if str(project_root) not in sys.path:
            sys.path.insert(0, str(project_root))
            self.logger.info("Added %s to sys.path", project_root)

        if file_path.suffix.lower() == ".so":
            # Cython 扩展（保护路线 B，docs/plugin/PY-SOURCE-PROTECT-RESEARCH.md）：
            # ExtensionFileLoader 按 PyInit_<stem> 约定找初始化函数，模块名必须
            # 与文件名 stem 一致（不能随机命名，否则 PyInit_ 找不到）
            module_name = file_path.stem
            loader = importlib.machinery.ExtensionFileLoader(module_name, abs_path)
            spec = importlib.util.spec_from_loader(module_name, loader)
            if spec is None:
                raise ImportError(f"Failed to load extension module: {file_path}")
            module = importlib.util.module_from_spec(spec)
            loader.exec_module(module)
            return module, module_name

        # 时间戳保证 module_name 唯一，避免缓存/类共享变量问题
        timestamp = str(time.time()).replace('.', '')
        module_name = f"t4_spider_{hashlib.sha256((abs_path + timestamp).encode('utf-8')).hexdigest()[:16]}"

        # .py → SourceFileLoader；.pyc → 按后缀自动选 SourcelessFileLoader
        #（CPython 标准行为，Chaquopy 原生支持，docs/plugin/
        # PY-SOURCE-PROTECT-RESEARCH.md 路线 A）
        spec = importlib.util.spec_from_file_location(module_name, abs_path)
        if spec is None or spec.loader is None:
            raise ImportError(f"Failed to load module from {file_path}")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module, module_name

    def _import_spider_module(self, script_path: str):
        p = Path(script_path)
        # 三形态均为文件加载（docs/plugin/PY-SOURCE-PROTECT-RESEARCH.md §四.3）：
        # .py 明文 / .pyc 字节码 / .so 扩展
        if p.exists() and p.is_file() and p.suffix.lower() in (".py", ".pyc", ".so"):
            return self._load_module_from_file(p)
        module = importlib.import_module(script_path)
        return module, None

    def _create_spider(self, script_path: str, env_str: str):
        """创建 spider 实例（仅实例化，不 init）"""
        try:
            proxy_url, _ = self._parse_env(env_str)
            # T3 兼容桩（§P2）：预注册 com.github.tvbox.osc.util，且把本次调用的
            # proxyUrl 注入桩（源内 PyUtil.getProxy() 拿到与 t4_api 同源的地址）
            _PYUTIL_PROXY["url"] = proxy_url
            install_t3_stub()
            module, module_name = self._import_spider_module(script_path)
            if not hasattr(module, "Spider"):
                raise AttributeError(f"{script_path} missing class 'Spider'")
            self.logger.info(f'_create_spider with t4_api={proxy_url} module={module_name}')
            try:
                spider = module.Spider(t4_api=proxy_url)
            except TypeError:
                # 兼容第三方源重写 __init__ 未接受 t4_api 约定参数（红果漫剧实锤）
                spider = module.Spider()
                # 回落实例化走的是无参 base __init__，t4_api 恒空 → 源内
                # getProxyUrl()（T4 分支返回 self.t4_api）拿不到代理地址，
                # 走 localProxy 的图床源（漫蛙漫实锤）会拼出缺前缀的死链。
                # 实例化后补注，ENV 已由 base __init__ 置 'T4'，无需重复
                spider.t4_api = proxy_url
            return spider, module_name
        except Exception as e:
            self.logger.error("Create Spider failed: %s", e)
            raise

    def _spider_init(self, spider, ext: str):
        """setExtendInfo / getDependence / init（耗时、放锁外运行）"""
        try:
            if hasattr(spider, "setExtendInfo"):
                spider.setExtendInfo(ext)
            depends = []
            if hasattr(spider, "getDependence"):
                depends = spider.getDependence() or []
            modules = []
            for lib in depends:
                try:
                    m = importlib.import_module(lib)
                    if hasattr(m, "Spider"):
                        modules.append(m.Spider(t4_api=ext))
                        self.logger.info("Loaded dependence: %s", lib)
                except Exception as e:
                    self.logger.warning("Dependence load failed %s: %s", lib, e)
            if hasattr(spider, "init"):
                self.logger.info(f"[_spider_init] spider.extend: {getattr(spider, 'extend', None)}")
                return spider.init(modules)
            return {"status": "no init"}
        except Exception as e:
            self.logger.error("Spider init failed: %s", e)
            raise

    # ---------- 内存估算（仅 commit 时对单个实例计算一次） ----------
    def _estimate_instance_size(self, spider) -> int:
        try:
            return _deep_sizeof(spider)
        except Exception:
            return int(sys.getsizeof(spider))

    # ---------- 淘汰单个实例资源 ----------
    def _evict_instance_resources(self, key: str, inst: SpiderInstance):
        try:
            if hasattr(inst.spider, "close") and callable(inst.spider.close):
                try:
                    inst.spider.close()
                except Exception as e:
                    self.logger.warning("Error closing spider for %s: %s", key[:16], e)
        except Exception:
            pass
        with self._lock:
            try:
                self._estimated_total_bytes -= getattr(inst, "estimated_size", 0) or 0
            except Exception:
                pass
            self.metrics["evictions"] += 1
        module_name = getattr(inst, "module_name", None)
        if module_name:
            try:
                if module_name in sys.modules:
                    del sys.modules[module_name]
                    self.logger.info("Unloaded module %s from sys.modules", module_name)
            except Exception as e:
                self.logger.debug("Failed to unload module %s: %s", module_name, e)

    # ---------- LRU 淘汰超阈值 ----------
    def _evict_if_needed(self):
        # 1.2.1：调用路径不再 move_to_end 维护 OrderedDict 顺序（热路径
        # 零锁化），LRU 语义改由 last_used 时间戳驱动——超容量时按最旧
        # 使用时间淘汰（淘汰是低频路径，min 扫描成本可忽略）
        with self._lock:
            while len(self._instances) > MAX_CACHED_INSTANCES:
                old_key = min(self._instances,
                              key=lambda k: self._instances[k].last_used)
                old_inst = self._instances.pop(old_key, None)
                if old_inst is None:
                    break
                self.logger.info("Evicting LRU instance: %s", old_key[:16])
                self._evict_instance_resources(old_key, old_inst)

    # ---------- init 成功且未超时才 commit ----------
    def _commit_instance(self, key: str, spider, module_name=None, script_path: str | None = None, proxy_url: str = "") -> SpiderInstance:
        inst = SpiderInstance(spider, module_name, proxy_url=proxy_url)
        try:
            inst.estimated_size = self._estimate_instance_size(spider)
        except Exception:
            inst.estimated_size = 0
        inst.last_used = time.time()
        with self._lock:
            self._instances[key] = inst
            if script_path:
                self._path_index.setdefault(str(Path(script_path).resolve()), set()).add(key)
            try:
                self._instances.move_to_end(key, last=True)
            except Exception:
                pass
            self._estimated_total_bytes += inst.estimated_size or 0
            self.metrics["commits"] += 1
            self._evict_if_needed()
            self.logger.info(
                "New Spider instance: %s | cache_count=%d | approx_cache_mem=%s",
                key[:16], len(self._instances), _format_bytes(self._estimated_total_bytes),
            )
        return inst

    # ---------- 统一调用入口（核心逻辑，与原版一致） ----------
    # 读方法白名单（1.2.0 性能重构，2026-10-13）：home/homeVod/category/
    # search/detail 是 fetch+parse 类方法，hipy 生态绝大多数无实例状态写
    # ——绕实例锁直接执行（Binder 线程并发进入，requests I/O 释放 GIL
    # 天然重叠）。切换分类时新请求立即执行不再等旧请求（"源忙"根除；
    # 此前旧分类长任务占锁 → 新分类等锁 10s 报 busy 的瘫痪路径消除）。
    # play/proxy/action/init 保持锁串行（写敏感/副作用方法）。
    _READ_METHODS = frozenset(
        {"home", "homeVod", "category", "search", "detail"})

    def call(self, script_path: str, method_name: str, env_str: str, args_list):
        # 热路径零锁化（1.2.1，对标 FongMi TV 直通设计）：每调用固定开销
        # 从「INFO 全参日志 + sha256+Path.resolve + 全局锁×3 + O(n) 遍历
        # move_to_end」降到「两次 dict 缓存查 + 无锁 get + 计数」——并发下
        # 全局锁竞争与日志管道是吞吐瓶颈（GIL 下锁竞争被放大），LRU 顺序
        # 改由 last_used 驱动（淘汰时按最旧扫，见 _evict_if_needed）
        self.metrics["calls"] += 1
        proxy_url, ext = self._parse_env_cached(env_str)
        key = self._instance_key_cached(script_path, env_str)

        # A. 缓存命中：无锁 get（CPython dict.get 原子；与 commit 写并发时
        # miss 走 B 段 inflight 协调，语义不变）
        inst = self._instances.get(key)

        if inst:
            inst.last_used = time.time()
            if method_name == "init":
                def _run_cached_init():
                    try:
                        init_ext = (args_list[0] if args_list else ext) or ""
                        ret = self._spider_init(inst.spider, init_ext)
                        inst.last_used = time.time()
                        return ret
                    except Exception as e:
                        self.metrics["init_failures"] += 1
                        return {"success": False, "error": str(e), "traceback": traceback.format_exc()}
                return self._with_inst_lock(inst, _run_cached_init)
            # 读方法绕锁（1.2.0）：并发执行不串行——见类头 _READ_METHODS 注释
            if method_name in self._READ_METHODS:
                return self._invoke(inst, method_name, args_list, env_str)
            # 写敏感方法保持实例锁串行（T10 收窄面：play/proxy/action）
            return self._with_inst_lock(
                inst,
                lambda: self._invoke(inst, method_name, args_list, env_str))

        # B. 未命中：inflight 占位协调。_create_spider（模块 import + 实例化，
        # 秒级）必须持占位后在全局锁外执行——持锁创建会让其他源的全部调用
        # 堵在 with self._lock 缓存查询上（资源管理源整盘扫描实锤）；
        # 等待方统一走 D 段 event
        created_by_me = False
        with self._lock:
            inflight = self._inflight.get(key)
            if inflight is None:
                inflight = _InflightInit(None, None)
                self._inflight[key] = inflight
                created_by_me = True
                self.metrics["inflight_count"] = len(self._inflight)

        if created_by_me:
            try:
                spider, module_name = self._create_spider(script_path, env_str)
            except Exception as e:
                self.logger.error("Failed to create spider object: %s", e)
                inflight.error = str(e)
                with self._lock:
                    self._inflight.pop(key, None)
                    self.metrics["inflight_count"] = len(self._inflight)
                inflight.event.set()
                return {"success": False, "error": str(e), "traceback": traceback.format_exc()}
            inflight.spider = spider
            inflight.module_name = module_name

        # C. 创建者决定同步/异步 init
        if created_by_me:
            spider = inflight.spider
            module_name = inflight.module_name
            if method_name == "init":
                acquired = self._init_semaphore.acquire(timeout=INIT_TIMEOUT)
                if not acquired:
                    with self._lock:
                        self._inflight.pop(key, None)
                        self.metrics["inflight_count"] = len(self._inflight)
                    inflight.error = "init resource busy"
                    inflight.event.set()
                    self.metrics["init_failures"] += 1
                    return {"success": False, "error": "init resource busy"}
                try:
                    try:
                        init_ext = (args_list[0] if args_list else ext) or ""
                        ret = self._spider_init(spider, init_ext)
                        with self._lock:
                            if not inflight.timed_out:
                                self._commit_instance(key, spider, module_name, script_path,
                                                      proxy_url=proxy_url)
                            else:
                                self.logger.info("Init finished but inflight was timed out; discarding instance")
                                if module_name and module_name in sys.modules:
                                    try:
                                        del sys.modules[module_name]
                                    except Exception:
                                        pass
                        with self._lock:
                            self._inflight.pop(key, None)
                            self.metrics["inflight_count"] = len(self._inflight)
                        inflight.event.set()
                        return ret
                    except Exception as e:
                        inflight.error = str(e)
                        with self._lock:
                            self._inflight.pop(key, None)
                            self.metrics["inflight_count"] = len(self._inflight)
                        inflight.event.set()
                        self.metrics["init_failures"] += 1
                        return {"success": False, "error": str(e), "traceback": traceback.format_exc()}
                finally:
                    try:
                        self._init_semaphore.release()
                    except Exception:
                        pass
            else:
                # 非 init：后台初始化 + 等待
                def _bg_init():
                    acquired = False
                    try:
                        acquired = self._init_semaphore.acquire(timeout=INIT_TIMEOUT)
                        if not acquired:
                            inflight.error = "init resource busy"
                            self.logger.warning("bg init cannot acquire semaphore for key %s", key[:16])
                            return
                        try:
                            self._spider_init(spider, ext)
                            with self._lock:
                                if not inflight.timed_out:
                                    self._commit_instance(key, spider, module_name, script_path,
                                                          proxy_url=proxy_url)
                                else:
                                    self.logger.info("bg init finished but inflight was timed out; discarding")
                                    if module_name and module_name in sys.modules:
                                        try:
                                            del sys.modules[module_name]
                                        except Exception:
                                            pass
                        except Exception as e:
                            inflight.error = str(e)
                            self.metrics["init_failures"] += 1
                        finally:
                            with self._lock:
                                self._inflight.pop(key, None)
                                self.metrics["inflight_count"] = len(self._inflight)
                            inflight.event.set()
                    finally:
                        if acquired:
                            try:
                                self._init_semaphore.release()
                            except Exception:
                                pass

                threading.Thread(target=_bg_init, daemon=True).start()

        # D. 等待 init 完成或超时（创建者与非创建者统一）
        finished = inflight.event.wait(INIT_TIMEOUT)
        if not finished:
            with self._lock:
                cur = self._inflight.get(key)
                if cur is inflight:
                    inflight.timed_out = True
                    self._inflight.pop(key, None)
                    self.metrics["inflight_count"] = len(self._inflight)
            return {"success": False, "error": "init timeout or failed"}
        if inflight.error:
            return {"success": False, "error": inflight.error}
        inst2 = self._instances.get(key)  # 无锁 get（1.2.1 热路径）
        if not inst2:
            return {"success": False, "error": "init completed but instance missing"}
        if method_name == "init":
            return {"status": "already initialized"}
        # 同上（1.2.0）：读方法绕锁并发，写敏感方法锁串行
        if method_name in self._READ_METHODS:
            return self._invoke(inst2, method_name, args_list, env_str)
        return self._with_inst_lock(
            inst2,
            lambda: self._invoke(inst2, method_name, args_list, env_str))

    # ---------- 实例锁调度 ----------
    def _with_inst_lock(self, inst: SpiderInstance, run):
        """实例锁带上限获取（1.1.2）：同源长任务（整盘扫描/无超时网络）占锁
        取消不掉，无上限 with 会让后续调用在锁上排 30s 长队——Dart 侧逐个
        超时弃单，排队只白烧 CPU 且把「忙」放大成源级瘫痪。超上限快速报忙，
        恢复交给 Dart 侧超时自动换实例（evictInstanceOnce）"""
        if not inst.lock.acquire(timeout=LOCK_WAIT_TIMEOUT):
            return {"success": False,
                    "error": f"source instance busy (lock wait >{LOCK_WAIT_TIMEOUT}s)"}
        try:
            return run()
        finally:
            inst.lock.release()

    # ---------- 调用 Spider 方法 ----------
    def _invoke(self, inst: SpiderInstance, method_name: str, args_list, env_str=""):
        # 移植版修正（真机实锤）：原版对 str 参数尝试 json.loads，纯数字字符串
        # （vod_id/'254624' 等）被转成 int，源内 ids[0]/ids.split(',') 直接崩——
        # drpy 协议的 str 参数语义恒为 str（数字 id/分类 tid/play id 均常见），
        # 这里 str 一律原样传递；dict/list/int/bool/None 本就按原生类型传入
        parsed_args = list(args_list or [])

        invoke = METHOD_MAP.get(method_name, method_name)
        if not hasattr(inst.spider, invoke):
            return {"success": False, "error": f"Spider missing method '{invoke}'"}

        try:
            inst.last_used = time.time()
            # T3 桩全局按「当前调用实例」刷新（SpiderInstance.proxy_url）：
            # base.spider 的 T3 分支 getProxyUrl 走 PyUtil.getProxy() 读模块级
            # _PYUTIL_PROXY。**只在持锁方法（play/proxy/action/init）刷新**
            # （1.2.0）：读方法绕锁并发，若也刷全局会互踩——proxy 持锁执行
            # 中被并发读方法覆盖会让 localProxy 代理地址错源；读方法本身
            # 不消费 proxy，跳过安全
            if method_name not in self._READ_METHODS:
                _PYUTIL_PROXY["url"] = inst.proxy_url
            # 参数个数自适应（2026-12-11 trace_22 定罪）：老式蜘蛛
            # searchContent(self, key, quick) 只收 2 个参数，宿主按
            # 新式传 3 个直接 TypeError（西瓜视频实锤）。按签名裁剪
            # 多余位置参数；带 *args 的不裁；签名读不到时原样传。
            fn = getattr(inst.spider, invoke)
            try:
                import inspect as _inspect
                _params = [
                    p for p in _inspect.signature(fn).parameters.values()
                    if p.kind in (p.POSITIONAL_ONLY, p.POSITIONAL_OR_KEYWORD)
                ]
                _has_var = any(
                    p.kind == p.VAR_POSITIONAL
                    for p in _inspect.signature(fn).parameters.values()
                )
                if not _has_var and len(parsed_args) > len(_params):
                    parsed_args = parsed_args[:len(_params)]
            except (TypeError, ValueError):
                pass
            result = fn(*parsed_args)
            # localProxy 二进制体规范化（漫蛙漫实锤）：图床源返回
            # [status, mime, <bytes>] 是 TVBox py 生态惯例，但 IPC 走 JSON、
            # bytes 不可序列化（"Object of type bytes is not JSON serializable"
            # 实锤）。转 base64 并补 toBytes=1——网关 _writeProxyResult 既有
            # 约定会解码回字节，Dart 侧零改动。不走 json2str（三元组结构体）
            if invoke == "localProxy":
                # 大载荷槽文件能力（PERF A1）：本体 env 注入 slotDir 才启用
                slot_dir = ""
                try:
                    _env = json.loads(env_str) if env_str else {}
                    if isinstance(_env, dict):
                        slot_dir = str(_env.get("slotDir") or "")
                except Exception:
                    pass
                return self._normalize_proxy_result(result, slot_dir)
            if result is not None and hasattr(inst.spider, "json2str"):
                try:
                    return inst.spider.json2str(result)
                except Exception:
                    return result
            return result
        except Exception as e:
            self.logger.error("Call '%s' failed: %s", invoke, e)
            return {"success": False, "error": str(e), "traceback": traceback.format_exc()}

    @staticmethod
    def _normalize_proxy_result(result, slot_dir=""):
        """localProxy 返回体规范化（PERF A1 大载荷直传）。

        bytes 体 >= 64KB 且本体注入 slotDir 能力 → 写槽文件回 file:// 引用
        （toBytes=4）：网关流式回写后删除，免 base64 双向编解码与 IPC ×1.33
        膨胀。写盘失败或小载荷回落 base64 + toBytes=1 旧路径（IPC JSON 通道，
        旧本体组合天然兼容——旧本体不注入 slotDir）。
        """
        if isinstance(result, (list, tuple)) and len(result) >= 3 \
                and isinstance(result[2], (bytes, bytearray)):
            out = list(result)
            body = bytes(out[2])
            if slot_dir and len(body) >= 64 * 1024:
                try:
                    os.makedirs(slot_dir, exist_ok=True)
                    path = os.path.join(slot_dir, uuid.uuid4().hex + ".bin")
                    with open(path, "wb") as f:
                        f.write(body)
                    out[2] = "file://" + path
                    if len(out) == 3:
                        out.append({})
                    if len(out) < 5:
                        out.append(4)
                    else:
                        out[4] = 4
                    return out
                except Exception:
                    pass  # 写盘失败回落 base64
            # urlsafe 字母表对齐网关 _writeProxyResult 的 base64Url 解码
            out[2] = base64.urlsafe_b64encode(body).decode("ascii")
            # 五元组 [status, mime, body, headers, toBytes]：缺 headers 位补空表
            if len(out) == 3:
                out.append({})
            if len(out) < 5:
                out.append(1)
            else:
                out[4] = 1
            return out
        return result

    # ---------- 按脚本路径逐出实例（unloadSource/缓存更新用） ----------
    def evict_script(self, script_path: str) -> int:
        rp = str(Path(script_path).resolve())
        self.logger.info("evict_script %s", rp)
        with self._lock:
            keys = self._path_index.pop(rp, set())
            evicted = 0
            for k in keys:
                inst = self._instances.pop(k, None)
                if inst:
                    self._evict_instance_resources(k, inst)
                    evicted += 1
            return evicted

    # ---------- 供监控/运维查看 ----------
    def stats(self):
        with self._lock:
            return {
                "cache_count": len(self._instances),
                "estimated_bytes": self._estimated_total_bytes,
                "inflight_count": len(self._inflight),
                **self.metrics
            }


# =========================
# Chaquopy 调用入口（JSON 字符串入出）
# =========================
_manager = SpiderManager(logger)


def get_manager():
    return _manager


def _wrap_resp(result) -> str:
    """与 t4_daemon.py T4Handler 相同的 success/error 组装逻辑"""
    is_err = isinstance(result, dict) and result.get("success") is False
    resp = {
        "success": not is_err,
        "result": None if is_err else result,
    }
    if is_err:
        resp["error"] = result.get("error")
        if result.get("traceback"):
            resp["traceback"] = result.get("traceback")
    return json.dumps(resp, ensure_ascii=False)


def call(script_key: str, method_name: str, env: str, args_json: str) -> str:
    """Kotlin via Chaquopy 调用；args_json 是 JSON 数组字符串。script_key 即 script_path。"""
    try:
        args = json.loads(args_json) if args_json else []
    except Exception as e:
        return json.dumps({"success": False, "error": f"bad args json: {e}"}, ensure_ascii=False)
    try:
        result = _manager.call(script_key, method_name, env, args)
        return _wrap_resp(result)
    except Exception as e:
        logger.error("call error: %s", e)
        return json.dumps(
            {"success": False, "error": str(e), "traceback": traceback.format_exc()},
            ensure_ascii=False,
        )


def exec_code(file_name: str, code: str, work_dir: str) -> str:
    """编程调试通道（docs/plugin/PLAYGROUND-DESIGN.md §十二.6，engine>=1.1.4）：
    执行任意代码，stdout/stderr 捕获进 envelope。
    与源加载同环境：base.* 可 import（Chaquopy 自动路径）、pip 预装包可用、
    work_dir 进 sys.path[0] 并临时 chdir（同目录模块可 import）。
    结果值约定：脚本内给 _result 赋值 → envelope.result = repr(_result)。"""
    out_buf, err_buf = io.StringIO(), io.StringIO()
    saved_cwd = None
    added = False
    try:
        if work_dir and os.path.isdir(work_dir):
            saved_cwd = os.getcwd()
            os.chdir(work_dir)
        if work_dir:
            work_dir = os.path.abspath(work_dir)
            if work_dir not in sys.path:
                sys.path.insert(0, work_dir)
                added = True
        globs = {"__name__": "__main__", "__file__": file_name}
        with contextlib.redirect_stdout(out_buf), contextlib.redirect_stderr(err_buf):
            exec(compile(code, file_name, "exec"), globs)
        return json.dumps({
            "success": True, "result": repr(globs.get("_result")),
            "stdout": out_buf.getvalue(), "stderr": err_buf.getvalue(),
        }, ensure_ascii=False)
    except Exception as e:
        return json.dumps({
            "success": False, "error": str(e),
            "stdout": out_buf.getvalue(), "stderr": err_buf.getvalue(),
            "traceback": traceback.format_exc(),
        }, ensure_ascii=False)
    finally:
        if added:
            try:
                sys.path.remove(work_dir)
            except ValueError:
                pass
        if saved_cwd is not None:
            try:
                os.chdir(saved_cwd)
            except Exception:
                pass


def ping() -> str:
    """引擎健康检查：Python 版本 + engine 版本"""
    sysv = f"{sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro}"
    return json.dumps({"success": True, "python": sysv, "engine": "1.1.6"}, ensure_ascii=False)


def stats() -> str:
    return json.dumps(_manager.stats(), ensure_ascii=False)


def evict_script(script_path: str) -> int:
    """按脚本路径逐出实例（模块级包装，供 Kotlin unloadSource 直调——
    1.1.2 前该通道对实例方法 AttributeError 被 runCatching 吞掉静默空转，
    deleteLocal/超时自愈的逐出从未真正生效过）"""
    return _manager.evict_script(script_path)


def stop() -> str:
    _manager.stop()
    return json.dumps({"success": True}, ensure_ascii=False)
