# LLVMCoverageKit

**简体中文** | [English](README.md)

**CodeCoverageHub 的 iOS LLVM 覆盖率采集 SDK。**

本项目是 [CodeCoverageHub](https://github.com/cx-z/CodeCoverageHub) 的组成部分。SDK 在内部 iOS 测试包中采集 LLVM profile，保存本地快照，并在用户主动操作时上传到 [CodeCoverageServer](https://github.com/cx-z/CodeCoverageServer)。服务端结合已注册的 Build 与 GitLab MR 生成报告；SDK 提供可选的 UIKit 诊断控制台。

基于 LLVM 源码覆盖率，适用于内部 iOS 测试包的真机测试与人工测试。运行证据可在脱离 IDE 覆盖率会话的情况下采集；Git 变更关联、增量覆盖率和逐行报告由服务端负责。

Swift Package、library product、Swift 模块与 CocoaPods Pod 均为 `CodeCoverageKit`。支持 iOS 15+；Package 的 macOS 12+ 支持用于不依赖宿主 App 的测试，宿主 API 和控制台需要 UIKit / iOS。

## 与 Hub 和服务端的关系

| 项目 | 职责 |
| --- | --- |
| [CodeCoverageHub](https://github.com/cx-z/CodeCoverageHub) | 平台介绍、架构与整体接入导航 |
| LLVMCoverageKit（本仓库） | 本地采集、持久化、受限 Run 上传与诊断控制台 |
| [CodeCoverageServer](https://github.com/cx-z/CodeCoverageServer) | 登记项目与 Cycle，接收 Build / Run，执行 LLVM 分析、历史覆盖映射并提供报告 |
| [GitLabCoverageExtension](https://github.com/cx-z/GitLabCoverageExtension) | 可选的 MR diff 逐行展示，读取服务端结果 |
| [JaCoCoCoverageKit](https://github.com/cx-z/JaCoCoCoverageKit) | 另一移动端采集组件 |

```mermaid
flowchart LR
    Build["coveragectl + Xcode"] -->|"注册 Build / Mach-O / dSYM"| Server["CodeCoverageServer"]
    Build -->|"注入 Build metadata"| App["iOS App + LLVMCoverageKit"]
    App -->|"主动上传 profile Run"| Server
    Server --> Web["Web 报告"]
    Server --> Extension["GitLabCoverageExtension"]
```

宿主只依赖 SDK，服务端与插件独立运行。SDK 不读取开发机 Git 仓库、不注册 Archive 产物，也不计算 MR 覆盖率。`coveragectl` 负责构建身份、metadata 和 Build 注册；服务端负责验证并分析。三方职责见 [Build and Metadata](Documentation/BuildAndMetadata.md)。

## 接入前准备

1. 按 [服务端指引](https://github.com/cx-z/CodeCoverageServer/blob/main/README.zh-CN.md) 部署兼容服务，登记业务项目，在 Web 提交 MR 并取得 `cycle_id`。
2. 准备宿主支持的 Xcode、内部 Coverage Debug 配置及兼容的 `coveragectl`。本仓库不包含该构建工具；若所选版本的公开资料未提供获取方式，请通过 [本仓库 Issues](https://github.com/cx-z/LLVMCoverageKit/issues) 确认后继续。
3. 确认服务端支持 SDK 所需的上传格式。0.1.6 要求 gzip Run、indexed aggregate 对象和严格的 canonical metadata 回显；应先更新兼容服务端，再分发 SDK 测试包。

同一服务可接收 iOS 与 Android，但 LLVM profile 仅进入匹配的 LLVM 分析链。服务可达不代表项目、Build 或分析依赖已经就绪。

## 添加依赖

SwiftPM 适用于目标允许所有配置包含依赖的场景：

```swift
.package(url: "https://github.com/cx-z/LLVMCoverageKit.git", exact: "<approved-version>")
```

Xcode 不能在单一 App Target 上按构建配置限制 Swift Package product 依赖。要求 Release 物理排除 SDK 时，使用配置隔离的依赖，例如 CocoaPods：

```ruby
pod 'CodeCoverageKit',
    :git => 'https://github.com/cx-z/LLVMCoverageKit.git',
    :tag => '<approved-version>',
    :configurations => ['Debug']
```

将示例版本与配置名替换为宿主批准的版本和内部测试配置。宿主负责 `:configurations` 边界；不要在要求 Release 无 SDK 时省略该限制。只链接 `CodeCoverageKit`，不直接依赖内部 `CodeCoverageRuntimeBridge`。

## 宿主接入步骤

1. 在宿主 App Target 的内部测试配置启用 LLVM coverage mapping，按 [Getting Started](Documentation/GettingStarted.md) 设置 `ENABLE_CODE_COVERAGE` 与 `CLANG_COVERAGE_MAPPING`。
2. 在已有 Debug 条件下调用 `CodeCoverage.start()` 一次，并提供控制台入口。
3. Archive 前执行 `coveragectl prepare`，通过宿主构建阶段把生成的 `CodeCoverageBuildMetadata.json` 注入 App Bundle。
4. 对同一个 Archive 执行 `coveragectl register`，确认注册与 GET 复核成功后再分发。导出 IPA 后按文档验证 metadata。
5. 安装已注册的 Coverage Debug 包，确认控制台的 Cycle / Build 身份，执行测试后主动上传。

宿主 API 示例：

```swift
#if INTERNAL_COVERAGE
import CodeCoverageKit

CodeCoverage.start()

if CodeCoverage.isAvailable {
    let console = CodeCoverage.makeConsoleViewController()
    navigationController?.pushViewController(console, animated: true)
}
#endif
```

`INTERNAL_COVERAGE` 由宿主定义，用于授权的内部测试配置。自定义 UI 可调用 `CodeCoverage.snapshot(completion:)` 与 `CodeCoverage.uploadPending(completion:)`；不直接操作内部 collector、store、上传客户端或 LLVM bridge。

## 采集、上传与服务端分析

- `start()` 启动本地采集，后台切换再次快照，重启恢复持久化记录。生命周期采集不联网，覆盖安装保留待上传数据。
- `uploadPending` 或控制台上传先产生新快照，再串行发送待确认对象。所有 Run 请求使用 multipart gzip；压缩失败保留 raw 数据并停止批次，不回退到未压缩传输。
- 单一 SDK 依赖内置固定版本 LLVM 合并引擎，由 `CodeCoverage.start()` 启用，无需第二个 Pod、product、import 或宿主引擎配置。
- 同 Build 的跨启动离线合并必须满足格式、预算与收益检查，否则上传原始 raw 对象。同启动 latest-only 替代保持关闭；有效未确认 raw 输入仍保留上传资格。
- 接收凭据通过严格校验并持久化后才确认来源送达；保留原始本地材料。预算、回退与设备验证边界见 [Offline Profile Merge](Documentation/OfflineProfileMerge.md)。
- SDK 不跨 Build 合并 profile。服务端对各 Build 独立分析，并按源码与映射证据处理历史覆盖继承。

metadata 中只包含受限 Run token，用于 probe 与 Run 上传，不是 packaging 或 operator 凭证。SDK 不展示 Token；它仍可从内部 IPA 中提取，因此 Coverage 测试包应保持内部使用。

## 构建与支持边界

- SwiftPM Debug 在 `CODE_COVERAGE_KIT_ENABLED` 下编译实现；Release 源码表面为空。要求物理排除时仍需配置隔离并检查最终 App。
- CocoaPods 使用同一实现，只在宿主声明的配置中编译。
- 普通 Debug 与 Release 不注入动态 metadata 或受限 Token；Release 不包含 Debug 入口或可调用的 SDK facade。
- SDK 不替宿主启用 coverage mapping、注入 metadata、签名、注册 Build 或分发 IPA。
- 用户可配置的服务地址只接受 private / link-local IPv4 或 `.local` 根地址；SDK 不自动上传。
- 本仓库不提供 Objective-C 宿主 API、示例 App、服务端、ProjectRegistry 或二进制发行包。源码依赖需固定审核通过的版本或提交。

## 接入完成检查

- 测试包包含正确的 Build metadata，控制台显示预期的 Cycle / Build。
- 启动和后台切换增加本地 pending，不增加服务端 Run 数。
- 重启与覆盖安装保留待上传记录，健康检查和无业务数据 probe 可用。
- 一次主动上传得到有效接收凭据，服务端生成对应的成功分析结果。
- 普通 Debug / Release 不含动态 metadata 或受限 Token，Release 满足宿主的依赖隔离要求。

## 文档与开发

| 目标 | 文档 |
| --- | --- |
| 完整接入步骤 | [Getting Started](Documentation/GettingStarted.md) |
| 构建身份与 metadata | [Build and Metadata](Documentation/BuildAndMetadata.md) |
| 服务地址与快照上传 | [Configuration](Documentation/Configuration.md)、[Runtime Behavior](Documentation/RuntimeBehavior.md) |
| 离线合并与回退 | [Offline Profile Merge](Documentation/OfflineProfileMerge.md) |
| 问题定位与维护 | [Troubleshooting](Documentation/Troubleshooting.md)、[Maintainer Guide](Documentation/MaintainerGuide.md) |
| 协作与版本变化 | [Contributing](CONTRIBUTING.md)、[Changelog](CHANGELOG.md) |

仓库包含 `Package.swift`、Swift runtime、内部 Objective-C / Clang bridge，以及不依赖宿主 App 的测试。使用所选 Xcode，在本仓库根目录执行：

```bash
xcrun swift test --enable-code-coverage
xcrun swift build -c release
xcodebuild -scheme CodeCoverageKit \
    -destination 'generic/platform=iOS Simulator' build
```

需要固定 Xcode 时，对上述命令设置 `DEVELOPER_DIR=/path/to/Xcode.app/Contents/Developer`。自动化编译不代替真机生命周期、权限、弱网、资源预算和突然重启验证。

## 许可

[Apache License 2.0](LICENSE)。
