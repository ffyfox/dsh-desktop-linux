// 每个用例单独运行，原版崩溃时仍能继续比较其余格式。
'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const [group, mode, repro] = process.argv.slice(2);
const root = process.env.SHARP_MODULE_PATH;
const sharp = require(root);

assert.equal(process.arch, 'arm64');
assert.equal(process.versions.electron, '44.11.5');
assert.equal(sharp.versions.sharp, '0.35.5');
assert.equal(sharp.versions.vips, '8.18.7');

// 同版本的两个库不能靠版本号区分，直接核对进程已映射的文件。
const addon = path.resolve(root, '../@img/sharp-linux-arm64/lib');
const lib = group === 'stock' ? path.resolve(root, '../@img/sharp-libvips-linux-arm64/lib') : addon;
const maps = fs.readFileSync('/proc/self/maps', 'utf8');
for (const file of [path.join(addon, 'sharp-linux-arm64-0.35.5.node'), path.join(lib, 'libvips-cpp.so.8.18.7')]) {
  assert.ok(maps.includes(' ' + fs.realpathSync(file) + '\n'), `没有加载 ${file}`);
}
fs.writeSync(1, `loaded ${group} ${mode} ${addon} ${lib}\n`);

async function check() {
  if (mode === 'pixel') {
    const pixel = Buffer.from([35, 70, 190]);
    const png = await sharp(pixel, { raw: { width: 1, height: 1, channels: 3 } }).png().toBuffer();
    assert.deepEqual(await sharp(png).raw().toBuffer(), pixel);
    return;
  }

  const samples = {
    png: '16-bit-grey-alpha.png', jpeg: '320x240.jpg', webp: '4.webp',
    tiff: '8bit_depth.tiff', gif: 'Crash_test.gif',
  };
  const input = path.join(root, 'test/fixtures', samples[mode]);
  assert.equal((await sharp(input).metadata()).format, mode);
  const resize = () => sharp(input).rotate().resize(26, 20, { fit: 'fill' }).png().toBuffer();
  const expected = await resize();
  const { width, height } = await sharp(expected).metadata();
  assert.deepEqual([width, height], [26, 20]);
  for (let i = 0; i < 3; i++) {
    for (const result of await Promise.all(Array.from({ length: 4 }, resize))) {
      assert.deepEqual(result, expected);
    }
  }
}

if (mode === 'repro') {
  require(repro); // 上游复现脚本自行输出 PASS 并退出。
} else {
  check().then(() => console.log('PASS:', mode)).catch(error => {
    console.error(error);
    process.exitCode = 1;
  });
}
