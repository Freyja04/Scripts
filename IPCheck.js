// ============================================================
// IPCheck 精简版 (Quantumult X) — 无需 API Key 版
// 左右两列布局: 左边检测项 (加粗), 右边检测结果 (右对齐); 字体与原 net-lsp-x 一致, 无节点行/标题行
//
// 数据源 (全部免 key):
//   落地归属: ip-api.com (失败时 IPQuery 兜底)
//   纯净度/风险: ip-api 标记 + ProxyCheck.io + IPLocate + IPQuery 四源交叉
//   AI 可用性: ChatGPT / Gemini 官方端点实测
// 注: ProxyCheck 免 key 100 次/天、IPLocate 免 key 50 次/天 (按请求出口 IP 计,
//     本脚本经节点查询, 每个节点出口单独计额); 任一源超额/失败自动降级, 不影响出结果。
//
// [task_local]
// event-interaction IPCheck.js, tag=IPCheck, enabled=true
// 远程版: event-interaction https://raw.githubusercontent.com/Freyja04/Scripts/main/IPCheck.js, tag=IPCheck, enabled=true
//
// 参数 (# 后, & 分隔, 均可选): MASK=1(打码IP)  TIMEOUT=4(单请求超时秒, 2~8)
// ============================================================

const arg = parseArg()
const isInteraction = typeof $environment !== 'undefined' && $environment.executor === 'event-interaction'
const nodeName = getNodeName()
const TIMEOUT = clampNum(parseFloat(arg.TIMEOUT), 4, 2, 8)
const MASK = arg.MASK === '1' || arg.MASK === 'true'
const UA = { 'User-Agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15' }
const DESKTOP_UA = { 'User-Agent': 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/126.0 Safari/537.36' }

let finished = false
const watchdog = setTimeout(() => finishError('查询超时'), (TIMEOUT * 4 + 3) * 1000)
main().catch(finishError)

async function main() {
  const aiPromise = Promise.all([checkChatGPT(), checkGemini()])
  const [direct, landing] = await Promise.all([getDirect(), getLanding()])
  const [purity, ai] = await Promise.all([getPurity(landing), aiPromise])

  // 左右两列: [检测项, 检测结果], null 为分组空行
  const rows = [
    ['IP', mask(direct.ip) || '-'],
    ['位置', direct.location || '-'],
    ['运营商', direct.isp || '-'],
    null,
    ['落地 IP', mask(landing.ip) || '-'],
    ['位置', landing.location || '-'],
    ['运营商', landing.isp || '-'],
  ]
  if (purity) {
    rows.push(['纯净度', `${purity.icon} ${purity.score}/100 ${purity.label} · ${purity.type}`])
    rows.push(['风险值', purity.risk === null ? '—' : `${purity.risk}/100 ${purity.riskLabel}`])
  } else {
    rows.push(['纯净度', '查询失败'])
    rows.push(['风险值', '—'])
  }
  rows.push(null)
  for (const r of ai) rows.push([r.name, `${r.icon} ${r.status}`])
  finish(rows)
}

function finish(rows) {
  if (finished) return
  finished = true
  clearTimeout(watchdog)
  const text = rows.map(r => (r ? `${r[0]}: ${r[1]}` : '')).join('\n')
  console.log(text)
  if (isInteraction) {
    // 左右布局用表格实现 (QX 弹窗对 flex 支持差, 表格列对齐更稳):
    // 左列检测项加粗不换行, 右列结果右对齐, 长值自动折行
    const body = rows.map(r => (r
      ? `<tr><td style="font-weight: bold; white-space: nowrap; vertical-align: top; padding: 1px 14px 1px 0">${esc(r[0])}</td>` +
        `<td style="text-align: right; vertical-align: top; padding: 1px 0; word-break: break-word">${esc(r[1])}</td></tr>`
      : '<tr><td colspan="2" style="height: 0.7em; padding: 0"></td></tr>'
    )).join('')
    const html = `<table style="font-family: -apple-system; font-size: large; width: 100%; border-collapse: collapse">${body}</table>`
    $done({ title: '', htmlMessage: html })
  } else {
    $notify('IPCheck', '', text)
    $done()
  }
}

function finishError(e) {
  if (finished) return
  finished = true
  clearTimeout(watchdog)
  const msg = String((e && e.message) || e || '未知错误')
  console.log('❗️', msg)
  if (isInteraction) {
    $done({ title: '', htmlMessage: `<div style="font-family: -apple-system; font-size: large">❌ ${esc(msg)}</div>` })
  } else {
    $notify('IPCheck', '❌ 查询失败', msg)
    $done()
  }
}

// ---------- 直连 / 落地信息 ----------

async function getDirect() {
  const t = Math.min(TIMEOUT, 3)
  let b = await getJson('https://api.bilibili.com/x/web-interface/zone', false, DESKTOP_UA, t)
  let d = b && b.data
  if (d && validIp(d.addr)) {
    return {
      ip: d.addr,
      location: uniq([d.country === '中国' ? flag('CN') : d.country, d.province, d.city]),
      isp: clean(d.isp),
    }
  }
  b = await getJson('https://myip.ipip.net/json', false, DESKTOP_UA, t)
  d = b && b.data
  if (d && validIp(d.ip)) {
    const loc = Array.isArray(d.location) ? d.location : []
    return {
      ip: d.ip,
      location: uniq([loc[0] === '中国' ? flag('CN') : loc[0], loc[1], loc[2]]),
      isp: clean(loc[4]),
    }
  }
  return {}
}

async function getLanding() {
  const b = await getJson(
    'http://ip-api.com/json/?lang=zh-CN&fields=status,country,countryCode,regionName,city,isp,org,mobile,proxy,hosting,query',
    true
  )
  if (b && b.status === 'success' && validIp(b.query)) {
    const country = clean(b.country)
    return {
      ip: b.query,
      location: uniq([
        flag(b.countryCode),
        country === '中国' ? '' : country.replace(/^中国(?=香港|澳门|台湾)/, ''),
        b.regionName,
        b.city,
      ]),
      isp: clean(b.isp || b.org),
      flags: { mobile: b.mobile, proxy: b.proxy, hosting: b.hosting },
    }
  }
  // ip-api 失败/限流时兜底: IPQuery 自查出口 (经节点), 顺带拿到 risk 标记供纯净度复用
  const q = await getJson('https://api.ipquery.io/?format=json', true, null, Math.min(TIMEOUT, 3))
  if (q && validIp(q.ip)) {
    const loc = q.location || {}
    const risk = q.risk || {}
    return {
      ip: q.ip,
      location: uniq([flag(loc.country_code), loc.country, loc.state, loc.city]),
      isp: clean((q.isp && (q.isp.isp || q.isp.org)) || ''),
      flags: { mobile: risk.is_mobile, proxy: risk.is_proxy, hosting: risk.is_datacenter, vpn: risk.is_vpn, tor: risk.is_tor },
      ipqueryRisk: risk,
    }
  }
  return {}
}

// ---------- 纯净度 / 风险 (四源交叉, 全部免 key) ----------

async function getPurity(landing) {
  const ip = landing.ip
  if (!validIp(ip)) return null

  const fetchSources = (viaNode, timeout) => Promise.all([
    getJson(`https://proxycheck.io/v2/${encodeURIComponent(ip)}?vpn=1&risk=1&tag=IPCheck`, viaNode, null, timeout),
    getJson(`https://iplocate.io/api/lookup/${encodeURIComponent(ip)}`, viaNode, null, timeout),
    landing.ipqueryRisk ? null : getJson(`https://api.ipquery.io/${encodeURIComponent(ip)}`, viaNode, null, timeout),
  ])

  // 经节点查询: 免 key 配额按节点出口 IP 计, 且不把真实 IP 暴露给数据源
  let parsed = parsePurity(landing, ...(await fetchSources(true, TIMEOUT)))
  // 三个外部源全军覆没 (如节点被数据源拦截) 且确实指定了节点时, 直连再试一次
  if (!parsed.externalUsable && nodeName) {
    const retry = parsePurity(landing, ...(await fetchSources(false, Math.min(TIMEOUT, 3))))
    if (retry.externalUsable) parsed = retry
  }
  return parsed.result
}

function parsePurity(landing, pc, iplocate, ipquery) {
  const f = {}
  let residential = false
  let companyType = ''
  const apply = (name, v) => { if (v === true) f[name] = true }
  const anyBool = obj => !!obj && Object.values(obj).some(v => typeof v === 'boolean')

  // ip-api / IPQuery 兜底带来的落地标记
  const lf = landing.flags || {}
  for (const k of ['mobile', 'proxy', 'hosting', 'vpn', 'tor']) apply(k, lf[k])
  if (lf.hosting === false) residential = true
  let usable = anyBool(lf)
  let externalUsable = false

  // ProxyCheck.io: 风险值主来源 + VPN/Tor/机房/被攻陷类型
  let riskPc = null
  const pcb = pc && pc[landing.ip]
  if (pc && (pc.status === 'ok' || pc.status === 'warning') && pcb && typeof pcb === 'object') {
    riskPc = parseRisk(pcb.risk)
    const t = String(pcb.type || '').toLowerCase()
    if (riskPc !== null || pcb.proxy === 'yes' || pcb.proxy === 'no' || t) {
      usable = externalUsable = true
      if (t.includes('vpn')) f.vpn = true
      if (t.includes('tor')) f.tor = true
      if (t.includes('hosting')) f.hosting = true
      if (t.includes('compromised')) f.abuser = true
      if (t.includes('residential')) residential = true
      if (pcb.proxy === 'yes' && !f.vpn && !f.tor) f.proxy = true
    }
  }

  // IPLocate: privacy 标记 (含滥用/中继) + 公司类型
  const priv = iplocate && iplocate.privacy
  if (priv && typeof priv === 'object') {
    companyType = String((iplocate.company && iplocate.company.type) || (iplocate.asn && iplocate.asn.type) || '').toLowerCase()
    if (anyBool(priv) || companyType) {
      usable = externalUsable = true
      apply('vpn', priv.is_vpn)
      apply('proxy', priv.is_proxy)
      apply('tor', priv.is_tor)
      apply('hosting', priv.is_hosting)
      apply('abuser', priv.is_abuser)
      apply('relay', priv.is_icloud_relay)
      if (companyType === 'hosting') f.hosting = true
      if (companyType === 'isp' || companyType === 'residential') residential = true
    }
  }

  // IPQuery: risk 标记 + 风险分 (ProxyCheck 拿不到时的风险值兜底)
  let riskIq = null
  const iqRisk = (ipquery && ipquery.risk) || landing.ipqueryRisk
  if (iqRisk && typeof iqRisk === 'object') {
    riskIq = parseRisk(iqRisk.risk_score)
    if (anyBool(iqRisk) || riskIq !== null) {
      usable = externalUsable = true
      apply('mobile', iqRisk.is_mobile)
      apply('vpn', iqRisk.is_vpn)
      apply('tor', iqRisk.is_tor)
      apply('proxy', iqRisk.is_proxy)
      apply('hosting', iqRisk.is_datacenter)
    }
  }

  if (!usable) return { result: null, externalUsable }

  const risk = riskPc !== null ? riskPc : riskIq
  // 匿名类只取最高一项, 避免 VPN+Tor+代理重复扣分
  const anon = Math.max(f.tor ? 45 : 0, f.proxy ? 25 : 0, f.vpn ? 20 : 0, f.relay ? 15 : 0)
  let score = 100 - (f.hosting ? 25 : 0) - anon - (f.abuser ? 40 : 0)
  if (risk !== null) score -= Math.round(risk * 0.25)
  score = Math.max(0, Math.min(100, score))

  const [icon, label] = score >= 90 ? ['🟢', '极纯净'] : score >= 75 ? ['🟢', '纯净'] : score >= 55 ? ['🟡', '一般'] : score >= 35 ? ['🟠', '较差'] : ['🔴', '污染']

  const parts = []
  if (f.hosting) parts.push('机房')
  if (f.tor) parts.push('Tor')
  else if (f.vpn) parts.push('VPN')
  else if (f.proxy) parts.push('代理')
  else if (f.relay) parts.push('中继')
  if (f.abuser) parts.push('滥用')
  const type = parts.length ? parts.join(' · ')
    : f.mobile ? '移动网络'
    : residential || companyType === 'business' ? '住宅/ISP'
    : '未知'
  const riskLabel = risk === null ? '' : risk <= 25 ? '低' : risk <= 50 ? '中' : risk <= 75 ? '高' : '极高'
  return { result: { score, icon, label, type, risk, riskLabel }, externalUsable }
}

// ---------- AI 可达性 ----------

async function checkChatGPT() {
  const [trace, api] = await Promise.all([
    req('https://chatgpt.com/cdn-cgi/trace', true),
    req('https://api.openai.com/v1/models', true),
  ])
  const locRaw = ((trace.body.match(/^loc=([A-Z]{2})$/m) || [])[1]) || ''
  const loc = locRaw === 'XX' ? '' : locRaw
  if (/unsupported_country|not supported in your country/i.test(api.body)) return ai('ChatGPT', '⛔', '地区不支持')
  if (api.status === 401 || api.status === 200) return ai('ChatGPT', '✅', '可达')
  if (/just a moment|challenges\.cloudflare\.com/i.test(api.body + trace.body)) return ai('ChatGPT', '⚠️', '人机验证')
  if (api.status === 429) return ai('ChatGPT', '⚠️', '限流/风控')
  if (['CN', 'HK', 'MO', 'RU', 'BY', 'KP', 'IR', 'SY', 'CU'].includes(loc)) return ai('ChatGPT', '⛔', '地区不支持')
  if (loc) return ai('ChatGPT', '⚠️', '部分可达')
  if (api.status) return ai('ChatGPT', '⚠️', '被拒绝')
  return ai('ChatGPT', '❌', '不可达')
}

async function checkGemini() {
  const res = await req('https://gemini.google.com/?hl=en', true, { ...DESKTOP_UA, Cookie: 'SOCS=CAI' })
  if (!res.status) return ai('Gemini', '❌', '不可达')
  if (/isn'?t currently supported in your country|not available in your country/i.test(res.body)) return ai('Gemini', '⛔', '地区不支持')
  if (res.status === 403 || res.status === 451) return ai('Gemini', '⛔', '被拒绝')
  const region3 = (res.body.match(/,2,1,200,"([A-Z]{3})"/) || [])[1] || ''
  // 明确不支持的地区即使页面没写文案也不误报可达 (港澳网页版已支持, 不在此列)
  if (['CHN', 'RUS', 'BLR', 'IRN', 'PRK', 'CUB', 'SYR', 'AFG'].includes(region3)) return ai('Gemini', '⛔', '地区不支持')
  if (/45631641[^\]]{0,24}true/.test(res.body)) return ai('Gemini', '✅', '可达')
  // 宽松判定: 页面 200 + 识别到地区 + 无不支持文案 (上面已排除) 即视为可达
  if (res.status === 200 && region3) return ai('Gemini', '✅', '可达')
  if (res.status === 200 && /gemini/i.test(res.body)) return ai('Gemini', '⚠️', '未确认')
  if (res.status >= 300 && res.status < 400) return ai('Gemini', '⚠️', '未确认')
  return ai('Gemini', '⚠️', `响应异常 ${res.status}`)
}

function ai(name, icon, status) { return { name, icon, status } }

// ---------- 工具 ----------

async function req(url, viaNode, headers, timeoutSec) {
  const timeout = clampNum(timeoutSec, TIMEOUT, 1, 10)
  try {
    const opt = { url, headers: headers || UA, timeout: (timeout + 1) * 1000 }
    if (viaNode && nodeName) opt.opts = { policy: nodeName }
    const res = await Promise.race([
      $task.fetch(opt),
      new Promise((_, reject) => setTimeout(() => reject(new Error('TIMEOUT')), timeout * 1000)),
    ])
    const body = typeof res.body === 'string' ? res.body : res.body ? JSON.stringify(res.body) : ''
    return { status: res.statusCode || res.status || 0, body }
  } catch (e) {
    return { status: 0, body: '' }
  }
}

async function getJson(url, viaNode, headers, timeoutSec) {
  const res = await req(url, viaNode, { ...(headers || UA), Accept: 'application/json' }, timeoutSec)
  if (res.status < 200 || res.status >= 300) return null
  try {
    const data = JSON.parse(res.body)
    return data && typeof data === 'object' ? data : null
  } catch (e) {
    return null
  }
}

function parseArg() {
  const out = {}
  let raw = ''
  try {
    const path = typeof $environment !== 'undefined' ? String($environment.sourcePath || '') : ''
    const i = path.indexOf('#')
    if (i >= 0) raw = path.slice(i + 1)
  } catch (e) {}
  if (!raw && typeof $argument === 'string') raw = $argument.replace(/^#/, '')
  for (const pair of raw.split('&')) {
    if (!pair) continue
    const i = pair.indexOf('=')
    try {
      const k = decodeURIComponent(i >= 0 ? pair.slice(0, i) : pair).trim()
      if (k) out[k] = i >= 0 ? decodeURIComponent(pair.slice(i + 1)) : '1'
    } catch (e) { /* 单个参数解码失败不影响其余参数 */ }
  }
  return out
}

function getNodeName() {
  if (!isInteraction) return ''
  const p = $environment.params
  if (typeof p === 'string') return p.trim()
  if (p && typeof p === 'object') return String(p.node || p.policy || p.name || '').trim()
  return ''
}

function clampNum(v, fallback, min, max) {
  return Number.isFinite(v) && v > 0 ? Math.max(min, Math.min(max, v)) : fallback
}
function parseRisk(v) {
  const n = Number(v)
  return v === null || v === undefined || v === '' || !Number.isFinite(n) ? null : Math.max(0, Math.min(100, Math.round(n)))
}
function validIp(ip) {
  if (typeof ip !== 'string') return false
  if (/^\d{1,3}(\.\d{1,3}){3}$/.test(ip)) return ip.split('.').every(o => Number(o) <= 255)
  return ip.includes(':') && /^[0-9a-fA-F:.]+$/.test(ip)
}
function flag(cc) {
  if (!cc || !/^[A-Z]{2}$/.test(cc) || cc === 'XX') return ''
  try { return String.fromCodePoint(...cc.split('').map(c => 127397 + c.charCodeAt())) } catch (e) { return '' }
}
function clean(s) { return String(s || '').trim().replace(/\s+/g, ' ') }
function uniq(parts) { return [...new Set(parts.map(clean).filter(Boolean))].join(' ') }
function mask(ip) {
  if (!ip || !MASK) return ip || ''
  if (ip.includes('.')) return ip.split('.').slice(0, 2).concat('*', '*').join('.')
  if (ip.includes(':')) return ip.split(':').filter(Boolean).slice(0, 2).join(':') + ':*:*:*'
  return ip
}
function esc(s) { return String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c])) }
