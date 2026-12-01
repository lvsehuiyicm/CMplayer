import 'package:ds_player/pages/common/focus/tv_slider.dart';
import 'package:ds_player/build_config.dart';
import 'package:ds_player/models/common/super_resolution_type.dart';
import 'package:ds_player/common/widgets/app_sheet.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/pages/settings/parse_manage_page.dart';
import 'package:ds_player/pages/settings/sniff_rules_page.dart';
import 'package:ds_player/plugin/player_kernel/kernel_id.dart';
import 'package:ds_player/services/player/kernel_bridge.dart';
import 'package:ds_player/services/player/kernel_plugin.dart';
import 'package:ds_player/services/site/local_source_limits.dart';
import 'package:ds_player/services/log/audit_log.dart';
import 'package:ds_player/services/t4/danmaku_match_service.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:ds_player/common/widgets/clearable_text_field.dart';
import 'package:ds_player/plugin/player_kernel/exo_kernel.dart';
import 'package:ds_player/utils/storage_key.dart';

/// 播放器设置：内核选择（MPV 插件）+ 播放行为 + 渲染解码 + 弹幕 + 嗅探 + 网络
class PlayerTab extends StatefulWidget {
  const PlayerTab({super.key});

  @override
  State<PlayerTab> createState() => _PlayerTabState();
}

class _PlayerTabState extends State<PlayerTab> {
  String? _pluginVersion;
  bool? _pluginInstalled; // null = 查询中
  bool _pluginFromFiles = false; // 插件中心 files 目录安装形态
  bool? _ijkInstalled; // IJK 插件探测（null = 查询中）
  // 输入框 controller 收归 State 生命周期（附注隐患：原 build 期每次新建
  // TextEditingController 不 dispose——泄漏 + setState 后光标丢失）
  final _uaCtrl = TextEditingController(text: Pref.customUserAgent);
  final _proxyTplCtrl = TextEditingController(text: Pref.proxyPlayTemplate);
  final _subTokenCtrl =
      TextEditingController(text: Pref.subtitleSearchToken);
  final _numberCtrls = <String, TextEditingController>{};

  /// 滑条拖动中间态（G8：拖动中仅内存，松手落盘）
  final _sliderEditing = <String, double>{};

  TextEditingController _numberCtrl(String key, int value) =>
      _numberCtrls.putIfAbsent(key, () => TextEditingController(text: '$value'));

  @override
  void initState() {
    super.initState();
    _probePlugin();
  }

  @override
  void dispose() {
    _uaCtrl.dispose();
    _proxyTplCtrl.dispose();
    _subTokenCtrl.dispose();
    for (final c in _numberCtrls.values) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _probePlugin() async {
    final avail = await KernelPluginManager.mpvAvailability();
    final info = await KernelPluginManager.mpvPluginInfo();
    final ijk = await KernelBridgeManager.ijkAvailability();
    if (!mounted) return;
    setState(() {
      _pluginInstalled = avail.usable;
      _pluginFromFiles = avail.fromFiles;
      _pluginVersion = info?.effectivePluginVersion;
      _ijkInstalled = ijk.usable;
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        _group(context, '播放器内核', [
          if (PlatformUtils.isAndroid) ...[
            ListTile(
              dense: true,
              title: const Text('播放内核', style: TextStyle(fontSize: 13)),
              subtitle: Text(_pluginSubtitle(),
                  style: const TextStyle(fontSize: 11)),
              trailing: SegmentedButton<KernelId>(
                showSelectedIcon: false,
                style: const ButtonStyle(
                ),
                segments: const [
                  ButtonSegment(value: KernelId.exo, label: Text('Exo')),
                  ButtonSegment(value: KernelId.mpv, label: Text('MPV')),
                  ButtonSegment(value: KernelId.ijk, label: Text('IJK')),
                ],
                selected: {Pref.playerKernel},
                onSelectionChanged: _onKernelChanged,
              ),
            ),
            if (_pluginInstalled == false)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.download_outlined, size: 16),
                  label: const Text('安装 MPV 内核插件'),
                  onPressed: _showPluginInstallDialog,
                ),
              ),
            if (_ijkInstalled == false)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.download_outlined, size: 16),
                  label: const Text('安装 IJK 内核插件'),
                  onPressed: () => _showPluginInstallDialog(ijk: true),
                ),
              ),
            if (_pluginInstalled == true &&
                Pref.playerKernel == KernelId.mpv &&
                !KernelPluginManager.mpvLoaded)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.link_outlined, size: 16),
                  label: const Text('复制插件下载链接（更新插件）'),
                  onPressed: _copyReleasesLink,
                ),
              ),
          ] else
            ListTile(
              dense: true,
              title:
                  const Text('播放内核', style: TextStyle(fontSize: 13)),
              subtitle: Text(
                _pluginInstalled == false
                    ? '缺省 MDK（内置）· MPV 未装市场插件（mpv-win）'
                    : '缺省 MDK（内置）· MPV 可选，切换后重进播放生效',
                style: const TextStyle(fontSize: 11),
              ),
              trailing: SegmentedButton<KernelId>(
                showSelectedIcon: false,
                segments: [
                  // 显示名平台映射（PC 拆包 §4.2）：Windows exo 通道=MDK；
                  // mpv-win 插件未装置灰（probe 结果，与 Android 语义一致）
                  ButtonSegment(
                      value: KernelId.exo, label: Text(KernelId.exo.label)),
                  ButtonSegment(
                    value: KernelId.mpv,
                    label: const Text('MPV'),
                    enabled: _pluginInstalled != false,
                  ),
                ],
                selected: {Pref.playerKernel},
                onSelectionChanged: _onKernelChanged,
              ),
            ),
          if (Pref.playerKernel == KernelId.mpv)
            SwitchListTile(
              dense: true,
              title: const Text('硬件直渲（Surface 直通）',
                  style: TextStyle(fontSize: 13)),
              subtitle: const Text(
                '开：MediaCodec 直渲 Surface，省电低延迟，无画质增强；'
                '关：硬解拷回走渲染管线，画质增强（Anime4K）可用、CPU 略高。'
                '切换后重新进入播放页生效',
                style: TextStyle(fontSize: 11),
              ),
              value: Pref.hwRender,
              onChanged: (v) {
                GStorage.setting.put('hwRender', v);
                Audit.log('pref.set',
                    target: '硬件直渲', after: {'v': '$v'});
                KernelPluginManager.renderDirty = true;
                SmartDialog.showToast('已${v ? '开启' : '关闭'}硬件直渲，重新进入播放页生效');
              },
            ),
          if (PlatformUtils.isAndroid && Pref.playerKernel == KernelId.exo)
            ListTile(
              dense: true,
              title: const Text('解码方式（Exo）', style: TextStyle(fontSize: 13)),
              subtitle: Text(_exoDecoderSubtitle(),
                  style: const TextStyle(fontSize: 11)),
              trailing: SegmentedButton<String>(
                showSelectedIcon: false,
                segments: [
                  const ButtonSegment(value: 'auto', label: Text('自动')),
                  ButtonSegment(
                      value: 'hw',
                      label: const Text('硬解'),
                      enabled: !PlatformUtils.isEmulator),
                  const ButtonSegment(value: 'sw', label: Text('软解')),
                ],
                selected: {Pref.exoDecoderMode},
                onSelectionChanged: (selection) {
                  final raw = selection.first;
                  final mode = ExoKernel.normalizeMode(raw);
                  GStorage.setting.put(SettingBoxKey.exoDecoderMode, mode);
                  Audit.log('pref.set',
                      target: 'Exo解码方式', after: {'v': mode});
                  ExoKernel.pushDecoderMode();
                  SmartDialog.showToast(
                      raw != mode ? '模拟器无硬件解码，已回退自动' : '已切换，下次播放生效');
                  setState(() {});
                },
              ),
            ),
        ]),
        _group(context, '播放行为', [
          _switchTile(
            '后台播放（锁屏继续出声，适合听歌）',
            Pref.backgroundPlay,
            (v) {
              GStorage.setting.put('backgroundPlay', v);
              // 只落偏好：此页打开时播放页必已关闭（FGS 已停），起停由
              // 播放页打开/关闭时机（BackgroundPlay.startIfEnabled/stop）负责
              SmartDialog.showToast(
                v ? '已开启：播放时锁屏/退后台继续出声' : '已关闭：退后台自动暂停',
              );
            },
          ),
          _switchTile(
            '自动连播（播完自动下一集）',
            Pref.autoNextEpisode,
            (v) => GStorage.setting.put('autoNextEpisode', v),
          ),
          // 刷剧模式入口总开关（docs/ui/BINGE-WATCH-DESIGN.md §3.5）：
          // 只控制入口显隐，不写任何会话态；已进入的会话不受影响
          _switchTile(
            '刷剧模式（竖屏连续观看入口）',
            Pref.bingeEnabled,
            (v) {
              Pref.bingeEnabled = v;
              SmartDialog.showToast(
                v ? '已开启：详情页出现「刷剧」入口' : '已关闭：隐藏全部刷剧入口',
              );
            },
          ),
          // 智能去广告（FIXAD-M3U8-DESIGN）：与三点面板开关同一 Pref；此页
          // 只落偏好不触发热重载（播放中切换请用播放器三点面板）
          _switchTile(
            '智能去广告（m3u8 点播去贴片广告）',
            Pref.m3u8FixAd,
            (v) {
              GStorage.setting.put(SettingBoxKey.m3u8FixAd, v);
              SmartDialog.showToast(v ? '已开启：下次播放生效' : '已关闭');
            },
          ),
          _switchTile(
            '播放失败自动切换内核（Exo 起播失败/超时静默换 MPV）',
            Pref.autoSwitchKernel,
            (v) {
              Pref.autoSwitchKernel = v;
              Audit.log('pref.set',
                  target: '自动切换内核', after: {'v': '$v'});
              SmartDialog.showToast(
                v ? '已开启：Exo 播不动时自动换 MPV' : '已关闭：播放失败直接报错，不自动换内核',
              );
            },
          ),
          _switchTile(
            '记住手动倍速（菜单变速写回默认）',
            Pref.rememberSpeed,
            (v) => GStorage.setting.put('rememberSpeed', v),
          ),
          _switchTile(
            '控制栏长时间显示（唤起后 30 秒才自动隐藏，排查切播加载更从容；'
            '关闭为 3 秒）',
            Pref.enableLongShowControl,
            (v) => GStorage.setting.put('enableLongShowControl', v),
          ),
          _switchTile(
            '滑动调节亮度 / 音量（播放器左 1/3 竖滑亮度、右 1/3 竖滑音量，'
            '横滑快进快退；关闭后仅亮度/音量手势停用）',
            Pref.enableSlideVolumeBrightness,
            (v) => GStorage.setting.put(
                SettingBoxKey.enableSlideVolumeBrightness, v),
          ),
          _numberTile(
            '跳过片头（秒）',
            Pref.skipHeadSeconds,
            (v) => GStorage.setting.put('skipHeadSeconds', v),
          ),
          _numberTile(
            '跳过片尾（秒）',
            Pref.skipTailSeconds,
            (v) => GStorage.setting.put('skipTailSeconds', v),
          ),
        ]),
        _group(context, '渲染与解码', [
          _switchTile(
            '硬件解码',
            Pref.enableHA,
            (v) => GStorage.setting.put('enableHA', v),
          ),
          _switchTile(
            '画质增强（Anime4K 超分）默认开启',
            Pref.superResolutionType != SuperResolutionType.disable,
            (v) => GStorage.setting.put('superResolutionType', v ? 1 : 0),
          ),
        ]),
        _group(context, '弹幕', [
          _switchTile(
            '显示弹幕（源提供 danmaku 字段时）',
            Pref.enableShowDanmaku,
            (v) => GStorage.setting.put('enableShowDanmaku', v),
          ),
          // 弹幕接口自动匹配（todo4#11）：源没给弹幕时按片名走接口
          _switchTile(
            '自动匹配弹幕（源未提供时按片名从弹幕接口获取）',
            Pref.danmakuAutoMatch,
            (v) => Pref.danmakuAutoMatch = v,
          ),
          // 自动匹配时长门槛（2026-09-22）：短内容（短剧/音频）不做无谓匹配；
          // 弹幕只对视频生效，音乐播放不参与匹配
          _numberTile(
            '自动匹配最小时长（分钟，0不限）',
            Pref.danmakuMinDurationMin,
            (v) => Pref.danmakuMinDurationMin = v,
          ),
          // 弹幕接口多配置（2026-09-21 需求：像点播接口配置那样随用户切换）
          ListTile(
            dense: true,
            title: const Text('弹幕接口', style: TextStyle(fontSize: 13)),
            subtitle: Text(
              _danmakuActiveSummary(),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11),
            ),
            trailing: const Icon(Icons.chevron_right, size: 18),
            onTap: _showDanmakuApiSheet,
          ),
          _sliderTile('不透明度', Pref.danmakuOpacity, 0.1, 1.0,
              (v) => GStorage.setting.put('danmakuOpacity', v),
              display: (v) => '${(v * 100).round()}%'),
          _sliderTile('字号缩放', Pref.danmakuFontScale, 0.5, 3.0,
              (v) => GStorage.setting.put('danmakuFontScale', v),
              display: (v) => v.toStringAsFixed(1)),
          _sliderTile('显示区域', Pref.danmakuShowArea, 0.1, 1.0,
              (v) => GStorage.setting.put('danmakuShowArea', v),
              display: (v) => '${(v * 100).round()}%'),
          _sliderTile('滚动速度（秒）', Pref.danmakuDuration, 3.0, 15.0,
              (v) => GStorage.setting.put('danmakuDuration', v),
              display: (v) => '${v.toStringAsFixed(0)}s'),
          _sliderTile('描边宽度', Pref.danmakuStrokeWidth, 0.0, 4.0,
              (v) => GStorage.setting.put('danmakuStrokeWidth', v),
              display: (v) => v.toStringAsFixed(1)),
          // 时间偏移校准（2026-09-21，文档 §4.8）：弹幕整体偏早/偏晚时用
          _sliderTile(
            '时间偏移（弹幕对不齐时校准）',
            Pref.danmakuTimeOffset,
            -10.0,
            10.0,
            Pref.setDanmakuTimeOffset,
            display: (v) =>
                '${v > 0 ? '+' : ''}${v.toStringAsFixed(1)}s${v == 0 ? '（默认）' : ''}',
          ),
          // assrt（射手字幕）token：在线字幕搜索面板消费（SUBTITLE-DESIGN.md
          // §7.4）——与弹幕接口同属第三方内容源配置，归弹幕组（用户拍板
          // 2026-10-08，原独立「字幕」分组已撤）
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: ClearableTextField(
              controller: _subTokenCtrl,
              maxLines: 2,
              minLines: 1,
              style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
              decoration: const InputDecoration(
                labelText: 'assrt（射手字幕）Token',
                hintText: 'api.assrt.net 注册获取，播放器「字幕 → 在线搜索」用',
                border: OutlineInputBorder(),
              ),
              // 即时保存（下次打开搜索面板生效）
              onChanged: (v) =>
                  GStorage.setting.put(SettingBoxKey.subtitleSearchToken,
                      v.trim()),
            ),
          ),
        ]),
        _group(context, '嗅探与解析', [
          _numberTile(
            '嗅探超时（毫秒）',
            Pref.snifferTimeoutMs,
            (v) => GStorage.setting.put('snifferTimeoutMs', v),
          ),
          ListTile(
            dense: true,
            title: const Text('站点嗅探规则', style: TextStyle(fontSize: 13)),
            subtitle: const Text('自定义正则优先于内置媒体特征',
                style: TextStyle(fontSize: 11)),
            trailing: const Icon(Icons.chevron_right, size: 18),
            onTap: () => Get.to<void>(() => const SniffRulesPage()),
          ),
          ListTile(
            dense: true,
            title: const Text('解析管理', style: TextStyle(fontSize: 13)),
            subtitle: const Text('jx 解析接口，官源走匹配解析，非官源失败回落嗅探',
                style: TextStyle(fontSize: 11)),
            trailing: const Icon(Icons.chevron_right, size: 18),
            onTap: () => Get.to<void>(() => const ParseManagePage()),
          ),
        ]),
        _group(context, '网络', [
          // 自定义 UA：源 headers 指定 > 此处配置 > 空 UA（不放行播放器默认 UA，
          // Exo/mpv 自带 UA 被部分视频源 403 拒绝）
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: ClearableTextField(
              controller: _uaCtrl,
              maxLines: 2,
              minLines: 1,
              style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
              decoration: const InputDecoration(
                labelText: '自定义 User-Agent（点播/电视生效）',
                hintText: '留空 = 不发送 UA（推荐）；源返回的 UA 优先于此处',
                border: OutlineInputBorder(),
              ),
              // 即时保存（下次播放生效）
              onChanged: (v) => Pref.setCustomUserAgent(v.trim()),
            ),
          ),
          SwitchListTile(
            dense: true,
            title: const Text('代理播放（unified-proxy 中转）',
                style: TextStyle(fontSize: 13)),
            subtitle: const Text('经源服务端代理直链（防盗链/统一 headers），需源侧支持',
                style: TextStyle(fontSize: 11)),
            value: Pref.proxyPlayEnabled,
            onChanged: (v) {
              GStorage.setting.put('proxyPlayEnabled', v);
              Audit.log('pref.set', target: '代理播放', after: {'v': '$v'});
              setState(() {});
            },
          ),
          if (Pref.proxyPlayEnabled) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
              child: ClearableTextField(
                controller: _proxyTplCtrl,
                maxLines: 3,
                style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
                decoration: const InputDecoration(
                  labelText: '代理模板',
                  hintText: '{host} {url_b64} {headers_b64} {type}',
                  border: OutlineInputBorder(),
                ),
                onSubmitted: (v) {
                  if (v.trim().isNotEmpty) {
                    GStorage.setting.put('proxyPlayTemplate', v.trim());
                    SmartDialog.showToast('模板已保存');
                  }
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: TextButton.icon(
                icon: const Icon(Icons.restore, size: 16),
                label: const Text('恢复默认模板'),
                onPressed: () {
                  GStorage.setting.put('proxyPlayTemplate', null);
                  setState(() {});
                  SmartDialog.showToast('已恢复默认模板');
                },
              ),
            ),
          ],
          // 本地源限速（2026-10-17 用户拍板）：dr2/dr3/cat/py 引擎接口
          // 超时统一档位（LocalSourceLimits 单一事实源）
          ListTile(
            dense: true,
            title: const Text('本地源限速', style: TextStyle(fontSize: 13)),
            subtitle: Text(
              'dr2/dr3/cat/py 本地引擎接口超时（源检测/播放解析/阅读翻章/下载/音乐全覆盖）· ${_localLimitDesc()}',
              style: const TextStyle(fontSize: 11),
            ),
            trailing: const Icon(Icons.chevron_right, size: 18),
            onTap: _showLocalSourceLimitSheet,
          ),
        ]),
      ],
    );
  }

  /// Exo 解码方式副标题（docs/player/EXO-DECODER-MODE-DESIGN.md §5 设置页入口）
  String _exoDecoderSubtitle() {
    final prefer = switch (Pref.exoDecoderMode) {
      'hw' => '硬解优先（失败自动回退软解）',
      'sw' => '软解置前（兼容性最好）',
      _ => '自动（硬解优先，失败自动回退）',
    };
    final suffix = PlatformUtils.isEmulator ? ' · 模拟器无硬件解码' : '';
    return '$prefer · 切换后下次播放生效$suffix';
  }

  String _pluginSubtitle() {
    switch (_pluginInstalled) {
      case null:
        return '当前：${Pref.playerKernel.label}，重进播放生效 · 插件检测中…';
      case false:
        return '未安装 · 仅 Exo 内核 · 当前：ExoPlayer';
      case true:
        final source = _pluginFromFiles ? '（插件中心）' : '';
        final ver = (_pluginFromFiles ||
                _pluginVersion == null ||
                _pluginVersion!.isEmpty)
            ? ''
            : ' v$_pluginVersion';
        return '已安装$source$ver · 当前：${Pref.playerKernel.label}';
    }
  }

  Future<void> _onKernelChanged(Set<KernelId> modes) async {
    if (modes.first == KernelId.mpv) {
      final err = await KernelPluginManager.ensureMpvLoaded();
      if (err != null) {
        SmartDialog.showToast(err);
        await _probePlugin();
        return;
      }
    }
    if (modes.first == KernelId.ijk) {
      final err = await KernelBridgeManager.ensureBridgeLoaded();
      if (err != null) {
        SmartDialog.showToast(err);
        await _probePlugin();
        return;
      }
    }
    Pref.playerKernel = modes.first;
    Audit.log('pref.set',
        target: '播放内核', after: {'kernel': modes.first.name});
    SmartDialog.showToast('已切换内核，重新进入播放生效');
    setState(() {});
  }

  Future<void> _showPluginInstallDialog({bool ijk = false}) async {
    final name = ijk ? 'IJK' : 'MPV';
    final fileHint = ijk
        ? 'DsPlayer-IJK-kernel-plugin-*.apk'
        : 'DsPlayer-MPV-kernel-plugin-*.apk';
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('安装 $name 内核插件'),
        // 滚动兜底：横屏矮视口 + 系统大字号下 3 段文本逼近可用高度上限
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '$name 内核由独立插件包提供（本体默认 Exo 内核）。'
                '请到 Releases 页下载 $fileHint 安装，'
                '安装后回到本页切换内核即可。',
                style: const TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 8),
              Text(
                '校验：下载后对比 SHA-256（见 Releases 附件）',
                style: TextStyle(fontSize: 11, color: _cs(context).outline),
              ),
              const SizedBox(height: 4),
              Text(
                BuildConfig.releasesUrl,
                style: TextStyle(fontSize: 11, color: _cs(context).primary),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: Get.back,
            child: const Text('关闭'),
          ),
          FilledButton.icon(
            icon: const Icon(Icons.copy, size: 14),
            label: const Text('复制链接'),
            onPressed: () {
              _copyReleasesLink();
              Get.back();
            },
          ),
        ],
      ),
    );
  }

  Future<void> _copyReleasesLink() async {
    await Clipboard.setData(const ClipboardData(text: BuildConfig.releasesUrl));
    SmartDialog.showToast('已复制 Releases 链接');
  }

  ColorScheme _cs(BuildContext context) => Theme.of(context).colorScheme;

  /// 当前启用弹幕接口摘要（名称 + 地址，条目副标题）
  String _danmakuActiveSummary() {
    final list = Pref.danmakuApiList;
    final act = Pref.danmakuApiBase;
    for (final e in list) {
      if (e['url'] == act) {
        final name = e['name']?.trim() ?? '';
        return name.isEmpty ? act : '$name · $act';
      }
    }
    return act;
  }

  /// 本地源限速副标题（LocalSourceLimits 档位表）
  String _localLimitDesc() => switch (Pref.localSourceLimit) {
        1 => '常规限制（全部接口 60s）',
        2 => '无限制（等源自然运行完）',
        _ => '性能优先（读 15s / 播放 20s / action·proxy 60s）',
      };

  /// 本地源限速三选（性能优先/常规限制/无限制）：写 setting box 即时生效
  /// ——各引擎客户端（qjs 池/IPC、dr3、py）每次调用实时读档位表；
  /// qjs 引擎进程经调用消息注入同档（:qjs 无 Hive/Pref）
  Future<void> _showLocalSourceLimitSheet() async {
    void refresh() {
      if (mounted) setState(() {});
    }

    void pick(int idx) {
      GStorage.setting.put(SettingBoxKey.localSourceLimit, idx);
      Audit.log('pref.set', target: '本地源限速', after: {'v': '$idx'});
      refresh();
    }

    await showAppSheet<void>(
      context,
      title: '本地源限速',
      child: StatefulBuilder(
        builder: (context, setSheetState) {
          final active = Pref.localSourceLimit;
          // 自动化 id（同 dmapi 范式，禁坐标铁律）
          UiActions.bindScope('locallimit', {
            for (var i = 0; i < LocalSourceLimit.values.length; i++)
              'locallimit.pick.$i': () => pick(i),
          });
          // TV 焦点（2026-10-17 评审补）：列表行包 DsFocusable——弹层虽有
          // DsFocusScope 焦点陷阱，但裸 ListTile 在 TV 上无焦点视觉且 OK
          // 键无激活语义（遥控「看得到但不知在哪 / 按 OK 没反应」）；
          // 触摸形态 DsFocusable 直接透传零影响。滚动容器防矮视口（TV
          // 516dp / 横屏手机 342dp）下三行 + 标题溢出
          Widget row(int idx, String name, String desc) => DsFocusable(
                showBadge: false,
                borderRadius: 12,
                onActivate: () {
                  pick(idx);
                  setSheetState(() {});
                },
                child: ListTile(
                  dense: true,
                  leading: Radio<int>(
                    value: idx,
                    // RadioGroup 新 API 需上溯重构子树（dmapi 同款 ignore 处理）
                    // ignore: deprecated_member_use
                    groupValue: active,
                    // ignore: deprecated_member_use
                    onChanged: (_) {
                      pick(idx);
                      setSheetState(() {});
                    },
                  ),
                  title: Text(name, style: const TextStyle(fontSize: 13)),
                  subtitle: Text(desc, style: const TextStyle(fontSize: 11)),
                  onTap: () {
                    pick(idx);
                    setSheetState(() {});
                  },
                ),
              );
          return SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                row(0, '性能优先',
                    '读 15s / 播放 20s / action·proxy 60s（坏源快速失败）'),
                row(1, '常规限制', '全部接口 60s（宽容，慢站/慢设备友好）'),
                row(2, '无限制', '不设超时，等源自然运行完（源卡死会一直等）'),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: Text(
                    '覆盖：首页/分类/详情/搜索/播放解析/源内动作/代理，以及源有效性检测、'
                    '小说漫画翻章与下载、音乐解析（批量链路在无限制档下仍有内部兜底上限）',
                    style: TextStyle(fontSize: 11, color: AppColors.text2),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
    // 自动化 id 生命周期：弹层关闭即注销（同 dmapi 范式——不注销会让
    // 静态注册表残留旧回调，后续 tap locallimit.pick.N 打到已销毁的 sheet）
    UiActions.unbindOwner('locallimit');
    if (mounted) setState(() {});
  }

  /// 测试弹幕接口连通性（弹幕接口管理列表「测试」按钮）：用固定片名真发
  /// 一次搜索请求，结论 toast（诊断文案由 DanmakuMatchService.probe 给）
  Future<void> _probeDanmakuApi(String url) async {
    SmartDialog.showLoading(msg: '测试中…');
    final msg = await DanmakuMatchService.probe(url);
    SmartDialog.dismiss(status: SmartStatus.loading);
    SmartDialog.showToast(msg);
  }

  /// 弹幕接口管理弹层：radio 切换启用 / 添加 / 编辑 / 删除（对齐点播接口
  /// 配置交互）。切换即落盘即时生效——匹配服务每次调用现读 Pref。
  Future<void> _showDanmakuApiSheet() async {
    void refresh() {
      if (mounted) setState(() {});
    }

    await showAppSheet<void>(
      context,
      title: '弹幕接口管理',
      child: StatefulBuilder(
        builder: (context, setSheetState) {
          final list = Pref.danmakuApiList;
          final active = Pref.danmakuApiBase;
          // 自动化 id（禁坐标铁律）：测试按钮按行索引注册，sheet 关闭后注销
          UiActions.bindScope('dmapi', {
            for (var i = 0; i < list.length; i++)
              'dmapi.test.$i': () => _probeDanmakuApi(list[i]['url']!),
          });
          return Column(
            children: [
              Expanded(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final e in list)
                      ListTile(
                        dense: true,
                        leading: Radio<String>(
                          value: e['url']!,
                          // RadioGroup 新 API 需上溯重构子树（site_manage
                          // 同款 ignore 处理）
                          // ignore: deprecated_member_use
                          groupValue: active,
                          // ignore: deprecated_member_use
                          onChanged: (_) {
                            Pref.saveDanmakuApis(list, e['url']!);
                            setSheetState(() {});
                            refresh();
                          },
                        ),
                        title: Text(
                          (e['name']?.trim().isEmpty ?? true)
                              ? e['url']!
                              : e['name']!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13),
                        ),
                        subtitle: Text(
                          e['url']!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11),
                        ),
                        isThreeLine: false,
                        onTap: () {
                          Pref.saveDanmakuApis(list, e['url']!);
                          setSheetState(() {});
                          refresh();
                        },
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              icon: const Icon(Icons.network_check, size: 18),
                              tooltip: '测试连通性',
                              onPressed: () => _probeDanmakuApi(e['url']!),
                            ),
                            IconButton(
                              icon:
                                  const Icon(Icons.edit_outlined, size: 18),
                              onPressed: () => _editDanmakuApi(
                                  e['url']!, setSheetState, refresh),
                            ),
                            IconButton(
                              icon: const Icon(Icons.delete_outline,
                                  size: 18),
                              onPressed: list.length <= 1
                                  ? null
                                  : () => _deleteDanmakuApi(
                                      e['url']!, setSheetState, refresh),
                            ),
                          ],
                        ),
                      ),
                    // 添加入口在列表尾部（StatefulBuilder 作用域内，
                    // 新增后可即时刷新弹层）
                    ListTile(
                      dense: true,
                      leading: const Icon(Icons.add, size: 18),
                      title: const Text('添加接口',
                          style: TextStyle(fontSize: 13)),
                      onTap: () =>
                          _editDanmakuApi('', setSheetState, refresh),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
    UiActions.unbindOwner('dmapi');
    if (mounted) setState(() {});
  }

  /// 添加（[url] 为空）/ 编辑弹幕接口。编辑就地改名改址并保持原启用位；
  /// 添加落盘即启用（添加即用）。
  Future<void> _editDanmakuApi(
      String url, StateSetter setSheetState, VoidCallback refresh) async {
    final list = Pref.danmakuApiList;
    final editing = list.where((e) => e['url'] == url).firstOrNull;
    final nameCtrl = TextEditingController(text: editing?['name'] ?? '');
    final urlCtrl = TextEditingController(text: url);
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: Text(editing == null ? '添加弹幕接口' : '编辑弹幕接口',
            style: const TextStyle(fontSize: 16)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClearableTextField(
              controller: nameCtrl,
              decoration: const InputDecoration(
                labelText: '名称（留空自动取地址）',
                hintText: '如 本地弹幕服务',
              ),
            ),
            const SizedBox(height: 10),
            ClearableTextField(
              controller: urlCtrl,
              maxLines: 2,
              minLines: 1,
              autofocus: url.isEmpty,
              decoration: const InputDecoration(
                labelText: '接口地址（dandanplay 协议兼容 base）',
                hintText: 'http://127.0.0.1:9321/87654321',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Get.back<bool>(result: false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Get.back<bool>(result: true),
              child: const Text('保存')),
        ],
      ),
    );
    if (ok != true) return;
    final newUrl = urlCtrl.text.trim();
    if (newUrl.isEmpty) {
      SmartDialog.showToast('地址为空，已取消');
      return;
    }
    final name = nameCtrl.text.trim().isEmpty
        ? (Uri.tryParse(newUrl)?.host ?? newUrl)
        : nameCtrl.text.trim();
    final wasActive = Pref.danmakuApiBase == url;
    final next = [
      for (final e in list)
        if (e['url'] != url) {'name': e['name'] ?? '', 'url': e['url']!},
    ];
    if (editing == null) {
      // 添加：追加并启用
      next.add({'name': name, 'url': newUrl});
      Pref.saveDanmakuApis(next, newUrl);
    } else {
      // 编辑：原位更新并保持启用位
      final i = list.indexWhere((e) => e['url'] == url);
      next.insert(i, {'name': name, 'url': newUrl});
      Pref.saveDanmakuApis(next, wasActive ? newUrl : Pref.danmakuApiBase);
    }
    setSheetState(() {});
    refresh();
    SmartDialog.showToast(editing == null ? '已添加并启用' : '已保存');
  }

  void _deleteDanmakuApi(
      String url, StateSetter setSheetState, VoidCallback refresh) {
    final list = Pref.danmakuApiList;
    if (list.length <= 1) return;
    final next = [
      for (final e in list)
        if (e['url'] != url) e,
    ];
    // 删除当前启用项：回落首项
    final active = Pref.danmakuApiBase == url
        ? next.first['url']!
        : Pref.danmakuApiBase;
    Pref.saveDanmakuApis(next, active);
    setSheetState(() {});
    refresh();
    SmartDialog.showToast('已删除');
  }

  Widget _group(BuildContext context, String title, List<Widget> children) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Text(title,
              style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: cs.primary)),
        ),
        Card(
          margin: EdgeInsets.zero,
          child: Column(children: children),
        ),
        const SizedBox(height: 16),
      ],
    );
  }

  Widget _switchTile(String title, bool value, ValueChanged<bool> onChanged) {
    return SwitchListTile(
      dense: true,
      title: Text(title, style: const TextStyle(fontSize: 13)),
      value: value,
      onChanged: (v) {
        onChanged(v);
        setState(() {}); // 无重建的话开关视觉不刷新
      },
    );
  }

  Widget _sliderTile(
    String title,
    double value,
    double min,
    double max,
    ValueChanged<double> onChanged, {
    String Function(double)? display,
  }) {
    // G8（BACKUP-RESTORE §四）：拖动中仅本地预览（_sliderEditing 中间态，
    // appearance_tab 同款），松手 onChangeEnd 才落盘——弹幕六滑条曾是
    // setting 箱逐 tick 高频写的来源
    final key = title;
    final editing = _sliderEditing[key];
    final v = editing ?? value;
    return ListTile(
      dense: true,
      title: Row(
        children: [
          Text(title, style: const TextStyle(fontSize: 13)),
          const Spacer(),
          Text(
            display?.call(v) ?? v.toStringAsFixed(1),
            style: TextStyle(fontSize: 11, color: _cs(context).outline),
          ),
        ],
      ),
      subtitle: TvSlider(
        value: v.clamp(min, max),
        min: min,
        max: max,
        divisions: ((max - min) * 10).round(),
        onChanged: (x) => setState(() => _sliderEditing[key] = x),
        onChangeEnd: (x) {
          _sliderEditing.remove(key);
          onChanged(x);
          setState(() {});
        },
      ),
    );
  }

  Widget _numberTile(
    String title,
    int value,
    ValueChanged<int> onChanged,
  ) {
    // controller 按 title 收进 _numberCtrls 生命周期管理（原 build 期新建不 dispose）
    final ctrl = _numberCtrl(title, value);
    return ListTile(
      dense: true,
      title: Text(title, style: const TextStyle(fontSize: 13)),
      trailing: SizedBox(
        // 132：容纳嗅探超时毫秒级 5 位数 + 清除按钮（80 时文字区被挤没）
        width: 132,
        child: ClearableTextField(
          controller: ctrl,
          keyboardType: TextInputType.number,
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 13),
          decoration: const InputDecoration(
            isDense: true,
            border: OutlineInputBorder(),
          ),
          onSubmitted: (v) => onChanged(int.tryParse(v) ?? value),
        ),
      ),
    );
  }
}
