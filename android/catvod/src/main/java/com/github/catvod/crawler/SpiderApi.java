package com.github.catvod.crawler;

import com.github.catvod.Proxy;
import com.google.gson.JsonArray;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * 宿主向 jar 蜘蛛提供的服务（2.1.17 新版 catvod API 补齐）。
 *
 * <p>新版 catvod 有这个类，旧版（本仓原样搬入的 FongMi 快照）没有；按新版编的
 * jar 蜘蛛（XBPQ 等）会调它的方法，缺了就 NoSuchMethodError。方法清单取自
 * 本地 10 个 jar 的 dex 方法引用（run51 审计）：webParse / multiReq / log /
 * getPort / getAddress / lrcToSrt / getScreenOrientation。
 *
 * <p>jar 里对这些方法的调用全是 invoke-virtual，说明上游这是个类不是接口，
 * 所以这里也写成类。宿主目前还不主动调 {@link Spider#initApi(SpiderApi)}，
 * 也就是还没真正传一个能干活的实例进来——下面各方法的实现按「能从本仓现有
 * 代码推导出来的写真实的，推导不出来的给安全默认值」处理，逐个标明；
 * 宿主侧传真实实例（WebView 解析、批量请求等）是下一轮的事。
 */
public class SpiderApi {

    // WebView 渲染取页（宿主能力，本仓没有）：先给空串占位，调用方按空结果走 fallback。
    public String webParse(String url, String rules) {
        return "";
    }

    // 批量请求（宿主能力，本仓没有）：调用方 XBPQ.U 等先判 null 再判长度，返回 null 安全。
    public String multiReq(JsonArray reqs) {
        return null;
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
