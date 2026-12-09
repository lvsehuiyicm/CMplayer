import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:tvbox_core/tvbox_core.dart';

import 'qjs_bindings.dart';

/// 由 Dart 实现的宿主函数句柄（尚未绑定到 JS 值）。
///
/// `registeredFunctionFor` 返回它；在编组进 JS 对象时由
/// [_dartToJs] 转成真正的 JS 函数值。
class _HostFunctionHandle {
  _HostFunctionHandle(this.id);
  final int id;
}

/// 一个已 dup 保活的 JS 函数值引用。
///
/// 从 JS 传到 Dart 的函数（如 `options.complete` 回调）都包装成它；
/// 由引擎统一持有生命周期，引擎 dispose 时一并释放。
class JsFunctionRef {
  JsFunctionRef._(this._engine, this._slot);
  final QuickjsEngine _engine;
  final Pointer<QjsValue> _slot;
  bool _closed = false;

  Pointer<QjsValue> get slot => _slot;

  void close() {
    if (_closed) return;
    _closed = true;
    _engine._bridge
      ..freeValue(_engine._ctxPointer, _slot)
      ..freeSlot(_slot);
  }
}

/// 自建 dart:ffi 的 QuickJS 引擎实现（quickjs-ng 2026-06-04）。
///
/// 原生侧由 `native/quickjs_bridge.c` 提供稳定 ABI：
/// 所有 JSValue 走堆指针，Dart 回调全部 void 签名，
/// 宿主函数异常转成 JS Error（JS 侧可 try/catch）。
class QuickjsEngine implements JsEngine {
  QuickjsEngine._(this._bridge, JsEngineConfig config) {
    _rt = _bridge.newRuntime();
    if (_rt == nullptr) throw StateError('JS_NewRuntime 失败');
    if (config.memoryLimit > 0) {
      _bridge.setMemoryLimit(_rt, config.memoryLimit);
    }
    if (config.stackSize > 0) {
      _bridge.setMaxStackSize(_rt, config.stackSize);
    }
    // 中断控制块：让宿主可从别的 isolate 原子置旗，JS 在下个中断检查点
    // 抛 InternalError("interrupted") 正常返回 Dart（见 requestInterruptAt）
    _bridge.installRuntimeCtl?.call(_rt);

    _hostCallCb = NativeCallable<
        Void Function(Int32, Pointer<Void>, Int32, Pointer<QjsValue>,
            Pointer<QjsValue>)>.isolateLocal(_hostCallImpl);
    _moduleLoadCb = NativeCallable<
        Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Pointer<Uint8>>,
            Pointer<Int32>)>.isolateLocal(_moduleLoadImpl, exceptionalReturn: 0);
    _normalizeCb = NativeCallable<
        Int32 Function(Pointer<Utf8>, Pointer<Utf8>,
            Pointer<Pointer<Utf8>>)>.isolateLocal(_normalizeImpl,
        exceptionalReturn: 0);
    // 先建 ctx 再注册回调（per-context 注册，2026-09-20 ABI：根治
    // 「新引擎覆盖旧引擎回调 → 旧 native 线程回调命中新 isolate 闭包 →
    // SIGABRT Cannot invoke native callback from a different isolate」）
    _ctxPointer = _bridge.newContext(_rt);
    if (_ctxPointer == nullptr) throw StateError('JS_NewContext 失败');
    _bridge.setCallbacks(
      _ctxPointer,
      _hostCallCb!.nativeFunction.cast(),
      _moduleLoadCb!.nativeFunction.cast(),
      _normalizeCb!.nativeFunction.cast(),
    );

    _bridge.installModuleLoader(_rt);
  }

  final QjsBridge _bridge;
  late final Pointer<Void> _rt;
  late final Pointer<Void> _ctxPointer;

  /// JSRuntime 地址（跨 isolate 中断用；so 不支持中断时为 0）。
  int get interruptHandle =>
      _bridge.requestInterrupt == null ? 0 : _rt.address;

  /// 跨 isolate 中断执行中的 JS（2026-10-15 根修 :qjs SIGABRT）。
  ///
  /// 背景：worker isolate 卡在 FFI 求值里时，宿主只能 `Isolate.kill
  /// (immediate)`——VM 立即把 kill 当 unwind 错误注入该 isolate，栈上压着
  /// quickjs C 帧，JS 继续执行并回调 Dart（hostCall trampoline）时 VM 检查
  /// 到 unwind 进行中 → FATAL「Cannot invoke native callback while unwind
  /// error propagates」整进程 abort（真机 tombstone 三连同栈实锤）。
  /// 正解是先在 C 层置中断旗：quickjs 下个检查点抛 interrupted 异常，栈
  /// 自然退回 Dart，worker 随即可正常处理 destroy 消息，无需强杀。
  ///
  /// [handle] 为 worker 上报的 [interruptHandle]；本函数可在任意 isolate
  /// 调用（只做原子写）。引擎已释放后调用是 use-after-free——调用方必须
  /// 保证 worker 未退出（runner 未 exit）。
  static void requestInterruptAt(int handle, {String? libPath}) {
    if (handle == 0) return;
    final fn = QjsBridge.open(path: libPath).requestInterrupt;
    fn?.call(Pointer<Void>.fromAddress(handle));
  }

  NativeCallable<
          Void Function(Int32, Pointer<Void>, Int32, Pointer<QjsValue>,
              Pointer<QjsValue>)>?
      _hostCallCb;
  NativeCallable<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Pointer<Uint8>>,
              Pointer<Int32>)>?
      _moduleLoadCb;
  NativeCallable<
          Int32 Function(
              Pointer<Utf8>, Pointer<Utf8>, Pointer<Pointer<Utf8>>)>?
      _normalizeCb;

  final _hostFunctions = <int, JsHostFunction>{};
  var _nextHostId = 1;

  /// 打开的 JS 函数引用，dispose 时统一释放。
  final _openFunctionRefs = <JsFunctionRef>{};

  JsModuleLoader? _moduleLoader;
  void Function(String)? _consoleSink;
  var _disposed = false;

  @override
  String get implementationName => 'quickjs-ffi';

  @override
  bool get isDisposed => _disposed;

  /// 工厂入口。注册到 [JsEngine.registerFactory] 使用。
  static JsEngineFactory factory({String? libPath}) =>
      _QuickjsFactory(libPath);

  static QuickjsEngine createWith(JsEngineConfig config, {String? libPath}) =>
      QuickjsEngine._(QjsBridge.open(path: libPath), config);

  // ---------- JsEngine ----------

  @override
  Object? evaluate(String script, {String? fileName}) {
    _checkDisposed();
    return _eval(script, fileName ?? 'script.js', QjsEvalFlags.global);
  }

  @override
  Object? evaluateModule(String script, {String? fileName}) {
    _checkDisposed();
    return _eval(script, fileName ?? 'module.js', QjsEvalFlags.module);
  }

  /// 计算 UTF-8 编码后的字节长度（C 桥按字节读取字符串）。
  static int _utf8Len(String s) => utf8.encode(s).length;

  /// 每次进 FFI 执行 JS 前以当前线程重算 quickjs 栈检查基线（2026-10-15
  /// 真机实锤：百忙无果 dr2 源 home/category 恒报 stack overflow）。
  ///
  /// quickjs 的 stack_top 在 JS_NewRuntime 所在线程记录，Dart isolate 会在
  /// 消息之间迁移 OS 线程——新线程栈地址与旧基线相差任意大，栈检查即误判
  /// 溢出（函数体一行未执行就抛）。此前靠 512MB 许可「赌」地址差小于许可线；
  /// :qjs 进程（headless 引擎 + 多 worker 并存）线程池调度不同，赌输即整源
  /// 恒红。qjs_ultra 早已逐入口刷新（_callRaw/_pumpUntilIdle），本绑定补齐。
  /// 旧 so 无 qjs_update_stack_top 时降级不刷新。
  void _refreshStack() => _bridge.updateStackTop?.call(_rt);

  Object? _eval(String script, String fileName, int flags) {
    final scriptPtr = script.toNativeUtf8();
    final namePtr = fileName.toNativeUtf8();
    final out = _newSlot();
    try {
      _refreshStack();
      final rc = _bridge.eval(
        _ctxPointer,
        scriptPtr,
        _utf8Len(script),
        namePtr,
        flags,
        out,
      );
      if (rc != 0) {
        final message = _takeExceptionMessage();
        throw JsEvalException(message);
      }
      final result = _jsToDart(out);
      _bridge.freeValue(_ctxPointer, out);
      _bridge.freeSlot(out);
      _drainJobs();
      return result;
    } finally {
      malloc
        ..free(scriptPtr)
        ..free(namePtr);
    }
  }

  @override
  Uint8List compileModule(String source, {String? fileName}) {
    _checkDisposed();
    return _compile(source, fileName ?? 'module.js', true);
  }

  Uint8List _compile(String source, String fileName, bool isModule) {
    final srcPtr = source.toNativeUtf8();
    final namePtr = fileName.toNativeUtf8();
    final bufPtr = malloc<Pointer<Uint8>>();
    final lenPtr = malloc<Int32>();
    try {
      _refreshStack();
      final rc = _bridge.compile(
        _ctxPointer,
        srcPtr,
        _utf8Len(source),
        namePtr,
        isModule ? 1 : 0,
        bufPtr,
        lenPtr,
      );
      if (rc != 0) {
        throw JsEvalException(_takeExceptionMessage());
      }
      final bytes = copyNativeBuffer(bufPtr.value, lenPtr.value);
      _bridge.freeBuffer(bufPtr.value.cast());
      return bytes;
    } finally {
      malloc
        ..free(srcPtr)
        ..free(namePtr)
        ..free(bufPtr)
        ..free(lenPtr);
    }
  }

  @override
  Object? executeBytecode(Uint8List bytecode, {String? fileName}) {
    _checkDisposed();
    final buf = malloc<Uint8>(bytecode.length);
    buf.asTypedList(bytecode.length).setAll(0, bytecode);
    final out = _newSlot();
    try {
      _refreshStack();
      final rc = _bridge.evalBytecode(_ctxPointer, buf, bytecode.length, out);
      if (rc != 0) {
        throw JsEvalException(_takeExceptionMessage());
      }
      final result = _jsToDart(out);
      _bridge.freeValue(_ctxPointer, out);
      _bridge.freeSlot(out);
      _drainJobs();
      return result;
    } finally {
      malloc.free(buf);
    }
  }

  @override
  void setModuleLoader(JsModuleLoader? loader) => _moduleLoader = loader;

  @override
  void registerFunction(String name, JsHostFunction fn) {
    _checkDisposed();
    final id = _nextHostId++;
    _hostFunctions[id] = fn;
    final namePtr = name.toNativeUtf8();
    try {
      final rc = _bridge.registerFunction(_ctxPointer, namePtr, id);
      if (rc != 0) {
        _hostFunctions.remove(id);
        throw StateError('注册宿主函数 $name 失败');
      }
    } finally {
      malloc.free(namePtr);
    }
  }

  @override
  Object? registeredFunctionFor(JsHostFunction fn) {
    _checkDisposed();
    final handle = _HostFunctionHandle(_nextHostId++);
    _hostFunctions[handle.id] = fn;
    return handle;
  }

  @override
  void setConsoleSink(void Function(String message)? sink) {
    _consoleSink = sink;
    if (sink == null || _consoleInstalled) return;
    _consoleInstalled = true;
    // 对齐 Java 版 QuickJSContext.setConsole()：引擎内置 console 对象，
    // 无需全量注册各方法，只在其上注册一个 stdout(level, message) 回调，
    // 由内置 console 把各方法（log/info/warn/error/debug...）格式化后转发到 Dart 层。
    final stdoutFn = registeredFunctionFor(
      (args) {
        if (args.length >= 2) {
          final level = args[0]?.toString() ?? 'log';
          final message = args[1]?.toString() ?? '';
          switch (level) {
            case 'info':
              _consoleSink?.call('[info] $message');
            case 'warn':
              _consoleSink?.call('[warn] $message');
            case 'error':
              _consoleSink?.call('[error] $message');
            default: // log / debug 及未知等级一律走 log
              _consoleSink?.call('[log] $message');
          }
        }
        return null;
      },
    );
    final v = _newSlot();
    try {
      _dartToJs(stdoutFn, v);
      final global = _newSlot();
      final consoleObj = _newSlot();
      try {
        _bridge.getGlobal(_ctxPointer, global);
        final namePtr = 'console'.toNativeUtf8();
        final stdoutPtr = 'stdout'.toNativeUtf8();
        try {
          _bridge.getProp(_ctxPointer, global, namePtr, consoleObj);
          _bridge.setProp(_ctxPointer, consoleObj, stdoutPtr, v);
        } finally {
          malloc
            ..free(namePtr)
            ..free(stdoutPtr);
        }
        _bridge.freeValue(_ctxPointer, global);
        _bridge.freeValue(_ctxPointer, consoleObj);
      } finally {
        _bridge
          ..freeSlot(global)
          ..freeSlot(consoleObj);
      }
    } finally {
      _bridge.freeSlot(v);
    }
  }

  bool _consoleInstalled = false;

  @override
  Object? getGlobalProperty(String name) {
    _checkDisposed();
    final global = _newSlot();
    final value = _newSlot();
    try {
      _bridge.getGlobal(_ctxPointer, global);
      final namePtr = name.toNativeUtf8();
      try {
        _bridge.getProp(_ctxPointer, global, namePtr, value);
      } finally {
        malloc.free(namePtr);
      }
      final result = _jsToDart(value);
      _bridge.freeValue(_ctxPointer, value);
      _bridge.freeValue(_ctxPointer, global);
      return result;
    } finally {
      _bridge.freeSlot(value);
      _bridge.freeSlot(global);
    }
  }

  @override
  void setGlobalProperty(String name, Object? value) {
    _checkDisposed();
    final v = _newSlot();
    try {
      _dartToJs(value, v);
      final global = _newSlot();
      _bridge.getGlobal(_ctxPointer, global);
      final namePtr = name.toNativeUtf8();
      try {
        _bridge.setProp(_ctxPointer, global, namePtr, v);
      } finally {
        malloc.free(namePtr);
      }
      _bridge.freeValue(_ctxPointer, global);
      _bridge.freeSlot(global);
    } finally {
      _bridge.freeSlot(v);
    }
  }

  @override
  Object? callFunction(Object? fn, List<Object?> args) {
    _checkDisposed();
    switch (fn) {
      case JsFunctionRef ref:
        return _callSlot(ref.slot, args);
      case String name:
        final target = getGlobalProperty(name);
        if (target is JsFunctionRef) {
          try {
            return _callSlot(target.slot, args);
          } finally {
            target.close();
            _openFunctionRefs.remove(target);
          }
        }
        throw StateError('全局属性 $name 不是函数');
      default:
        throw StateError('callFunction 只接受 JsFunctionRef 或全局函数名');
    }
  }

  Object? _callSlot(Pointer<QjsValue> funcSlot, List<Object?> args) {
    final argv = calloc<QjsValue>(args.isEmpty ? 1 : args.length);
    try {
      for (var i = 0; i < args.length; i++) {
        _dartToJs(args[i], argv + i);
      }
      final out = _newSlot();
      try {
        _refreshStack();
        final rc = _bridge.call(
          _ctxPointer,
          funcSlot,
          nullptr,
          args.length,
          argv,
          out,
        );
        if (rc != 0) {
          throw JsEvalException(_takeExceptionMessage());
        }
        final result = _jsToDart(out);
        _bridge.freeValue(_ctxPointer, out);
        _drainJobs();
        return result;
      } finally {
        _bridge.freeSlot(out);
      }
    } finally {
      for (var i = 0; i < args.length; i++) {
        _bridge.freeValue(_ctxPointer, argv + i);
      }
      malloc.free(argv);
    }
  }

  @override
  Object? parseJson(String json) {
    _checkDisposed();
    final ptr = json.toNativeUtf8();
    final out = _newSlot();
    try {
      final rc = _bridge.parseJson(_ctxPointer, ptr, _utf8Len(json), out);
      if (rc != 0) {
        throw JsEvalException(_takeExceptionMessage());
      }
      final result = _jsToDart(out);
      _bridge.freeValue(_ctxPointer, out);
      return result;
    } finally {
      malloc.free(ptr);
      _bridge.freeSlot(out);
    }
  }

  @override
  String stringify(Object? value) {
    _checkDisposed();
    final slot = _newSlot();
    try {
      _dartToJs(value, slot);
      final outPtr = malloc<Pointer<Utf8>>();
      final lenPtr = malloc<Int32>();
      try {
        final rc = _bridge.stringify(_ctxPointer, slot, outPtr, lenPtr);
        if (rc != 0) {
          throw JsEvalException(_takeExceptionMessage());
        }
        final s = outPtr.value.toDartString();
        _bridge.freeBuffer(outPtr.value.cast());
        return s;
      } finally {
        malloc
          ..free(outPtr)
          ..free(lenPtr);
        _bridge.freeValue(_ctxPointer, slot);
      }
    } finally {
      _bridge.freeSlot(slot);
    }
  }

  @override
  bool executePendingJobs() {
    _checkDisposed();
    for (;;) {
      _refreshStack();
      final rc = _bridge.executePendingJob(_rt);
      if (rc == 0) return true; // 队列已空
      if (rc < 0) return true; // job 内异常：清空待处理状态后视为结束
    }
  }

  /// 排空微任务队列。job 内抛出的 JS 异常不能吞掉，
  /// 否则模块顶层求值失败会表现为"静默不执行"。
  void _drainJobs() {
    for (;;) {
      _refreshStack();
      final rc = _bridge.executePendingJob(_rt);
      if (rc == 0) return;
      if (rc < 0) throw JsEvalException(_takeExceptionMessage());
    }
  }

  @override
  void runGC() {
    _checkDisposed();
    _bridge.runGc(_rt);
  }

  @override
  JsMemoryUsage? getMemoryUsage() {
    _checkDisposed();
    final mallocSize = malloc<Int64>();
    final usedSize = malloc<Int64>();
    try {
      _bridge.memoryUsage(_rt, mallocSize, usedSize);
      return JsMemoryUsage(
        mallocSize: mallocSize.value,
        memoryUsedSize: usedSize.value,
      );
    } finally {
      malloc
        ..free(mallocSize)
        ..free(usedSize);
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final ref in List<JsFunctionRef>.of(_openFunctionRefs)) {
      ref.close();
    }
    _openFunctionRefs.clear();
    _hostFunctions.clear();
    _bridge
      ..clearCallbacks(_ctxPointer) // per-ctx 回调表释放（必须先于 free ctx）
      ..freeContext(_ctxPointer)
      ..freeRuntime(_rt);
    // NativeCallable.close() 必须在引擎线程执行（isolateLocal 约束）——
    // dispose 由 worker isolate 内的 destroy 消息驱动，天然满足
    _hostCallCb?.close();
    _moduleLoadCb?.close();
    _normalizeCb?.close();
    _hostCallCb = null;
    _moduleLoadCb = null;
    _normalizeCb = null;
  }

  // ---------- Dart → JS 回调（bridge.c 触发） ----------

  void _hostCallImpl(
    int id,
    Pointer<Void> ctx,
    int argc,
    Pointer<QjsValue> argv,
    Pointer<QjsValue> ret,
  ) {
    // native callback 内禁止任何 Dart 异常穿透：Dart 异常沿 FFI 栈
    // 传播时，quickjs 不感知并继续执行 JS，再次进入任一 native
    // callback 即 SIGABRT「Cannot invoke native callback while unwind
    // error propagates」（真机多源切换闪退实锤）——最外层兜底封死
    try {
      _hostCallInner(id, argc, argv, ret);
    } catch (e) {
      _writeExceptionSlot(ret);
    }
  }

  void _hostCallInner(
    int id,
    int argc,
    Pointer<QjsValue> argv,
    Pointer<QjsValue> ret,
  ) {
    final fn = _hostFunctions[id];
    if (fn == null) return;
    final args = <Object?>[
      for (var i = 0; i < argc; i++) _jsToDart(argv + i),
    ];
    try {
      final result = fn(args);
      _dartToJs(result, ret);
    } catch (e) {
      // Dart 异常转 JS Error，让 JS 侧可以 try/catch（conformance 覆盖）
      final msgPtr = e.toString().toNativeUtf8();
      try {
        _bridge.throwNativeError(_ctxPointer, msgPtr);
      } finally {
        malloc.free(msgPtr);
      }
      _writeExceptionSlot(ret);
    }
  }

  int _moduleLoadImpl(
    Pointer<Void> ctx,
    Pointer<Utf8> namePtr,
    Pointer<Pointer<Uint8>> outBuf,
    Pointer<Int32> outLen,
  ) {
    // 异常禁止穿透（同 _hostCallImpl 注释）：返回 0 让 quickjs 走
    // 「模块未找到」的常规 JS 异常路径
    try {
      return _moduleLoadInner(namePtr, outBuf, outLen);
    } catch (e) {
      return 0;
    }
  }

  int _moduleLoadInner(
    Pointer<Utf8> namePtr,
    Pointer<Pointer<Uint8>> outBuf,
    Pointer<Int32> outLen,
  ) {
    final loader = _moduleLoader;
    if (loader == null) return 0;
    final name = namePtr.toDartString();
    // 优先 bytecode；否则回退源码文本，交由 C 桥 loader 直接
    // JS_Eval(COMPILE_ONLY)（对齐 Java 版 ModuleLoader 行为，
    // 避免多余的 WriteObject/ReadObject 往返与 loader 内 ResolveModule）。
    final bytes = loader.getModuleBytecode(name);
    if (bytes != null) {
      // C 堆分配（qjs_alloc_buffer）：C 侧 loader trampoline 会 free——
      // Dart malloc 与 DLL 静态 CRT 堆不同源，跨堆 free 在 Windows 上崩
      //（qjs_ultra 同款修复，2026-10-10 PC 首跑实锤：drpy2 源装载即闪退）
      final buf = _allocCrossHeap(bytes.length);
      buf.asTypedList(bytes.length).setAll(0, bytes);
      outBuf.value = buf;
      outLen.value = bytes.length;
      return 1; // bytecode
    }
    final source = loader.getModuleSource(name);
    if (source == null) return 0;
    final srcBytes = utf8.encode(source);
    final buf = _allocCrossHeap(srcBytes.length);
    buf.asTypedList(srcBytes.length).setAll(0, srcBytes);
    outBuf.value = buf;
    outLen.value = srcBytes.length;
    return 2; // 源码文本（len 字节、无 NUL；终结符由 C 侧 trampoline 统一补齐）
  }

  /// 跨 FFI 边界（C 侧 free）缓冲区分配：qjs_alloc_buffer 优先（同堆）；
  /// 旧 so 无该导出（plugin_qjs ≤1.0.1）时回退 malloc——Android bionic
  /// 全进程单堆，跨堆 free 安全（Windows vendored dll 恒有符号不走回退）
  Pointer<Uint8> _allocCrossHeap(int length) =>
      (_bridge.allocBuffer?.call(length) ?? malloc<Uint8>(length).cast())
          .cast<Uint8>();

  int _normalizeImpl(
    Pointer<Utf8> basePtr,
    Pointer<Utf8> namePtr,
    Pointer<Pointer<Utf8>> out,
  ) {
    // 异常禁止穿透（同 _hostCallImpl 注释）
    try {
      return _normalizeInner(basePtr, namePtr, out);
    } catch (e) {
      return 0;
    }
  }

  int _normalizeInner(
    Pointer<Utf8> basePtr,
    Pointer<Utf8> namePtr,
    Pointer<Pointer<Utf8>> out,
  ) {
    final loader = _moduleLoader;
    if (loader == null) return 0;
    final normalized = loader.normalizeName(
      basePtr.toDartString(),
      namePtr.toDartString(),
    );
    final bytes = utf8.encode(normalized);
    // C 堆分配（qjs_alloc_buffer）：C 侧 trampoline 会 free（跨堆 free 会崩）
    final ptr = _allocCrossHeap(bytes.length + 1);
    ptr.asTypedList(bytes.length).setAll(0, bytes);
    ptr[bytes.length] = 0;
    out.value = ptr.cast();
    return 1;
  }

  // ---------- 值编组 ----------

  Pointer<QjsValue> _newSlot() => malloc<QjsValue>();

  /// 进程位宽（Dart FFI 指针宽度）。JSValue 的 C 侧布局随架构不同：
  /// 64 位（JS_PTR64）是 `{u, tag}` 结构体；32 位（JS_NAN_BOXING，quickjs.h
  /// 无 INTPTR_MAX>=INT64_MAX 时启用）压成单个 uint64，编码
  /// `JS_MKVAL(tag,val) = (tag<<32)|val`。本 isolate 生命周期内恒定。
  static final bool _ptr64 = sizeOf<Pointer<Void>>() == 8;

  /// 向槽位写 JS_TAG_EXCEPTION（Dart 异常兜底返回值，C 回调读 *v）。
  /// 32 位必须写 NaN-boxing 编码——裸写低位 0 会被 C 读成 JS_TAG_INT 的 0，
  /// 异常语义静默丢失。
  void _writeExceptionSlot(Pointer<QjsValue> ret) {
    if (_ptr64) {
      ret.ref
        ..u.u64 = 0
        ..tag = QjsTag.exception;
    } else {
      ret.ref.u.u64 = QjsTag.exception << 32;
    }
  }

  /// 读 float64。32 位 NaN-boxing 下 double 带 JS_FLOAT64_TAG_ADDEND 偏移
  /// 存储，必须走 C API 的还原读法；64 位下与裸读 u.d 等价。
  double _readFloat64(Pointer<QjsValue> slot) {
    final out = calloc<Double>();
    try {
      _bridge.getFloat64(slot, out);
      return out.value;
    } finally {
      calloc.free(out);
    }
  }

  Object? _jsToDart(Pointer<QjsValue> slot) {
    switch (_bridge.getTag(slot)) {
      case QjsTag.int_:
        // 与 C 侧 `JS_VALUE_GET_INT(v) = (int)(v).u.uint64` 对齐：u64 是无符号
        // 容器，负数存二补码，**必须做 int32 有符号转换**。直接返回 u64 会把
        // -42 读成 4294967254 —— 源里返回负数（偏移量/坐标/-1 哨兵）会静默
        // 变成巨大正数。2026-09-21 由 qjs_ultra 的真实引擎测试抓到同源缺陷。
        // 位宽双兼容：64 位取 u.int32、32 位 NaN-boxing 的
        // `JS_VALUE_GET_INT(v)=(int)(v)` 都等于低 32 位，toSigned(32) 两侧同式。
        return slot.ref.u.u64.toSigned(32);
      case QjsTag.bool_:
        // 同 int 的低 32 位口径：32 位 NaN-boxing 下 `JS_MKVAL(1,0)` 高 32 位
        // 是 tag（u64 != 0 会把 false 读成 true），取低 32 位才两架构一致。
        return slot.ref.u.u64.toSigned(32) != 0;
      case QjsTag.float64:
        // 32 位 NaN-boxing 的 double 以 `+JS_FLOAT64_TAG_ADDEND` 偏移存储
        // （quickjs.h 的 JS_VALUE_GET_FLOAT64 读时减回），裸读 u.d 是错值——
        // 统一走 C API 的还原读法（64 位下与裸读等价）。
        return _readFloat64(slot);
      case QjsTag.string:
      case QjsTag.stringRope:
        // STRING_ROPE（长字符串拼接的 rope 结构）同样用 JS_ToCStringLen
        // 展开，与普通 string 走同一条读取路径。
        return _readCString(slot);
      case QjsTag.symbol:
      case QjsTag.bigInt:
        // core 契约：Symbol 等未列值转 String，不得静默丢弃。
        // JS_ToCStringLen 对 symbol 产出 description、bigInt 产出十进制文本。
        final s = _readCString(slot);
        // 兜底只在 toCString 失败时触发：打印原始槽位数值供排查。32 位
        // NaN-boxing 高 32 位是 tag，须取低 32 位（64 位保留原指针值）。
        return s ??
            (_ptr64
                ? slot.ref.u.u64.toString()
                : slot.ref.u.u64.toSigned(32).toString());
      case QjsTag.null_:
      case QjsTag.undefined:
        return null;
      case QjsTag.object:
        return _objectToDart(slot);
      default:
        return null;
    }
  }

  String? _readCString(Pointer<QjsValue> slot) {
    final outPtr = malloc<Pointer<Utf8>>();
    final lenPtr = malloc<Int32>();
    try {
      final rc = _bridge.toCString(_ctxPointer, slot, outPtr, lenPtr);
      if (rc != 0) return null;
      // 按 JS_ToCStringLen 回的长度读字节，不用 NUL 截断的 toDartString()：
      // 二进制字符串里含 0x00 时 toDartString 会从 NUL 处截断，请求体就缺
      // 了一截、服务器解不开（FongMi 的 Java 字符串是按长度的，没这问题）。
      final len = lenPtr.value;
      final bytes = outPtr.value.cast<Uint8>().asTypedList(len);
      final s = utf8.decode(bytes, allowMalformed: true);
      _bridge.freeBuffer(outPtr.value.cast());
      return s;
    } finally {
      malloc
        ..free(outPtr)
        ..free(lenPtr);
    }
  }

  Object? _objectToDart(Pointer<QjsValue> slot) {
    // TypedArray / ArrayBuffer？直接回读为 Uint8List。
    // 必须放在数组判定之前（TypedArray 也是 object tag）。
    final bytes = _tryReadBytes(slot);
    if (bytes != null) return bytes;

    // 数组？用引擎内置 JS_IsArray 精确判定（替代 length 属性猜测：
    // 旧方案对 {length: 3} 这类普通对象会误判成数组）。
    if (_bridge.isArray(_ctxPointer, slot) != 0) {
      final lenSlot = _newSlot();
      try {
        final namePtr = 'length'.toNativeUtf8();
        try {
          _bridge.getProp(_ctxPointer, slot, namePtr, lenSlot);
        } finally {
          malloc.free(namePtr);
        }
        // 经完整分派读取（int32 形态两架构同取低 32 位；极端 float64 形态
        // 也走 NaN-boxing 还原路径）
        final nv = _jsToDart(lenSlot);
        final n = nv is num ? nv.toInt() : 0;
        final list = <Object?>[];
        for (var i = 0; i < n; i++) {
          final item = _newSlot();
          try {
            _bridge.getPropU32(_ctxPointer, slot, i, item);
            list.add(_jsToDart(item));
          } finally {
            _bridge.freeValue(_ctxPointer, item);
            _bridge.freeSlot(item);
          }
        }
        return list;
      } finally {
        _bridge.freeValue(_ctxPointer, lenSlot);
        _bridge.freeSlot(lenSlot);
      }
    }

    // 函数？
    if (_bridge.isFunction(_ctxPointer, slot) != 0) {
      final refSlot = _newSlot();
      _bridge.dupValue(_ctxPointer, slot);
      _bridge.valueMove(refSlot, slot);
      final ref = JsFunctionRef._(this, refSlot);
      _openFunctionRefs.add(ref);
      return ref;
    }

    // 普通对象 → Map。
    // 属性名枚举用 bridge 的 qjs_own_property_names（JS_GetOwnPropertyNames，
    // 仅枚举可枚举 string key），替代早期「临时挂全局 + evaluate」的 hack。
    final names = _ownPropertyNames(slot);
    if (names == null) return null;

    final map = <String, Object?>{};
    for (final name in names) {
      final value = _newSlot();
      try {
        final namePtr = name.toNativeUtf8();
        try {
          _bridge.getProp(_ctxPointer, slot, namePtr, value);
        } finally {
          malloc.free(namePtr);
        }
        map[name] = _jsToDart(value);
      } finally {
        _bridge.freeValue(_ctxPointer, value);
        _bridge.freeSlot(value);
      }
    }
    return map;
  }

  /// 尝试把 JS 值读成 Uint8List（Uint8Array / ArrayBuffer）。
  /// 非二进制值返回 null。成功时字节是 C 侧 malloc 的副本，
  /// 拷贝进 Dart 后 C 缓冲立即释放。
  Uint8List? _tryReadBytes(Pointer<QjsValue> slot) {
    final outPtr = malloc<Pointer<Uint8>>();
    final lenPtr = malloc<Int32>();
    try {
      final rc = _bridge.getBytes(_ctxPointer, slot, outPtr, lenPtr);
      if (rc != 0) return null;
      final len = lenPtr.value;
      final bytes = Uint8List(len);
      bytes.setAll(0, outPtr.value.asTypedList(len));
      _bridge.freeBuffer(outPtr.value.cast());
      return bytes;
    } finally {
      malloc
        ..free(outPtr)
        ..free(lenPtr);
    }
  }

  /// 枚举对象自身可枚举 string 属性名，失败（含异常挂起）返回 null。
  List<String>? _ownPropertyNames(Pointer<QjsValue> slot) {
    final namesPtr = malloc<Pointer<Pointer<Utf8>>>();
    final countPtr = malloc<Uint32>();
    try {
      final rc = _bridge.ownPropertyNames(_ctxPointer, slot, namesPtr, countPtr);
      if (rc != 0) return null;
      final count = countPtr.value;
      final list = <String>[];
      for (var i = 0; i < count; i++) {
        final p = namesPtr.value[i];
        if (p != nullptr) list.add(p.toDartString());
      }
      _bridge.freeBuffer(namesPtr.value.cast());
      return list;
    } finally {
      malloc
        ..free(namesPtr)
        ..free(countPtr);
    }
  }

  void _dartToJs(Object? value, Pointer<QjsValue> out) {
    switch (value) {
      case null:
        _bridge.makeUndefined(out);
      case bool b:
        _bridge.makeBool(_ctxPointer, out, b ? 1 : 0);
      case int i:
        if (i >= -2147483648 && i <= 2147483647) {
          _bridge.makeInt32(_ctxPointer, out, i);
        } else {
          _bridge.makeFloat64(_ctxPointer, out, i.toDouble());
        }
      case double d:
        _bridge.makeFloat64(_ctxPointer, out, d);
      case String s:
        final ptr = s.toNativeUtf8();
        try {
          _bridge.newString(_ctxPointer, ptr, _utf8Len(s), out);
        } finally {
          malloc.free(ptr);
        }
      case _HostFunctionHandle handle:
        _bridge.newHostFunction(_ctxPointer, handle.id, out);
      case JsFunctionRef ref:
        _bridge.dupValue(_ctxPointer, ref.slot);
        _bridge.valueMove(out, ref.slot);
      case Map m:
        _bridge.newObject(_ctxPointer, out);
        m.forEach((k, v) {
          final child = _newSlot();
          try {
            _dartToJs(v, child);
            final keyPtr = k.toString().toNativeUtf8();
            try {
              _bridge.setProp(_ctxPointer, out, keyPtr, child);
            } finally {
              malloc.free(keyPtr);
            }
          } finally {
            _bridge.freeSlot(child);
          }
        });
      case Uint8List bytes:
        // core 契约：Uint8List 映射为 JS TypedArray（非 JS Array of int）。
        // 必须放在 List 之前（Uint8List 是 List<int> 的子类型）。
        if (bytes.isEmpty) {
          _bridge.newUint8Array(_ctxPointer, nullptr, 0, out);
        } else {
          final dataPtr = malloc<Uint8>(bytes.length);
          try {
            dataPtr.asTypedList(bytes.length).setAll(0, bytes);
            _bridge.newUint8Array(_ctxPointer, dataPtr, bytes.length, out);
          } finally {
            malloc.free(dataPtr);
          }
        }
      case List l:
        _bridge.newArray(_ctxPointer, out);
        for (var i = 0; i < l.length; i++) {
          final child = _newSlot();
          try {
            _dartToJs(l[i], child);
            _bridge.setPropU32(_ctxPointer, out, i, child);
          } finally {
            _bridge.freeSlot(child);
          }
        }
      default:
        _bridge.makeUndefined(out);
    }
  }

  String _takeExceptionMessage() {
    final exc = _newSlot();
    try {
      _bridge.getException(_ctxPointer, exc);
      final direct = _readCString(exc);
      if (direct != null) return direct;
      // JS_ToCString 对部分异常（挂起嵌套等）失败——按名取 message/stack
      // 字段兜底，避免真实错误被 'JS exception' 兜底文本吞掉（真机排障
      // 实锤：category 失败只剩无信息兜底文本）
      final msgSlot = _newSlot();
      try {
        for (final field in const ['message', 'stack']) {
          final namePtr = field.toNativeUtf8();
          try {
            _bridge.getProp(_ctxPointer, exc, namePtr, msgSlot);
          } finally {
            malloc.free(namePtr);
          }
          final v = _readCString(msgSlot);
          if (v != null && v.isNotEmpty) return '$field: $v';
        }
      } finally {
        _bridge.freeValue(_ctxPointer, msgSlot);
      }
      return 'JS exception';
    } finally {
      _bridge.freeValue(_ctxPointer, exc);
      _bridge.freeSlot(exc);
    }
  }

  void _checkDisposed() {
    if (_disposed) throw StateError('QuickjsEngine 已 dispose');
  }
}

class _QuickjsFactory implements JsEngineFactory {
  _QuickjsFactory(this.libPath);
  final String? libPath;

  @override
  String get name => 'quickjs-ffi';

  @override
  JsEngine create(JsEngineConfig config) =>
      QuickjsEngine.createWith(config, libPath: libPath);
}

/// evaluate / compile 失败时抛出，message 为 JS 异常文本。
class JsEvalException implements Exception {
  JsEvalException(this.message);
  final String message;

  @override
  String toString() => 'JsEvalException: $message';
}
