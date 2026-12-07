# build/gecko-src —— 历史遗留，不参与构建

这里的 `GSHShell.swift` / `GeckoShell-Info.plist` 是**早期**打算在
dsh-ios 仓库里自己编译 Gecko 时的草稿，已经废弃。

现在 Gecko 的构建在 [gecko-shell](https://github.com/twoyears666/gecko-shell)
仓库里完成，dsh-ios 的 CI 直接下载它发布的 `embed-kit.zip`
（见 `.github/workflows/build.yml` 里的「下载 embed-kit」步骤）。

**改 Gecko 相关代码请去 gecko-shell 仓库** —— 改这里的文件不会生效，
因为 CI 根本不编译它们。

保留这个目录只是因为它记录了当年的方案演进；`ptrace_jit.c` 和
`*.entitlements` 仍被文档引用。
