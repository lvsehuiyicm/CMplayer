import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/jar_plugin/jar_spider_client.dart';
import 'package:ds_player/services/log/log_bus.dart';
import 'package:ds_player/services/log/log_level.dart';
import 'package:ds_player/services/py_plugin/py_source_store.dart';
import 'package:ds_player/services/qjs_plugin/qjs_spider_client.dart';

/// 当前源引擎后台预热（2.1.2，MarcoMovie「启动后后台预热当前源引擎」）：
/// 首页首帧画出后调用，把当前源的爬虫引擎热好——py 源装载脚本模块
/// （含 Chaquopy Python 启动）、js 源拉起 QJS worker、jar 源装载 jar；
/// CMS / T4 / Web / Drpy3 无本层引擎可预热，直接跳过。
/// 失败一律静默（调用方正常拉取时会再初始化一次；预热只是把这次
/// 初始化提前到后台）。调用方用 unawaited 火了就走，不阻塞 UI 与首页加载。
abstract final class SiteEnginePrewarmer {
  /// 预热成功过的源 key（详情预取的「引擎已热」门：只用已热好的引擎，
  /// 未预热的 py/qjs/jar 源不后台唤醒——正常点开详情仍会初始化）。
  static final _warmedKeys = <String>{};

  /// 该源的引擎是否已热：CMS/T4/Web/Drpy3 无本层引擎可热，直接放行；
  /// py/qjs/jar 只有预热成功过才算热（正常使用唤醒的引擎不在此集——
  /// 门是「已知已热」才放行，宁可少预取、不错唤醒）。
  static bool isWarmed(T4Site site) {
    if (!site.isPy && !site.isQjs && !site.isJar) return true;
    return _warmedKeys.contains(site.key);
  }

  static Future<void> prewarm(T4Site site) async {
    try {
      if (site.isPy) {
        await PySourceStore.ensureReady(site);
      } else if (site.isQjs) {
        await QjsSpiderClient(site).warmup();
      } else if (site.isJar) {
        await JarSpiderClient(site).warmup();
      } else {
        return;
      }
      _warmedKeys.add(site.key);
      LogBus.instance.log(LogLevel.debug, 'prewarm', '${site.name} 引擎已热');
    } catch (e) {
      LogBus.instance.log(
          LogLevel.debug, 'prewarm', '${site.name} 预热失败（静默）：$e');
    }
  }
}
