package com.github.catvod;

import android.app.Activity;
import android.content.Context;

import com.github.catvod.utils.Task;

import java.lang.ref.WeakReference;
import java.util.concurrent.CompletableFuture;
import java.util.function.BiFunction;
import java.util.function.Consumer;
import java.util.function.Function;
import java.util.function.Supplier;

public class Runtime {

    /**
     * 取证钩子（2.2.44 一次记全）：宿主在 register 时注入，Runtime 的
     * 每个入口被调用时记一行（activity/context/toast/dialog 与三个
     * set* 注册）。背景：2.2.42 证明蜘蛛 detailContent 返回空、从不
     * 调 dialog、约 1 秒后原生层杀进程——蜘蛛在宿主接口上到底碰了
     * 什么、没碰什么，必须一次看清。null 时零开销；钩子抛错被吞，
     * 取证不能反过来弄死蜘蛛调用。
     */
    public static volatile Consumer<String> trace;

    private static final java.util.concurrent.atomic.AtomicInteger contextCalls =
            new java.util.concurrent.atomic.AtomicInteger();

    private static void log(String s) {
        Consumer<String> t = trace;
        if (t == null) return;
        try {
            t.accept(s);
        } catch (Throwable ignored) {
        }
    }

    private volatile Supplier<Activity> activity;
    private volatile Consumer<String> toast;
    private volatile BiFunction<String, Function<String, CompletableFuture<String>>, CompletableFuture<String>> dialog;
    private WeakReference<Context> context;

    private static Runtime get() {
        return Loader.INSTANCE;
    }

    public static void set(Context context) {
        get().context = new WeakReference<>(context);
        log("set context=" + (context == null ? "null"
                : context.getClass().getName() + " pkg=" + context.getPackageName()));
    }

    public static Context context() {
        Context c = get().context == null ? null : get().context.get();
        int n = contextCalls.incrementAndGet();
        // context() 被 catvod 内部高频调用（Path/Local 等），只记前 100
        // 次与每第 100 次，避免取证文件被刷爆；蜘蛛自己的调用在前段
        // 窗口内看得见。
        if (n <= 100 || n % 100 == 0) {
            log("context() n=" + n + " -> " + (c == null ? "null"
                    : c.getClass().getName() + " pkg=" + c.getPackageName()));
        }
        return c;
    }

    public static void setActivity(Supplier<Activity> activity) {
        get().activity = activity;
        log("setActivity registered=" + (activity != null));
    }

    public static Activity activity() {
        Supplier<Activity> supplier = get().activity;
        Activity activity = supplier == null ? null : supplier.get();
        Activity result = activity == null || activity.isFinishing() || activity.isDestroyed() ? null : activity;
        log("activity() -> " + (result == null
                ? "null (supplier=" + (supplier != null) + " raw=" + (activity == null ? "null"
                        : activity.getClass().getName() + " finishing=" + activity.isFinishing()
                                + " destroyed=" + activity.isDestroyed()) + ")"
                : result.getClass().getName()));
        return result;
    }

    public static void setToast(Consumer<String> toast) {
        get().toast = toast;
        log("setToast registered=" + (toast != null));
    }

    public static void toast(String text) {
        log("toast() text=" + (text == null ? "null" : text.substring(0, Math.min(text.length(), 120))));
        get().toast.accept(text);
    }

    public static void setDialog(BiFunction<String, Function<String, CompletableFuture<String>>, CompletableFuture<String>> dialog) {
        get().dialog = dialog;
        log("setDialog registered=" + (dialog != null));
    }

    public static CompletableFuture<String> dialog(String options, Function<String, CompletableFuture<String>> callback) {
        var dialog = get().dialog;
        log("dialog() called optionsLen=" + (options == null ? -1 : options.length())
                + " handler=" + (dialog != null) + " callback=" + (callback != null));
        if (dialog == null) return Task.failedFuture(new UnsupportedOperationException("Dialog requires a compatible App"));
        return dialog.apply(options, callback);
    }

    private static class Loader {
        static volatile Runtime INSTANCE = new Runtime();
    }
}
