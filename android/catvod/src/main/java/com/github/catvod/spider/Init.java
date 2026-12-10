package com.github.catvod.spider;

import android.app.Activity;
import android.app.Application;
import android.content.Context;
import android.content.SharedPreferences;
import android.os.Handler;
import android.os.Looper;

import com.github.catvod.Runtime;

import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * 宿主侧蜘蛛 Init 兼容垫片（2.2.58）。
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
 * 本类提供 XBPQ 家族蜘蛛期望的完整 Init 表面：静态字段 d/e 与
 * init/context/execute/run/getActivity/show 方法集（签名按 xbpq.jar
 * dex 方法引用表核对）。JarLoader 的类委托只在「站点 jar 自带 Init
 * 与主 jar Init 都缺 d/e 字段」时才把 Init 解析到本类；主 jar 与
 * 自带完整 Init 的站点 jar 仍用各自的 Init，不受影响。
 */
public class Init {

    /** 蜘蛛共享的 SharedPreferences（XBPQ 存 cookie/配置用），init 时赋值。 */
    public static SharedPreferences d;

    /** 蜘蛛共享字符串槽（XBPQ.initApi 写入），init 不清零、跨调用保留。 */
    public static String e;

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
        if (app != null && d == null) {
            d = app.getSharedPreferences("spider_init", Context.MODE_PRIVATE);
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

    public static void execute(Runnable runnable) {
        if (runnable != null) EXECUTOR.execute(runnable);
    }

    public static void run(Runnable runnable) {
        if (runnable != null) HANDLER.post(runnable);
    }

    public static void run(Runnable runnable, int delayMillis) {
        if (runnable != null) HANDLER.postDelayed(runnable, delayMillis);
    }

    public static void show(String text) {
        if (text == null || text.isEmpty()) return;
        try {
            Runtime.toast(text);
        } catch (Throwable ignored) {
            // toast 通道未注册时静默：蜘蛛提示失败不得拖死调用方。
        }
    }
}
