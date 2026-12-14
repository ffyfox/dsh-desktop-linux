// 从本次验证的主窗口读取一个 UI 指标。每次重新取页面，兼容启动时的页面切换。
const [port, probe] = process.argv.slice(2)
const expressions = {
  nodes: 'document.querySelectorAll("*").length',
  titlebar: 'document.documentElement.hasAttribute("data-windows-titlebar")',
  menu: 'Boolean(document.querySelector("[data-windows-menu]"))',
}
if (!(probe in expressions)) throw new Error('未知的 UI 检查项')
const pages = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json()
const targets = pages.filter(t => t.type === 'page')
const page = targets.find(t => /^dsh-app:\/\/app(?:[/?#]|$)/.test(t.url))
if (!page) {
  // 轮询期间由调用者保留最后一次诊断，避免把查询参数和片段写入日志。
  const locations = targets.map(t => {
    if (!URL.canParse(t.url)) return '无效 URL'
    const url = new URL(t.url)
    return url.host ? `${url.protocol}//${url.host}${url.pathname}` : url.protocol
  })
  console.error('没有找到 dsh-app://app，当前页面：', locations.join(', ') || '无')
  process.exit(3)
}

const ws = new WebSocket(page.webSocketDebuggerUrl)
try {
  const value = await new Promise((resolve, reject) => {
    ws.onopen = () => ws.send(JSON.stringify({
      id: 1, method: 'Runtime.evaluate',
      params: { expression: expressions[probe], returnByValue: true },
    }))
    ws.onerror = reject
    ws.onclose = () => reject(new Error('页面已关闭'))
    ws.onmessage = event => {
      const message = JSON.parse(event.data)
      if (message.id === 1) resolve(message.result?.result?.value)
    }
  })
  console.log(value)
} finally {
  ws.close()
}
