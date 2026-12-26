// 商汤小浣熊每日积分领取（Quantumult X）
//
// 一个脚本两种模式：
// 1. 抓取模式（rewrite）：在 Safari 打开 xiaohuanxiong.com 并登录后，
//    自动把登录态 xhx_token 存到 QX 本地存储，之后每次访问网页自动刷新。
// 2. 领取模式（cron 定时任务）：查今日流水 -> 未到账则调 prepare 探测领取槽
//    -> 等几秒复查流水。web 端常被无验证码放行、积分自动落账；
//    若被验证码拦住，只发通知提醒手动领取，不自动过验证码。
//
// 安装（两步，脚本本身不能直接丢进重写引用，QX 只认 .snippet 规则文件）：
//
// 1. 重写引用：QX 设置 -> 重写 -> 规则资源（引用）-> 添加链接
//    https://raw.githubusercontent.com/Freyja04/Scripts/refs/heads/main/XHXCheckin.snippet
//    片段里已包含直连规则、抓 token 的重写规则和 MitM hostname。
//    或在配置里写：
//    [rewrite_remote]
//    https://raw.githubusercontent.com/Freyja04/Scripts/refs/heads/main/XHXCheckin.snippet, tag=小浣熊领积分, enabled=true
//
// 2. 定时任务：配置里加
//    [task_local]
//    5 8 * * * https://raw.githubusercontent.com/Freyja04/Scripts/refs/heads/main/XHXCheckin.js, tag=小浣熊领积分, enabled=true
//
// 脚本更新后在 QX 里刷新一次远程资源，避免跑缓存的旧版。
//
// 说明：
// - token 只存在手机本地（$persistentStore），不写进脚本和配置。
// - 定时任务只在 QX 隧道开启时运行，iOS 后台可能延迟，建议设在早上用手机的时间。
// - 每日积分 0 点重置不累计、当天 24 点前领取、每笔 7 天有效。

const BASE = "https://xiaohuanxiong.com";
const CLAIM_PAGE = BASE + "/work/home";
const KEY_TOKEN = "xhx_checkin_token";
const KEY_DEVICE = "xhx_checkin_device_id";
const UA =
  "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 " +
  "(KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1";

let finished = false;
function done(value) {
  if (finished) return;
  finished = true;
  $done(value || {});
}
// 看门狗：任何异常都不能让脚本挂住
setTimeout(() => done({}), 60000);

function notify(subtitle, body, openUrl) {
  const opts = openUrl ? { "open-url": openUrl } : undefined;
  $notify("小浣熊每日积分", subtitle, body, opts);
}

function beijingToday() {
  return new Date(Date.now() + 8 * 3600 * 1000).toISOString().slice(0, 10);
}

function headerValue(headers, name) {
  if (!headers) return "";
  const lower = name.toLowerCase();
  for (const k of Object.keys(headers)) {
    if (k.toLowerCase() === lower) return String(headers[k] || "");
  }
  return "";
}

// ---------- 抓取模式 ----------
function captureToken() {
  const headers = $request.headers || {};
  let token = "";
  const cookie = headerValue(headers, "Cookie");
  const m = cookie.match(/(?:^|;\s*)xhx_token=([^;]+)/) ||
            cookie.match(/(?:^|;\s*)[A-Za-z0-9_-]*raccoon_token=([^;]+)/);
  if (m) token = decodeURIComponent(m[1]).trim();
  if (!token) {
    const auth = headerValue(headers, "Authorization");
    const b = auth.match(/^Bearer\s+(.+)$/i);
    if (b) token = b[1].trim();
  }
  if (token && token.length > 20) {
    const old = $persistentStore.read(KEY_TOKEN);
    if (old !== token) {
      $persistentStore.write(token, KEY_TOKEN);
      notify("登录态已保存", old ? "xhx_token 已更新，定时领取将使用新登录态" : "xhx_token 已抓取，定时领取可以开始了");
    }
  }
  done({});
}

// ---------- 领取模式 ----------
function deviceId() {
  let id = $persistentStore.read(KEY_DEVICE);
  if (!id) {
    id = "xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx".replace(/[xy]/g, (c) => {
      const r = (Math.random() * 16) | 0;
      return (c === "x" ? r : (r & 0x3) | 0x8).toString(16);
    });
    $persistentStore.write(id, KEY_DEVICE);
  }
  return id;
}

function authHeaders(token, extra) {
  return Object.assign(
    {
      Accept: "application/json",
      Authorization: "Bearer " + token,
      Cookie: "xhx_token=" + token,
      Origin: BASE,
      Referer: CLAIM_PAGE,
      "User-Agent": UA,
    },
    extra || {}
  );
}

function request(token, method, path, bodyObj, extraHeaders) {
  const req = {
    url: BASE + path,
    method: method,
    headers: authHeaders(token, extraHeaders),
  };
  if (bodyObj !== undefined) {
    req.headers["Content-Type"] = "application/json";
    req.body = JSON.stringify(bodyObj);
  }
  const timeout = new Promise((_, reject) =>
    setTimeout(() => reject(new Error("请求超时")), 15000)
  );
  return Promise.race([$task.fetch(req), timeout]).then((resp) => {
    let payload = {};
    try {
      payload = JSON.parse(resp.body || "{}");
    } catch (e) {
      throw new Error("响应不是 JSON（HTTP " + resp.statusCode + "）");
    }
    const code = typeof payload.code === "number" ? payload.code : undefined;
    if (resp.statusCode === 401 || code === 200001 || code === 200003) {
      const err = new Error("登录态已失效");
      err.authExpired = true;
      throw err;
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw new Error(
        "HTTP " + resp.statusCode + (payload.message ? "：" + payload.message : "")
      );
    }
    return payload.data !== undefined ? payload.data : payload;
  });
}

function todayGrant(items) {
  const today = beijingToday();
  for (const row of items || []) {
    if (!row || row.biz_type !== "daily_grant") continue;
    const pts = Number(row.points);
    if (!isFinite(pts) || pts <= 0) continue;
    const stamp = String(row.created_at || row.grant_at || "");
    if (stamp.slice(0, 10) === today) return pts;
  }
  return null;
}

async function fetchBills(token) {
  const query = "?paging.limit=50&type=all";
  try {
    const data = await request(token, "GET", "/api/web/points/v2/bills" + query);
    return data.items || [];
  } catch (e) {
    if (e.authExpired) throw e;
    const data = await request(token, "GET", "/api/web/points/v1/bills" + query);
    return data.items || [];
  }
}

async function fetchBalance(token) {
  try {
    const data = await request(token, "GET", "/api/web/points/v1/balance");
    const v = Number(data.available_points);
    return isFinite(v) ? v : null;
  } catch (e) {
    return null;
  }
}

function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

async function claim() {
  const token = $persistentStore.read(KEY_TOKEN);
  if (!token) {
    notify(
      "还没抓到登录态",
      "先在 Safari 打开 xiaohuanxiong.com 登录一次，脚本会自动保存 xhx_token",
      CLAIM_PAGE
    );
    return done({});
  }

  try {
    // 1. 先查流水，今天已到账就不用再领
    let items = await fetchBills(token);
    let granted = todayGrant(items);
    if (granted !== null) {
      const bal = await fetchBalance(token);
      notify("今日已到账", "每日积分 +" + granted + (bal !== null ? "，当前余额 " + bal : ""));
      return done({});
    }

    // 2. 登录心跳（续期）+ prepare 探测领取槽；web 端常无验证码放行
    try {
      await request(token, "POST", "/api/web/auth/v1/devices_current_heartbeat", {}, {
        "X-Client-Platform": "web",
        "X-Client-Version": "",
        "X-Client-Device-ID": deviceId(),
      });
    } catch (e) {
      if (e.authExpired) throw e;
    }
    const prep = await request(token, "POST", "/api/web/points/v2/daily-claim/prepare", {});
    const claimable = !!(prep && String(prep.claim_token || "").trim());
    const points = Number(prep && prep.points) || 300;

    // 3. 等落账后复查流水（实测到账比 prepare 晚几秒）
    await sleep(5000);
    items = await fetchBills(token);
    granted = todayGrant(items);
    if (granted !== null) {
      const bal = await fetchBalance(token);
      notify("领取成功", "每日积分 +" + granted + (bal !== null ? "，当前余额 " + bal : ""));
      return done({});
    }

    if (claimable) {
      notify(
        "待人工领取",
        "今日 " + points + " 积分需要过验证码，点开小浣熊手动领取（24 点前有效）",
        CLAIM_PAGE
      );
    } else {
      notify("今日无可领积分", "prepare 未返回领取槽，流水里也没有今日到账，稍后再看");
    }
    return done({});
  } catch (e) {
    if (e && e.authExpired) {
      notify(
        "登录态已失效",
        "在 Safari 打开 xiaohuanxiong.com 重新登录一次，脚本会自动更新 xhx_token",
        CLAIM_PAGE
      );
    } else {
      notify("领取失败", String((e && e.message) || e));
    }
    return done({});
  }
}

if (typeof $request !== "undefined" && $request && $request.headers) {
  captureToken();
} else {
  claim();
}
