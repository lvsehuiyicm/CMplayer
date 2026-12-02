# -*- coding: utf-8 -*-
"""引擎包。导入即安装进程级 HTTP 连接池（幂等，docs/infra/IMAGE-PY-PERF-DEV-PLAN.md T14）。

触发链：Kotlin `Python.getInstance().getModule("engine.manager")` → 导入
engine 包 → 本文件执行 → requests.api patch 生效于整个解释器生命周期。
manager 导入早于任何源加载，顺序天然正确。
"""
from . import http_pool

http_pool.install()
