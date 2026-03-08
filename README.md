# AAA（Anime Auto Arrange）

[English version](README.en.md)

**AAA** 是一个用 Zig 编写的命令行工具，用来自动整理动漫/番剧文件，让你的媒体库更整洁、命名更规范。

主要功能：

- 从文件名或文件夹名解析番剧名称、季与集数
- 调用 Bangumi（bgm.tv）API 获取条目与剧集信息，自动补全元数据
- 匹配本地视频与字幕文件，生成统一的标准命名
- 在目标目录以**硬链接**生成整理后的目录结构（不复制文件、节省空间）
- 可选：在识别不确定时调用 OpenRouter（LLM）做辅助提示和校验
- 自动保护输入/输出目录，避免相同路径或互相嵌套时误删源数据

> 该项目已迁移到 Zig（推荐 Zig 0.15.2）。另有旧的 Nim 实现保存在 `nim` 分支。

---

## 要求

- Zig 0.15.2（或兼容版本）
- Windows / macOS / Linux（已在多平台测试）
- 网络访问：需要访问 `https://api.bgm.tv`
-（可选）OpenRouter API Key（用于启用 LLM 辅助）

---

## 获取与构建

- 下载：从 Releases 页面获取对应平台的二进制文件，放到可执行路径或当前目录。
- 源码构建：

```powershell
zig build
```

构建产物（Windows 示例）：`zig-out/bin/aaa.exe`

---

## 使用方法

程序启动时默认读取当前目录下的 config.toml。也可以显式指定一个配置文件路径。

1. 直接运行当前目录下的 config.toml：

```powershell
.\zig-out\bin\aaa.exe
```

2. 指定配置文件路径：

```powershell
.\zig-out\bin\aaa.exe --config .\config.toml
```

3. 通过 Zig 直接运行并指定配置文件：

```powershell
zig build run -- --config .\config.toml
```

也支持把配置文件路径作为唯一的位置参数传入：

```powershell
.\zig-out\bin\aaa.exe .\config.toml
```

### 配置项

主要配置以 [config.toml](config.toml) 为准：

- `[paths]`：输入目录与输出目录
- `[runtime]`：缓存目录与日志目录
- `[options]`：是否使用中文名、是否写调试日志
- `[filter]`：自定义清洗规则
- `[specials]`：统一管理“要一并处理的子文件夹名”
- `[llm]`：OpenRouter 地址、模型、提示词模板
- `[bangumi]`：Bangumi 请求头等网络配置

说明：`[paths]` 和 `[runtime]` 里的相对路径都会相对“配置文件所在目录”解析，不再依赖程序启动时的工作目录。

### 运行产物

- 输出目录会在 `[paths].anime` 下生成整理后的番剧目录结构
- 缓存文件会写到 `[runtime].cache_dir/cache.yaml`
- 当 `[options].debug = true` 时，运行日志会写到 `[runtime].log_dir/run_<timestamp>.log`

### 输入约定

- 输入根目录下的一级子目录会被视为待处理的番剧目录
- 这个项目默认假设用户已经有相对合理的目录结构，例如 `主目录/番剧名/视频文件`
- 对番剧目录里的零碎子文件夹，默认不会整体搬运；只有 `[specials].folders` 中命中的子文件夹才会额外参与处理

---

## 示例

Windows：

```powershell
# 使用当前目录 config.toml
.\aaa.exe

# 指定另一个配置文件
.\aaa.exe --config D:\configs\aaa.toml
```

Linux/macOS：

```bash
./aaa
./aaa --config ./config.toml
```

示例输入目录结构：

```
input_dir/
    AnimeA/
        S01E01.mkv
        S01E02.mkv
    AnimeB.S02/
        AnimeB - 01.mkv
        AnimeB - 02.mkv
```

> 注意：程序使用**硬链接**生成输出文件，所以输入与输出需要位于同一文件系统。

> 注意：`[specials].folders` 只决定“哪些子文件夹要一并处理”；它不是一个通用白名单，程序仍会只对其中看起来像特典/SP 的文件做额外重命名。

---

## LLM（可选）

当自动解析结果不确定或需要人工风格判断时，程序可以调用 OpenRouter 提供的 Chat Completions 接口做辅助。启用方法：在运行前设置环境变量 `OPENROUTER_API_KEY`。

```powershell
$env:OPENROUTER_API_KEY = "你的 key"
```

> LLM 调用是可选且可能产生外部请求费用，默认不启用。

---

