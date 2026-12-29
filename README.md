# AAA（Anime Auto Arrange）

[English version](README.en.md)

**AAA** 根据 Bangumi 条目整理番剧、剧集和字幕。可以在本机网页逐项核对、手动改集号，再勾选要整理的文件，也可以用命令行批量处理。

[下载最新正式版](https://github.com/uuzp/AAA/releases/latest) · [网页控制台](#网页控制台) · [命令行预览](#预览纠错和缺集检测)

**Windows 快速开始**　解压整个 ZIP 到可写目录，双击 `启动控制台.cmd`，在浏览器打开 [127.0.0.1:8788](http://127.0.0.1:8788/)。首次使用可先试示例库。点击「目录设置」后再选择实际的输入和输出目录。已有配置和缓存请保留。

主要功能：

- 从文件名或文件夹名解析番剧名称、季与集数
- 调用 Bangumi（bgm.tv）API 获取条目与剧集信息，自动补全元数据
- 匹配本地视频与字幕文件，生成统一的标准命名
- 在目标目录以**硬链接**生成整理后的目录结构（同卷节省空间；不支持时可回退复制）
- 可选：在识别不确定时调用 OpenRouter（LLM）做辅助提示和校验
- 自动保护输入/输出目录，避免相同路径或互相嵌套时误删源数据

> 该项目已迁移到 Zig（推荐 Zig 0.17.1）。另有旧的 Nim 实现保存在 `nim` 分支。

---

## 要求

- 使用下载包无需安装 Zig 或 Node.js。源码构建使用 Zig 0.17.1
- Windows / macOS / Linux
- 在线匹配访问 `https://api.bgm.tv`。离线整理需要已有的剧集缓存
- （可选）OpenRouter API Key（用于启用 LLM 辅助）

---

## 获取与构建

- 下载 [Releases](https://github.com/uuzp/AAA/releases/latest) 中对应平台的包。Windows x64 用 ZIP，Linux x64 和 Apple 芯片 Mac 用 tar.gz。可以用 `SHA256SUMS.txt` 校验压缩包。
- 在解压目录运行 `.\aaa.exe --version`（Linux/macOS 用 `./aaa --version`）核对版本。Linux/macOS 运行 `./aaa --web` 启动网页。下方命令中的 `.\zig-out\bin\aaa.exe` 是源码构建路径，下载包直接用 `.\aaa.exe`。
- 源码构建：

```powershell
zig build
zig build test
zig build test -Doptimize=small
```

构建产物（Windows 示例）：`zig-out/bin/aaa.exe`

---

## 网页控制台

Windows 在项目目录双击 [启动控制台.cmd](启动控制台.cmd)，或在终端运行：

```powershell
.\zig-out\bin\aaa.exe --web
# 也可以换端口并指定配置文件
.\zig-out\bin\aaa.exe --web --port 9090 -c D:/configs/aaa.toml
```

在同一台电脑的浏览器打开 [http://127.0.0.1:8788/](http://127.0.0.1:8788/)。自定义端口时替换网址中的端口。仅监听本机，页面和服务器都内置于 AAA，无需 Node.js。保留终端，按 Ctrl+C 停止。也可使用 `zig build run -- --web`。

1. 默认读启动目录下的配置。未设置有效目录时会显示标注为「示例库」的演示，模拟整理不会改动磁盘。在「目录设置」里填写或浏览本地输入与输出位置。目录和语言等偏好按启动配置保存在当前浏览器，不会修改原 TOML。
2. 扫描后在左侧切换番剧，右侧核对番名、缺集和目标文件名。选择「更换条目」可按名称或 Bangumi ID 查询；用集号下拉框纠正视频、字幕。手动修改后会重新生成预览。要保留纠错记录请用「导出规则」下载 JSON，下次可从扫描菜单导入。
3. 勾选文件，选择「当前番剧」或「全部番剧」范围，确认列表后写入。批量范围包含其他已匹配番剧的勾选项，不受左侧搜索框或文件类型筛选影响。已存在、冲突的目标不会覆盖。一次预览只能确认一次；其他窗口重新扫描、源文件变化后需重新预览。
4. 在线扫描与封面、搜索使用 Bangumi。网页默认不使用 OpenRouter，只有在配置密钥并在当前页面主动勾选后才启用，刷新后需重新勾选。`--web --offline` 将整个服务限制在离线模式，不加载远程封面。目录不同于启动配置时使用独立缓存。操作记录只保存在当前浏览器，最多 60 条。

## 使用方法

**从 v0.1.0 升级**　旧命令 `aaa 输入目录 输出目录 1 debug` 需要改用配置文件。将两个目录分别填入 `[paths]` 下的 `base` 和 `anime`，在 `[options]` 下设置 `use_cn = true` 和 `debug = true`。原来使用 `0` 时填 `use_cn = false`，无需日志时保留 `debug = false`。用 `aaa -n -c config.toml` 核对路径。新版唯一的位置参数是配置文件名。

首次使用请将 [config.example.toml](config.example.toml) 复制为 `config.toml`（已有配置请保留），修改输入和输出目录。程序默认读取当前工作目录下的配置，也可以显式指定文件路径。Windows 路径可写成 `base = 'D:\Anime'`、`base = "D:/Anime"` 或 `base = "D:\\Anime"`。双引号内不要直接写单反斜杠。路径为空、重复或含非法转义时会报错。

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

### 预览、纠错和缺集检测

```powershell
# 首先检查每个源文件对应的目标路径、已有文件和本轮重名
.\zig-out\bin\aaa.exe --dry-run

# 自动生成纠错模板，同时预览。只新建指定的 JSON，不写媒体或缓存
.\zig-out\bin\aaa.exe --export-overrides .\overrides.json

# 修改模板中识别错误的条目和集号，再预览
.\zig-out\bin\aaa.exe -n --overrides .\overrides.json

# 若本机已有缓存，也可以完全离线核对
.\zig-out\bin\aaa.exe --offline -n --overrides .\overrides.json

# 核对无误后去掉 -n，正式整理
.\zig-out\bin\aaa.exe --overrides .\overrides.json
```

- `--dry-run`（也可用 `--preview` 或 `-n`）不创建目录、链接或副本，不更新缓存或写日志。仍可能查询 Bangumi，以及已启用的 OpenRouter。正式运行会重新扫描，已有目标始终跳过，预览不保证写入权限或剩余空间。
- `--export-overrides 新文件.json` 自动启用预览，把已识别的条目 ID、已匹配的正片与特典集号写成可编辑模板。不会覆盖已有文件，父目录须已存在。未识别的条目和未匹配的文件不会自动填写。模板可只保留需要纠正的部分；删除不再存在的路径，否则会报错。模板只记录匹配关系，不是已执行的操作清单。
- `--offline` 不连接 Bangumi 或 OpenRouter，使用本地正片缓存（即使超过一小时），不更新缓存。自动识别没有缓存时跳过，缺少元数据的手动指定会报错。特典元数据未缓存，离线时不处理配置的特典目录。单独使用 `--offline` 仍会整理文件；只想查看时请加 `-n`。
- 也可复制 [overrides.example.json](overrides.example.json) 为 `overrides.json` 后修改。只有传入 `--overrides` 才应用；命令行路径相对当前工作目录。键按预览原样填写，区分大小写，Windows 路径分隔符可写成 `/`。独立目录用 `Demo`，季目录用 `Demo/S02`，同目录多季拆分用 `Demo::S2`。
- `subject_id` 是 Bangumi 动画条目 ID，优先于自动识别。`episodes` 的键是相对当前处理目录的文件路径，值为 Bangumi 集号（可以是小数）；视频和字幕分别指定。示例把 Demo 指定为《葬送的芙莉莲》，把标成第 2 集的视频和对应字幕指定为第 3 集。两类规则可单独使用。
- 手动集号优先匹配。条目或路径不存在、集号不在列表内、同一处理目录内两个手动视频抢同一集等情况会报错。正式整理先检查整批规则、源文件和目标路径，再开始写入，避免后面有错误却先整理了一半。已有目标和本轮重名目标会跳过；执行期间出现磁盘故障等错误时，不会自动回滚已写入的文件。移除规则也不会删除已有文件。
- 按 Bangumi 条目 ID 汇总正片列表（查询失败时用缓存），同一部番分散在多个目录时，共享本轮剧集清单，各自匹配后只报告所有目录都缺少的视频集号。手工优先级在各处理目录内生效。跨目录遇到同一目标时按条目键顺序保留首个，请先预览冲突。只有字幕也算缺集；特典不计入。尚未播出但已收录的集数也可能列出。没有剧集信息时记为未核对。

### 番名、季度和多版本匹配

- 标题清洗支持常见字幕组括号、点号、下划线、画质与编码标签。可识别 `S02`、`2nd Season`、`第二季`、`第２期` 等标记。目录名中的 `01-12` 不会被当成季号。
- 季目录、电影/剧场版和 OVA/OAD 子目录分别查询；父目录散放的视频和字幕仍单独处理。显式列入 `[specials].folders` 的目录沿用特典流程。正片中混放的 NCOP、NCED、预告、SP 等保留原名，不占用正片集号。
- 搜索会比较中文名、原名和可用别名。指定季度或片种时，只接受符合条件的结果。未找到时可用基础标题再查一次，仍按原条件筛选；无法确认时不再直接选第一条。
- 集号识别支持 `[03v2]`、`S02E03`、`第03话` 与小数集。Bangumi 的季内编号 `ep` 可以对应不同的总集号 `sort`，例如 S02E01 → E29。输出、缺集检查和手动纠错都用 `sort`。没有明确对应时，只在完整、连续且数量相符的整季推算编号偏移；区间合集、冲突数字和孤立越界集号保留原名。
- 无集号字幕只跟随能唯一确定的同名视频。同集有多个版本时，优先选择与字幕名称最匹配的版本；没有足够证据区分的字幕和其他版本保留原名。可在纠错文件里显式指定要采用的视频和字幕。

已有缓存想重新识别时，先运行：

```powershell
.\zig-out\bin\aaa.exe --rematch --dry-run
```

`--rematch` 绕过已有的自动条目映射，重新联网搜索并尝试刷新剧集。它与 `--offline` 互斥，仍尊重手动指定。预览不修改缓存；确认后去掉 `--dry-run` 再整理。重新匹配未命中时跳过该条目，不清除原映射。旧输出不会自动删除。

### 配置项

参见[配置示例](config.example.toml)：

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
- 缓存文件会写到 `[runtime].cache_dir/cache.json`
- 如果扫描或预览期间其他进程更新了缓存，确认时会提示并保留较新的缓存。已完成的媒体操作不受影响。
- 当 `[options].debug = true` 时，运行日志会写到 `[runtime].log_dir/run_<timestamp>.log`

### 输入约定

- 输入根目录下的一级子目录会被视为待处理的番剧目录
- 这个项目默认假设用户已经有相对合理的目录结构，例如 `主目录/番剧名/视频文件`
- 递归查找视频与字幕，保留字幕等子目录层级。已配置的特典目录不参与正片集号匹配，只有符合 SP 命名规则的文件才尝试按特典改名。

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

### 重复运行与数据保护

- 输入和输出目录不能相同或互相嵌套。推荐放在同一文件系统；跨卷或不支持硬链接时将尝试复制并提示，可能占用额外空间。
- 直接按最终名称创建文件。已有同名文件会保留并记录为跳过；不清空输出目录，也不会主动清理旧命名或已移除的剧集。硬链接与源文件共享内容，修改其内容会影响源文件。
- 未识别的文件保留原名。正片文件路径和语言选项未变、且文件全部匹配时，会复用最近一小时的剧集信息。新增文件会触发刷新；网络失败时仍会尝试读取旧剧集信息。
- 切换输入目录后，不再套用缓存中已知属于其他目录的自动条目映射。按 ID 存储的剧集信息仍可供手动指定使用。
- JSON 不存在时可导入同目录旧版 `cache.yaml`；无效或超出支持版本的 JSON 会停止处理，不会用空缓存覆盖。

---

## LLM（可选）

当自动解析结果不确定或需要人工风格判断时，程序可以调用 OpenRouter 提供的 Chat Completions 接口做辅助。启用方法：在运行前设置环境变量 `OPENROUTER_API_KEY`。

```powershell
$env:OPENROUTER_API_KEY = "你的 key"
```

> LLM 调用是可选且可能产生外部请求费用，默认不启用。

---

