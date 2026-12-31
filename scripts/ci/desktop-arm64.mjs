// 仅使用新建的 HOME 和桌面 profile。在 Xvfb 下验证打包后的程序。
import assert from 'node:assert/strict'
import { execFileSync, spawn } from 'node:child_process'
import { copyFileSync, cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, symlinkSync, writeFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { setTimeout as sleep } from 'node:timers/promises'
import { createPluginProfile } from '../../upstream/apps/desktop/src/project-manager.ts'

const [app, plugins] = process.argv.slice(2)
const executable = join(app, 'deepseek-harness')
const resources = join(app, 'resources')
assert.ok(existsSync(join(resources, 'app.asar')))
assert.ok(!existsSync(join(resources, 'app')))
const work = mkdtempSync(join(tmpdir(), 'desktop-integration-'))
const home = join(work, 'home')
const data = join(work, 'data')
mkdirSync(home)
Object.assign(process.env, {
  HOME: home, DSH_HOME: data, DSH_DESKTOP_LINUX_HOME: data, DSH_TELEMETRY_DISABLED: '1',
  XDG_DATA_HOME: join(home, 'data'), XDG_CONFIG_HOME: join(home, 'config'),
  XDG_CACHE_HOME: join(home, 'cache'), XDG_STATE_HOME: join(home, 'state'), XDG_RUNTIME_DIR: work,
})
for (const key of ['ELECTRON_RUN_AS_NODE', 'DSH_DESKTOP_RESOURCES_PATH', 'WAYLAND_DISPLAY']) delete process.env[key]

const cli = join(work, 'dsh')
symlinkSync(join(resources, 'runtime/cli/bin/dsh'), cli)
const run = flag => execFileSync(cli, [flag], { cwd: work, timeout: 20000, encoding: 'utf8' })
assert.equal(run('--version').trim(), '0.4.1-alpha.1')
assert.match(run('--help'), /dsh plugin --profile/)
console.log('PASS CLI')

const profile = join(data, 'profiles/desktop')
createPluginProfile(profile)
const manifest = join(profile, 'package.json')
const pkg = JSON.parse(readFileSync(manifest, 'utf8'))
pkg.dependencies = { ...pkg.dependencies, dshmarket: '1.89.3', 'host-probe': '1.0.0' }
pkg.dsh.profile.bundles.push('dshmarket', 'host-probe')
cpSync(plugins, join(profile, 'node_modules'), { recursive: true, force: false, errorOnExist: true })
const plugin = join(profile, 'node_modules/host-probe')
mkdirSync(plugin)
writeFileSync(join(plugin, 'package.json'), JSON.stringify({
  name: 'host-probe', version: '1.0.0', type: 'module', exports: './index.js', dsh: { bundle: { patch: './bundle.yml' } },
}))
writeFileSync(join(plugin, 'bundle.yml'), '- insert:\n    - id: host-probe\n      name: host-probe\n      inject: [webServer]\n')
copyFileSync(join(import.meta.dirname, 'desktop-arm64-plugin.mjs'), join(plugin, 'index.js'))
writeFileSync(manifest, JSON.stringify(pkg))

const { chromium } = createRequire(new URL('../../upstream/apps/desktop/package.json', import.meta.url))('playwright')
const child = spawn(executable, ['--no-sandbox', '--disable-gpu', '--ozone-platform=x11', '--remote-debugging-port=0'], {
  cwd: work, detached: true, stdio: ['ignore', 'ignore', 'pipe'],
})
let stderr = ''
child.stderr.on('data', chunk => { stderr += chunk })
try {
  // 从本次子进程获取随机调试端口，避免误连用户正在使用的桌面实例。
  let browser
  let waitingFor = 'Electron 调试端口'
  const probe = join(data, 'probe.json')
  for (let i = 0; i < 100; i++) {
    await sleep(500)
    // 日志可能含有本地服务令牌，只报告匹配到的故障类别。
    const fatal = stderr.match(/GLib[^\n]*?\b(?:CRITICAL|ERROR)\b|Segmentation fault|uncaught exception/i)
    assert.ok(!fatal, fatal?.[0])
    assert.equal(child.exitCode ?? child.signalCode, null, '桌面进程提前退出')
    const endpoint = stderr.match(/DevTools listening on (ws:\/\/127\.0\.0\.1:\d+\/devtools\/browser\/\S+)/)
    if (!endpoint) continue
    browser ??= await chromium.connectOverCDP(endpoint[1], { timeout: 8000 })
    const pages = browser.contexts().flatMap(context => context.pages())
    const welcome = pages.find(page => page.url().startsWith('file:') && page.url().includes('/welcome.html'))
    if (welcome) {
      waitingFor = '通过欢迎页'
      const button = welcome.getByRole('button', { name: /^(Set up later|稍后配置|稍后设置|Add API Key|添加 API Key)$/i })
      if (await button.first().isVisible()) {
        try { await button.first().click({ timeout: 2000 }) } catch (error) {
          if (!welcome.isClosed()) throw error
        }
      }
      continue
    }
    waitingFor = 'Host 插件报告'
    if (!existsSync(probe)) continue
    const report = JSON.parse(readFileSync(probe, 'utf8'))
    assert.ok(!report.error, report.error)
    assert.equal(report.execPath, executable)
    assert.equal(report.resourcesPath, resources)
    assert.equal(report.arch, process.arch)
    waitingFor = '桌面主窗口和菜单'
    const page = pages.find(item => item.url().startsWith('dsh-app://app/'))
    if (!page || await page.locator('html[data-windows-titlebar] [data-windows-menu]').count() === 0) continue
    waitingFor = 'dshmarket 返回正确的 Host 版本'
    const market = await page.evaluate(async () => {
      const response = await fetch('/dsh-market/logs', { signal: AbortSignal.timeout(3000) })
      return response.ok && (await response.text()).includes('dsh host: 0.4.1-alpha.1')
    }).catch(() => false)
    if (!market) continue
    console.log('PASS desktop, plugins and native modules', report)
    waitingFor = undefined
    break
  }
  assert.ok(!waitingFor, `等待超时：${waitingFor}`)
} finally {
  if (child.pid) {
    try { process.kill(-child.pid, 'SIGTERM') } catch (error) { if (error.code !== 'ESRCH') throw error }
  }
}
