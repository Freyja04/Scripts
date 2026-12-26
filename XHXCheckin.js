//2026/12/26

/*

@Name：商汤小浣熊每日积分

@Author：Muse

@Version：1.1.1

[filter_local]

host-suffix, xiaohuanxiong.com, direct

[rewrite_local]

^https:\/\/xiaohuanxiong\.com\/api\/(web\/auth\/v1\/user_info|iam\/v1\/account|web\/points\/) url script-request-header https://raw.githubusercontent.com/Freyja04/Scripts/refs/heads/main/XHXCheckin.js?v=1.1.1


[task_local]

5 8 * * * https://raw.githubusercontent.com/Freyja04/Scripts/refs/heads/main/XHXCheckin.js?v=1.1.1, tag=小浣熊领积分, enabled=true

[MITM]

hostname = xiaohuanxiong.com

*/

// 说明：先在 Safari 打开 xiaohuanxiong.com 登录一次，脚本自动保存 xhx_token 到本地；
// 每天 08:05 定时任务查流水，未到账则调 prepare 领取（web 端常无验证码放行），
// 被验证码拦住时发通知提醒手动领取，不自动过验证码。token 只存在手机本地。

const BASE = "https://xiaohuanxiong.com";
const CLAIM_PAGE = BASE + "/work/home";
const KEY_TOKEN = "xhx_checkin_token"; // 旧版单账号键，自动迁移
const KEY_ACCOUNTS = "xhx_checkin_accounts"; // 多账号 {账号标识: token}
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

// ---------- 多账号存储 ----------
function b64urlDecode(str) {
  const chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
  let out = "", buf = 0, bits = 0;
  for (const c of str) {
    const v = chars.indexOf(c);
    if (v < 0) continue;
    buf = (buf << 6) | v; bits += 6;
    if (bits >= 8) { bits -= 8; out += String.fromCharCode((buf >> bits) & 255); }
  }
  return out;
}
function accountId(token) {
  try {
    const payload = JSON.parse(b64urlDecode(token.split(".")[1] || ""));
    const id = payload.sub || payload.user_id || payload.uid || payload.id;
    if (id) return String(id);
  } catch (e) {}
  return "default";
}
function loadAccounts() {
  let map = {};
  try { map = JSON.parse($prefs.valueForKey(KEY_ACCOUNTS) || "{}") || {}; } catch (e) {}
  const legacy = $prefs.valueForKey(KEY_TOKEN);
  if (legacy && !Object.values(map).includes(legacy)) map[accountId(legacy)] = legacy;
  return map;
}
function saveAccounts(map) {
  return $prefs.setValueForKey(JSON.stringify(map), KEY_ACCOUNTS);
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
    const map = loadAccounts();
    const id = accountId(token);
    if (map[id] !== token) {
      const isNew = !(id in map);
      map[id] = token;
      const ok = saveAccounts(map);
      notify("登录态已保存", (isNew ? "新账号已添加" : "账号登录态已更新") + "，共 " + Object.keys(map).length + " 个账号，写入结果 " + ok);
    }
  }
  done({});
}

// ---------- 领取模式 ----------
function deviceId() {
  let id = $prefs.valueForKey(KEY_DEVICE);
  if (!id) {
    id = "xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx".replace(/[xy]/g, (c) => {
      const r = (Math.random() * 16) | 0;
      return (c === "x" ? r : (r & 0x3) | 0x8).toString(16);
    });
    $prefs.setValueForKey(id, KEY_DEVICE);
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

async function claimOne(token) {
  // 返回一行结果文本，不直接发通知（多账号汇总后统一发）
  try {
    let items = await fetchBills(token);
    let granted = todayGrant(items);
    if (granted !== null) {
      const bal = await fetchBalance(token);
      return "今日已到账 +" + granted + (bal !== null ? "，余额 " + bal : "");
    }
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
    await sleep(5000);
    items = await fetchBills(token);
    granted = todayGrant(items);
    if (granted !== null) {
      const bal = await fetchBalance(token);
      return "领取成功 +" + granted + (bal !== null ? "，余额 " + bal : "");
    }
    if (claimable) return "待人工领取（" + points + " 积分需过验证码，24 点前手动领）";
    return "今日无可领积分";
  } catch (e) {
    if (e && e.authExpired) return "登录态已失效，请重新登录该账号";
    return "领取失败：" + String((e && e.message) || e);
  }
}

async function claim() {
  const map = loadAccounts();
  const ids = Object.keys(map);
  if (!ids.length) {
    notify("还没抓到登录态", "先在浏览器打开 xiaohuanxiong.com 登录一次，脚本会自动保存", CLAIM_PAGE);
    return done({});
  }
  const lines = [];
  for (let i = 0; i < ids.length; i++) {
    const line = await claimOne(map[ids[i]]);
    lines.push((ids.length > 1 ? "账号" + (i + 1) + "：" : "") + line);
  }
  // 结果写一份到脚本日志（只有状态/积分/余额，不含 token 和账号标识）
  console.log("[小浣熊领积分] 结果 " + lines.join(" | "));
  const needManual = lines.some((l) => l.includes("待人工") || l.includes("已失效"));
  notify(ids.length > 1 ? "多账号领取结果" : lines[0].split("，")[0], lines.join("\n"), needManual ? CLAIM_PAGE : undefined);
  return done({});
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
