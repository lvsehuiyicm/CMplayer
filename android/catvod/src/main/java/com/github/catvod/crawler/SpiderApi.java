package com.github.catvod.crawler;

import android.util.Base64;

import com.github.catvod.Proxy;
import com.github.catvod.net.OkHttp;
import com.google.gson.JsonArray;
import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import com.google.gson.JsonPrimitive;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.Callable;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

import okhttp3.FormBody;
import okhttp3.Headers;
import okhttp3.Request;
import okhttp3.RequestBody;
import okhttp3.Response;

/**
 * 宿主向 jar 蜘蛛提供的服务（2.1.17 新版 catvod API 补齐）。
 *
 * <p>新版 catvod 有这个类，旧版（本仓原样搬入的 FongMi 快照）没有；按新版编的
 * jar 蜘蛛（XBPQ 等）会调它的方法，缺了就 NoSuchMethodError。方法清单取自
 * 本地 10 个 jar 的 dex 方法引用（run51 审计）：webParse / multiReq / log /
 * getPort / getAddress / lrcToSrt / getScreenOrientation。
 *
 * <p>jar 里对这些方法的调用全是 invoke-virtual，说明上游这是个类不是接口，
 * 所以这里也写成类。宿主 JarLoader 建蜘蛛时经 {@link Spider#initApi(SpiderApi)}
 * 传入共享实例。3.0.5 起 webParse/multiReq 均为真实实现（webParse 产出
 * proxy 占位地址、网关 do=webParse 走 WebView 嗅探；multiReq 并行批量
 * 请求），此前两处空实现让调到的源直接断链。
 */
public class SpiderApi {

    /**
     * 网页解析（3.0.5 真实实现）：返回 proxy 占位地址，播放时由宿主
     * 网关 do=webParse 接住、走 WebView 嗅探解析出真流再转发——
     * 与通行 catvod 语义一致（webParse 不在蜘蛛线程同步嗅探，
     * 只产出待解析地址；此前空串占位让调它的源直接断链）。
     * url 以 URL_SAFE base64 携带，避免页面地址里的 &/? 破坏 query。
     */
    public String webParse(String url, String flag) {
        try {
            if (url == null || url.isEmpty()) return "";
            String encoded = Base64.encodeToString(
                    url.getBytes(StandardCharsets.UTF_8),
                    Base64.URL_SAFE | Base64.NO_WRAP);
            return "proxy://do=webParse&flag="
                    + (flag == null ? "" : flag) + "&url=" + encoded;
        } catch (Throwable ignored) {
            return "";
        }
    }

    /**
     * 批量请求（3.0.5 真实实现）：reqs 每项 {url, method, headers,
     * data, postType}，并行（至多 6 路）发请求，结果按原序拼成
     * JsonArray 字符串——响应体是 JSON 的解析成 JSON 元素，其余按
     * 字符串元素；单项失败该位给空串，整体异常给空串。
     */
    public String multiReq(JsonArray reqs) {
        ExecutorService executor = null;
        try {
            if (reqs == null || reqs.size() == 0) return "";
            executor = Executors.newFixedThreadPool(Math.min(reqs.size(), 6));
            List<Future<String>> futures = new ArrayList<>();
            for (JsonElement element : reqs) {
                if (!element.isJsonObject()) continue;
                JsonObject obj = element.getAsJsonObject();
                futures.add(executor.submit((Callable<String>) () -> request(obj)));
            }
            JsonArray result = new JsonArray();
            for (Future<String> future : futures) {
                result.add(toResult(future.get()));
            }
            return result.toString();
        } catch (Throwable ignored) {
            return "";
        } finally {
            if (executor != null) executor.shutdown();
        }
    }

    private static String request(JsonObject obj) {
        try {
            String url = string(obj, "url");
            if (url.isEmpty()) return "";
            Request.Builder builder = new Request.Builder()
                    .url(url)
                    .headers(headers(obj.get("headers")));
            if ("POST".equalsIgnoreCase(string(obj, "method"))) {
                builder.post(body(obj));
            }
            try (Response response = OkHttp.client().newCall(builder.build()).execute()) {
                return response.body() != null ? response.body().string() : "";
            }
        } catch (Throwable ignored) {
            return "";
        }
    }

    private static JsonElement toResult(String text) {
        if (text == null) return new JsonPrimitive("");
        try {
            String trim = text.trim();
            if (trim.startsWith("{") || trim.startsWith("[")) {
                return JsonParser.parseString(trim);
            }
        } catch (Throwable ignored) {
            // 不是合法 JSON 就按原字符串元素给
        }
        return new JsonPrimitive(text);
    }

    private static RequestBody body(JsonObject obj) {
        JsonElement data = obj.get("data");
        if (data == null || data.isJsonNull()) {
            return RequestBody.create(new byte[0], null);
        }
        if ("form".equalsIgnoreCase(string(obj, "postType")) && data.isJsonObject()) {
            FormBody.Builder builder = new FormBody.Builder();
            for (java.util.Map.Entry<String, JsonElement> entry
                    : data.getAsJsonObject().entrySet()) {
                builder.add(entry.getKey(), entry.getValue().getAsString());
            }
            return builder.build();
        }
        String text = data.isJsonPrimitive() ? data.getAsString() : data.toString();
        return RequestBody.create(text.getBytes(StandardCharsets.UTF_8), null);
    }

    private static Headers headers(JsonElement element) {
        try {
            if (element == null || element.isJsonNull() || !element.isJsonObject()) {
                return new Headers.Builder().build();
            }
            Headers.Builder builder = new Headers.Builder();
            for (java.util.Map.Entry<String, JsonElement> entry
                    : element.getAsJsonObject().entrySet()) {
                builder.add(entry.getKey(), entry.getValue().getAsString());
            }
            return builder.build();
        } catch (Throwable ignored) {
            return new Headers.Builder().build();
        }
    }

    private static String string(JsonObject obj, String key) {
        JsonElement element = obj.get(key);
        return element == null || element.isJsonNull() ? "" : element.getAsString();
    }

    public void log(String msg) {
        SpiderDebug.log(msg);
    }

    public String getPort() {
        return String.valueOf(Proxy.getPort());
    }

    public String getAddress(boolean local) {
        return Proxy.getUrl(local);
    }

    // LRC 歌词转 SRT 字幕：按标准格式逐行转换（[mm:ss.xx] 时间戳 + 文本，
    // 多时间戳一行拆多块，[offset:] 整体偏移，[ti:/ar: 等元信息行跳过）。
    public String lrcToSrt(String lrc) {
        if (lrc == null || lrc.isEmpty()) return "";
        List<long[]> stamps = new ArrayList<>();
        List<String> texts = new ArrayList<>();
        Pattern time = Pattern.compile("\\[(\\d{1,2}):(\\d{2})(?:\\.(\\d{1,3}))?\\]");
        Pattern meta = Pattern.compile("^\\[(ti|ar|al|au|by|offset):(.*)\\]$");
        long offset = 0;
        for (String raw : lrc.split("\\r?\\n")) {
            String line = raw.trim();
            if (line.isEmpty()) continue;
            Matcher m = meta.matcher(line);
            if (m.matches()) {
                if ("offset".equals(m.group(1))) {
                    try {
                        offset = Long.parseLong(m.group(2).trim());
                    } catch (NumberFormatException ignored) {
                    }
                }
                continue;
            }
            Matcher t = time.matcher(line);
            List<Long> found = new ArrayList<>();
            int end = 0;
            while (t.find()) {
                int ms = 0;
                if (t.group(3) != null) ms = Integer.parseInt((t.group(3) + "000").substring(0, 3));
                found.add((Integer.parseInt(t.group(1)) * 60L + Integer.parseInt(t.group(2))) * 1000 + ms + offset);
                end = t.end();
            }
            if (found.isEmpty()) continue;
            String text = line.substring(end).trim();
            for (Long s : found) {
                stamps.add(new long[]{s});
                texts.add(text);
            }
        }
        List<Integer> order = new ArrayList<>();
        for (int i = 0; i < stamps.size(); i++) order.add(i);
        Collections.sort(order, (a, b) -> Long.compare(stamps.get(a)[0], stamps.get(b)[0]));
        StringBuilder srt = new StringBuilder();
        for (int i = 0; i < order.size(); i++) {
            int idx = order.get(i);
            long start = stamps.get(idx)[0];
            long finish = i + 1 < order.size() ? stamps.get(order.get(i + 1))[0] : start + 5000;
            srt.append(i + 1).append("\n").append(srtTime(start)).append(" --> ").append(srtTime(finish)).append("\n").append(texts.get(idx)).append("\n\n");
        }
        return srt.toString();
    }

    // 屏幕方向（宿主能力，本仓没有）：先给竖屏（Configuration.ORIENTATION_PORTRAIT = 1）。
    public int getScreenOrientation() {
        return 1;
    }

    private static String srtTime(long ms) {
        long h = ms / 3600000;
        ms %= 3600000;
        long m = ms / 60000;
        ms %= 60000;
        long s = ms / 1000;
        ms %= 1000;
        return String.format("%02d:%02d:%02d,%03d", h, m, s, ms);
    }
}
