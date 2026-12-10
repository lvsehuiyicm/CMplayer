package com.github.catvod.net.interceptor;

import androidx.annotation.NonNull;

import java.io.IOException;

import okhttp3.Interceptor;
import okhttp3.Request;
import okhttp3.Response;

/**
 * 配置认证记账拦截器（2.2.69，微光 ConfigAuth 同机制自研实现）：
 * 配置地址带账号密码（坚果云 WebDAV 直链接口）时，宿主把
 * host→Basic 头推下来；蜘蛛/jar 下载请求同 host 的干净地址
 * （配置里补全出的源文件、蜘蛛自己拉的配置）自动补头，否则
 * WebDAV 401——网盘蜘蛛取不到下载链接、播放 inner url 为空。
 * 已有 Authorization 头的请求不覆盖。
 */
public class ConfigAuthInterceptor implements Interceptor {

    private static volatile String authHost = "";
    private static volatile String authHeader = "";

    public static void set(String host, String header) {
        authHost = host == null ? "" : host.toLowerCase();
        authHeader = header == null ? "" : header;
    }

    @NonNull
    @Override
    public Response intercept(Chain chain) throws IOException {
        Request request = chain.request();
        String host = authHost;
        String header = authHeader;
        if (!host.isEmpty() && !header.isEmpty()
                && request.header("Authorization") == null
                && request.url().host().equalsIgnoreCase(host)) {
            request = request.newBuilder().header("Authorization", header).build();
        }
        return chain.proceed(request);
    }
}
