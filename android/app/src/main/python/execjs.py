# -*- coding: utf-8 -*-
"""execjs 垫片（3.0.6）：让道长正版 py 源的 `import execjs` 能跑。

正版源（爱奇艺/腾讯/西瓜/QQ音乐/PPTV/斗鱼）用法只有一种形态：
    ctx = execjs.compile(js_code)
    ctx.call(func_name, *args)   # 参数/返回值均为字符串（偶有 int）

实现：compile 只存源码；call 时同步 POST 到本地网关 /execjs
（loopback-only），宿主用内置 QuickJS 求值后 JSON 回结果。
网关地址从 engine.manager 注入的 _PYUTIL_PROXY 取同源 origin
（端口会顺延，不能写死 9978）。
"""
import json
from urllib.parse import urlparse


class ExecJSException(Exception):
    pass


def _gateway_origin():
    try:
        from engine.manager import _PYUTIL_PROXY
        url = _PYUTIL_PROXY.get("url") or ""
    except Exception:
        url = ""
    if not url:
        raise ExecJSException("execjs: 网关地址未注入（proxyUrl 为空）")
    parsed = urlparse(url)
    return "%s://%s" % (parsed.scheme, parsed.netloc)


def _eval_call(code, func, args):
    import requests

    origin = _gateway_origin()
    try:
        resp = requests.post(
            origin + "/execjs",
            data=json.dumps(
                {"code": code, "func": func, "args": list(args)},
                ensure_ascii=False,
            ).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            # 宿主 eval 超时 60s，py 侧等满它再报，不抢先断
            timeout=65,
        )
    except Exception as e:
        raise ExecJSException("execjs: 网关请求失败 %s" % e)
    try:
        payload = resp.json()
    except Exception:
        raise ExecJSException(
            "execjs: 网关回非 JSON（HTTP %s）" % resp.status_code)
    if payload.get("error"):
        raise ExecJSException("execjs: %s" % payload["error"])
    return payload.get("result")


class _Context:
    def __init__(self, source):
        self._source = source

    def call(self, func, *args):
        return _eval_call(self._source, func, args)

    def eval(self, expr):
        # 真实 execjs 的 context.eval 在已 compile 源码上下文里求值：
        # 源码 + 表达式包装函数一起送，函数定义才找得到
        code = "%s\nfunction __execjs_eval__() { return (%s); }" % (
            self._source, expr)
        return _eval_call(code, "__execjs_eval__", ())


class _Runtime:
    name = "QuickJS"

    def compile(self, source, *args, **kwargs):
        return _Context(source)

    def eval(self, expr):
        return _Context("").eval(expr)


def compile(source, *args, **kwargs):
    return _Context(source)


def eval(expr):
    return _Context("").eval(expr)


def get(*args, **kwargs):
    return _Runtime()
