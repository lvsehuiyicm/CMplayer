import 'package:ds_player/services/plugin_center/plugin_descriptor.dart';
import 'package:ds_player/services/plugin_market/market_manager.dart';
import 'package:flutter_test/flutter_test.dart';

/// 内置插件注册表覆盖性断言（2026-09-23 ijk 实锤的杜绝机制）：
/// 新增 Descriptor 漏登记市场 id / 卡片分支时，此处测试红（而不是
/// 带病发布后「已安装但不显示卡片」）。
///
/// 配套人工验证三件套（CLAUDE.md「插件体系接入约定」）：
/// 插件卡渲染 / 市场条目判定 / probeLocal 计数。
void main() {
  group('PluginDescriptors 覆盖性（新增插件杜绝对账）', () {
    const all = PluginDescriptors.all;
    final registrable = all.toList();

    test('注册表非空且无重复身份', () {
      expect(all, isNotEmpty);
      final pkgs = all.map((d) => d.package).toSet();
      expect(pkgs.length, all.length, reason: '包名重复=注册表登记异常');
    });

    test('除 binary（按扫描动态判定）外 marketId 必填——漏填市场 UI 恒判未安装', () {
      for (final d in registrable) {
        if (d is BinaryPluginDescriptor) {
          // binary 是类别身份（一卡一插件由 scan 决定），无固定市场条目
          continue;
        }
        expect(
          d.identity.marketId,
          isNotNull,
          reason: '${d.package} 未声明 marketId——'
              'probeLocal 结果将按完整包名落键、与市场条目短 id 对不上，'
              '市场 UI 恒判「未安装」（ijk 实锤）',
        );
      }
    });

    test('marketId 与身份一致：descriptorIdOf 返回市场条目短名而非包名', () {
      for (final d in registrable) {
        if (d is BinaryPluginDescriptor) continue;
        final id = MarketManager.descriptorIdOf(d);
        expect(
          id.contains('.'),
          isFalse,
          reason:
              '${d.package} 的 descriptorIdOf 返回了完整包名（$id）——'
              'marketId 未生效，市场条目将匹配不上',
        );
      }
    });

    test('官方市场内置条目 id 全量对齐（防市场侧漏登记）', () {
      // 官方市场内置条目 id 白名单快照（防市场侧漏登记；新增内置插件同步
      // 市场仓库 market.json 后在此补一行；Stage 5b 起 mpv/qjs 已内置，
      // Stage 5c 起 ijk/ffmpeg 已内置，Stage 5d 起 py 已内置，
      // 不再是市场条目，从白名单移除）
      const officialIds = {
        'mediaProxy',
        'nodejs',
        'php',
      };
      for (final d in registrable) {
        if (d is BinaryPluginDescriptor) continue;
        final id = d.identity.marketId!;
        expect(
          officialIds.contains(id),
          isTrue,
          reason:
              '$id 未出现在官方市场条目白名单——新增内置插件必须同步上架'
              '市场仓库（packages/ + market.json + README 条目表）后再更新此快照',
        );
      }
    });
  });
}
