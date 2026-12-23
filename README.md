# 微信聊天整理工具

项目包含企业微信归档整理脚本、微信采集与诊断脚本，以及两份技术文档。公开仓库中的会话名称和账号标识使用示例值。在本地运行前，将示例值换成已获授权的会话。

## 恢复微信工具的本地构建

在仓库根目录使用 PowerShell 执行以下命令。补丁保存了项目对锁定版 WeFlow CLI 的源码和 JavaScript 修改。

~~~powershell
npm ci --prefix '微信工具/weflow-cli'
if ($LASTEXITCODE -ne 0) { throw '依赖安装失败' }
$build = '微信工具/weflow-cli/builds/deferred-output'
if (Test-Path -LiteralPath $build) { throw '本地构建目录已存在' }
Copy-Item -LiteralPath '微信工具/weflow-cli/node_modules/weflow-cli' -Destination $build -Recurse
git apply "--directory=$build" '微信工具/weflow-cli/builds/deferred-output.patch'
~~~

本地运行环境和归档配置见 [微信接入诊断](docs/Dot环境EPERM原因分析与修复方案.md)和[企业微信整理方案](docs/企业微信聊天记录非控制式整理方案.md)。
