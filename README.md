# White Knuckle（白色关节）简体中文汉化与一键控制中心

> **快速下载（推荐小白直接点这里）**：前往 [Releases 最新发行版页面](https://github.com/COCMOD104/WhiteKnuckle-CN/releases/latest) 下载汉化控制中心 ZIP 包（不到 1 MB），解压到任意文件夹后双击 **`打开汉化控制中心.bat`** 即可。

**v1.0.28 支持一键更新汉化和 Simple Multi Player 1.8.9。** 退出游戏，在新版控制中心点击 **一键更新汉化和联机 Mod**，即可依次安装两项。只玩单机可点 **一键安装 / 更新汉化**。仅更新联机可点 **安装 / 更新联机 Mod**。联机包从 [Thunderstore](https://thunderstore.io/c/white-knuckle/p/WK_Simple_Multi/Simple_Multi_Player/) 下载，离线安装只包含汉化。详见[更新日志](CHANGELOG.md)。

## 叠甲声明

- **纯 AI 生成**：本项目的全部 C# 插件代码、更新脚本及简体中文翻译词库均由纯 AI 独立生成，未经系统性人工全量校译，偶尔可能出现机械翻译脱离画面的直译，欢迎自行在控制中心改词润色。
- **自用和与朋友使用**：本仓库仅用于个人日常游玩及与朋友联机时的一键同步更新，并非面向大众长期维护的正式发行项目。
- **作者不懂代码**：仓库创建者本人不具备编程、模组开发背景，无法处理底层代码定制或复杂技术排错。
- **使用风险说明**：本工具不会修改游戏原始资产文件。如因游戏后续版本更新导致失效或异常，可在控制中心使用「仅卸载汉化」或「移除本工具及 BepInEx」（均会先移入游戏目录下的 `_WhiteKnuckleCN_Backup` 备份目录，便于恢复），请自行评估风险后使用。

---

## 联机 Mod 兼容说明

游戏 0.71e 和 Simple Multi Player 1.8.9 已完成安装、升级和离线文本检查，尚未实测双人联机。之前玩家在 v1.0.25 汉化搭配联机 Mod 1.8.8 时联机成功。

- **控制中心提供的联机 Mod** 为 **Simple Multi Player**（作者 Shen-X-L / WK_Simple_Multi）。控制中心从本项目的 GitHub 仓库读取已核对的联机版本，无法连接时使用本次已获取的版本或内置的 1.8.9。更改汉化仓库不会更改联机来源。
  - Thunderstore 主页：https://thunderstore.io/c/white-knuckle/p/WK_Simple_Multi/Simple_Multi_Player/
  - GitHub 开源仓库：https://github.com/Shen-X-L/WKMultiMod

> **以下内容均为 AI 生成，请自行判断合理性：**

### 专项兼容设计
1. **同框架兼容**：同属 `BepInEx 5` 插件生态，避免 MelonLoader 汉化与 BepInEx 联机双加载器混装引发冲突。
2. **隔离游戏底层逻辑 Key**：不篡改内存中区域名（`regionName` / `subregionName`）与模式名（`gamemodeName`），避免影响联机地图/模式同步及跨大区过渡楼层生成。
3. **保护联机界面触发词**：保留联机 Mod 内部用于生成「创建大厅」按钮与刷新房间名的触发词（`Play`、`Fetching...`、`Loading Name...`），此前实测 `0.70k` + `Simple Multi Player 1.8.8` 大厅列表与开房按钮工作正常。
4. **保护控制台指令输入**：自动跳过所有可编辑输入框组件，按 `~` 输入 `host`、`join`、`invite`、`leave`、`playermodel slugcat` 等联机命令不会被误翻。
5. **联机 UI 同步汉化 + 中文聊天气泡防方块**：补齐联机界面英文按钮与进房提示；联机 Mod 的 `talk` / `subtitletalk` 发送中文时直接共享本插件的 Unity 6 动态中文字体回退，不再显示方块字。

### 联机注意事项
- 房主与队友的**游戏版本**及 **`Simple Multi Player` 版本**必须一致；**是否安装本汉化插件互不影响**（一方装汉化、一方玩英文原版也可正常联机）。
- 若之前装过 MelonLoader 版汉化（目录存在 `version.dll` / `MelonLoader`）或 `XUnity.AutoTranslator`，请先在控制中心点一次「清理冲突文件」。

---

## 使用方式

> **使用 v1.0.27 或更早的控制中心？** 请先关闭旧控制中心，再下载并解压[最新完整 ZIP](https://github.com/COCMOD104/WhiteKnuckle-CN/releases/latest) 到新文件夹。旧版的联机按钮仍指向旧包，仅更新汉化不会升级控制中心。

无需安装 Node.js 或 Python，纯 Windows 自带 PowerShell 运行：

1. 双击 **`打开汉化控制中心.bat`**，在浏览器打开纯白极简控制面板：
   - 自动检测 Steam 里的 `White Knuckle` 安装目录与游戏运行状态；
   - 一键检查并在线更新汉化（内置国内镜像与 GitHub 回退、先全量暂存校验 SHA-256 与大小后再替换，失败自动回滚）；
   - 单独安装联机 Mod，或与汉化一起更新。控制中心核对联机包大小、SHA-256、版本和必需 DLL，安装后逐个校验文件。两项分别安装，若汉化成功但联机下载失败，只需重试联机按钮。
   - 清理冲突文件与卸载均改为移入 `_WhiteKnuckleCN_Backup` 可恢复备份目录，不误删玩家 `Mods`、`UserData` 及其他第三方 BepInEx 插件；
   - 内置快捷词库搜索与多行改词（仅修改已安装词库，保存后重启游戏生效；注意下次在线更新会覆盖官方词库）。
2. 懒得开网页的话，直接双击 **`一键更新汉化.bat`**，在命令行自动拉取、校验并安装最新汉化。

### 可选设置
- **更换字体（可选）**：默认调用 Windows 系统等线体（`Deng.ttf`）；如需更换像素字体或其他字体，将任意 `.ttf` 改名为 `font.ttf` 放入 `游戏目录\BepInEx\plugins\WhiteKnuckleCN\` 即可。

- **更新日志**：完整历史版本更新记录见 [CHANGELOG.md](CHANGELOG.md)（汉化控制中心网页内也可直接查看）。

---

## 维护者发版说明

修改词库或重新编译 `WhiteKnuckleCN.dll` 后，在仓库目录执行：

```powershell
.\发布新版本.ps1 -Version "1.0.x" -Note @("更新说明1", "更新说明2")
git add -A
git commit -m "v1.0.x"
git push
```

朋友双击控制中心「检查更新」或 `一键更新汉化.bat` 即可自动拉取同步。
