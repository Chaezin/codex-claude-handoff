# Codex-Claude Handoff

这是一个本地、文件式、过程可见的互审工具。它让 Codex Desktop 和 Claude Code 围绕同一份方案交叉检查，并把每轮结果保存成 Markdown，方便追踪和复盘。

![Codex 与 Claude Code 交接流程示意动画](docs/assets/handoff-demo.gif)

这是一段程序生成的示意动画，不包含真实桌面、账号、项目或对话内容。

## 工作流程

```mermaid
flowchart LR
    A["启动 handoff"] --> B["Codex 撰写方案"]
    B --> C["Claude Code 审查"]
    C --> D["Codex 核验并修改"]
    D --> E{"是否批准？"}
    E -- "否" --> C
    E -- "是" --> F["生成最终评审文件"]
```

## 包含内容

- `handoff-runner`：初始化并启动 handoff。
- `handoff-visible-codex-loop`：让 Codex 侧的可见评审继续运行。
- `kit/`：两个 skill 共用的 PowerShell 状态机。
- `integrations/claude-code/`：双向互审需要的三个 Claude Code 配套 skill。

四个 Codex guard skill 属于可选增强，运行时自动发现，本仓库不捆绑。

Codex 可见循环会在 Codex Desktop 提供 app automation 工具时使用当前任务的 heartbeat。Claude-first 创建任务时只注入这一个本地工具；远程 apps 和 MCP 工具仍保持隔离。

## 运行条件

- Windows 和 PowerShell 7。
- Git。
- Codex 侧需要 Codex Desktop 与 Codex CLI。
- Claude 侧需要 VS Code 与 Claude Code。
- 创建 Codex Desktop 任务和运行协议测试需要 Node.js。

Claude-first 路径必须使用 Windows，因为它通过 `explorer.exe` 打开 `codex://` 链接。其他路径尚未验证为跨平台可用。

## 安装

先运行安装脚本查看目标位置：

```powershell
pwsh -NoProfile -File .\scripts\install.ps1 -DryRun
pwsh -NoProfile -File .\scripts\install.ps1
```

目标位置已有同名文件夹时，脚本会停止。只有确认目标无误后才使用 `-Force`；旧文件夹会先改名备份。

安装后检查：

```powershell
pwsh -NoProfile -File .\scripts\verify-install.ps1
```

## 快速使用

在 Codex Desktop 中调用：

```text
$handoff-runner
```

也可以直接初始化：

```powershell
$codexHome = if ($env:CODEX_HOME) {
  $env:CODEX_HOME
} else {
  Join-Path ([Environment]::GetFolderPath("UserProfile")) ".codex"
}
$kit = if ($env:CODEX_HANDOFF_KIT) {
  $env:CODEX_HANDOFF_KIT
} else {
  Join-Path $codexHome "handoff-kit"
}

& "$kit\start-handoff.ps1" `
  -ProjectDir "D:\work\example-project" `
  -VisibleReviewMode `
  -InitializeOnly
```

没有设置 `CODEX_HOME` 时，安装器使用当前用户目录下的 `.codex`。

正常失败会返回非零状态或写入明确错误。工具不会偷偷更换模型。

## 它不会做什么

- 默认不会修改项目代码。
- 不会上传项目文件。
- 不会自动提交或推送 Git。
- 默认不会启动隐藏评审进程。
- 无法替第三方模型服务承诺“内容绝不被处理”。

`.handoff` 和归档可能包含你的任务内容，不要把它们提交到公开仓库。

## 状态词含义

- `submitted_verified`：已经观察到消息提交记录。
- `dispatched_unverified`：Windows 已接收打开链接的请求，但没有独立确认目标窗口成功打开。
- `manual_required`：下一步需要人工完成或确认。

Claude 的终审结论会通过状态机一次性登记，归档验证完成后再清理临时 `.handoff`。活动中的 handoff 不会被清理。

## 更多说明

- [架构](docs/architecture.md)
- [工作流程](docs/workflow.md)
- [隐私模型](docs/privacy-model.md)
- [验证方法](docs/verification.md)
- [故障排查](docs/troubleshooting.md)
- [发布检查清单](docs/release-checklist.md)
- [Claude Code 配套说明](integrations/claude-code/README.md)

## 卸载

先检查 Codex home 下的安装清单，再运行：

```powershell
pwsh -NoProfile -File .\scripts\uninstall.ps1 -Force
```

卸载脚本只处理安装清单记录的目标，并恢复安装器创建的备份。

## 许可证

MIT，见 [LICENSE](LICENSE)。
