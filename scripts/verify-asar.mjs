// 由随包 Electron 在 Node 模式下运行，和桌面 Host 走同一套 ASAR 解析。
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'

const [arch, version] = process.argv.slice(2)
assert.equal(process.arch, arch)
const archive = join(process.resourcesPath, 'app.asar')
const dsh = join(archive, 'dsh')
const modules = join(dsh, 'node_modules')
const require = createRequire(join(dsh, 'package.json'))
const manifest = require(join(archive, 'package.json'))
assert.equal(manifest.version, version, '桌面版本与 PKGBUILD 不符')
for (const pkg of [manifest, require('./package.json')]) {
  assert.ok(!Object.hasOwn(pkg, 'dshMandatoryUpdatePolicy'), 'Linux unsigned 产物不应带强制更新策略')
}

const { resolveDshHome, defaultDshHome } = await import(pathToFileURL(join(modules, '@deepseek-ai/dsh-home-paths/lib/index.js')))
assert.equal(resolveDshHome(undefined, { DSH_HOME: dsh }), dsh)
assert.equal(resolveDshHome(undefined, { DSH_HOME: '   ' }), defaultDshHome())
const { platformClientHeaders } = await import(pathToFileURL(join(modules, '@deepseek-ai/dsh-deepseek-account/lib/types/client-metadata.js')))
const client = { version: '0', locale: 'en-US', timezoneOffsetSeconds: 0 }
assert.deepEqual(['linux', 'darwin', null].map(p => platformClientHeaders(p, client)['x-client-platform']),
  ['desktop-linux', 'desktop-mac', 'web'])
console.log(`桌面 ${version}：策略字段、DSH_HOME 与客户端身份验证通过`)

// 只认产物中的模块。require 成功也不能保证解码或 SVG 渲染时不会遇到 GLib 符号冲突。
require(join(modules, 'node-pty'))
const sharp = require(join(modules, 'sharp'))
const pixel = Buffer.from([17, 103, 231])
const png = await sharp(pixel, { raw: { width: 1, height: 1, channels: 3 } }).png().toBuffer()
assert.deepEqual(await sharp(png).raw().toBuffer(), pixel)
const svg = Buffer.from('<svg xmlns="http://www.w3.org/2000/svg" width="84" height="48">'
  + '<rect width="84" height="48" fill="yellow"/><text x="8" y="25">DSH</text></svg>')
const rendered = await sharp(svg).removeAlpha().raw().toBuffer()
assert.equal(rendered.length, 84 * 48 * 3)
assert.deepEqual([...rendered.subarray(0, 3)], [255, 255, 0])
assert.ok(rendered.some((value, index) => index % 3 === 0 && value < 255), 'SVG 缺少文字像素')

// Electron 将原生文件解包到 app.asar.unpacked。直接核对进程映射，防止加载到系统库或构建依赖。
const unpacked = join(archive + '.unpacked', 'dsh/node_modules')
const x64 = 'sharp/linux-x64/sharp/src/build/Release'
const addon = arch === 'x64' ? x64 : '@img/sharp-linux-arm64/lib'
const lib = arch === 'x64' ? x64 : '@img/sharp-libvips-linux-arm64/lib'
const addonVersion = arch === 'x64' ? sharp.versions.sharp : require(join(modules, '@img/sharp-linux-arm64/package.json')).version
const maps = readFileSync('/proc/self/maps', 'utf8')
for (const relative of [
  `node-pty/prebuilds/linux-${arch}/pty.node`,
  `${addon}/sharp-linux-${arch}-${addonVersion}.node`,
  `${lib}/libvips-cpp.so.${sharp.versions.vips}`,
]) {
  const file = join(unpacked, relative)
  assert.ok(maps.includes(' ' + file + '\n'), `未加载产物中的 ${file}`)
}
console.log(`Electron ${process.versions.electron} / ${arch}：sharp ${sharp.versions.sharp}，libvips ${sharp.versions.vips}`)
