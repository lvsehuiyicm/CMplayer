// AIDL 契约（docs/plugin/PY-PLUGIN-DESIGN.md §五）：本体侧放同名同包文件。
// 返回值均为 JSON 字符串（call 的 Binder 1MB 回包上限由宿主 callBigFile 通道兜底）。
package com.zhulong.plugin.python;

interface IPySpiderService {
    // 引擎健康检查 → {"success":true,"python":"3.12.12","engine":"1.0.0"}
    String ping();

    // 本体从源文件（在线缓存 filesDir/py_cache 或本地源 sdcard）打开 PFD 传入；
    // 插件落到 filesDir/sources/<sha256>.py（运行时缓存，幂等），
    // 返回 {"success":true,"key":"<sha256>"}；失败 {"success":false,"error":"..."}
    String loadSource(in ParcelFileDescriptor pfd, String fileName);

    // 调源方法：key=loadSource 返回的 sha256；method ∈ METHOD_MAP（bridge.js 契约名）；
    // env 同 bridge.js（{"proxyUrl":"","ext":"..."}）；argsJson = JSON 数组字符串。
    // 返回 {"success":bool,"result"|"error"|"traceback"}（同 Python 侧 _wrap_resp）。
    String call(String key, String methodName, String env, String argsJson);

    // 删运行时缓存文件 + 按路径逐出实例缓存；返回 {"success":true,"evicted":n}
    String unloadSource(String key);

    // 切换 fs_guard 模式（宿主写入开关）：off=全放行（开关开）/ audit=写删
    // 只记日志放行（默认）/ hard=拦截（严格诊断）。返回 {"success":true,"mode":..}
    String setFsGuardMode(String mode);

    // 大响应二通道（插件 engine>=1.1.0）：与 call 参数一致，额外传入宿主创建的
    // 写方向 PFD（宿主缓存临时文件）。执行结果完整写入该 fd，恒返回
    // {"success":true,"file":true,"size":<字节数>}。宿主仅在 call() 回包失败
    // （Binder 1MB 事务上限）时走此通道，读完后自行删除临时文件。
    // 新方法只能追加在接口末尾（AIDL 事务码按声明序分配，插入会错位）。
    String callBigFile(String key, String methodName, String env, String argsJson,
        in ParcelFileDescriptor output);

    // 编程调试通道（docs/plugin/PLAYGROUND-DESIGN.md §十二.6，engine>=1.1.4）：
    // 执行任意 Python 代码片段。传内容而非路径（插件进程不读 sdcard，与
    // fs_guard 无涉）；work_dir 注入 sys.path[0] 并临时 chdir（同目录模块可
    // import）。完整 envelope {"success","result","stdout","stderr","error",
    // "traceback"} 写入 output fd，恒返回 {"success":true,"file":true,"size":n}。
    String execCode(String fileName, String code, String workDir,
        in ParcelFileDescriptor output);
}
