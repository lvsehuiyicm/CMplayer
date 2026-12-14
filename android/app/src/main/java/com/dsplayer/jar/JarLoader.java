package com.dsplayer.jar;

import android.content.Context;
import android.text.TextUtils;
import android.util.Base64;
import android.util.Log;

import com.github.catvod.crawler.Spider;
import com.github.catvod.crawler.SpiderApi;
import com.github.catvod.net.Download;
import com.github.catvod.net.Net;
import com.github.catvod.net.OkHttp;
import com.github.catvod.utils.Crypto;
import com.github.catvod.utils.Local;
import com.github.catvod.utils.Path;
import com.github.catvod.utils.RuntimeModule;

import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.Closeable;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.lang.reflect.Modifier;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Enumeration;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.TreeSet;
import java.util.concurrent.CancellationException;
import java.util.concurrent.ConcurrentHashMap;
import java.util.function.Consumer;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

import dalvik.system.DexClassLoader;
import dalvik.system.DexFile;

// J1 jar 加载：FongMi fork 的 JarLoader 原样移植（364 行），只改 FongMi 专属依赖：
// - App.get() → 构造时注入的 applicationContext；
// - JsHost → JarJsHost（本壳实现）；
// - UrlUtil.convert 的 assets 映射（旧烛龙本地 HTTP 服务地址）→ 资产拷到
//   jar 缓存目录再加载；
// - 其余逻辑（md5 校验 / 下载 / 本地拷贝 / 长度+修改时间逐出重载 /
//   DexClassLoader + odex 写 app 私有目录 / Init 与 Proxy 反射）一字未动。
// 同步阻塞调用：桥必须在后台线程调（见 JarSpiderBridge），不要在主线程调。
public class JarLoader extends SpiderLoader {

    private static final String TAG = "JarLoader";

    /**
     * 取证钩子（2.2.44 一次记全）：桥 register 时注入，jar 装载与类
     * 解析的每个关键点记一行。背景：2.2.42 证明蜘蛛 detailContent
     * 返回空、从不调 dialog、约 1 秒后原生层杀进程——蜘蛛到底摸了
     * 哪些宿主类、哪次类查找落空，必须一次看清。null 时零开销，
     * 钩子抛错被吞。
     */
    public static volatile Consumer<String> traceSink;

    static void trace(String s) {
        Consumer<String> t = traceSink;
        if (t == null) return;
        try {
            t.accept(s);
        } catch (Throwable ignored) {
        }
    }

    /**
     * 带类查找记录的 DexClassLoader（2.2.44 取证）：loadClass 每次
     * 被问到一个类名就记一行（去重，上限 4000 个类名）——谁定义的
     * （父加载器=宿主 / 本 jar / 找不到）。蜘蛛载荷的类请求经父优先
     * 委托都会路过这里：它引用了哪些宿主类（Runtime、SpiderApi、
     * com.fongmi.* 等）、哪次查找落空（宿主身份探针的典型痕迹），
     * 一次全记下来。记录只读不改委托语义。
     */
    private static final class TraceDexClassLoader extends DexClassLoader {

        private static final ConcurrentHashMap<String, Boolean> SEEN =
                new ConcurrentHashMap<>();
        private static final int MAX_SEEN = 4000;
        private static final String INIT_CLASS = "com.github.catvod.spider.Init";

        // Init 解析来源（2.2.58）：OWN=本 jar 自带 Init 字段齐全；
        // MAIN=配置主 jar 的 Init 字段齐全（共享主 jar 状态）；
        // HOST=两者都缺 d/e 字段，回落宿主兼容垫片
        // com.github.catvod.spider.Init（VOX 包 xbpq.jar 实锤：
        // 自带 Init 只有 Handler/Application，主 jar Init 的 d 是
        // int，XBPQ 引用的 d:SharedPreferences/e:String 谁都给不了）。
        private enum InitProvider { OWN, MAIN, HOST }

        /** 配置主 jar 的加载器（本站 jar ≠ 主 jar 时非空）：Init 委托与缺类兜底用。 */
        private final TraceDexClassLoader mainLoader;

        /** 本 jar 文件路径（Init 字段表核对用，dexPath 即 jar 路径）。 */
        private final String dexPathForInspect;

        /** DexClassLoader 优化目录（补跑 jar Init.init 的隔离加载器用）。 */
        private final String optimizedDir;

        /** jar 自带 Init.init 是否已补跑（每加载器只跑一次）。 */
        private volatile boolean jarInitRan;

        private volatile InitProvider initProvider;

        TraceDexClassLoader(String dexPath, String optimizedDirectory,
                            String librarySearchPath, ClassLoader parent) {
            this(dexPath, optimizedDirectory, librarySearchPath, parent, null);
        }

        TraceDexClassLoader(String dexPath, String optimizedDirectory,
                            String librarySearchPath, ClassLoader parent,
                            TraceDexClassLoader mainLoader) {
            super(dexPath, optimizedDirectory, librarySearchPath, parent);
            this.mainLoader = mainLoader;
            this.dexPathForInspect = dexPath;
            this.optimizedDir = optimizedDirectory;
        }

        private static boolean isInitClass(String name) {
            return name.equals(INIT_CLASS) || name.startsWith(INIT_CLASS + "$");
        }

        /** Init 类是否带蜘蛛代码要的静态字段 d:SharedPreferences + e:String。 */
        private static boolean hasInitFields(InitInfo info) {
            return info.hasD && info.hasE;
        }

        /** defines 满足 refs 的个数（选 Init 来源按满足数计较用）。 */
        private static int satisfied(java.util.Set<String> defines,
                                     java.util.Set<String> refs) {
            int count = 0;
            for (String ref : refs) if (defines.contains(ref)) count++;
            return count;
        }

        /** refs 里 defines 缺的成员（取证：选定来源后仍可能抛错的面）。 */
        private static String missingOf(java.util.Set<String> defines,
                                        java.util.Set<String> refs) {
            java.util.List<String> missing = new java.util.ArrayList<>();
            for (String ref : refs) if (!defines.contains(ref)) missing.add(ref);
            java.util.Collections.sort(missing);
            return missing.toString();
        }

        /** 宿主垫片 Init 定义的成员（与 catvod Init.java 同步维护）。 */
        private static final java.util.Set<String> HOST_INIT_DEFINES =
                new java.util.HashSet<>(java.util.Arrays.asList(
                        "a:Ljava/util/concurrent/ExecutorService;",
                        "b:Landroid/os/Handler;",
                        "c:Landroid/app/Application;",
                        "d:Landroid/content/SharedPreferences;",
                        "e:Ljava/lang/String;",
                        "v:Ljava/lang/String;",
                        "<init>()V",
                        "init(Landroid/content/Context;)V",
                        "context()Landroid/app/Application;",
                        "getActivity()Landroid/app/Activity;",
                        "getConfigActivity()Landroid/app/Activity;",
                        "get()Lcom/github/catvod/spider/Init;",
                        "execute(Ljava/lang/Runnable;)V",
                        "run(Ljava/lang/Runnable;)V",
                        "run(Ljava/lang/Runnable;I)V",
                        "post(Ljava/lang/Runnable;)V",
                        "show(Ljava/lang/String;)V",
                        "a()V",
                        "checkPermission()V",
                        "saveConfig()V",
                        "startFloatBall()V",
                        "interceptActivityStart()V",
                        "startGoProxy(Landroid/content/Context;)V",
                        "d(Ljava/io/File;)Ljava/lang/String;",
                        "e(Ljava/io/InputStream;Ljava/lang/String;)V",
                        "i(Ljava/lang/String;)Ljava/io/InputStream;",
                        "write(Ljava/io/File;Ljava/io/InputStream;)V"));

        /** 本 jar 自带 Init 的 dex 核对结果（不加载类）。 */
        private static final class InitInfo {
            boolean exists;
            boolean hasD;
            boolean hasE;
            /** 自带 Init 定义的成员（字段 name:type / 方法 name+描述符）。 */
            final java.util.Set<String> defines = new java.util.HashSet<>();
            /** 本 jar 代码引用的 Init 成员（同形态）。 */
            final java.util.Set<String> refs = new java.util.HashSet<>();
        }

        private volatile InitInfo ownInitInfo;

        private InitInfo ownInit() {
            InitInfo info = ownInitInfo;
            if (info != null) return info;
            synchronized (this) {
                if (ownInitInfo == null) ownInitInfo = inspectInit(dexPathForInspect);
                return ownInitInfo;
            }
        }

        /**
         * 只读 jar 的 dex 字段表核对 spider.Init 的静态字段，不定义类。
         * 2.2.58 用 findClass 探字段会把残缺 Init 定义进本加载器缓存，
         * 后续 loadClass 命中缓存、HOST 委托失效（trace_147 实锤：
         * provider=HOST 仍抛 NoSuchFieldError，Init 定义在 xbpq.jar）。
         */
        private static InitInfo inspectInit(String jarPath) {
            InitInfo info = new InitInfo();
            try (java.util.zip.ZipFile zip = new java.util.zip.ZipFile(jarPath)) {
                java.util.Enumeration<? extends java.util.zip.ZipEntry> entries =
                        zip.entries();
                while (entries.hasMoreElements()) {
                    java.util.zip.ZipEntry entry = entries.nextElement();
                    String name = entry.getName();
                    if (!name.startsWith("classes") || !name.endsWith(".dex")) continue;
                    byte[] dex;
                    try (java.io.InputStream in = zip.getInputStream(entry)) {
                        dex = in.readAllBytes();
                    }
                    inspectDex(dex, info);
                }
            } catch (Exception ignored) {
                // 读不到按无 Init 处理（回落宿主垫片）
            }
            return info;
        }

        private static void inspectDex(byte[] d, InitInfo info) {
            if (d.length < 0x70) return;
            int stringIdsOff = u32(d, 0x3c);
            int typeIdsSize = u32(d, 0x40);
            int typeIdsOff = u32(d, 0x44);
            int protoIdsOff = u32(d, 0x4c);
            int fieldIdsSize = u32(d, 0x50);
            int fieldIdsOff = u32(d, 0x54);
            int methodIdsSize = u32(d, 0x58);
            int methodIdsOff = u32(d, 0x5c);
            int classDefsSize = u32(d, 0x60);
            int classDefsOff = u32(d, 0x64);
            // 引用收集：field_ids/method_ids 里类为 Init 的成员——本 jar
            // 代码真正用到的 Init 表面。只查 d/e 字段会误判嗷呜这类
            // 自带完整 Init（有 getSpider 等方法、无 d/e 字段）的 jar
            // （2.2.60 真机实锤：provider=HOST 后蜘蛛构造抛
            // NoSuchMethodError Init.getSpider，嗷呜整源空白）。
            for (int i = 0; i < fieldIdsSize; i++) {
                int fid = fieldIdsOff + i * 8;
                int classIdx = u16(d, fid);
                if (classIdx >= typeIdsSize) continue;
                String cls = dexString(d, stringIdsOff,
                        u32(d, typeIdsOff + classIdx * 4));
                if (!"Lcom/github/catvod/spider/Init;".equals(cls)) continue;
                int fTypeIdx = u16(d, fid + 2);
                String fName = dexString(d, stringIdsOff, u32(d, fid + 4));
                String fType = fTypeIdx < typeIdsSize
                        ? dexString(d, stringIdsOff, u32(d, typeIdsOff + fTypeIdx * 4))
                        : "";
                info.refs.add(fName + ":" + fType);
            }
            for (int i = 0; i < methodIdsSize; i++) {
                int mid = methodIdsOff + i * 8;
                int classIdx = u16(d, mid);
                if (classIdx >= typeIdsSize) continue;
                String cls = dexString(d, stringIdsOff,
                        u32(d, typeIdsOff + classIdx * 4));
                if (!"Lcom/github/catvod/spider/Init;".equals(cls)) continue;
                String mName = dexString(d, stringIdsOff, u32(d, mid + 4));
                info.refs.add(mName + methodDesc(d, stringIdsOff, typeIdsOff,
                        typeIdsSize, protoIdsOff, u16(d, mid + 2)));
            }
            for (int i = 0; i < classDefsSize; i++) {
                int def = classDefsOff + i * 32;
                int classIdx = u32(d, def);
                if (classIdx >= typeIdsSize) continue;
                String type = dexString(d, stringIdsOff,
                        u32(d, typeIdsOff + classIdx * 4));
                if (!"Lcom/github/catvod/spider/Init;".equals(type)) continue;
                info.exists = true;
                int classDataOff = u32(d, def + 24);
                if (classDataOff == 0) return;
                int[] pos = {classDataOff};
                int staticFields = uleb(d, pos);
                int instanceFields = uleb(d, pos);
                int directMethods = uleb(d, pos);
                int virtualMethods = uleb(d, pos);
                int fieldIdx = 0;
                for (int f = 0; f < staticFields + instanceFields; f++) {
                    fieldIdx += uleb(d, pos);
                    uleb(d, pos); // access_flags
                    if (fieldIdx >= fieldIdsSize) continue;
                    int fid = fieldIdsOff + fieldIdx * 8;
                    int fTypeIdx = u16(d, fid + 2);
                    int fNameIdx = u32(d, fid + 4);
                    String fName = dexString(d, stringIdsOff, fNameIdx);
                    String fType = fTypeIdx < typeIdsSize
                            ? dexString(d, stringIdsOff, u32(d, typeIdsOff + fTypeIdx * 4))
                            : "";
                    info.defines.add(fName + ":" + fType);
                    if (f < staticFields) {
                        if ("d".equals(fName)
                                && "Landroid/content/SharedPreferences;".equals(fType)) {
                            info.hasD = true;
                        }
                        if ("e".equals(fName) && "Ljava/lang/String;".equals(fType)) {
                            info.hasE = true;
                        }
                    }
                }
                int methodIdx = 0;
                for (int m = 0; m < directMethods + virtualMethods; m++) {
                    methodIdx += uleb(d, pos);
                    uleb(d, pos); // access_flags
                    uleb(d, pos); // code_off
                    if (methodIdx >= methodIdsSize) continue;
                    int mid = methodIdsOff + methodIdx * 8;
                    String mName = dexString(d, stringIdsOff, u32(d, mid + 4));
                    info.defines.add(mName + methodDesc(d, stringIdsOff,
                            typeIdsOff, typeIdsSize, protoIdsOff, u16(d, mid + 2)));
                }
                return;
            }
        }

        /** method_id 的 proto → 描述符 "(参数)返回"。 */
        private static String methodDesc(byte[] d, int stringIdsOff,
                                         int typeIdsOff, int typeIdsSize,
                                         int protoIdsOff, int protoIdx) {
            int pid = protoIdsOff + protoIdx * 12;
            int returnIdx = u32(d, pid + 4);
            int paramsOff = u32(d, pid + 8);
            StringBuilder sb = new StringBuilder("(");
            if (paramsOff != 0) {
                int count = u32(d, paramsOff);
                for (int i = 0; i < count; i++) {
                    int tIdx = u16(d, paramsOff + 4 + i * 2);
                    if (tIdx < typeIdsSize) {
                        sb.append(dexString(d, stringIdsOff,
                                u32(d, typeIdsOff + tIdx * 4)));
                    }
                }
            }
            sb.append(')');
            if (returnIdx < typeIdsSize) {
                sb.append(dexString(d, stringIdsOff,
                        u32(d, typeIdsOff + returnIdx * 4)));
            }
            return sb.toString();
        }

        private static int u16(byte[] d, int off) {
            return (d[off] & 0xff) | ((d[off + 1] & 0xff) << 8);
        }

        private static int u32(byte[] d, int off) {
            return (d[off] & 0xff) | ((d[off + 1] & 0xff) << 8)
                    | ((d[off + 2] & 0xff) << 16) | ((d[off + 3] & 0xff) << 24);
        }

        private static int uleb(byte[] d, int[] pos) {
            int result = 0;
            int shift = 0;
            int b;
            do {
                b = d[pos[0]++] & 0xff;
                result |= (b & 0x7f) << shift;
                shift += 7;
            } while ((b & 0x80) != 0);
            return result;
        }

        private static String dexString(byte[] d, int stringIdsOff, int idx) {
            int off = u32(d, stringIdsOff + idx * 4);
            int[] pos = {off};
            int len = uleb(d, pos);
            return new String(d, pos[0], len, java.nio.charset.StandardCharsets.UTF_8);
        }

        private InitProvider resolveInitProvider() {
            InitProvider provider = initProvider;
            if (provider != null) return provider;
            synchronized (this) {
                if (initProvider != null) return initProvider;
                InitInfo own = ownInit();
                // 引用口径优先（2.2.61）：本 jar 代码引用的 Init 成员，
                // 谁定义齐全用谁。嗷呜自带 Init 无 d/e 字段但有
                // getSpider 等全套方法、满足自身引用 → OWN（只查 d/e
                // 的旧口径把它误判 HOST，蜘蛛构造抛 NoSuchMethodError
                // 整源空白，2.2.60 真机实锤）；XBPQ 引用 d/e 而自带
                // Init 缺失 → 仍落 HOST，行为不变。
                if (own.exists && own.defines.containsAll(own.refs)) {
                    provider = InitProvider.OWN;
                } else if (mainLoader != null
                        && mainLoader.ownInit().defines.containsAll(own.refs)
                        && !own.refs.isEmpty()) {
                    provider = InitProvider.MAIN;
                } else if (!own.refs.isEmpty()
                        && HOST_INIT_DEFINES.containsAll(own.refs)) {
                    provider = InitProvider.HOST;
                } else if (!own.refs.isEmpty()) {
                    // 谁都不全满足（3.0.1，trace_9 实锤）：按满足数选，
                    // 满足最多者胜；并列时有主 jar 优先主 jar（共享
                    // 状态），否则优先自带。RRZY 主 jar 自带 Init 缺
                    // a/b/c/d/show/a 六个经典成员、宿主垫片补全后只
                    // 缺 e:HashMap 一个 → HOST；旧口径按 hasE 一刀切
                    // 落 HOST 却没补垫片，蜘蛛调 checkPermission 抛
                    // NoSuchMethodError 整批 jar 源不能播。
                    int ownScore = own.exists ? satisfied(own.defines, own.refs) : -1;
                    int mainScore = mainLoader != null
                            ? satisfied(mainLoader.ownInit().defines, own.refs) : -1;
                    int hostScore = satisfied(HOST_INIT_DEFINES, own.refs);
                    if (mainScore >= ownScore && mainScore >= hostScore
                            && mainLoader != null && mainLoader.ownInit().exists) {
                        provider = InitProvider.MAIN;
                    } else if (ownScore >= hostScore && own.exists) {
                        provider = InitProvider.OWN;
                    } else {
                        provider = InitProvider.HOST;
                    }
                } else if (hasInitFields(own)) {
                    provider = InitProvider.OWN;
                } else if (mainLoader != null) {
                    InitInfo main = mainLoader.ownInit();
                    if (hasInitFields(main)) {
                        provider = InitProvider.MAIN;
                    } else if (!own.exists) {
                        // 本 jar 没带 Init：用主 jar 的（与主 jar 蜘蛛共享状态），
                        // 主 jar 也没有才回落宿主垫片。
                        provider = main.exists ? InitProvider.MAIN : InitProvider.HOST;
                    } else if (own.hasE && main.hasE) {
                        // vox 家族：两边 Init 都有 e、d 是 int 口径——共享主 jar
                        // Init 状态（checkConfigRemote 等主 jar 方法也在那边）。
                        provider = InitProvider.MAIN;
                    } else {
                        provider = InitProvider.HOST;
                    }
                } else {
                    // 无主 jar：自带 Init 有 e 的是 vox 家族自洽口径（d 按 int
                    // 用自己的），用自己的；没有 e 的残缺 Init 回落宿主垫片
                    // （旧存站点 mainJar 为空时也走这条，trace_147 实锤）。
                    provider = own.hasE ? InitProvider.OWN : InitProvider.HOST;
                }
                java.util.Set<String> chosen = provider == InitProvider.OWN
                        ? own.defines
                        : provider == InitProvider.MAIN && mainLoader != null
                        ? mainLoader.ownInit().defines
                        : HOST_INIT_DEFINES;
                trace("init provider=" + provider
                        + " ownInit=" + own.exists + "/" + own.hasD + "/" + own.hasE
                        + " refs=" + own.refs.size()
                        + " defines=" + own.defines.size()
                        + " missing=" + missingOf(chosen, own.refs));
                initProvider = provider;
                return provider;
            }
        }

        private Class<?> loadInitClass(String name)
                throws ClassNotFoundException {
            switch (resolveInitProvider()) {
                case MAIN:
                    return mainLoader.loadClass(name);
                case HOST:
                    return getParent().loadClass(name);
                default:
                    return findClass(name);
            }
        }

        /**
         * 只对 Init 类 child-first 的隔离加载器：定义 jar 自带的 Init 类，
         * 其余类全部委托本 jar 加载器——jar Init.init 引用的 InitCheck/Gate
         * 等类与蜘蛛读到的是同一份，开关状态才真正共享（3.0.5，RRZY
         * Gate 定罪：check 头三条即 ok=true 返回，名单段不可达；ok 仅
         * jar Init.init 写，宿主只跑宿主 Init.init 时 ok 恒 false，
         * 78 个带 Gate 模板的蜘蛛全回空）。
         */
        private static final class OwnInitLoader extends DexClassLoader {
            OwnInitLoader(String dexPath, String optimizedDirectory,
                          TraceDexClassLoader parent) {
                super(dexPath, optimizedDirectory, null, parent);
            }

            @Override
            protected Class<?> loadClass(String name, boolean resolve)
                    throws ClassNotFoundException {
                if (isInitClass(name)) {
                    synchronized (this) {
                        Class<?> c = findLoadedClass(name);
                        if (c == null) c = findClass(name);
                        if (resolve) resolveClass(c);
                        return c;
                    }
                }
                return super.loadClass(name, resolve);
            }
        }

        /**
         * provider 非 OWN 时补跑 jar 自带的 Init.init（3.0.5）：宿主/主 jar
         * Init 表面继续供蜘蛛读（行为不变），jar Init.init 的副作用
         * （Gate 开关、saveConfig、AuthUi/KeepAlive 等 jar 内部初始化）
         * 此前从未执行，带内部开关的蜘蛛整批回空。异常只记 trace，
         * 永不让 jar 加载失败——保护现在能播的源。
         */
        void runOwnInitIfNeeded(Context ctx) {
            if (jarInitRan) return;
            jarInitRan = true;
            try {
                if (resolveInitProvider() == InitProvider.OWN) return;
                InitInfo own = ownInit();
                if (!own.exists
                        || !own.defines.contains("init(Landroid/content/Context;)V")) {
                    return;
                }
                DexClassLoader iso =
                        new OwnInitLoader(dexPathForInspect, optimizedDir, this);
                Class<?> clz = iso.loadClass(INIT_CLASS);
                clz.getMethod("init", Context.class).invoke(null, ctx);
                trace("initDex jarInit.init ok");
            } catch (Throwable t) {
                trace("initDex jarInit.init threw " + t);
            }
        }

        @Override
        protected Class<?> loadClass(String name, boolean resolve)
                throws ClassNotFoundException {
            try {
                Class<?> c;
                // 与 ClassLoader.loadClass 同口径按加载器串行化查找，
                // 防并发双定义（桥池多线程建蜘蛛时同类并发加载）。
                synchronized (this) {
                    c = findLoadedClass(name);
                    if (c == null) {
                        if (isInitClass(name)) {
                            c = loadInitClass(name);
                        } else {
                            try {
                                c = getParent().loadClass(name);
                            } catch (ClassNotFoundException parentMiss) {
                                try {
                                    c = findClass(name);
                                } catch (ClassNotFoundException ownMiss) {
                                    if (mainLoader == null) throw ownMiss;
                                    c = mainLoader.loadClass(name);
                                }
                            }
                        }
                    }
                }
                if (resolve) resolveClass(c);
                if (SEEN.size() < MAX_SEEN && SEEN.putIfAbsent(name, Boolean.TRUE) == null) {
                    ClassLoader def = c.getClassLoader();
                    trace("loadClass " + name + " -> "
                            + (def == this ? "jar"
                                    : def == mainLoader ? "mainjar"
                                    : def == null ? "boot" : "host"));
                }
                return c;
            } catch (ClassNotFoundException e) {
                if (SEEN.size() < MAX_SEEN
                        && SEEN.putIfAbsent("!" + name, Boolean.TRUE) == null) {
                    trace("loadClass " + name + " -> NOT-FOUND");
                }
                throw e;
            }
        }
    }

    private final Context appContext;
    private final ConcurrentHashMap<String, DexClassLoader> loaders;
    private final ConcurrentHashMap<String, Method> methods;
    private final ConcurrentHashMap<String, Object> locks;
    // 本地 jar 源文件的长度+修改时间（key → {length, lastModified}），
    // JarLoader 跨切换保留后，靠它发现用户换了新的 spider.jar 文件。
    private final ConcurrentHashMap<String, long[]> fileStamps;
    private volatile String recent;

    // 宿主传给全部 jar 蜘蛛的 SpiderApi 共享实例（无状态：3.0.5 起
    // webParse/multiReq 均为真实实现，见 SpiderApi 注释）。
    private static final SpiderApi SPIDER_API = new SpiderApi();

    public JarLoader(Context context) {
        this.appContext = context.getApplicationContext();
        loaders = new ConcurrentHashMap<>();
        methods = new ConcurrentHashMap<>();
        locks = new ConcurrentHashMap<>();
        fileStamps = new ConcurrentHashMap<>();
    }

    @Override
    protected void clearReferences() {
        loaders.clear();
        methods.clear();
        locks.clear();
        fileStamps.clear();
        recent = null;
    }

    public synchronized void setRecent(String recent) {
        checkOpen();
        this.recent = recent;
    }

    private void load(String key, File file, TraceDexClassLoader mainLoader) {
        if (Thread.interrupted()) return;
        if (!Path.exists(file)) {
            Log.e(TAG, "JAR missing or empty, cannot load: " + file);
            throw new SpiderLoadException(new IllegalStateException("Cannot load spider JAR: " + file));
        }
        // setReadOnly() is best-effort only. On shared storage it often
        // fails (read-only media / SAF), and DexClassLoader does NOT need the file
        // to be read-only.
        try {
            file.setReadOnly();
        } catch (Exception ignored) {
        }
        String cachePath = Path.jar().getAbsolutePath();
        trace("dex load key=" + key + " file=" + file.getName() + " len=" + file.length()
                + " mainLoader=" + (mainLoader != null));
        DexClassLoader loader = new TraceDexClassLoader(file.getAbsolutePath(), cachePath, cachePath, RuntimeModule.getSpiderClassLoader(), mainLoader);
        try {
            initDex(loader);
        } catch (Exception e) {
            throw new SpiderLoadException(e);
        }
        cacheLoader(key, loader);
    }

    private synchronized void cacheLoader(String key, DexClassLoader loader) {
        checkOpen();
        invokeProxy(key, loader);
        loaders.put(key, loader);
    }

    private void initDex(DexClassLoader loader) throws Exception {
        // 2.2.46 定向取证：Init.init 前后快照 app 目录，抓载荷解密
        // 落盘的 dex（载荷在自己的 classloader 里跑，类查找看不见；
        // 它把解密代码写到哪、写了什么，文件清单是实锤机会）。
        Map<String, long[]> before = snapshotAppFiles();
        try {
            Class<?> clz = loader.loadClass("com.github.catvod.spider.Init");
            clz.getMethod("init", Context.class).invoke(null, appContext);
            trace("initDex Init.init(appContext) ok");
            // 3.0.5：选定来源的 Init.init 跑完后，补跑 jar 自带 Init.init
            // （provider 非 OWN 时此前从未跑，jar 内部 Gate 开关恒关，
            // RRZY 78 个带模板蜘蛛整批回空实锤）。补跑异常只记 trace。
            if (loader instanceof TraceDexClassLoader traceLoader) {
                traceLoader.runOwnInitIfNeeded(appContext);
            }
        } catch (ClassNotFoundException ignored) {
            trace("initDex no Init class in jar");
        } catch (InvocationTargetException e) {
            trace("initDex Init.init threw " + e.getCause());
            if (e.getCause() instanceof Exception error) throw error;
            if (e.getCause() instanceof Error error) throw error;
            throw e;
        } finally {
            diffAndCapturePayload(before, "initDex");
        }
    }

    /** 取证：递归清单 app 三个目录（路径 → [大小, mtime]），永不抛。 */
    private Map<String, long[]> snapshotAppFiles() {
        Map<String, long[]> out = new HashMap<>();
        try {
            File[] roots = {appContext.getFilesDir(), appContext.getCacheDir(), appContext.getCodeCacheDir()};
            for (File root : roots) {
                if (root != null) collectFiles(root, out, 0);
            }
        } catch (Throwable ignored) {
        }
        return out;
    }

    private void collectFiles(File dir, Map<String, long[]> out, int depth) {
        if (depth > 6 || out.size() > 4000) return;
        File[] kids = dir.listFiles();
        if (kids == null) return;
        for (File f : kids) {
            try {
                if (f.isDirectory()) {
                    collectFiles(f, out, depth + 1);
                } else {
                    out.put(f.getAbsolutePath(), new long[]{f.length(), f.lastModified()});
                }
            } catch (Throwable ignored) {
            }
        }
    }

    /**
     * 取证：与基线 diff，新出现/变化的文件记行；dex/zip 魔数的文件
     * 拷一份到外部 cmplayer pro/payload-capture-*.bin 供 xu 发回分析。
     * 永不抛（取证不能弄死加载）。
     */
    private void diffAndCapturePayload(Map<String, long[]> before, String tag) {
        try {
            Map<String, long[]> after = snapshotAppFiles();
            int fresh = 0;
            for (Map.Entry<String, long[]> e : after.entrySet()) {
                long[] old = before.get(e.getKey());
                long[] now = e.getValue();
                if (old != null && old[0] == now[0] && old[1] == now[1]) continue;
                fresh++;
                File f = new File(e.getKey());
                String magic = fileMagic(f);
                trace("payload-file " + tag + " " + (old == null ? "new" : "changed")
                        + " path=" + e.getKey() + " len=" + now[0] + " magic=" + magic);
                if (("dex".equals(magic) || "zip".equals(magic)) && now[0] > 0 && now[0] <= 30_000_000L) {
                    capturePayloadFile(f);
                }
            }
            trace("payload-file " + tag + " diff done fresh=" + fresh + " total=" + after.size());
        } catch (Throwable ignored) {
        }
    }

    private String fileMagic(File f) {
        try (FileInputStream in = new FileInputStream(f)) {
            byte[] head = new byte[4];
            int n = in.read(head);
            if (n < 4) return "short";
            if (head[0] == 0x64 && head[1] == 0x65 && head[2] == 0x78 && head[3] == 0x0A) return "dex";
            if (head[0] == 0x50 && head[1] == 0x4B) return "zip";
            if (head[0] == 0x7F && head[1] == 0x45 && head[2] == 0x4C && head[3] == 0x46) return "elf";
            return "other";
        } catch (Throwable ignored) {
            return "unreadable";
        }
    }

    private void capturePayloadFile(File f) {
        try {
            File root = android.os.Environment.getExternalStorageDirectory();
            if (root == null) return;
            File dir = new File(root, "cmplayer pro");
            dir.mkdirs();
            String safe = f.getName().replaceAll("[^A-Za-z0-9._-]", "_");
            File dst = new File(dir, "payload-capture-" + safe + ".bin");
            try (FileInputStream in = new FileInputStream(f); FileOutputStream out = new FileOutputStream(dst)) {
                byte[] buf = new byte[65536];
                int n;
                while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            }
            trace("payload-file captured " + dst.getName() + " len=" + dst.length());
        } catch (Throwable ignored) {
        }
    }

    private void invokeProxy(String key, DexClassLoader loader) {
        try {
            Class<?> clz = loader.loadClass("com.github.catvod.spider.Proxy");
            Method method = clz.getMethod("proxy", Map.class);
            methods.put(key, method);
            trace("invokeProxy key=" + key + " proxy method ok");
        } catch (Throwable e) {
            trace("invokeProxy key=" + key + " failed " + e);
            e.printStackTrace();
        }
    }

    /** 站点 jar 是否挂在配置主 jar 之下（2.2.58 Init 委托）：主 jar 非空且与本站 jar 不同。 */
    private static boolean parented(String jar, String mainJar) {
        return mainJar != null && !mainJar.isEmpty() && !mainJar.equals(jar);
    }

    /** 加载器缓存键：挂主 jar 的站点 jar 与独立加载是两个加载器，键必须分开。 */
    private static String loaderKey(String jar, String mainJar) {
        return parented(jar, mainJar) ? Crypto.md5(mainJar + "|" + jar) : Crypto.md5(jar);
    }

    public void parseJar(String jar, String mainJar) {
        String key = loaderKey(jar, mainJar);
        Object lock;
        synchronized (this) {
            checkOpen();
            if (loaders.containsKey(key)) {
                // 本地 jar 文件被用户换掉时缓存会一直命中旧的 DexClassLoader。
                // 命中时校验源文件长度/修改时间，变了就逐出重载；没变才直接返回。
                // http jar 不校验（URL 缓存 + md5 机制已覆盖）。
                if (!isLocalJarChanged(key, jar)) return;
                loaders.remove(key);
                methods.remove(key);
                fileStamps.remove(key);
            }
            lock = locks.computeIfAbsent(key, k -> new Object());
        }
        synchronized (lock) {
            checkOpen();
            if (!loaders.containsKey(key)) {
                loadJar(key, jar, mainJar);
                recordLocalJarStamp(key, jar);
            }
        }
    }

    // 本地 jar 源文件的长度+修改时间（换文件检测用）；不是本地文件返回 null。
    private static long[] localJarStamp(String jar) {
        String plain = jar.split(";md5;")[0];
        if (!plain.startsWith("file") && !new File(plain).isFile()) return null;
        File src = localJarFile(plain);
        if (!Path.exists(src)) return null;
        return new long[]{src.length(), src.lastModified()};
    }

    private boolean isLocalJarChanged(String key, String jar) {
        long[] recorded = fileStamps.get(key);
        if (recorded == null) return false;
        long[] current = localJarStamp(jar);
        if (current == null) return false;
        return current[0] != recorded[0] || current[1] != recorded[1];
    }

    private void recordLocalJarStamp(String key, String jar) {
        long[] stamp = localJarStamp(jar);
        if (stamp != null) fileStamps.put(key, stamp);
    }

    // 本地 jar 路径确定性剥离 file:// scheme。不要用 Path.local()：
    // 它 replace("file:/","") 后先拼 new File(root(), path) 再回退，
    // file:/ 单斜杠与 file:// 三斜杠走不同分支，容易在共享存储路径上悄悄算错。
    // file:// URL 的路径段是百分号编码的（中文文件夹名常见，如
    // file:///.../%E6%9C%AC%E5%9C%B0%E5%8C%85/new.jar）：不解码就拿编码串
    // 当文件名，文件永远找不到（2.1.1 实锤）。只解码带 scheme 的输入；
    // 裸路径原样返回，文件名里的真 % 不受影响。
    private static File localJarFile(String jar) {
        String path = jar;
        boolean hadScheme = false;
        if (path.startsWith("file://")) {
            path = path.substring("file://".length());
            hadScheme = true;
        } else if (path.startsWith("file:")) {
            path = path.substring("file:".length());
            hadScheme = true;
        }
        return new File(hadScheme ? decodeUrlPath(path) : path);
    }

    // URL 路径段 UTF-8 解码。URLDecoder 会把 + 解成空格，文件路径里的 +
    // 是合法字符，先护住；解码失败回落原串（不比原来更差）。
    private static String decodeUrlPath(String path) {
        try {
            return URLDecoder.decode(path.replace("+", "%2B"), "UTF-8");
        } catch (Exception ignored) {
            return path;
        }
    }

    private static synchronized File copyLocalJar(String jar) {
        File src = localJarFile(jar);
        if (!Path.exists(src)) {
            Log.e(TAG, "Local spider JAR not found: " + jar);
            throw new SpiderLoadException(new IllegalStateException("Cannot load spider JAR: " + jar));
        }
        File dst = Path.jar(jar);
        if (Path.exists(dst) && Path.exists(src) && dst.length() == src.length() && dst.lastModified() >= src.lastModified()) return dst;
        File parent = dst.getParentFile();
        if (parent != null) parent.mkdirs();
        File tmp = new File(dst.getParent(), dst.getName() + ".tmp");
        try (InputStream in = new FileInputStream(src); OutputStream out = new FileOutputStream(tmp)) {
            byte[] buffer = new byte[8192];
            int read;
            while ((read = in.read(buffer)) != -1) out.write(buffer, 0, read);
            if (!tmp.renameTo(dst)) throw new IOException("Cannot move cached JAR into place");
            return dst;
        } catch (IOException | RuntimeException e) {
            Log.w(TAG, "Cannot cache local JAR, use original: " + jar, e);
            if (tmp.exists()) tmp.delete();
            return src;
        }
    }

    // assets:// 或 assets/ 开头的 jar：旧烛龙把它映射到本地 HTTP 服务地址，
    // 本壳没有这个服务——直接把资产拷到 jar 缓存目录再加载。
    private File copyAssetJar(String jar) {
        String assetPath = jar;
        if (assetPath.startsWith("assets://")) assetPath = assetPath.substring("assets://".length());
        else if (assetPath.startsWith("assets/")) assetPath = assetPath.substring("assets/".length());
        else if (assetPath.startsWith("assets:")) assetPath = assetPath.substring("assets:".length());
        File dst = Path.jar(jar);
        File parent = dst.getParentFile();
        if (parent != null) parent.mkdirs();
        try (InputStream in = appContext.getAssets().open(assetPath);
             OutputStream out = new FileOutputStream(dst)) {
            byte[] buffer = new byte[8192];
            int read;
            while ((read = in.read(buffer)) != -1) out.write(buffer, 0, read);
            return dst;
        } catch (IOException e) {
            throw new SpiderLoadException(new IllegalStateException("Cannot load spider JAR from assets: " + jar, e));
        }
    }

    // 把 jar 位置串解析成本地文件（md5 命中 / 下载 / 本地拷贝 / 资产拷贝），
    // 不建 DexClassLoader。供 listSpiders 用；loadJar 复用同一解析。
    public File resolveJarFile(String jar) {
        String[] texts = jar.split(";md5;");
        String md5 = texts.length > 1 ? texts[1].trim() : "";
        if (md5.startsWith("http")) md5 = OkHttp.string(md5).trim();
        jar = texts[0];
        if (!md5.isEmpty() && Crypto.equals(Path.jar(jar), md5)) return Path.jar(jar);
        if (jar.startsWith("http") || jar.startsWith("img+")) return downloadHttpJar(jar, Path.jar(jar));
        if (jar.startsWith("assets")) return copyAssetJar(jar);
        if (jar.startsWith("file")) return copyLocalJar(jar);
        if (isLocalFile(jar)) return copyLocalJar(jar);
        Log.e(TAG, "Unsupported spider JAR location, skip loading: " + jar);
        throw new SpiderLoadException(new IllegalStateException("Unsupported spider JAR location: " + jar));
    }

    // 图里藏 jar 的记号（嗷呜同款）：响应是张图 + `XXXXXXXX**` + Base64 jar。
    // 与 Dart 侧解配置的 unwrapEmbeddedConfig 同一个正则，只取 Base64 段、
    // 不解析 JSON；机制自己写，没抄 AVBox 的 getImgJar 原文。
    private static final Pattern IMG_JAR_PATTERN =
            Pattern.compile("[A-Za-z0-9]{8}\\*\\*([A-Za-z0-9+/=]+)");

    // http(s) jar 下载（含图里藏 jar 解包）。触发二选一：位置串带 `img+`
    // 前缀（AVBox 同款写法），或下载回来的响应体里含记号（嗷呜的 spider
    // 就是裸 PNG 地址，没带 img+ 前缀）。真 jar 是 ZIP（头两字节 `PK`），
    // 不会误判；只有非 PK 的响应才去找记号解包，找不到就原样返回、走老路
    // 加载报错，不比原来更差。解出的 jar 写回同一缓存文件，配置里的
    // `;md5;` 校验（对解包后的 jar 算）不受影响。
    private static File downloadHttpJar(String location, File cache) {
        String url = location;
        boolean inImg = false;
        if (url.startsWith("img+")) {
            url = url.substring(4);
            inImg = true;
        }
        File downloaded = Download.create(url, cache).get();
        if (!inImg && isZipFile(downloaded)) return downloaded;
        byte[] jarBytes = unpackImgJar(downloaded);
        if (jarBytes == null) {
            if (inImg) {
                throw new SpiderLoadException(new IllegalStateException("No embedded JAR found in image: " + location));
            }
            return downloaded;
        }
        try (OutputStream out = new FileOutputStream(downloaded)) {
            out.write(jarBytes);
            return downloaded;
        } catch (IOException e) {
            throw new SpiderLoadException(new IllegalStateException("Cannot write unpacked JAR: " + cache, e));
        }
    }

    // ZIP 魔数：jar 就是 ZIP，头两字节是 `PK`。
    private static boolean isZipFile(File file) {
        try (InputStream in = new FileInputStream(file)) {
            return in.read() == 'P' && in.read() == 'K';
        } catch (IOException ignored) {
            return false;
        }
    }

    // 在响应体里找 `8 位字符 + **` 记号，取其后 Base64 解码成 jar 字节；
    // 找不到记号或解码失败返回 null。响应是二进制图片，读字节后按
    // ISO-8859-1 转串（每字节 1 字符不走样），ASCII 记号与 Base64 不受影响。
    private static byte[] unpackImgJar(File file) {
        try {
            ByteArrayOutputStream buffer = new ByteArrayOutputStream();
            try (InputStream in = new FileInputStream(file)) {
                byte[] chunk = new byte[8192];
                int read;
                while ((read = in.read(chunk)) != -1) buffer.write(chunk, 0, read);
            }
            Matcher matcher = IMG_JAR_PATTERN.matcher(
                    new String(buffer.toByteArray(), StandardCharsets.ISO_8859_1));
            if (!matcher.find()) return null;
            return Base64.decode(matcher.group(1), Base64.DEFAULT);
        } catch (Exception ignored) {
            return null;
        }
    }

    private void loadJar(String key, String jar, String mainJar) {
        TraceDexClassLoader main = null;
        if (parented(jar, mainJar)) {
            // 先把配置主 jar 装好，站点 jar 的 Init 委托与缺类兜底都指它。
            parseJar(mainJar, "");
            DexClassLoader mainDex = loaders.get(loaderKey(mainJar, ""));
            if (mainDex instanceof TraceDexClassLoader) {
                main = (TraceDexClassLoader) mainDex;
            }
        }
        load(key, resolveJarFile(jar), main);
    }

    private static boolean isLocalFile(String jar) {
        return !TextUtils.isEmpty(jar) && new File(jar).isFile();
    }

    public DexClassLoader dex(String jar, String mainJar) {
        if (TextUtils.isEmpty(jar)) return null;
        String jaKey = loaderKey(jar, mainJar);
        parseJar(jar, mainJar);
        DexClassLoader loader = loaders.get(jaKey);
        if (loader == null) throw new SpiderLoadException(new IllegalStateException("Cannot load spider JAR: " + jar));
        return loader;
    }

    public Spider getSpider(String key, String api, String ext, String jar, String mainJar) {
        trace("getSpider key=" + key + " api=" + api + " extLen=" + (ext == null ? -1 : ext.length()));
        // 2.2.46 取证：载荷可能在第一次建蜘蛛时才落盘，每 key 补一次 diff。
        boolean first = payloadDiffedKeys.add(loaderKey(jar, mainJar) + key);
        Map<String, long[]> before = first ? snapshotAppFiles() : null;
        try {
            return load(loaderKey(jar, mainJar) + key, appContext, ext, () -> newSpider(key, api, jar, mainJar));
        } finally {
            if (before != null) diffAndCapturePayload(before, "getSpider");
        }
    }

    private final java.util.Set<String> payloadDiffedKeys = ConcurrentHashMap.newKeySet();

    Spider newSpider(String key, String api, String jar, String mainJar) throws Exception {
        String jaKey = loaderKey(jar, mainJar);
        parseJar(jar, mainJar);
        DexClassLoader loader = loaders.get(jaKey);
        if (loader == null) throw new IllegalStateException("Cannot load spider JAR: " + jar);
        return newSpider(key, api, loader);
    }

    private static DexClassLoader openDex(File file) throws Exception {
        if (!Path.exists(file)) throw new IllegalArgumentException("JAR is missing or empty: " + file);
        try {
            file.setReadOnly();
        } catch (Exception ignored) {
        }
        String cachePath = file.getParent();
        return new TraceDexClassLoader(file.getAbsolutePath(), cachePath, cachePath, RuntimeModule.getSpiderClassLoader());
    }

    @SuppressWarnings("deprecation")
    static List<String> spiders(File file) throws Exception {
        DexClassLoader loader = openDex(file);
        TreeSet<String> names = new TreeSet<>();
        DexFile dex = new DexFile(file);
        try (Closeable close = dex::close) {
            readSpiders(dex, loader, names);
        }
        return new ArrayList<>(names);
    }

    private static void readSpiders(DexFile dex, DexClassLoader loader, TreeSet<String> names) throws Exception {
        Enumeration<String> entries = dex.entries();
        while (entries.hasMoreElements()) {
            if (Thread.currentThread().isInterrupted()) throw new CancellationException("Crawler test session has ended");
            addSpider(entries.nextElement().replace('/', '.'), loader, names);
        }
    }

    private static void addSpider(String name, DexClassLoader loader, TreeSet<String> names) throws Exception {
        String prefix = "com.github.catvod.spider.";
        if (!name.startsWith(prefix)) return;
        Class<?> clz = Class.forName(name, false, loader);
        if (clz.getClassLoader() != loader || !Spider.class.isAssignableFrom(clz) || !Modifier.isPublic(clz.getModifiers()) || Modifier.isAbstract(clz.getModifiers())) return;
        if (Arrays.stream(clz.getConstructors()).anyMatch(constructor -> constructor.getParameterTypes().length == 0)) names.add("csp_" + name.substring(prefix.length()));
    }

    static DexClassLoader newDex(File file) throws Exception {
        DexClassLoader loader = openDex(file);
        initDexStatic(loader);
        return loader;
    }

    private static void initDexStatic(DexClassLoader loader) throws Exception {
        try {
            Class<?> clz = loader.loadClass("com.github.catvod.spider.Init");
            clz.getMethod("init", Context.class).invoke(null, com.github.catvod.Runtime.context());
        } catch (ClassNotFoundException ignored) {
        } catch (InvocationTargetException e) {
            if (e.getCause() instanceof Exception error) throw error;
            if (e.getCause() instanceof Error error) throw error;
            throw e;
        }
    }

    static Spider newSpider(String key, String api, DexClassLoader loader) throws Exception {
        Spider spider;
        String className = "com.github.catvod.spider." + api.substring(4);
        try {
            spider = (Spider) loader.loadClass(className).getDeclaredConstructor().newInstance();
            trace("newSpider key=" + key + " class=" + className + " instance ok");
        } catch (InvocationTargetException e) {
            trace("newSpider key=" + key + " class=" + className + " ctor threw " + e.getCause());
            if (e.getCause() instanceof Exception error) throw error;
            if (e.getCause() instanceof Error error) throw error;
            throw e;
        }
        // 2.2.23：宿主传一个能干活的 SpiderApi（2.1.17 只补了类、没传实例，
        // Spider.api 一直是 null，按新版编的蜘蛛调 api.webParse/multiReq
        // 等直接空指针）。共享实例即可——SpiderApi 无状态（webParse/
        // multiReq 目前给安全默认值，见 SpiderApi 注释；log/getPort/
        // getAddress/lrcToSrt/getScreenOrientation 是真实实现）。
        // 在 createSpider 的 spider.init(context, ext) 之前调：蜘蛛的
        // init 里就可能用 api。
        spider.initApi(SPIDER_API);
        spider.siteKey = key;
        spider.net = new Net(JarJsHost.INSTANCE, key);
        spider.local = new Local(key);
        return spider;
    }

    // 列出 jar 里的 spider 类（csp_XXX 形态）。J1 桥 listSpiders 用。
    public List<String> listSpiders(String jar) throws Exception {
        return spiders(resolveJarFile(jar));
    }

    private DexClassLoader requireRecentLoader() {
        DexClassLoader loader = loaders.get(recent);
        if (loader == null) throw new IllegalStateException("No jar loaded for recent key: " + recent);
        return loader;
    }

    public JSONObject jsonExt(String key, LinkedHashMap<String, String> jxs, String url) throws Throwable {
        Class<?> clz = requireRecentLoader().loadClass("com.github.catvod.parser.Json" + key);
        Method method = clz.getMethod("parse", LinkedHashMap.class, String.class);
        return (JSONObject) method.invoke(null, jxs, url);
    }

    public JSONObject jsonExtMix(String flag, String key, String name, LinkedHashMap<String, HashMap<String, String>> jxs, String url) throws Throwable {
        Class<?> clz = requireRecentLoader().loadClass("com.github.catvod.parser.Mix" + key);
        Method method = clz.getMethod("parse", LinkedHashMap.class, String.class, String.class, String.class);
        return (JSONObject) method.invoke(null, jxs, name, flag, url);
    }

    public Object[] proxy(Map<String, String> params) throws Exception {
        Method method = recent != null ? methods.get(recent) : null;
        Object[] result = proxyInvoke(method, params);
        if (result != null) return result;
        return tryOthers(params);
    }

    private Object[] tryOthers(Map<String, String> p) {
        return methods.entrySet().stream().filter(e -> !e.getKey().equals(recent)).map(e -> proxyInvoke(e.getValue(), p)).filter(Objects::nonNull).findFirst().orElse(null);
    }

    private Object[] proxyInvoke(Method method, Map<String, String> params) {
        try {
            if (method == null) return null;
            Object raw = method.invoke(null, params);
            return normalizeProxyResult(raw);
        } catch (Throwable e) {
            RuntimeModule.MissingException missing = RuntimeModule.MissingException.find(e);
            if (missing != null) throw missing;
            e.printStackTrace();
            return null;
        }
    }

    // Proxy 返回归一化（2.2.62，trace_159 定罪）：部分 jar 的 Proxy
    // 不回 Object[] 三元组、直接回 NanoHTTPD Response 对象——旧代码
    // 强转 Object[] 抛 ClassCastException 被吞成 null，网关回 404，
    // VOX「测试解析」(do=voxjx) 因此永远不可能命中。反射读
    // Response 的 status/mimeType/data/headers 归一成四元组
    // [code, mime, InputStream, headersMap]（FongMi 同款分支）。
    private Object[] normalizeProxyResult(Object raw) {
        if (raw == null) return null;
        if (raw instanceof Object[]) {
            Object[] arr = (Object[]) raw;
            // 数组包 Response（VOX Proxy 实测形态，trace_169）：
            // proxyFor 追踪只看得到 res[0] 是 Response、看不到数组
            // 长度，故首元素是 Response 一律拆开再归一（不限单元素），
            // 并记长度取证；旧代码原样放行被桥按 size<3 或 code 非
            // 数字丢成 404。
            if (arr.length >= 1 && arr[0] != null
                    && arr[0].getClass().getName().endsWith("NanoHTTPD$Response")) {
                trace("proxy return array-wrapped Response len=" + arr.length);
                return normalizeProxyResult(arr[0]);
            }
            return arr;
        }
        Class<?> clz = raw.getClass();
        if (!clz.getName().endsWith("NanoHTTPD$Response")) {
            trace("proxy return unhandled type=" + clz.getName());
            return null;
        }
        try {
            Object status = clz.getMethod("getStatus").invoke(raw);
            int code = 200;
            if (status instanceof Number) {
                code = ((Number) status).intValue();
            } else if (status != null) {
                Object req = status.getClass().getMethod("getRequestStatus").invoke(status);
                if (req instanceof Number) code = ((Number) req).intValue();
            }
            Object mime = clz.getMethod("getMimeType").invoke(raw);
            Object data = clz.getMethod("getData").invoke(raw);
            // 正文在此读尽成 byte[]（trace_176：桥侧读流得 0 字节，
            // code/mime 都对唯独正文空）：读流后记字节数+预览取证；
            // 流为空时再走 Response.send() 捕获兜底（NanoHTTPD 的
            // send 写出完整响应，剥头取体），两路都空才是真空。
            byte[] body = new byte[0];
            if (data instanceof java.io.InputStream) {
                body = readAll((java.io.InputStream) data);
            } else if (data instanceof byte[]) {
                body = (byte[]) data;
            }
            if (body.length == 0) {
                body = captureSendBody(clz, raw);
            }
            trace("proxy Response body bytes=" + body.length
                    + " preview=" + preview(body));
            Map<String, String> headers = new java.util.LinkedHashMap<>();
            try {
                Object h = clz.getMethod("getHeaders").invoke(raw);
                if (h instanceof Map) {
                    for (Map.Entry<?, ?> e : ((Map<?, ?>) h).entrySet()) {
                        if (e.getKey() != null && e.getValue() != null) {
                            headers.put(e.getKey().toString(), e.getValue().toString());
                        }
                    }
                }
            } catch (Throwable ignored) {
            }
            trace("proxy return Response normalized code=" + code + " mime=" + mime);
            return new Object[]{code, mime == null ? "application/octet-stream" : mime.toString(), body, headers};
        } catch (Throwable e) {
            trace("proxy Response normalize failed " + e);
            return null;
        }
    }

    // ---- 桥用包装：先保证 jar 已加载、recent 指向该 jar，再调对应方法。
    // FongMi 里 recent 由调用层 setRecent；这里收进 loader 内部，桥不用记状态。

    private static byte[] readAll(java.io.InputStream in) {
        try {
            java.io.ByteArrayOutputStream out = new java.io.ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            return out.toByteArray();
        } catch (Throwable e) {
            return new byte[0];
        }
    }

    private static String preview(byte[] body) {
        if (body == null || body.length == 0) return "";
        int n = Math.min(body.length, 160);
        return new String(body, 0, n, java.nio.charset.StandardCharsets.UTF_8)
                .replaceAll("\\s+", " ");
    }

    /** Response.send() 捕获兜底：写出完整 HTTP 响应后剥头取体；
     *  chunked 编码做最小去块（十六进制块长行剥除）。 */
    private static byte[] captureSendBody(Class<?> clz, Object raw) {
        try {
            java.io.ByteArrayOutputStream out = new java.io.ByteArrayOutputStream();
            clz.getMethod("send", java.io.OutputStream.class).invoke(raw, out);
            byte[] all = out.toByteArray();
            int sep = indexOfHeaderEnd(all);
            if (sep < 0) return new byte[0];
            byte[] body = java.util.Arrays.copyOfRange(all, sep, all.length);
            String head = new String(all, 0, sep, java.nio.charset.StandardCharsets.UTF_8)
                    .toLowerCase();
            if (head.contains("transfer-encoding: chunked")) {
                body = dechunk(body);
            }
            return body;
        } catch (Throwable e) {
            return new byte[0];
        }
    }

    private static int indexOfHeaderEnd(byte[] all) {
        for (int i = 0; i + 3 < all.length; i++) {
            if (all[i] == '\r' && all[i + 1] == '\n'
                    && all[i + 2] == '\r' && all[i + 3] == '\n') {
                return i + 4;
            }
        }
        return -1;
    }

    private static byte[] dechunk(byte[] body) {
        java.io.ByteArrayOutputStream out = new java.io.ByteArrayOutputStream();
        int pos = 0;
        while (pos < body.length) {
            int lineEnd = -1;
            for (int i = pos; i + 1 < body.length; i++) {
                if (body[i] == '\r' && body[i + 1] == '\n') { lineEnd = i; break; }
            }
            if (lineEnd < 0) break;
            String sizeLine = new String(body, pos, lineEnd - pos,
                    java.nio.charset.StandardCharsets.UTF_8).trim();
            int size;
            try {
                size = Integer.parseInt(sizeLine.split(";")[0].trim(), 16);
            } catch (Throwable e) {
                break;
            }
            if (size <= 0) break;
            int start = lineEnd + 2;
            int end = Math.min(start + size, body.length);
            out.write(body, start, end - start);
            pos = end + 2;
        }
        return out.toByteArray();
    }

    public Object[] proxyFor(String jar, String mainJar, Map<String, String> params) throws Exception {
        trace("proxyFor params=" + (params == null ? "null" : params.keySet().toString()));
        dex(jar, mainJar);
        setRecent(loaderKey(jar, mainJar));
        Object[] res = proxy(params);
        trace("proxyFor return " + (res == null ? "null" : "code=" + res[0]));
        return res;
    }

    public JSONObject jsonExtFor(String jar, String key, LinkedHashMap<String, String> jxs, String url) throws Throwable {
        trace("jsonExtFor key=" + key);
        dex(jar, "");
        setRecent(Crypto.md5(jar));
        return jsonExt(key, jxs, url);
    }

    public JSONObject jsonExtMixFor(String jar, String flag, String key, String name, LinkedHashMap<String, HashMap<String, String>> jxs, String url) throws Throwable {
        trace("jsonExtMixFor key=" + key + " flag=" + flag);
        dex(jar, "");
        setRecent(Crypto.md5(jar));
        return jsonExtMix(flag, key, name, jxs, url);
    }
}
