# AECVoiceProcessingDemo

最小 UIKit Demo，用于对比 `VoiceProcessingIO` 与 `RemoteIO` 在外放听感上的差异（重点观察音量/动态处理变化）。

## 运行

1. 用 Xcode 打开 `AECVoiceProcessingDemo.xcodeproj`
2. 选择真机（建议 iPhone）或模拟器运行
3. 首次点击 `Start` 时允许麦克风权限
4. 听 440Hz 连续正弦波

## 页面开关

- `AudioUnit` 开关：
  - `On` = `VoiceProcessingIO`
  - `Off` = `RemoteIO`
  - 仅在 `Start` 前可切换；`Start` 后会禁用，`Stop` 后恢复可切换
- `Output` 开关：
  - `On` = `Speaker`（外放）
  - `Off` = `Receiver`（听筒）
  - `Start` 后可实时切换，不重启 AudioEngine
- `Mic` 开关：
  - `On` = 启用麦克风采集（input bus 1 + input callback）
  - `Off` = 启动时硬关闭麦克风采集
  - 仅在 `Start` 前可切换；`Start` 后会禁用，`Stop` 后恢复可切换
- `Source` 开关：
  - `Off` = 440Hz 正弦波
  - `On` = `bundle/news.wav`（构建时从当前工程目录 `news.wav` 复制到 app 包内；16-bit PCM wav 会转换为 Float32，必要时重采样）
  - 仅在 `Start` 前可切换；`Start` 后会禁用，`Stop` 后恢复可切换


## 观察点

- 控制台与页面日志都会打印：
  - `AVAudioSession.currentRoute.inputs/outputs`
  - 输出是否为 `builtInSpeaker`
  - 当前 `category/mode/options`
  - 当前 AudioUnit subtype

- 反复 `Start/Stop` 可验证资源释放与重启稳定性。
