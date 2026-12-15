# 随声（SuiSheng）v0.3.0

常驻后台的 macOS 原生语音输入法。切到「随声」输入法即开麦待命，开口自动定位眼前窗口输入框并实时写入，回车发送；切到任何其他输入法或锁屏/休眠时自动关麦。

## 编译与安装

```bash
# 1. 编译生成 build/SuiSheng.app
./scripts/build.sh

# 2. 运行内置自检
./build/SuiSheng.app/Contents/MacOS/SuiSheng --self-test

# 3. 安装到 ~/Library/Input Methods 并启动
./scripts/install.sh
```

## 豆包语音 2.0 密钥配置

只需填写新版单密钥 **`DOUBAO_API_KEY`**（读取优先级：**设置窗口** > `~/Library/Application Support/SuiSheng/suisheng.env` > **进程环境变量**）：

```env
DOUBAO_API_KEY=
```

## 权限与快捷键

- **麦克风**：用于收音（开启系统原生回声消除与近场降噪；切去其他输入法或锁屏时自动关麦）
- **随声输入法**：在系统设置中启用，用于将识别文字直接写入任意输入框
- **辅助功能**（可选）：用于自动定位当前/最上层可见窗口的输入框，无需手动点击
- **全局快捷键**：`⌥ Space` 暂停 / 恢复聆听
