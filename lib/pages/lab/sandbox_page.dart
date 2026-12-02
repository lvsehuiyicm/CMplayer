import 'dart:async' show unawaited;

import 'package:ds_player/common/widgets/app_sheet.dart' show sheetScrollBody;
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/common/widgets/spin_loading_view.dart';
import 'package:ds_player/services/binary_plugin/binary_plugin_model.dart'
    show BinaryPluginStatus, splitArgs;
import 'package:ds_player/services/binary_plugin/service_manager.dart';
import 'package:ds_player/services/binary_plugin/service_model.dart'
    show ServiceConfig;
import 'package:ds_player/services/sandbox/sandbox_model.dart'
    show
        SandboxAptMirror,
        SandboxCatalog,
        SandboxEnvMeta,
        SandboxImage,
        SandboxMirror,
        isSandboxService,
        kSandboxPrompt,
        parseSandboxLaunchCommand;
import 'package:ds_player/services/sandbox/sandbox_service.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

/// 实验室·Linux 沙盒（PRoot）管理页：环境安装 / 快速命令 / 沙盒服务。
/// Android 专用（桌面有真环境）。UiActions id：sandbox.* 前缀。
class SandboxPage extends StatefulWidget {
  const SandboxPage({super.key});

  @override
  State<SandboxPage> createState() => _SandboxPageState();
}

class _SandboxPageState extends State<SandboxPage> {
  SandboxEnvMeta? _meta;
  String? _prootBinDir;
  bool _installing = false;
  String _phase = '';
  double? _progress;
  String? _installError;

  /// 一键装运行环境（三件套）在途状态与最近输出行（进度回显）
  bool _runtimeBusy = false;
  String _runtimePhase = '';

  /// 运行环境探测结果（python/node/php → x.y 版本；null 值=未装；
  /// null 整表=未检测——标题行 tag 展示）
  Map<String, String?>? _runtimes;

  final _cmdCtrl = TextEditingController();

  /// 沙盒服务表单的备注聚焦节点（2026-10-17）：页面级持有、随 State 销毁
  /// ——原「每次开表单新建 + sheet whenComplete 里 dispose」在键盘/IME
  /// 收起时序下 dispose 竞态面大（真机红屏排查发现，`_dependents` 断言
  /// 与焦点节点早释疑相关），生命周期上移彻底去竞态
  final _svcDescFocus = FocusNode();
  bool _running = false;
  final _output = <_OutLine>[];

  /// 长驻终端会话（行协议）：null = 未启动。会话内 cd/环境/已装软件
  /// 全部保持，输入行连续喂命令
  SandboxSession? _session;
  bool get _inSession => _session != null && !_session!.isClosed;

  @override
  void initState() {
    super.initState();
    UiActions.bindScope('sandbox', {
      'sandbox.install.alpine': () => _install(SandboxCatalog.alpine),
      'sandbox.install.ubuntu': () => _install(SandboxCatalog.ubuntu),
      'sandbox.session.start': _startSession,
      'sandbox.session.stop': _stopSession,
      'sandbox.send': _sendCommand,
      'sandbox.demo.create': _createDemoService,
      'sandbox.runtimes.install': _installRuntimesFlow,
      'sandbox.mirrors.pick': _pickAptMirrorFlow,
      'sandbox.mirrors.repair': _pickAptMirrorFlow, // 旧 id 兼容（同一入口）
    });
    _refresh();
  }

  @override
  void dispose() {
    UiActions.unbindOwner('sandbox');
    UiActions.unbindOwner('sandbox.svc');
    _session?.close();
    SandboxService.stopCurrent();
    _cmdCtrl.dispose();
    _svcDescFocus.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    final meta = await SandboxService.meta();
    final bin = await SandboxService.prootBinDir();
    if (!mounted) return;
    setState(() {
      _meta = meta;
      _prootBinDir = bin;
    });
    // 装好环境后异步探测三件套版本（不阻塞页面；失败静默灰标）
    if (meta != null) unawaited(_probeRuntimes());
  }

  /// 探测运行环境三件套（单次 proot ~1s；装完三件套/进页面时刷新 tag）
  Future<void> _probeRuntimes() async {
    try {
      final r = await SandboxService.probeRuntimes();
      if (mounted) setState(() => _runtimes = r);
    } catch (_) {}
  }

  /// 运行环境 tag（有版本=主题色底；未装=灰底灰字「—」）
  Widget _runtimeTag(ColorScheme cs, String name, String? ver) {
    final ok = ver != null;
    return Container(
      margin: const EdgeInsets.only(left: 6),
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: ok
            ? cs.primaryContainer.withValues(alpha: 0.5)
            : cs.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        ok ? '$name $ver' : '$name —',
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w500,
          color: ok ? cs.primary : cs.outline,
        ),
      ),
    );
  }

  // ============ 环境 ============

  /// 镜像源选择（2026-10-17 用户拍板：直连海外官方源不挂梯 403）。
  /// 返回 null = 取消；「自动」= 国内源依次回退（免用户判断）
  Future<List<SandboxMirror>?> _pickMirrors(SandboxImage image) {
    return showModalBottomSheet<List<SandboxMirror>>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 2),
              child: Text('下载镜像源 · ${image.label}',
                  style: const TextStyle(
                      fontSize: 15, fontWeight: FontWeight.w600)),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                '海外官方源直连多数网络会 403/超时，推荐自动（国内镜像优先）',
                style: TextStyle(
                    fontSize: 11,
                    color: Theme.of(sheetContext).colorScheme.outline),
              ),
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.auto_awesome, size: 20),
              title: const Text('自动（华为 → 清华 → 官方，推荐）'),
              onTap: () => Navigator.of(sheetContext).pop(const [
                SandboxMirror.huawei,
                SandboxMirror.tuna,
                SandboxMirror.official,
              ]),
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.school_outlined, size: 20),
              title: const Text('仅清华源'),
              onTap: () => Navigator.of(sheetContext)
                  .pop(const [SandboxMirror.tuna]),
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.cloud_outlined, size: 20),
              title: const Text('仅华为源'),
              onTap: () => Navigator.of(sheetContext)
                  .pop(const [SandboxMirror.huawei]),
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.public, size: 20),
              title: const Text('仅官方源（需自备网络环境）'),
              onTap: () => Navigator.of(sheetContext)
                  .pop(const [SandboxMirror.official]),
            ),
            const SizedBox(height: 6),
          ],
        ),
      ),
    );
  }

  Future<void> _install(SandboxImage image) async {
    if (_installing) return;
    final bin = await SandboxService.prootBinDir();
    if (bin == null) {
      SmartDialog.showToast('请先安装「Linux 沙盒运行时（PRoot）」插件');
      return;
    }
    final mirrors = await _pickMirrors(image);
    if (mirrors == null) return;
    final ok = await _confirm(
      '安装 ${image.label}',
      image.distro == 'alpine'
          ? '约 3.5MB 下载（解压后 ~10MB），musl 体系，apk 装服务最省流量，'
              '推荐大多数场景。继续？'
          : '约 30MB 下载（解压后 ~250MB），glibc 全家桶，apt 生态最全。'
              '继续？',
    );
    if (ok != true) return;
    setState(() {
      _installing = true;
      _installError = null;
      _phase = '准备';
      _progress = null;
    });
    Object? lastErr;
    for (final m in mirrors) {
      try {
        if (mirrors.length > 1) {
          setState(() {
            _phase = '准备（镜像源 ${_mirrorName(m)}'
                '${mirrors.indexOf(m) > 0 ? ' 回退重试' : ''}）';
          });
        }
        await SandboxService.install(
          image,
          m,
          onProgress: (phase, p) {
            if (!mounted) return;
            setState(() {
              _phase = mirrors.length > 1
                  ? '$phase（${_mirrorName(m)}）'
                  : phase;
              _progress = p;
            });
          },
        );
        lastErr = null;
        break;
      } catch (e) {
        lastErr = e;
        debugPrint('[sandbox] install via ${m.name} failed: $e');
      }
    }
    if (lastErr != null) {
      if (mounted) {
        setState(() => _installError = '$lastErr');
      }
    } else {
      await _refresh();
    }
    if (mounted) setState(() => _installing = false);
  }

  String _mirrorName(SandboxMirror m) => switch (m) {
        SandboxMirror.official => '官方',
        SandboxMirror.tuna => '清华',
        SandboxMirror.huawei => '华为',
      };

  Future<void> _uninstall() async {
    final ok = await _confirm(
        '卸载沙盒环境', '删除整个 Linux 环境与已装的服务软件（不影响已注册的沙盒服务条目）。继续？');
    if (ok != true) return;
    try {
      await SandboxService.uninstall();
      await _refresh();
      SmartDialog.showToast('已卸载');
    } catch (e) {
      SmartDialog.showToast('卸载失败：$e');
    }
  }

  /// 一键装运行环境（Python/PHP/Node 三件套，2026-10-17 用户拍板）：
  /// 二次确认（标注体积/耗时）→ 沙盒内「先换国内源再装包」流式回传
  /// （节流 400ms 刷新最后一行）→ 结果 toast；执行中是独立进程，退出
  /// 页面/切走不影响安装，可「停止」杀树
  Future<void> _installRuntimesFlow() async {
    final ok = await _confirm(
      '装运行环境（Python / Node.js / PHP）',
      '将在线下载安装三套运行环境（Alpine 约 60MB，Ubuntu 约 300MB），'
      '自动使用国内镜像源加速，耗时约 1-5 分钟。装好后可在沙盒内直接使用 '
      'python / node / php（也可注册为常驻服务）。继续？',
    );
    debugPrint('[DSDEBUG] runtimes.install confirm=$ok');
    if (ok != true) return;
    setState(() {
      _runtimeBusy = true;
      _runtimePhase = '准备…';
    });
    var lastPush = 0;
    try {
      await SandboxService.installRuntimes(onLine: (line) {
        // 全量行进 logcat（排障取证；UI 行节流 400ms）
        debugPrint('[DSDEBUG] runtime: $line');
        final now = DateTime.now().millisecondsSinceEpoch;
        if (now - lastPush < 400) return; // 节流：避免高频 setState
        lastPush = now;
        if (mounted) setState(() => _runtimePhase = line);
      });
      if (mounted) {
        setState(() {
          _runtimeBusy = false;
          _runtimePhase = '';
        });
        SmartDialog.showToast('运行环境已就绪：python / node / php 可直接使用');
        unawaited(_probeRuntimes()); // 立即回显 tag（免用户再点确认）
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _runtimeBusy = false;
          _runtimePhase = '';
        });
        SmartDialog.showToast('安装失败：$e');
      }
    }
  }

  /// 切换沙盒内软件包源（2026-10-17 用户拍板：内部源不再定死清华）：
  /// 弹四站单选（当前生效项标记）→ 选中即写偏好并重写 rootfs 源文件。
  /// 「一键装运行环境」的换源步骤同样读该偏好。
  Future<void> _pickAptMirrorFlow() async {
    if (_meta == null) {
      SmartDialog.showToast('请先安装沙盒环境');
      return;
    }
    final current = SandboxAptMirror.fromName(Pref.sandboxAptMirror);
    final picked = await showModalBottomSheet<SandboxAptMirror>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 2),
              child: Text(
                  '沙盒软件源 · ${SandboxCatalog.byId(_meta!.imageId).label}',
                  style: const TextStyle(
                      fontSize: 15, fontWeight: FontWeight.w600)),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                '重写沙盒内 apk/apt 源文件（装包走该源，「一键装运行环境」亦用）；'
                '选中即生效并记住',
                style: TextStyle(
                    fontSize: 11,
                    color: Theme.of(sheetContext).colorScheme.outline),
              ),
            ),
            for (final m in SandboxAptMirror.values)
              ListTile(
                dense: true,
                leading: Icon(
                    m == current
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked,
                    size: 20,
                    color: m == current
                        ? Theme.of(sheetContext).colorScheme.primary
                        : null),
                title: Text('${m.label}（${m.host}）'),
                onTap: () => Navigator.of(sheetContext).pop(m),
              ),
            const SizedBox(height: 6),
          ],
        ),
      ),
    );
    if (picked == null || picked == current) return;
    try {
      await SandboxService.applyDomesticMirrors(mirror: picked);
      Pref.sandboxAptMirror = picked.name;
      SmartDialog.showToast('沙盒软件源已切换：${picked.label}');
    } catch (e) {
      SmartDialog.showToast('切换失败：$e');
    }
  }

  // ============ 终端会话 ============

  Future<void> _startSession() async {
    if (_inSession || _running) return;
    if (_meta == null) {
      SmartDialog.showToast('请先安装沙盒环境');
      return;
    }
    setState(() => _running = true);
    try {
      final s = await SandboxService.startSession(
        onLine: (line, isErr) {
          if (!mounted) return;
          setState(() => _output.add(_OutLine(line, isErr)));
        },
      );
      if (s == null) {
        SmartDialog.showToast('proot 插件未安装或环境未就绪');
        return;
      }
      _session = s;
      if (mounted) {
        setState(() => _output.add(const _OutLine(
            '（终端已启动：连续输入命令，cd/环境变量/已装软件全程保持；'
            'exit 或结束按钮退出）', false)));
      }
    } catch (e) {
      SmartDialog.showToast('终端启动失败：$e');
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  void _stopSession() {
    final s = _session;
    if (s == null || s.isClosed) {
      SmartDialog.showToast('终端未在运行');
      return;
    }
    s.close();
    if (mounted) {
      setState(() => _output.add(const _OutLine('（会话已结束）', false)));
    }
  }

  /// 会话内发一条命令（回显由 sh prompt 分隔；无 PTY 无作业控制）
  void _sendCommand() {
    final cmd = _cmdCtrl.text.trim();
    if (cmd.isEmpty) return;
    if (!_inSession) {
      SmartDialog.showToast('请先启动终端');
      return;
    }
    setState(() {
      _output.add(_OutLine('$kSandboxPrompt$cmd', false));
    });
    _session!.write(cmd);
    _cmdCtrl.clear();
    if (cmd == 'exit') {
      // sh 退出后会话自然结束（onLine 收到退出提示）
      Future.delayed(const Duration(milliseconds: 600), () {
        if (mounted) setState(() {});
      });
    }
  }

  // ============ 服务 ============

  static const _demoServiceName = '沙盒示例·httpd';

  /// 一键创建示例服务：沙盒内建 busybox httpd 静态站 → 注册 ServiceConfig
  /// → 直接拉起。用户可在服务页看到完整配置形态，照抄改自己的服务。
  /// 发行版分派：Alpine 用 `apk add busybox-extras` + 独立 `httpd` 命令；
  /// Ubuntu 用 `apt install busybox` + `busybox httpd` applet（两发行版的
  /// httpd 提供形态不同，真机各自实锤——Alpine 主 busybox 无 httpd applet、
  /// Ubuntu 无 busybox-extras 包）
  Future<void> _createDemoService() async {
    if (_meta == null) {
      SmartDialog.showToast('请先安装沙盒环境');
      return;
    }
    await ServiceManager.ensureLoaded();
    final existing = ServiceManager.byName(_demoServiceName);
    // 已存在先确认再覆盖：重建会重装沙盒内依赖并重启服务（Ubuntu 首次
    // apt 拉索引较慢），用户应可取消避免干等
    if (existing != null) {
      final ok = await _confirm(
        '覆盖示例服务',
        '示例服务「$_demoServiceName」已存在（端口 '
        '${existing.healthPort ?? '未配'}）。重新创建会重装沙盒内依赖并'
        '重启服务，可能需要等待。是否覆盖？',
        confirmText: '覆盖',
      );
      if (ok != true) return;
    }
    final isUbuntu = _meta!.distro == 'ubuntu';
    SmartDialog.showLoading(
        builder: (_) => const SpinLoadingView('正在创建示例服务…'));
    try {
      // ① 装 httpd 载体 + 建站点（一次装齐：首次 apt update 拉索引较久）
      final install = isUbuntu
          ? 'apt-get update -qq >/dev/null 2>&1; '
              'apt-get install -y -qq busybox >/dev/null 2>&1; '
          : 'apk add --no-cache busybox-extras >/dev/null 2>&1; ';
      final checkHttpd = isUbuntu
          ? 'busybox httpd --help >/dev/null 2>&1 && echo SETUP_OK || echo SETUP_NO_HTTPD'
          : 'which httpd >/dev/null 2>&1 && echo SETUP_OK || echo SETUP_NO_HTTPD';
      final setup = '$install'
          "mkdir -p /root/www && cat > /root/www/index.html <<'EOF'\n"
          '<!DOCTYPE html><html><head><meta charset="utf-8">'
          '<meta name="viewport" content="width=device-width,initial-scale=1">'
          '<title>DsPlayer 沙盒示例</title></head>'
          "<body style=\"font-family:sans-serif;background:#1e1f24;color:#eee;"
          'padding:40px;line-height:1.6">'
          '<h1>🐧 DsPlayer Linux 沙盒示例服务</h1>'
          '<p>本页由 busybox httpd 提供，运行在你手机上的 Ubuntu / Alpine'
          ' Linux 里（PRoot 沙盒）。</p>'
          '<p id="t"></p>'
          "<script>t.textContent='页面生成于 '+new Date().toLocaleString()"
          "+'；服务端口 18080'</script>"
          '</body></html>\nEOF\n'
          '$checkHttpd';
      final buf = <String>[];
      final code = await SandboxService.runCommand(
        setup,
        onLine: (line, _) => buf.add(line),
        timeout: const Duration(seconds: 120),
      );
      if (code != 0 || !buf.contains('SETUP_OK')) {
        SmartDialog.dismiss(status: SmartStatus.loading);
        final noHttpd = buf.contains('SETUP_NO_HTTPD');
        SmartDialog.showToast(noHttpd
            ? (isUbuntu
                ? '安装 busybox 失败（apt 需联网且首次拉索引较慢），请检查网络后重试'
                : '安装 busybox-extras 失败（需联网），请检查网络后重试')
            : '站点初始化失败（exit $code）');
        return;
      }
      // ② 注册服务（-f 前台常驻 + TCP 探活；启动命令按发行版分派）
      final (params, env, workDir) = await SandboxService.buildServiceLaunch(
        isUbuntu
            ? ['busybox', 'httpd', '-f', '-p', '18080', '-h', '/root/www']
            : ['httpd', '-f', '-p', '18080', '-h', '/root/www'],
      );
      final c = ServiceConfig(
        id: existing?.id ?? 'svc-new',
        name: _demoServiceName,
        executable: '__plugin:proot__/bin/${SandboxCatalog.execName}',
        params: params,
        workDir: workDir,
        env: env,
        pidFile: '__filesDir__/services/$_demoServiceName.pid',
        healthType: 'tcp',
        healthPort: 18080,
        desc: '沙盒示例服务（busybox httpd · '
            '${_meta!.distro == 'ubuntu' ? 'Ubuntu' : 'Alpine'}）：可作为模板复制修改',
      );
      final finalC = existing == null ? c.withNewIdentity() : c;
      if (existing == null) {
        ServiceManager.add(finalC);
      } else {
        ServiceManager.update(finalC);
      }
      // ③ 直接拉起（立即见效；旧实例若在先停）
      if (existing != null) {
        await ServiceManager.stop(finalC.id);
      }
      await ServiceManager.start(finalC.id);
      SmartDialog.dismiss(status: SmartStatus.loading);
      await SmartDialog.showToast(
          '示例服务已创建并启动：127.0.0.1:18080（服务页可管理/打开 Web）');
      if (mounted) setState(() {});
    } catch (e) {
      SmartDialog.dismiss(status: SmartStatus.loading);
      SmartDialog.showToast('创建失败：$e');
    }
  }

  Future<void> _showAddServiceSheet() async {
    if (_meta == null) {
      SmartDialog.showToast('请先安装沙盒环境');
      return;
    }
    final saved = await _showServiceForm();
    if (saved == true) {
      await SmartDialog.showToast('已添加，到「服务」页启动');
      setState(() {});
    }
  }

  /// 沙盒服务编辑流（列表项超链接入口，2026-10-17 用户拍板）：点服务名 →
  /// 弹出同款表单（预填当前值）→ 保存走 ServiceManager.update 原位更新，
  /// 服务列表同步（同一存储）。原运行中的服务保存后自动重启让新
  /// 参数立即生效（重启失败仅提示，配置已落库）。
  Future<void> _editServiceFlow(ServiceConfig c) async {
    final wasRunning =
        ServiceManager.statusOf(c.id) == BinaryPluginStatus.running;
    final saved = await _showServiceForm(existing: c);
    if (saved != true) return;
    if (wasRunning) {
      try {
        await ServiceManager.stop(c.id);
        await ServiceManager.start(c.id, userInitiated: true);
        SmartDialog.showToast('已更新并重启（服务已同步）');
      } catch (e) {
        SmartDialog.showToast('已更新；重启失败：$e');
      }
    } else {
      SmartDialog.showToast('已更新（服务已同步）');
    }
    if (mounted) setState(() {});
  }

  /// 沙盒服务表单（name / command / port / desc）——params·env·workDir
  /// 由 buildServiceLaunch 生成，用户只填沙盒内命令本体。
  /// [existing] 非空 = 编辑模式：预填当前值（命令经 parseSandboxLaunchCommand
  /// 从 params 反解；不可解析时降级空填提示重输）、保存走 update 并保留
  /// id/pidFile/autoStart/keepAlive 等生命周期字段。
  Future<bool?> _showServiceForm({ServiceConfig? existing}) {
    final isEdit = existing != null;
    final parsedCmd =
        existing == null ? null : parseSandboxLaunchCommand(existing.params);
    final nameCtl = TextEditingController(text: existing?.name ?? '');
    final cmdCtl = TextEditingController(
        text: parsedCmd == null ? '' : parsedCmd.join(' '));
    final portCtl = TextEditingController(
        text: existing?.healthPort?.toString() ?? '');
    final descCtl = TextEditingController(text: existing?.desc ?? '');
    final formKey = GlobalKey<FormState>();
    // 保存逻辑提取（按钮与自动化 id 共用；sheet 关闭后 formKey.currentState
    // 为 null 自然短路，unbindOwner 一帧延迟的竞态安全）
    Future<void> submit() async {
      final state = formKey.currentState;
      if (state == null || !state.validate()) return;
      final name = nameCtl.text.trim();
      final tokens = splitArgs(cmdCtl.text.trim());
      if (tokens.isEmpty) {
        SmartDialog.showToast('命令为空');
        return;
      }
      final port = int.tryParse(portCtl.text.trim());
      try {
        final (params, env, workDir) =
            await SandboxService.buildServiceLaunch(tokens);
        final c = ServiceConfig(
          id: existing?.id ?? 'svc-new',
          name: name,
          executable: '__plugin:proot__/bin/${SandboxCatalog.execName}',
          params: params,
          workDir: workDir,
          env: env,
          // 编辑保留原 pidFile（改名不换生命周期锚点）与自启/保活等配置项；
          // 添加走新身份
          pidFile: existing?.pidFile ?? '__filesDir__/services/$name.pid',
          autoStart: existing?.autoStart ?? false,
          keepAlive: existing?.keepAlive ?? false,
          healthPath: existing?.healthPath ?? '/',
          healthType: port != null && port > 0 ? 'tcp' : null,
          healthPort: port,
          desc: descCtl.text.trim().isEmpty
              ? '沙盒服务（${SandboxImage.distroName(_meta?.distro ?? '')} ${_meta?.version ?? ''}）'.trim()
              : descCtl.text.trim(),
        );
        await ServiceManager.ensureLoaded();
        if (existing == null) {
          ServiceManager.add(c.withNewIdentity());
        } else {
          ServiceManager.update(c);
        }
      } catch (e) {
        SmartDialog.showToast('$e');
        return;
      }
      if (mounted) Navigator.of(context).pop(true);
    }

    // 自动化语义 id（真机禁坐标盲点）：desc 聚焦 + 保存触发
    UiActions.bindScope('sandboxform', {
      'sandboxform.desc': _svcDescFocus.requestFocus,
      'sandboxform.save': submit,
    });
    return showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => Padding(
        padding: EdgeInsets.only(
          left: 16,
          right: 16,
          top: 16,
          bottom: MediaQuery.of(sheetContext).viewInsets.bottom + 16,
        ),
        // 键盘弹起/矮视口时限高滚动（2026-10-17）：原裸 Column 在键盘
        // viewInsets padding 撑高时 RenderFlex 溢出（真机红屏日志实锤
        // OVERFLOWING），滚动化后内容超出即滚动不再溢出
        child: sheetScrollBody(
          sheetContext,
          Form(
            key: formKey,
            child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(isEdit ? '编辑沙盒服务' : '添加沙盒服务',
                  style: const TextStyle(
                      fontSize: 15.5, fontWeight: FontWeight.w600)),
              const SizedBox(height: 4),
              Text(
                isEdit
                    ? (parsedCmd == null
                        ? '未能从现有配置解析出命令（可能为手工添加），请重新填写完整命令；保存后同步到服务列表'
                        : '保存后同步到服务列表；服务运行中时会自动重启')
                    : '命令在沙盒内执行（先在快速命令里装好依赖），如 '
                        '「node /srv/app.js --port 5757」',
                style: TextStyle(
                    fontSize: 11, color: Theme.of(sheetContext).colorScheme.outline),
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: nameCtl,
                decoration: const InputDecoration(
                    labelText: '服务名称', isDense: true, border: OutlineInputBorder()),
                validator: (v) =>
                    (v ?? '').trim().isEmpty ? '必填' : null,
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: cmdCtl,
                maxLines: 2,
                decoration: const InputDecoration(
                    labelText: '启动命令（沙盒内）',
                    hintText: 'node /srv/app.js --port 5757',
                    isDense: true,
                    border: OutlineInputBorder()),
                validator: (v) =>
                    (v ?? '').trim().isEmpty ? '必填' : null,
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: portCtl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                    labelText: '端口（选填，用于探活与打开 Web）',
                    isDense: true,
                    border: OutlineInputBorder()),
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: descCtl,
                focusNode: _svcDescFocus,
                decoration: const InputDecoration(
                    labelText: '备注（选填）', isDense: true, border: OutlineInputBorder()),
              ),
              const SizedBox(height: 14),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(sheetContext).pop(false),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: submit,
                    child: Text(isEdit ? '保存' : '添加'),
                  ),
                ],
              ),
            ],
            ),
          ),
        ),
      ),
    ).whenComplete(() {
      // 焦点节点为页面级持有（见 _svcDescFocus 注释），此处只解绑 id
      UiActions.unbindOwner('sandboxform');
    });
  }

  // ============ UI ============

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 底部垫系统导航栏 inset（三大金刚虚拟键机型，2026-10-17 全仓排查）
    final safeBottom = MediaQuery.paddingOf(context).bottom;
    return Scaffold(
      appBar: AppBar(title: const Text('Linux 沙盒')),
      body: ListView(
        padding: EdgeInsets.fromLTRB(12, 12, 12, 24 + safeBottom),
        children: [
          if (_prootBinDir == null) ...[
            _runtimeMissingCard(cs),
            const SizedBox(height: 8),
          ],
          _envCard(context, cs),
          const SizedBox(height: 8),
          _commandCard(context, cs),
          const SizedBox(height: 8),
          _serviceCard(context, cs),
        ],
      ),
    );
  }

  Widget _card(ColorScheme cs, {required Widget child}) => Container(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: BorderRadius.circular(12),
          border: AppColors.cardBorder,
        ),
        child: child,
      );

  Widget _title(IconData icon, String text, ColorScheme cs) => Row(children: [
        Icon(icon, size: 20, color: cs.primary),
        const SizedBox(width: 8),
        Text(text,
            style:
                const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600)),
      ]);

  /// proot 运行时未装：仅提示（Stage 5e 起无插件中心安装入口）
  Widget _runtimeMissingCard(ColorScheme cs) => _card(
        cs,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _title(Icons.extension_off, '缺少沙盒运行时', cs),
            const SizedBox(height: 6),
            Text(
              'Linux 沙盒依赖「Linux 沙盒运行时（PRoot）」，当前未安装，沙盒功能不可用',
              style: TextStyle(fontSize: 11.5, color: cs.outline),
            ),
          ],
        ),
      );

  Widget _envCard(BuildContext context, ColorScheme cs) {
    final meta = _meta;
    final body = _installing
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 10),
                Expanded(
                    child: Text(_phase,
                        style: const TextStyle(fontSize: 13))),
              ]),
              if (_progress != null) ...[
                const SizedBox(height: 10),
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(value: _progress),
                ),
                const SizedBox(height: 4),
                Text('${(_progress! * 100).toStringAsFixed(0)}%',
                    style: TextStyle(fontSize: 10.5, color: cs.outline)),
              ],
            ],
          )
        : meta != null
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 标题行右侧运行环境 tag（Python/Node/PHP 版本；未装灰标）
                  // ——2026-10-17 用户拍板：一眼可见环境就绪，免重复点一键装
                  // 标题（全文）+ 右侧 tag 区：tag 用 Wrap 弹性区（放不下
                  // 自动折第二排——2026-10-17 用户拍板两排空间足够，勿精简标题）
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Flexible(
                        flex: 5,
                        child: Text(
                            '${SandboxImage.distroName(meta.distro)} ${meta.version}',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 14, fontWeight: FontWeight.w600)),
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        flex: 6,
                        child: Wrap(
                          alignment: WrapAlignment.end,
                          spacing: 6,
                          runSpacing: 4,
                          children: _runtimes == null
                              ? const []
                              : [
                                  _runtimeTag(
                                      cs, 'Python', _runtimes!['python']),
                                  _runtimeTag(cs, 'Node', _runtimes!['node']),
                                  _runtimeTag(cs, 'PHP', _runtimes!['php']),
                                ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '已就绪 · 装于 ${meta.installedAt.toLocal().toString().substring(0, 16)}\n'
                    '在沙盒内自由安装服务（如 ${meta.distro == 'ubuntu' ? 'apt install' : 'apk add'} nodejs ffmpeg）并注册为常驻服务',
                    style: TextStyle(fontSize: 11, color: cs.outline),
                  ),
                  const SizedBox(height: 10),
                  Row(children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => _install(SandboxCatalog.byId(meta.imageId)),
                        child: const Text('重装', style: TextStyle(fontSize: 12.5)),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton(
                        onPressed: _uninstall,
                        child: const Text('卸载', style: TextStyle(fontSize: 12.5)),
                      ),
                    ),
                  ]),
                  const SizedBox(height: 10),
                  // 一键运行环境（Python/Node/PHP）——小白开箱入口
                  //（2026-10-17 用户拍板：不会命令/换源的用户一键到位）
                  SizedBox(
                    width: double.infinity,
                    height: 38,
                    child: FilledButton.icon(
                      onPressed: _runtimeBusy ? null : _installRuntimesFlow,
                      icon: _runtimeBusy
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child:
                                  CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.rocket_launch_outlined, size: 16),
                      label: Text(
                          _runtimeBusy ? '安装中…（约 1-5 分钟）' : '一键装运行环境（Python/Node/PHP）',
                          style: const TextStyle(fontSize: 12.5)),
                    ),
                  ),
                  if (_runtimeBusy) ...[
                    const SizedBox(height: 6),
                    Row(children: [
                      Expanded(
                        child: Text(
                          _runtimePhase,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 10.5, color: cs.outline),
                        ),
                      ),
                      const TextButton(
                        onPressed: SandboxService.stopCurrent,
                        child: Text('停止', style: TextStyle(fontSize: 11)),
                      ),
                    ]),
                  ],
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton(
                      onPressed: _pickAptMirrorFlow,
                      child: Text(
                          '沙盒软件源：${SandboxAptMirror.fromName(Pref.sandboxAptMirror).label}（点击切换）',
                          style: const TextStyle(fontSize: 12.5)),
                    ),
                  ),
                ],
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('安装一个完整 Linux 环境到应用私有目录（免 root，'
                      'PRoot 用户态隔离）',
                      style: TextStyle(fontSize: 11.5, color: cs.outline)),
                  const SizedBox(height: 10),
                  Row(children: [
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _prootBinDir == null
                            ? null
                            : () => _install(SandboxCatalog.alpine),
                        icon: const Icon(Icons.download_outlined, size: 16),
                        label: const Text('Alpine（推荐 · 3.5MB）',
                            style: TextStyle(fontSize: 12)),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: FilledButton.tonal(
                        onPressed: _prootBinDir == null
                            ? null
                            : () => _install(SandboxCatalog.ubuntu),
                        child: const Text('Ubuntu 24.04（30MB）',
                            style: TextStyle(fontSize: 12)),
                      ),
                    ),
                  ]),
                ],
              );
    return _card(
      cs,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _title(Icons.dns_outlined, '沙盒环境', cs),
          if (_installError != null) ...[
            const SizedBox(height: 8),
            Text('安装失败：$_installError',
                style: TextStyle(fontSize: 11.5, color: cs.error)),
          ],
          const SizedBox(height: 10),
          body,
        ],
      ),
    );
  }

  /// 终端卡：长驻会话（cd/环境/软件全程保持），连续执行命令
  Widget _commandCard(BuildContext context, ColorScheme cs) {
    final ready = _meta != null;
    final inSession = _inSession;
    return _card(
      cs,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            _title(Icons.terminal, '沙盒终端', cs),
            const SizedBox(width: 8),
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: inSession ? Colors.green : cs.outlineVariant,
              ),
            ),
            const SizedBox(width: 5),
            Text(inSession ? '会话中' : '未启动',
                style: TextStyle(fontSize: 10.5, color: cs.outline)),
          ]),
          const SizedBox(height: 4),
          Text(
            '进入沙盒环境持续执行命令：cd 生效、装完即用、环境变量保持'
            '（如 ${_meta?.distro == 'ubuntu' ? 'apt install nodejs' : 'apk add nodejs'} 后直接 node -v）',
            style: TextStyle(fontSize: 11, color: cs.outline),
          ),
          const SizedBox(height: 10),
          if (!inSession)
            SizedBox(
              width: double.infinity,
              height: 40,
              child: FilledButton.icon(
                onPressed: ready && !_running ? _startSession : null,
                icon: _running
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.play_circle, size: 18),
                label: Text(_running ? '启动中…' : '启动终端',
                    style: const TextStyle(fontSize: 12.5)),
              ),
            )
          else ...[
            ClearableTextField(
              controller: _cmdCtrl,
              autofocus: true,
              style: const TextStyle(fontSize: 12.5, fontFamily: 'monospace'),
              decoration: InputDecoration(
                isDense: true,
                hintText: _meta?.distro == 'ubuntu'
                    ? 'apt install nodejs …（回车发送）'
                    : 'apk add nodejs …（回车发送）',
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
                border: const OutlineInputBorder(),
              ),
              onSubmitted: (_) => _sendCommand(),
            ),
            const SizedBox(height: 8),
            Row(children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: _sendCommand,
                  icon: const Icon(Icons.keyboard_return, size: 16),
                  label:
                      const Text('发送', style: TextStyle(fontSize: 12.5)),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                onPressed: _stopSession,
                child: const Text('结束会话', style: TextStyle(fontSize: 12.5)),
              ),
            ]),
          ],
          if (_output.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              constraints: const BoxConstraints(maxHeight: 300),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                borderRadius: BorderRadius.circular(8),
              ),
              child: SingleChildScrollView(
                reverse: true,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final l in _output)
                      Text(
                        l.text,
                        style: TextStyle(
                          fontSize: 11,
                          fontFamily: 'monospace',
                          color: l.isErr ? cs.error : null,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _serviceCard(BuildContext context, ColorScheme cs) {
    final services = ServiceManager.isLoaded
        ? ServiceManager.all.where((c) => isSandboxService(c.executable)).toList()
        : <ServiceConfig>[];
    _bindSvcEditActions(services);
    return _card(
      cs,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _title(Icons.cloud_outlined, '沙盒服务', cs),
          const SizedBox(height: 4),
          Text(
            '把沙盒内装的软件注册为常驻服务（服务页统一启停/探活/自启）。'
            '不确定怎么填？先一键建个示例照着改',
            style: TextStyle(fontSize: 11, color: cs.outline),
          ),
          const SizedBox(height: 10),
          Row(children: [
            Expanded(
              child: FilledButton.tonalIcon(
                onPressed: _meta == null ? null : _showAddServiceSheet,
                icon: const Icon(Icons.add, size: 16),
                label: const Text('自定义', style: TextStyle(fontSize: 12.5)),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              flex: 2,
              child: FilledButton.icon(
                onPressed: _meta == null ? null : _createDemoService,
                icon: const Icon(Icons.bolt, size: 16),
                label: const Text('一键创建示例服务', style: TextStyle(fontSize: 12.5)),
              ),
            ),
          ]),
          if (services.isNotEmpty) ...[
            const SizedBox(height: 10),
            for (final c in services)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  children: [
                    Icon(
                      c.healthType == 'tcp' ? Icons.lan : Icons.lan_outlined,
                      size: 15,
                      color: cs.outline,
                    ),
                    const SizedBox(width: 6),
                    // 服务名超链接（2026-10-17 用户拍板）：点击弹编辑表单
                    // （预填当前值，保存同步服务列表）；仅主题色
                    // 不带下划线（用户定稿）
                    Expanded(
                      child: InkWell(
                        onTap: () => _editServiceFlow(c),
                        borderRadius: BorderRadius.circular(4),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 3),
                          child: Text(
                            '${c.name}${c.healthPort != null ? ' · ${c.healthPort}' : ''}',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: cs.primary,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }

  /// 动态编辑入口 id 注册（独立 owner，随列表刷新整表替换；bindScope
  /// 不能放 children 表达式位——返回 void）
  void _bindSvcEditActions(List<ServiceConfig> services) {
    if (services.isEmpty) return;
    UiActions.bindScope('sandbox.svc', {
      for (final c in services) ...{
        'sandbox.svc.${c.id}.edit': () => _editServiceFlow(c),
      },
    });
  }

  Future<bool?> _confirm(String title, String content,
      {String confirmText = '继续'}) {
    UiActions.bindScope('sandbox.confirm', {
      'sandbox.confirm.yes': () => _closeConfirm(true),
      'sandbox.confirm.no': () => _closeConfirm(false),
    });
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title, style: const TextStyle(fontSize: 16)),
        content: Text(content, style: const TextStyle(fontSize: 13)),
        actions: [
          TextButton(
              onPressed: () {
                UiActions.unbindOwner('sandbox.confirm');
                Navigator.of(ctx).pop(false);
              },
              child: const Text('取消')),
          FilledButton(
              onPressed: () {
                UiActions.unbindOwner('sandbox.confirm');
                Navigator.of(ctx).pop(true);
              },
              child: Text(confirmText)),
        ],
      ),
    );
  }

  void _closeConfirm(bool v) {
    UiActions.unbindOwner('sandbox.confirm');
    Navigator.of(context).pop(v);
  }
}

class _OutLine {
  const _OutLine(this.text, this.isErr);
  final String text;
  final bool isErr;
}
