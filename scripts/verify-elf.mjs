// 扫描未打包树里的所有 ELF，包括无扩展名的工具、共享库和 Python 扩展。
// 只读文件头辨认 ELF，跳过其他平台的预编译模块，不跟随目录内的符号链接。
import { execFileSync } from 'node:child_process'
import { closeSync, openSync, readdirSync, readSync } from 'node:fs'
import { join, relative } from 'node:path'

const [root, arch] = process.argv.slice(2)
const machine = { x64: 62, arm64: 183 }[arch]
if (!machine || !root) throw new Error('需要未打包目录和目标架构')
const core = { name: '核心', limit: '2.31' }
const voice = { name: '可选语音', limit: '2.32' }
const versions = new Intl.Collator('en', { numeric: true })
const header = Buffer.alloc(20)
let count = 0

function inspect(file) {
  const fd = openSync(file, 'r')
  try {
    const size = readSync(fd, header)
    if (size < 4 || header.readUInt32BE() !== 0x7f454c46) return
    if (size < 20 || header[4] !== 2 || header[5] !== 1 || header.readUInt16LE(18) !== machine) {
      throw new Error(`ELF 文件头异常或架构与 ${arch} 不符：${file}`)
    }
  } finally {
    closeSync(fd)
  }
  count++
  const output = execFileSync('readelf', ['--version-info', '--', file], {
    encoding: 'utf8',
    // Node 和 Electron 的版本符号表可能超过默认的 1 MiB。
    maxBuffer: 32 * 1024 * 1024,
  })
  const group = relative(root, file).includes('/sherpa-onnx-') ? voice : core
  for (const [, version] of output.matchAll(/\bGLIBC_(\d+(?:\.\d+)+)/g)) {
    if (!group.max || versions.compare(version, group.max) > 0) {
      group.max = version
      group.file = relative(root, file)
    }
  }
}

function scan(dir) {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const file = join(dir, entry.name)
    if (entry.isDirectory()) scan(file)
    else if (entry.isFile()) inspect(file)
  }
}

scan(root)
if (!core.max) throw new Error('未检测到核心 ELF 的 GLIBC 版本要求')
console.log(`已校验 ${count} 个 ${arch} ELF`)
for (const group of [core, voice]) {
  if (!group.max) continue
  console.log(`${group.name}最高 GLIBC ${group.max}（上限 ${group.limit}）：${group.file}`)
  if (versions.compare(group.max, group.limit) > 0) process.exitCode = 1
}
