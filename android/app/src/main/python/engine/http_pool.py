# -*- coding: utf-8 -*-
"""进程级 requests 连接复用（docs/infra/IMAGE-PY-PERF-DEV-PLAN.md T14）。

背景：第三方 py 源方法体直接 requests.get(...)，不经过任何基类，
无法注入 Session；Chaquopy 单进程共享 requests 模块 → 进程级 patch
一次即可让所有源（含存量第三方）自动走共享 Session 的连接池，
省去每请求 DNS+TLS 握手（HTTPS 常见 100~500ms）。

只 patch requests.api（requests.get/post 的入口），不改写
requests.sessions.Session 类本身，避免影响显式自建 Session 的源。
默认超时与 base.spider 对齐（timeout=10s），源在调用时显式传参
仍优先（仅未传时用默认）。
"""

import logging
import threading

import requests
from requests.adapters import HTTPAdapter

logger = logging.getLogger("py_plugin.http_pool")

_session = None
_lock = threading.Lock()


def _get_session():
    global _session
    with _lock:
        if _session is None:
            _session = requests.Session()
            adapter = HTTPAdapter(
                pool_connections=10,      # 最多同时缓存连接的主机数
                pool_maxsize=10,          # 每主机连接池大小
                max_retries=0,            # 维持现状：不自动重试（失败记忆在实例层）
            )
            _session.mount("http://", adapter)
            _session.mount("https://", adapter)
        return _session


# 逃生口：patch 前的原始 requests.api.request（诊断/回退用）
_original_request = None
_installed = False

# 配置认证记账（2.2.68，微光 ConfigAuth 同机制自研实现）：宿主把
# 配置地址里的 host→Basic 头推下来，py 源请求同 host 的干净地址
# （配置里补全出的源文件/数据地址）时自动补头，否则 WebDAV 401。
_auth_host = ""
_auth_header = ""


def set_config_auth(host: str, header: str) -> None:
    global _auth_host, _auth_header
    _auth_host = (host or "").lower()
    _auth_header = header or ""


def _inject_auth(url, kwargs):
    if not _auth_host or not _auth_header:
        return
    if kwargs.get("auth") is not None:
        return
    try:
        from urllib.parse import urlparse

        host = (urlparse(str(url)).hostname or "").lower()
    except Exception:
        return
    if host != _auth_host:
        return
    headers = dict(kwargs.get("headers") or {})
    if any(k.lower() == "authorization" for k in headers):
        return
    headers["Authorization"] = _auth_header
    kwargs["headers"] = headers


def install() -> bool:
    """幂等安装：替换 requests.api.request 为共享 Session 实现。"""
    global _installed, _original_request
    if _installed:
        return True
    _original_request = requests.api.request

    def pooled_request(method, url, **kwargs):
        # 源未显式给 timeout 时兜底 10s，防无限挂死（显式传参仍优先）
        kwargs.setdefault("timeout", 10)
        _inject_auth(url, kwargs)
        try:
            return _get_session().request(method, url, **kwargs)
        except Exception:
            # 异常路径不做二次包装，原样抛出（调用方/manager 统一处理）
            raise

    requests.api.request = pooled_request
    _installed = True
    logger.info("http_pool installed: requests.api.request -> pooled session")
    return True


def stats() -> dict:
    """供运维/冒烟查看（连接池是否已装 + Session 存活）。"""
    return {
        "installed": _installed,
        "session_alive": _session is not None,
    }
