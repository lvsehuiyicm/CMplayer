import 'package:ds_player/services/music/lx_models.dart';
import 'package:get/get.dart';

/// 音乐当前平台（源切换）全局状态：推荐页右上源切换钮、歌单页
/// 平台 chips、搜索页平台选择共用同一真源（xu 2026-12-14）。
/// 只放已实测有数据的平台：酷我/QQ/网易云/酷狗（咪咕接口
/// 2026-12-14 实测无数据，不进切换列表）。
const lxBrowsePlatformKeys = [
  LxPlatform.kw,
  LxPlatform.kg,
  LxPlatform.wy,
  LxPlatform.tx,
];

final lxCurrentPlatform = LxPlatform.kw.obs;
