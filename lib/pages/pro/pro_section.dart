import 'package:flutter/foundation.dart' show ValueNotifier;

/// CMplayer Pro 顶层分区状态：0=影视 1=音乐 2=书籍。
///
/// 独立小文件持有，避免 shell_page 与 pro_shell_page 循环 import：
/// ProShellPage 写（顶栏切换），ShellPage 读（返回键分层——在音乐/书籍
/// 按返回先回影视，再按才是影视的双击退出）。
abstract final class ProSection {
  static final ValueNotifier<int> current = ValueNotifier<int>(0);
}
