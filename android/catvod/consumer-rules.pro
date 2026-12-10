-keep class com.github.catvod.** { *; }
-keep class com.fongmi.quickjs.host.Host { *; }
-keep class com.google.gson.** { *; }
-keep class okhttp3.** { *; }
-keep class okio.** { *; }
-keep class * extends com.github.catvod.crawler.Spider
# 2.2.49 蜘蛛宿主库整包 keep：jar 蜘蛛载荷经宿主 classloader 按原名
# 解析这些库，R8 改名/裁剪后载荷 Failed resolution（zxing 同类问题
# 2.2.48 真机实锤；guava/logger 此前已声明但被改名，2.2.48 真机
# trace 实锤 logger NOT-FOUND）。库版本与 FongMi fork 一致。
-keep class com.google.common.** { *; }
-keep class com.orhanobut.logger.** { *; }
-keep class org.brotli.** { *; }
-keep class com.thegrizzlylabs.sardineandroid.** { *; }
-keep class com.hierynomus.** { *; }
-keep class org.mozilla.universalchardet.** { *; }
