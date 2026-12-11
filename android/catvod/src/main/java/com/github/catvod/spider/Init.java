package com.github.catvod.spider;

import android.app.Activity;
import android.app.Application;
import android.content.Context;
import android.content.SharedPreferences;
import android.os.Handler;
import android.os.Looper;

import com.github.catvod.Runtime;
import com.github.catvod.net.OkHttp;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * 宿主侧蜘蛛 Init 兼容垫片（2.2.58 建，3.0.1 补全标准面）。
 *
 * 背景（2026-12-10 VOX 包 XBPQ 真机实锤）：个别站点 jar（如 VOX 包的
 * xbpq.jar）自带的 {@code spider.Init} 是残缺构建——只有 Handler /
 * Application 两个字段，而 jar 内蜘蛛代码（XBPQ.initApi、XBPQ.M/o 等）
 * 还引用 {@code Init.e}（String）与 {@code Init.d}
 * （SharedPreferences）两个静态字段；配置主 jar（vox.jar）的 Init
 * 有 e 却把 d 定义成 int，同样对不上。两个 jar 的 Init 都满足不了
 * XBPQ，homeContent 在 initApi 写 Init.e 时抛 NoSuchFieldError，
 * 首页恒空。
 *
 * 3.0.1 背景（2026-12-11 RRZY 接口 trace_9 实锤）：该接口主 jar
 * （20261210.jar）自带 Init 定义了 checkPermission / startGoProxy
 * 等一整套新式方法，却缺经典字段 a/b/c/d 与 show/a 方法；选 Init
 * 规则判定自带 Init 不合格、回落本垫片，而垫片当时只有
 * d/e/init/context/execute/run/getActivity/show 一小套——蜘蛛调
 * checkPermission 抛 NoSuchMethodError（天天 jar 详情空、配置中心
 * 初始化抛错），jar 自带 Init.init 从未运行、其内部静态状态没建
 * 起来（哔哩蜘蛛初始化空指针、梨园戏曲卡死）。
 *
 * 本类提供蜘蛛代码期望的完整 Init 表面：经典字段 a/b/c/d/e/v 与
 * init/context/execute/run/post/getActivity/show/a/checkPermission/
 * get/getConfigActivity/saveConfig/startFloatBall/
 * interceptActivityStart/startGoProxy/d/e/i/write 方法集（签名按
 * 20261210.jar dex 方法引用表核对）。JarLoader 的类委托按「谁满足
 * 本 jar 引用的 Init 成员最多」选来源（精确全满足优先）；自带完整
 * Init 的 jar 仍用各自的 Init，不受影响。字段 e 保持 String 口径
 * （XBPQ 家族）；个别 jar 引用的 e:HashMap 本垫片给不了，选来源时
 * 按满足数计较，自带 Init 满足更多时走自带。
 */
public class Init {

    /** 蜘蛛共享线程池（经典 Init.a），init 时赋值。 */
    public static ExecutorService a;

    /** 蜘蛛共享主线程 Handler（经典 Init.b），init 时赋值。 */
    public static Handler b;

    /** 蜘蛛共享 Application（经典 Init.c），init 时赋值。 */
    public static Application c;

    /** 蜘蛛共享的 SharedPreferences（XBPQ 存 cookie/配置用），init 时赋值。 */
    public static SharedPreferences d;

    /** 蜘蛛共享字符串槽（XBPQ.initApi 写入），init 不清零、跨调用保留。 */
    public static String e;

    /** 蜘蛛共享字符串槽（新式 Init.v），init 不清零、跨调用保留。 */
    public static String v;

    private static volatile Application app;

    private static final Handler HANDLER = new Handler(Looper.getMainLooper());

    private static final ExecutorService EXECUTOR =
            Executors.newCachedThreadPool(runnable -> {
                Thread thread = new Thread(runnable, "spider-init");
                thread.setDaemon(true);
                return thread;
            });

    /** 与各 jar Init$Loader 同形态的单例持有者（蜘蛛代码偶有引用）。 */
    public static class Loader {
        public static final Init a = new Init();
    }

    public static void init(Context context) {
        if (context == null) return;
        Context application = context.getApplicationContext();
        if (application instanceof Application) {
            app = (Application) application;
        }
        a = EXECUTOR;
        b = HANDLER;
        if (app != null) {
            c = app;
            if (d == null) {
                d = app.getSharedPreferences("spider_init", Context.MODE_PRIVATE);
            }
        }
        // 预热共享 OkHttp 客户端：部分蜘蛛初始化直接取客户端发请求，
        // 客户端没建起来会空指针（trace_9 哔哩蜘蛛实锤）。
        try {
            OkHttp.client();
        } catch (Throwable ignored) {
            // 预热失败不拖死初始化：真发请求时还会懒建。
        }
    }

    public static Application context() {
        Application current = app;
        if (current != null) return current;
        Context runtimeContext = Runtime.context();
        return runtimeContext instanceof Application
                ? (Application) runtimeContext
                : null;
    }

    public static Activity getActivity() {
        return Runtime.activity();
    }

    /** 配置页 Activity：宿主无独立配置页，回当前 Activity。 */
    public static Activity getConfigActivity() {
        return Runtime.activity();
    }

    /** 单例入口（新式 Init.get）：回 Loader 持有的实例。 */
    public static Init get() {
        return Loader.a;
    }

    public static void execute(Runnable runnable) {
        if (runnable != null) EXECUTOR.execute(runnable);
    }

    public static void run(Runnable runnable) {
        if (runnable != null) HANDLER.post(runnable);
    }

    public static void run(Runnable runnable, int delayMillis) {
        if (runnable != null) HANDLER.postDelayed(runnable, delayMillis);
    }

    /** 主线程投递（新式 Init.post），与 run 同义。 */
    public static void post(Runnable runnable) {
        if (runnable != null) HANDLER.post(runnable);
    }

    public static void show(String text) {
        if (text == null || text.isEmpty()) return;
        try {
            Runtime.toast(text);
        } catch (Throwable ignored) {
            // toast 通道未注册时静默：蜘蛛提示失败不得拖死调用方。
        }
    }

    /** 经典 Init.a()：无参初始化钩子，宿主无额外动作。 */
    public static void a() {
    }

    /**
     * 权限检查钩子：蜘蛛在读写文件前调用。宿主走应用私有目录与
     * SAF，不需要蜘蛛侧申请存储权限，静默放行。
     */
    public static void checkPermission() {
    }

    /** 配置保存钩子：蜘蛛配置由蜘蛛自己落盘，宿主无额外动作。 */
    public static void saveConfig() {
    }

    /** 悬浮球钩子：宿主无悬浮球，静默。 */
    public static void startFloatBall() {
    }

    /** Activity 启动拦截钩子：宿主不拦截，静默。 */
    public static void interceptActivityStart() {
    }

    /** Go 代理钩子：宿主无 Go 代理运行时，静默（蜘蛛自有回落）。 */
    public static void startGoProxy(Context context) {
    }

    /** 读文件全文（新式 Init.d(File)）；读不到回空串。 */
    public static String d(File file) {
        if (file == null) return "";
        try (InputStream input = new FileInputStream(file)) {
            ByteArrayOutputStream output = new ByteArrayOutputStream();
            byte[] buffer = new byte[8192];
            int read;
            while ((read = input.read(buffer)) > 0) output.write(buffer, 0, read);
            return output.toString(StandardCharsets.UTF_8.name());
        } catch (Throwable ignored) {
            return "";
        }
    }

    /** 把流写到路径（新式 Init.e(InputStream,String)）；失败静默。 */
    public static void e(InputStream input, String path) {
        if (input == null || path == null) return;
        write(new File(path), input);
    }

    /** 按路径打开输入流（新式 Init.i(String)）；打不开回 null。 */
    public static InputStream i(String path) {
        if (path == null) return null;
        try {
            File file = new File(path);
            return file.isFile() ? new FileInputStream(file) : null;
        } catch (Throwable ignored) {
            return null;
        }
    }

    /** 把流写进文件（新式 Init.write(File,InputStream)）；失败静默。 */
    public static void write(File file, InputStream input) {
        if (file == null || input == null) return;
        try {
            File parent = file.getParentFile();
            if (parent != null && !parent.exists()) parent.mkdirs();
            try (OutputStream output = new FileOutputStream(file)) {
                byte[] buffer = new byte[8192];
                int read;
                while ((read = input.read(buffer)) > 0) output.write(buffer, 0, read);
            }
        } catch (Throwable ignored) {
            // 写失败静默：蜘蛛文件辅助失败不得拖死调用方。
        }
    }
}
