// m3u8 智能去广告算法（fixAdM3u8Ai，drpy 生态原版微调适配版）。
// 来源：tmp/todo/fixAdM3u8Ai.js；算法逻辑零改动，仅做 DsPlayer qjs eval
// 档宿主适配（docs/player/FIXAD-M3U8-DESIGN.md）：
//  - drpy 的 request 调用改为 req，返回值取 .content（宿主 req 同步返回
//    {code,headers,content} 对象，drpy2 模块作用域的 request 拿不到）
//  - redirect 传 0 而非 false（宿主 _asInt 对 bool 会抛）；取 location
//    改为遍历响应 headers 找小写键
//  - urljoin/urljoin2 内联实现（so 内置 URL 类，drpy2 的 urljoin 在模块
//    作用域不可见）
//  - log → console.log（evalScript 收集 log 回传 Dart 侧打日志）
//  - ss.toReversed() → ss.slice().reverse()（ES2023 API，引擎不支持）
//  - 前置守卫：非 m3u8（无 #EXTM3U）或 master playlist（无 #EXTINF）
//    原样返回，防误处理
// 入参：m3u8_url = 直链地址；headers = 请求头对象（可空）
// 返回：清洗（或原样）的 m3u8 文本（内部已把相对地址转绝对）
function fixAdM3u8Ai(m3u8_url, headers) {
    var adTime = ['6|150.56000', '5|107.88000', '5|117.86700'];
    let option = headers ? {
        headers: headers
    } : {};

    function urljoin(base, u) {
        try {
            return new URL(u, base).href;
        } catch (e) {
            return u;
        }
    }
    var urljoin2 = urljoin;

    function b(s1, s2) {
        let i = 0;
        while (i < s1.length) {
            if (s1[i] !== s2[i]) break;
            i++;
        }
        return i;
    }

    function reverseString(str) {
        return str.split("").reverse().join("");
    }

    // 头尾对比统计（宿主 toast 感知用）：处理前后 ts 行数差 + EXTINF
    // 时长差——统一覆盖所有删除路径（URL 差异/时间指纹/fallback/SSAI），
    // 不在各删除点埋点
    function _fixStat(arr) {
        let ts = 0, dur = 0;
        for (let i = 0; i < arr.length; i++) {
            const l = arr[i];
            if (l && !l.startsWith('#')) ts++;
            else if (l.startsWith('#EXTINF')) dur += parseFloat(l.slice(8)) || 0;
        }
        return { ts: ts, dur: dur };
    }

    let m3u8 = req(m3u8_url, option)?.content ?? '';
    // 前置守卫：仅拦「非 m3u8 内容」（php 中转误判/拉取失败错误页）。
    // master playlist（无 #EXTINF）**不在此拦截**——相对路径子清单行的
    // base 是 fixad 代理地址，原样返回必解析错位；且主流程的嵌套跟进
    // （last_url 含 .m3u8 即拉子清单）+ 绝对化会正确处理它，master 无
    // EXTINF 时广告算法各分支自然空转不误删（2026-10-10 用户实锤）
    if (m3u8.indexOf('#EXTM3U') < 0) {
        console.log('fixad: 非 m3u8 内容，原样返回');
        return m3u8;
    }
    m3u8 = m3u8.replace(/\n+/g, "\n");
    const lines = m3u8.trim().split("\n");
    let last_url = lines.filter(line => line.length >= 5 && !line.startsWith("#")).pop();
    if (last_url && last_url.includes(".m3u8") && last_url !== m3u8_url) {
        m3u8_url = urljoin2(m3u8_url, last_url);
        console.log("嵌套的m3u8_url:" + m3u8_url);
        m3u8 = req(m3u8_url, option)?.content ?? '';
    }
    m3u8 = m3u8.trim().split("\n").map(it => it.startsWith("#") ? it : (it.startsWith("http") ? it : urljoin(m3u8_url, it))).join("\n");
    let ts = (new Date).getTime();
    let s = m3u8.trim().split("\n").filter(it => it.trim()).join("\n");
    // g 全局 + 非贪婪：多段加密（SSAI 正片/广告交替）清单有多个
    // EXT-X-KEY/EXT-X-MAP 的 URI，只绝对化第一个会让后续段 KEY 相对
    // path 挂在 fixad 代理地址上 404——起播正常、seek 跨段拉 key 必挂
    //（2026-10-11 360zyx 源实锤）
    s = s.replace(/URI=\"(?!http)([^\"]+)\"/g, (m, u) => 'URI="' + urljoin(m3u8_url, u) + '"');
    m3u8 = s;
    // 电视守卫（2026-10-17 用户实锤：有的源把电视写进点播，点播界面播的
    // 就是电视流）：**媒体清单**（有 EXTINF）且无 #EXT-X-ENDLIST = 滚动
    // 窗口电视——广告算法会删实时段（画面跳）且 /fixad 的 LRU 会把滚动
    // 清单钉死。**必须放在绝对化/嵌套跟进之后**（原样返回的清单里相对
    // 路径的 base 是 fixad 代理地址，未绝对化必解析错位；master 无
    // EXTINF 不在此列，其跟进子清单在此处已被替换判定）。Dart 侧
    // isLivePlaylist 同谓词（决定不缓存/不弹统计）
    if (s.indexOf('#EXTINF') >= 0 && s.indexOf('#EXT-X-ENDLIST') < 0) {
        console.log('fixad: 电视清单（无 ENDLIST），原样返回');
        return m3u8;
    }
    let ss = s.split("\n");
    // 绝对化后的原清单存底（过删守卫回落用，见文末）
    const _origAbs = m3u8;

    // 记录原长度，作为是否触发终极去广后备逻辑的凭证
    let ss_original_len = ss.length;
    const _statOrig = _fixStat(ss);

    let firststr = "";
    let urls = [];
    for (let i = 0; i < ss.length && urls.length < 30; i++) {
        let item = ss[i];
        if (!item.startsWith("#")) urls.push(item);
    }

    // --- 哈希命名白名单检测 开始 ---
    let isHashNamed = urls.length > 0;
    for (let i = 0; i < Math.min(urls.length, 10); i++) {
        let url = urls[i];
        let urlPath = url.split('?')[0];
        let parts = urlPath.split('/');
        let filename = parts[parts.length - 1];

        if (!filename || filename.length !== 35 || !filename.endsWith('.ts') ||
            !/^[a-f0-9]+\.ts$/.test(filename)) {
            isHashNamed = false;
            break;
        }
    }
    // --- 哈希命名白名单检测 结束 ---

    let ad_urls = [],
        t1 = 0,
        tl = 0,
        n1 = 0,
        l1 = 0,
        l2 = 0;

    if (!isHashNamed) {
        const findfirstURL = urls => {
            const groups = urls.reduce((acc, url) => {
                const base = url.lastIndexOf('://') === url.lastIndexOf('/') - 1 ? url : url.slice(0, url.lastIndexOf('/') + 1);
                (acc[base] = acc[base] || []).push(url);
                return acc;
            }, {});
            return Object.values(groups).sort((a, b) => b.length - a.length)[0]?.[0] || null;
        };
        firststr = findfirstURL(urls);
        if (firststr) {
            console.log('firststr:' + firststr);
            let firststrlen = firststr.length;
            let ml = Math.round(ss.length / 2).toString().length;
            let maxlCounts = {};
            let maxc = 0;
            let minl = firststr.lastIndexOf('/') + 1;
            ss.slice().reverse().find(x => {
                if (!x.startsWith("#")) {
                    let k = b(reverseString(firststr), reverseString(x));
                    let currentMaxl = b(firststr, x);
                    if (currentMaxl < minl) currentMaxl = minl;
                    maxlCounts[currentMaxl] = (maxlCounts[currentMaxl] || 0) + 1;
                    maxc++;
                    return (firststrlen - currentMaxl <= ml + k || maxc > 10);
                }
                return false;
            });
            let maxl = Object.entries(maxlCounts).reduce((a, b) => a[1] > b[1] ? a : b)[0];
            if (maxl - minl > 6) maxl--;
            console.log("maxl：" + maxl);

            for (let i = 0; i < ss.length; i++) {
                let item = ss[i];
                if (item.startsWith("#EXTINF")) {
                    t1 += parseFloat(item.slice(8));
                    n1 += 2;
                }
                if (item.startsWith("#")) continue;
                if (b(firststr, item) < maxl) {
                    l1 += 2;
                    l2 = i;
                } else {
                    if (n1 == (l1 + 2) && t1 < 40 && l1 > 2) {
                        for (let i1 = 0; i1 < l1; i1 += 2) {
                            tl += parseFloat(ss[l2 - i1 - 1].slice(8));
                            ad_urls.push(ss[l2 - i1]);
                        }
                        ss.splice(l2 - l1 + 1, l1);
                        i = l2 - l1;
                    }
                    t1 = 0;
                    l1 = 0;
                    n1 = 0;
                    l2 = 0;
                }
            }
            if (n1 == l1 && t1 < 40 && l1 > 2) {
                for (let i1 = 0; i1 < n1; i1 += 2) {
                    tl += parseFloat(ss[l2 - i1 - 1].slice(8));
                    ad_urls.push(ss[l2 - i1]);
                }
                ss.splice(l2 - l1 + 1, l1);
            }
            if (tl > 120) {
                ss = m3u8.split("\n");
                ad_urls = [];
                tl = 0;
            }
            if (tl > 0) {
                let data = req(ad_urls[0], { headers: headers, redirect: 0 });
                let hs = (data && data.headers) || {};
                let sLoc = null;
                for (var hk in hs) {
                    if (String(hk).toLowerCase() === 'location') {
                        sLoc = hs[hk];
                        break;
                    }
                }
                if (sLoc && b(firststr, sLoc) >= maxl) {
                    ss = m3u8.split("\n");
                    ad_urls = [];
                    tl = 0;
                }
            }
            console.log('差异广告总时间：' + tl + '秒');
        }
    } else {
        console.log('跳过URL差异型广告检测（匹配哈希命名白名单）');
    }

    console.log("处理的m3u8地址:" + m3u8_url);
    console.log("----广告地址----");
    console.log(ad_urls);
    tl = ad_urls?.length ?? 0;

    if (tl < 1) {
        console.log("----处理时间广告----");
        let itemdata = [];
        tl = 0;
        let nt0 = 0,
            nt1 = 0,
            nt2 = 0;

        function addData(position, quantity, time, type) {
            itemdata.push({ position, quantity, time, type });
        }

        function count3(str) {
            let count = 0;
            for (let i = 0; i < str.length; i++) {
                if (str[i] === '3' || str[i] === '6') count++;
            }
            return count;
        }

        function printMinTimeData() {
            let countMap = new Map();
            let minTimeCount = 4;
            let minTimeData = [];
            itemdata.forEach(item => {
                countMap.set(item.time, (countMap.get(item.time) || 0) + 1);
            });
            countMap.forEach((count, time) => {
                if (count <= minTimeCount) {
                    minTimeCount = count;
                    let tmp = itemdata.filter(item => item.time == time);
                    tmp.forEach(item => {
                        if (!minTimeData.some(existingItem => existingItem.position === item.position)) {
                            minTimeData.push(item);
                        }
                    });
                }
            });
            minTimeData.sort((a, b) => a.position - b.position);
            for (let k = minTimeData.length - 1; k > -1; k--) {
                let k1 = minTimeData[k].position;
                let n = minTimeData[k].quantity;
                let t = minTimeData[k].time;
                if (parseFloat(n) < 20) {
                    console.log('已删除 -> 位置：' + k1 + ' 数量：' + n + ' 时间：' + t);
                    ss.splice(k1, 2 * n + 1);
                }
            }
        }

        function findAdTime(t, n, t1) {
            let tstr = t.toFixed(5).toString() + '00000';
            for (let i = 0; i < t1.length; i++) {
                let dd = t1[i].split("|");
                if (n == dd[0] && tstr.startsWith(dd[1])) return true;
            }
            return false;
        }

        let k1 = 0, m = 0, n = 0, l = 0, tt = 0, t = 0, t2 = 0, t4 = 0, t3 = 0;
        let s2 = "";
        const segmentRecords = [];
        for (let i = 0; i < ss.length; i++) {
            let item = ss[i];
            if (item.startsWith("#EXTINF")) {
                let dur = item.slice(8);
                n++;
                if (n === 1) k1 = i;
                if (!s2.includes(dur)) s2 += dur;
                l += count3(dur);
                let d = parseFloat(dur);
                t3++;
                t += d;
                t4 += d * (2 * t3 + 1);
                tt += d;
                i++;
                item = ss[i];
            }
            if (item && item.startsWith("#EXT-X-")) {
                if (n > 0) {
                    let sum = 0, idx = 0;
                    for (let j = k1; j < i; j++) {
                        if (ss[j].startsWith("#EXTINF")) {
                            idx++;
                            sum += parseFloat(ss[j].slice(8)) * (2 * idx + 1);
                        }
                    }
                    let cur = { k1, n, t, l, t4, t2, t3, tt, sum };
                    let isAd = false;
                    if (n >= 3 && l > n * 4 && t < 30) {
                        isAd = true;
                        addData(k1, n, t.toFixed(5), 0);
                        nt0++;
                    }
                    if (findAdTime(t4, n, adTime) || findAdTime(t4 - t2 * (2 * t3 + 1), n, adTime)) {
                        isAd = true;
                        addData(k1, n, t.toFixed(5), 1);
                        nt1++;
                    }
                    if (!isAd) {
                        let next = { n: 0, t: 0, l: 0, t4: 0, t3: 0, k1: 0, sum: 0 };
                        let idxNext = cur.n;
                        let firstDur = 0;
                        let pos = i + 1;
                        while (pos < ss.length) {
                            if (ss[pos].startsWith("#EXTINF")) {
                                let dur = ss[pos].slice(8);
                                next.n++;
                                idxNext++;
                                if (next.n === 1) {
                                    next.k1 = pos;
                                    firstDur = parseFloat(dur);
                                }
                                next.l += count3(dur);
                                let d = parseFloat(dur);
                                next.t3++;
                                next.t += d;
                                next.t4 += d * (2 * idxNext + 1);
                                next.sum += d * (2 * idxNext + 1);
                                pos++;
                            } else if (ss[pos].startsWith("#EXT-X-")) {
                                break;
                            } else {
                                pos++;
                            }
                        }
                        if (next.n > 0) {
                            let merged = {
                                n: cur.n + next.n,
                                t: cur.t + next.t,
                                l: cur.l + next.l,
                                t4: cur.t4 + next.t4,
                                sum: cur.sum + next.sum
                            };
                            if (merged.n >= 3 && merged.l > merged.n * 4 && merged.t < 30) {
                                addData(cur.k1, merged.n, merged.t.toFixed(5), 0);
                                nt0++;
                            }
                            if (findAdTime(merged.t4, merged.n, adTime) || findAdTime(merged.t4 - firstDur * (2 * (cur.n + 1) + 1), merged.n, adTime)) {
                                addData(cur.k1, merged.n, merged.t.toFixed(5), 1);
                                nt1++;
                            }
                        }
                    }
                    segmentRecords.push({
                        k1: cur.k1, n: cur.n, t: cur.t, l: cur.l, tt: cur.tt, sum: cur.sum
                    });
                }
                t = m = n = l = t3 = t4 = 0;
                s2 = "";
            }
        }
        if (segmentRecords.length < 10) {
            const hasLongSegment = segmentRecords.some(record => record.t > 120);
            if (hasLongSegment) {
                const validRecords = segmentRecords.filter(record => record.t < 40 && record.n > 2);
                validRecords.forEach(record => {
                    console.log('自动去时间广告 - 位置：' + record.k1 + ' 数量：' + record.n + ' 时间：' + record.t + '秒 3的数量：' + record.l + ' 进度：' + Math.floor(record.tt / 60) + '分钟' + Math.floor(record.tt - Math.floor(record.tt / 60) * 60) + '秒');
                    addData(record.k1, record.n, record.t.toFixed(5), 2);
                    nt2++;
                });
            }
        }
        if (nt0 > 4) itemdata = itemdata.filter(item => item.type !== 0);
        if (nt1 > 4) itemdata = itemdata.filter(item => item.type !== 1);
        if (nt2 > 4) itemdata = itemdata.filter(item => item.type !== 2);
        printMinTimeData();
    }

    // 【后备去广机制】：前置逻辑未剔除任何广告时触发
    if (ss.length === ss_original_len) {
        console.log("----原逻辑未命中任何广告，启动增强型Fallback去广算法(严格模式)----");
        let fallback_text = ss.join("\n");
        let segments = fallback_text.split("#EXT-X-DISCONTINUITY");
        let new_segments = [];
        let hit_strict_ad_count = 0;

        for (let idx = 0; idx < segments.length; idx++) {
            let seg = segments[idx];
            let seg_lines = seg.split("\n").map(l => l.trim()).filter(l => l);
            if (seg_lines.length === 0) continue;

            let dur_strs = [];
            let durations = [];
            let num_ts = 0;

            for (let line of seg_lines) {
                if (line.startsWith("#EXTINF")) {
                    let d_str = line.substring(8).split(',')[0].trim();
                    dur_strs.push(d_str);
                    let d_val = parseFloat(d_str);
                    if (!isNaN(d_val)) durations.push(d_val);
                } else if (line && !line.startsWith("#")) {
                    num_ts++;
                }
            }

            // 无 TS 链接的区块直接保留（可能是文件头部声明）
            if (num_ts === 0) {
                new_segments.push(seg_lines.join("\n"));
                continue;
            }

            let total_dur = durations.reduce((a, b) => a + b, 0);
            let has_weird_frac = false;

            // 检查是否存在溢出异常的小数指纹 (处理 30/60fps 帧率换算溢出)
            for (let d_str of dur_strs) {
                if (d_str.includes('.')) {
                    let frac = d_str.split('.')[1];
                    if (frac.length >= 3 && frac[2] !== '0') {
                        has_weird_frac = true;
                        break;
                    }
                }
            }

            // 【条件检测：同时满足三个条件】
            // 1. 切片孤岛 (< 5个切片)
            // 2. 总时长极短 (< 15.0秒)
            // 3. 含有帧率换算溢出的非零第三位小数
            let is_ad = false;
            if (num_ts < 5 && total_dur < 15.0 && has_weird_frac) {
                console.log(`Fallback严格模式拦截: 同时命中孤岛(${num_ts}个)、短时(${total_dur.toFixed(3)}s)及异常小数精度，判定为广告`);
                is_ad = true;
                hit_strict_ad_count++;
            }

            if (is_ad) {
                // 安全剔除媒体实体，但保留头部的非媒体声明 (EXT-X-KEY等)
                let head_lines = seg_lines.filter(l => l.startsWith("#") && !l.startsWith("#EXTINF"));
                if (head_lines.length > 0) {
                    new_segments.push(head_lines.join("\n"));
                }
            } else {
                new_segments.push(seg_lines.join("\n"));
            }
        }

        if (hit_strict_ad_count > 0) {
            // 三条件严格模式成功命中广告，执行缝合
            let stitched = new_segments.join("\n#EXT-X-DISCONTINUITY\n");
            stitched = stitched.replace(/(#EXT-X-DISCONTINUITY\s*){2,}/g, "#EXT-X-DISCONTINUITY\n");
            ss = stitched.split("\n");
        } else {
            // 【增强算法接入】：三条件严格模式仍未找到广告，启动基于“非整数尾部碎片”的 SSAI 增强算法
            console.log("----三条件严格模式仍未找到广告，启动基于【非整数尾部碎片】的 SSAI 增强算法----");
            let segments_raw = fallback_text.split("#EXT-X-DISCONTINUITY");
            let ssai_new_segments = [];

            // 动态提取切片目标基准时长 (通常为 2.0 或 4.0)
            let target_duration = 2.0;
            let targetMatch = fallback_text.match(/#EXT-X-TARGETDURATION:(\d+(?:\.\d+)?)/);
            if (targetMatch) {
                target_duration = parseFloat(targetMatch[1]);
            }

            for (let idx = 0; idx < segments_raw.length; idx++) {
                let seg = segments_raw[idx];
                let seg_lines = seg.split("\n").map(l => l.trim()).filter(l => l);
                if (seg_lines.length === 0) continue;

                let num_ts = 0;
                let dur_list = [];

                for (let line of seg_lines) {
                    if (line.startsWith("#EXTINF")) {
                        let d_str = line.substring(8).split(',')[0].trim();
                        dur_list.push(parseFloat(d_str));
                    } else if (line && !line.startsWith("#")) {
                        num_ts++;
                    }
                }

                // 无媒体区块（如纯头部配置），安全保留
                if (num_ts === 0) {
                    ssai_new_segments.push(seg_lines.join("\n"));
                    continue;
                }

                let is_ad = false;
                let last_dur = dur_list[dur_list.length - 1];

                // 【SSAI 核心拦截铁律】
                // 1. 最后一个切片时长明显不等于 Target Duration (容差 0.1s 应对微小抖动)
                // 2. 绝对排除最后一段区块 (正片片尾的大结局切片正常带有非整数碎片)
                if (last_dur < target_duration - 0.1 && idx !== segments_raw.length - 1) {
                    console.log(`精准拦截 SSAI 广告区块 -> 切片数: ${num_ts} | 尾部暴露残破时长: ${last_dur}s`);
                    is_ad = true;
                }

                if (is_ad) {
                    // 安全剔除广告切片，保留加密密钥与序列声明 (EXT-X-KEY 等)
                    let head_lines = seg_lines.filter(l => l.startsWith("#") && !l.startsWith("#EXTINF"));
                    if (head_lines.length > 0) {
                        ssai_new_segments.push(head_lines.join("\n"));
                    }
                } else {
                    ssai_new_segments.push(seg_lines.join("\n"));
                }
            }

            // 无缝缝合并优化连续的幽灵 DISCONTINUITY 断层
            let final_m3u8 = ssai_new_segments.join("\n#EXT-X-DISCONTINUITY\n");
            final_m3u8 = final_m3u8.replace(/(#EXT-X-DISCONTINUITY\s*){2,}/g, "#EXT-X-DISCONTINUITY\n");
            ss = final_m3u8.split("\n");
        }
    }

    m3u8 = ss.join("\n");
    const _statNew = _fixStat(ss);
    // 过删守卫（2026-12-10 旺旺 XBPQ 实锤：清洗后只剩 9 秒广告段、
    // 正片 46 分钟被整段删掉）：广告不可能占正片一半以上，删掉
    // 超过一半时长必是误判——回落到绝对化后的原清单（宁可带广告，
    // 不可只剩广告）。时长下限只设 30 秒：短剧一集常只有一两分钟，
    // 门槛设高了短片被过删时守卫不触发（2026-12-10 审计补）。
    if (_statOrig.dur > 30 && _statNew.dur < _statOrig.dur * 0.5) {
        console.log('fixad: 过删守卫触发 orig=' + _statOrig.dur +
            ' new=' + _statNew.dur + '，回落原清单');
        globalThis.__fixadStat = {
            ts: 0, sec: 0, guard: 1,
            origTs: _statOrig.ts, origDur: Math.round(_statOrig.dur),
            newTs: _statNew.ts, newDur: Math.round(_statNew.dur)
        };
        return _origAbs;
    }
    globalThis.__fixadStat = {
        ts: Math.max(0, _statOrig.ts - _statNew.ts),
        sec: Math.round(Math.max(0, _statOrig.dur - _statNew.dur) * 10) / 10,
        guard: 0,
        origTs: _statOrig.ts, origDur: Math.round(_statOrig.dur),
        newTs: _statNew.ts, newDur: Math.round(_statNew.dur)
    };
    console.log("处理耗时：" + ((new Date).getTime() - ts).toString());
    return m3u8;
}
