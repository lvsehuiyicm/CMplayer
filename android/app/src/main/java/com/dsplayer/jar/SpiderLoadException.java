package com.dsplayer.jar;

// J1 jar 加载：FongMi fork 的 SpiderLoadException 原样搬入（只换包名）。
public final class SpiderLoadException extends IllegalStateException {

    public SpiderLoadException(Throwable cause) {
        super(cause);
    }
}
