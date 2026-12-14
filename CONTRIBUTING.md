# 参与贡献

感谢你愿意为 **DeepSeek Harness 桌面端 Linux 打包** 出一份力！无论是报告一个问题、
提个新想法，还是直接送代码过来，本项目都非常欢迎。

为了让大家协作起来更高效、也更愉快，动手前请花几分钟读一下这份指南。

## 这个仓库只做一件事

**把官方 DeepSeek Harness 桌面端（Electron）打包到 Linux。** 这里没有应用源码 ——
上游代码由 `scripts/fetch-upstream.sh` 取到 `upstream/`（不入库），仓库里只有补丁、
`PKGBUILD` 和脚本。

## 先读这两份

- [patches/README.md](patches/README.md)：补丁系列的编号、每块在解决什么、有哪些约束。
- [README.md](README.md)：用户可见行为、支持矩阵、构建方式。

## 提交 issue

- **先搜一下**：提交前建议先搜现有 issue，避免重复。
- **带上环境**：请尽量写清发行版与版本、桌面环境（X11 / Wayland）、包格式
  （AppImage / deb / rpm / Arch）、产物版本，以及能复现的最短步骤。
- **上游本身的缺陷请报给上游**：上游目前不收外部 PR、issue 也关着，只能走
  [GitHub Discussions](https://github.com/deepseek-ai/deepseek-harness/discussions)。
  本仓库只处理移植层的问题（打包、Linux 平台适配）。

## 提交 PR

- **分支名**：从最新 `master` 切出短期分支；前缀使用 `fix/<短描述>`、`feature/<短描述>`、
  `build/<短描述>`、`ci/<短描述>`、`docs/<短描述>`、`chore/<短描述>`、`refactor/<短描述>`。
  一个 PR 只做一件事，不为单个补丁文件单独拆分支；尚未完成的较大改动可先开 Draft PR。
- **提交信息**：请用中文，标题带类型前缀（`fix` / `feat` / `docs` / `build` / `ci` /
  `refactor` / `test` / `chore` 等），正文写清楚**为什么**这么改，而不是复述
  改了什么；触及补丁时，正文宜写明涉及的补丁编号与对应上游行为背景，必要时可附
  `Verified:` 行记录本地验证结果。
- **文档要成对**：改 `README.md` 时请同步改 `README.en.md`，两份是对照的。
- **改补丁前先看组织约定**：[patches/README.md](patches/README.md) 开头那条要求
  **一条改动只属于一个补丁**；一个文件可以被多个补丁触及，这时要按「基线 + 只有这一个
  补丁」的隔离树取 diff。这样每个补丁的职责都能单独说清。
- **动了 `PKGBUILD` 里的 `_tag`，受影响的那批补丁就要重做**，否则
  `scripts/apply-patches.sh` 会直接失败。

## 收录边界

为了控制维护成本并贴合上游体验，提交 PR 前请先确认改动落在本仓库的范围内：

- **只做打包与必要的 Linux 适配**：补丁尽量贴近上游、最小侵入，不改变官方的开箱默认行为，不做下游功能定制分支。
- **不新增上游没有的独立功能**：不额外引入上游各平台不存在的功能模块、交互流程或配置项。
- **保持启动链与进程生命周期清晰**：不接管或替换官方的启动入口、进程管理与退出流程。
- **个性化定制欢迎发到 Discussions 展示**：超出范围的定制方案，建议在 fork 仓库维护或做成独立补丁形式，欢迎在 [Discussions](https://github.com/ffyfox/dsh-desktop-linux/discussions) 展示。

## 本地怎么验证

```sh
./scripts/check-static.sh            # 轻量静态检查（不需构建；加 --with-upstream 同时校验上游补丁与源码包）
./scripts/fetch-upstream.sh          # 取上游（默认用 PKGBUILD 里的 _tag）
./scripts/apply-patches.sh           # 打补丁 + 把托盘 PNG 放进源码树
pnpm install --frozen-lockfile       # 在 upstream/ 里跑
./scripts/build.sh --all             # AppImage + deb + rpm
./scripts/verify.sh --all --runtime  # 当版三种格式 + 活体矩阵
```

- **数据目录是隔离的**：用 `DSH_DESKTOP_LINUX_HOME`（默认 `/tmp/dsh-desktop-test`）。
  脚本**刻意不继承** `DSH_HOME`：DSH 会话会把它指向你真实的 `~/.dsh`。
- **结束应用**请用 `pkill -f '[d]eepseek-harness$'`；`pkill -x deepseek-harness` 打不中
  （进程名被截成 `deepseek-harnes`）。
- **依赖**：打 rpm 的机器要有 `rpmbuild`；跑 AppImage 要有 `libfuse.so.2`。
  deb 不需要额外工具。
- **改了上游源码行为，建议把对应的上游 spec 一起改掉，就改在同一个补丁里。** 补丁全部应用
  之后，上游自己的桌面单测应该是零失败；如果它红了，可以先看看是不是这次改行为时漏掉了
  对应的 spec。
- **想跑这套单测**，在 `upstream/` 里用 **pnpm 11** 执行
  `pnpm exec vitest run apps/desktop/tests apps/desktop-host/tests`（避免用旧版或系统里自带的 `@pnpm/exe` 遮住）。
  跑之前把代理环境变量摘掉，否则连 `127.0.0.1` 也会走代理、多出几个失败。更细的说明在
  [patches/README.md](patches/README.md) 的「注意」里。`scripts/` 与 CI 都不跑它，需要时
  手动跑一次即可。

## 合并方式

根据提交是否具有独立历史价值决定合并方式：

- **Rebase and merge**：PR 内每个提交都独立、完整、逻辑边界清晰，且值得在主分支历史中
  单独保留时使用。
- **Squash and merge**：PR 包含开发过程中的零碎修补提交，或整体属于一个不可拆分的原子
  交付单元时使用（作为默认兜底）。
- 本仓库**不使用 merge commit**（`master` 保持线性历史），也**不会改写你已经推送过的
  分支** —— 需要修正时，维护者会在你的分支上追加提交，最后 squash 合入。
- 来自本仓库内的短期分支会在合并后自动删除，外部贡献者 fork 仓库中的分支不受影响。

## 许可

本仓库以 [MIT](LICENSE) 发布；提交 PR 即表示你同意你的贡献也按该许可分发。
