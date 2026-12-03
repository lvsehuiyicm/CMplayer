package com.dsplayer.jar;

import com.fongmi.quickjs.host.Host;

import java.util.concurrent.TimeUnit;

// J1 jar 加载：FongMi fork 的 JsHost 的 CMplayer 版。
// 给 jar 爬虫的 Net 提供 cookie / UA / 超时等宿主能力：
// - 超时 30s（与旧烛龙 Constant.TIMEOUT_VOD 一致）；
// - UA 用 CMplayer/2.0（与 Dart 侧 T4Request 一致）；
// - openWeb / dialog：本壳无 FongMi 的 WebActivity / 弹窗通道，
//   走 Host 接口默认实现（openWeb=false，dialog=失败 Future）；
// - cookie：本壳的 QJS / WebView cookie 各走各的通道，J1 不接，
//   返回空/失败——爬虫的 Net 遇空 cookie 只是不带 Cookie 请求，
//   不会崩。J2 如有爬虫报 cookie 相关失败再接。
final class JarJsHost implements Host {

    static final JarJsHost INSTANCE = new JarJsHost();

    private JarJsHost() {
    }

    @Override
    public long getCallTimeout() {
        return TimeUnit.SECONDS.toMillis(30);
    }

    @Override
    public boolean openWeb(String options) {
        return false;
    }

    @Override
    public String getCookie(String url) {
        return "";
    }

    @Override
    public boolean setCookie(String url, String cookie) {
        return false;
    }

    @Override
    public String getUserAgent() {
        return "CMplayer/2.0";
    }
}
