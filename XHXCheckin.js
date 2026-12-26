//2026/12/26

/*

@Name：商汤小浣熊每日积分

@Author：Muse

@Version：1.0.5

[filter_local]

host-suffix, xiaohuanxiong.com, direct

[rewrite_local]

^https:\/\/xiaohuanxiong\.com\/api\/(web\/auth\/v1\/user_info|iam\/v1\/account|web\/points\/) url script-request-header https://raw.githubusercontent.com/Freyja04/Scripts/refs/heads/main/XHXCheckin.js?v=1.0.5


[task_local]

5 8 * * * https://raw.githubusercontent.com/Freyja04/Scripts/refs/heads/main/XHXCheckin.js?v=1.0.5, tag=小浣熊领积分, enabled=true

[MITM]

hostname = xiaohuanxiong.com

*/

// 说明：先在 Safari 打开 xiaohuanxiong.com 登录一次，脚本自动保存 xhx_token 到本地；
// 每天 08:05 定时任务查流水，未到账则调 prepare 领取（web 端常无验证码放行），
// 被验证码拦住时发通知提醒手动领取，不自动过验证码。token 只存在手机本地。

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
  // 请求 Cookie（已登录后的接口请求）和响应 Set-Cookie（登录成功那一刻）都认
  const cookie =
    headerValue(headers, "Cookie") +
    ";" +
    (typeof $response !== "undefined" && $response
      ? headerValue($response.headers, "Set-Cookie")
      : "");
  const m = cookie.match(/(?:^|;\s*)xhx_token=([^;]+)/) ||
            cookie.match(/(?:^|;\s*)[A-Za-z0-9_-]*raccoon_token=([^;]+)/);
  if (m) token = decodeURIComponent(m[1]).trim();
  console.log("[小浣熊领积分] 抓取触发 " + ($request.url || "") + " token=" + (token ? "有" : "无"));
  if (!token) {
    const auth = headerValue(headers, "Authorization");
    const b = auth.match(/^Bearer\s+(.+)$/i);
    if (b) token = b[1].trim();
  }
  if (token && token.length > 20) {
    const old = $persistentStore.read(KEY_TOKEN);
    if (old !== token) {
      const ok = $persistentStore.write(token, KEY_TOKEN);
      notify("登录态已保存", (old ? "xhx_token 已更新" : "xhx_token 已抓取") + "，写入结果 " + ok + "，回读 " + ($persistentStore.read(KEY_TOKEN) === token ? "一致" : "不一致"));
    } else {
      notify("登录态已存在", "token 未变化，无需重复保存");
    }
  } else {
    // 诊断：请求头里到底有什么（只报键名，不报值）
    notify("抓取未拿到 token", "请求头键名：" + Object.keys(headers).join(","));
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
  // 抓取模式：绝不挂定时器、绝不抛错，拿到就放行原请求
  try {
    captureToken();
  } catch (e) {
    console.log("[小浣熊领积分] 抓取异常 " + e);
  }
  done({});
} else {
  // 看门狗只在领取模式：任何异常都不能让任务挂住
  setTimeout(() => done({}), 60000);
  claim();
}
