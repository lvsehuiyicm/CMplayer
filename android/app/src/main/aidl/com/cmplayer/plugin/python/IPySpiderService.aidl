// AIDL 契约（docs/plugin/PY-PLUGIN-DESIGN.md §五）：与 plugin_python 工程同名同包，
// 两端各持一份（仅 String/ParcelFileDescriptor 基础类型，无自定义 parcelable）。
package com.cmplayer.plugin.python;

interface IPySpiderService {
    String ping();
    String loadSource(in ParcelFileDescriptor pfd, String fileName);
    String call(String key, String methodName, String env, String argsJson);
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

    // 配置认证记账（2.2.68）：宿主把配置地址里的 host→Basic 头推给
    // Python 侧，py 源 requests 请求同 host 的干净地址时自动补头
    // （坚果云 WebDAV 直链接口；微光 ConfigAuth 同机制自研实现）。
    String setConfigAuth(String host, String header);
}
