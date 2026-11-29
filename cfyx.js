// Sub-Store operator script.
// Replaces VLESS WebSocket / XHTTP proxy servers with the preferred domains
// below, one copy per domain. Only `name` and `server` are changed: port,
// sni/servername, xhttp-opts and every other field are inherited from the
// original proxy untouched (no `host` is added).
//
// QX keeps every input node and replaces matching VLESS servers directly.
// Other environments drop WS nodes only from `_subName` groups that also
// contain XHTTP nodes.
// Every output node is renamed to its subscription's `_subDisplayName`.
async function operator(proxies) {
  const isQX = $substore.env.isQX === true

  const PREFERRED_DOMAINS = [
    'cf.877774.xyz',
    'cf.0sm.com',
    'cfip.1323123.xyz',
    'cnamefuckxxs.yuchen.icu',
  ]

  const source = isQX
    ? proxies
    : withoutMixedGroupWs(proxies)

  const result = []
  for (const proxy of source) {
    const protocol = String(proxy.type || '').toLowerCase()
    const network = String(proxy.network || '').toLowerCase()
    const name = proxy._subDisplayName || proxy.name

    if (protocol !== 'vless' || (network !== 'ws' && network !== 'xhttp')) {
      result.push({ ...proxy, name })
      continue
    }

    for (const server of PREFERRED_DOMAINS) {
      result.push({
        ...proxy,
        name,
        server,
        port: proxy.port,
      })
    }
  }

  return result

  function withoutMixedGroupWs(input) {
    const groups = new Map()

    for (const proxy of input) {
      const subName = String(proxy._subName || '').trim()
      if (!subName) continue

      const group = groups.get(subName) || { hasWs: false, hasXhttp: false }
      const network = String(proxy.network || '').toLowerCase()
      if (network === 'ws') group.hasWs = true
      if (network === 'xhttp') group.hasXhttp = true
      groups.set(subName, group)
    }

    return input.filter((proxy) => {
      if (String(proxy.network || '').toLowerCase() !== 'ws') return true

      const subName = String(proxy._subName || '').trim()
      if (!subName) return true

      const group = groups.get(subName)
      return !(group?.hasWs && group?.hasXhttp)
    })
  }
}
