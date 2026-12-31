// 作为临时桌面插件运行，观测的是实际提供服务的 Host 进程。
import assert from 'node:assert/strict'
import { accessSync, closeSync, constants, openSync, readFileSync, writeFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { join } from 'node:path'
import { dshHostInfo } from '../dshmarket/lib/dsh-install.js'

export async function apply() {
  const { resourcesPath, arch, execPath, versions } = process
  const report = { resourcesPath, arch, execPath, electron: versions.electron }
  try {
    assert.equal(versions.electron, '44.11.5')
    assert.equal(process.env.DSH_DESKTOP_RESOURCES_PATH, undefined)
    const modules = join(resourcesPath, 'app.asar/dsh/node_modules')
    assert.equal(process.argv[1], join(modules, '@deepseek-ai/dsh-desktop-host/lib/index.js'))
    const market = dshHostInfo()
    assert.equal(market.directory, join(modules, '@deepseek-ai/dsh'))
    assert.equal(market.version, '0.4.1-alpha.1')

    const require = createRequire(join(resourcesPath, 'app.asar/dsh/package.json'))
    const sharp = require('sharp')
    const rgb = Buffer.alloc(24 * 12 * 3, 48)
    const png = await sharp(rgb, { raw: { width: 24, height: 12, channels: 3 } }).png().toBuffer()
    assert.deepEqual(await sharp(png).raw().toBuffer(), rgb)
    const jpeg = await sharp(png).resize(8, 4).jpeg().toBuffer()
    const { width, height } = await sharp(jpeg).metadata()
    assert.deepEqual([width, height], [8, 4])
    const lib = join(resourcesPath, 'app.asar.unpacked/dsh/node_modules/@img', `sharp-linux-${arch}/lib`)
    const maps = readFileSync('/proc/self/maps', 'utf8')
    for (const file of [`sharp-linux-${arch}-0.35.5.node`, 'libvips-cpp.so.8.18.7']) {
      assert.ok(maps.includes(' ' + join(lib, file) + '\n'), `Host 未加载 ${file}`)
    }

    const landlock = require('@deepseek-ai/node-addon-system/landlock-run')
    accessSync(landlock.launcherPath(), constants.X_OK)
    report.landlock = landlock.probe()
    assert.notEqual(report.landlock, 'unusable')
    const fd = openSync(join(process.env.DSH_HOME, 'probe.lock'), 'wx')
    try {
      await require('@deepseek-ai/node-addon-system/flock').tryLockExclusive(fd)
    } finally {
      closeSync(fd)
    }
    assert.equal(require('sherpa-onnx-node').version, '1.13.8')
    const db = new (require('node:sqlite').DatabaseSync)(':memory:')
    assert.equal(db.prepare('SELECT 42 AS n').get().n, 42)
    db.close()
  } catch (error) {
    report.error = String(error.stack ?? error)
  }
  writeFileSync(join(process.env.DSH_HOME, 'probe.json'), JSON.stringify(report), { flag: 'wx' })
}
