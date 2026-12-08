<div align="center">

<img src="main/Resources/LocalSendEC-1024.png" alt="LocalSend EC" width="88">

# LocalSend EC

适用于 OS X El Capitan 的原生 LocalSend 移植

[![Release](https://img.shields.io/github/v/release/SalinX/LocalSend-EC?label=release)](https://github.com/SalinX/LocalSend-EC/releases/latest)
[![License](https://img.shields.io/github/license/SalinX/LocalSend-EC)](LICENSE)

[English](README.md) · **简体中文**

</div>

<p align="center">
  <picture>
    <source srcset="screenshots/screenshot-zh.png">
    <img src="screenshots/screenshot-zh.png" alt="LocalSend-EC Screenshot">
  </picture>
</p>


## 说明

- 基于 Objective-C 和 AppKit 实现。
- 试着尽可能实现所有功能，但不完全保证。
- 在 OS X 10.11.6 和 Xcode 8.2.1 环境下开发和测试。
- 本项目包含 AI 生成的代码，最终产物经过人工测试。
- 本 README **没有**使用 AI 生成。

> 作为 LocalSend 重度用户，为了能让自己的老 MacBook 也能使用，最终制作了本项目。  
> 我每天都会用 LocalSend 传输大量文件，~~要是这个项目做的很差我自己也会受不了的 lol~~


## 开发

### 通常情况下

```sh
git clone https://github.com/SalinX/LocalSend-EC.git
cd LocalSend-EC
```

使用 Xcode 打开 `LocalSendOSX.xcodeproj`，选择 `LocalSend` 方案构建。

在源码根目录运行

```sh
bash scripts/package-osx.sh
```

来生成发布 ZIP。

### 修改 WebRTC 辅助程序

在支持 Go 1.26.1 的平台上进行修改。
源码位于 `WebRTC/`，在该目录运行 `go test ./...`。
如果修改了主程序与辅助程序之间的命令或事件，还需要检查 `main/LSWebRTCBridge.m` 及其调用处。

若要重新生成二进制文件，目前仅在 Windows x64 上完成了构建，在其他平台构建需要进行构建脚本的移植。

准备好 Go 1.26.1, Powershell 7 和 Git。

在源码根目录运行

```powershell
pwsh -NoProfile -File WebRTC/build-elcapitan.ps1 -GoRoot 'path\to\go1.26.1'
```

之后在 Mac 上重新构建并测试 WebRTC 功能。


## 鸣谢

- 上游项目: [LocalSend](https://github.com/localsend/localsend)
- Socket 库: [CocoaAsyncSocket](https://github.com/robbiehanson/CocoaAsyncSocket)

## 许可证

Apache License 2.0\
详见 [LICENSE](LICENSE) 和 [NOTICE](NOTICE)。