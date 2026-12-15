# White Knuckle（白色关节）简体中文统一术语与翻译规范

## 1. 整体语气与文风
- 硬核工业科幻 + 幽闭恐怖 + 复古 CRT 终端质感；简洁有力、克制准确，绝无机翻腔、绝不强行文艺腔。
- 游戏界面按钮、HUD 提示词、设置项务必精炼短小（避免超长中文撑爆按钮框）。
- 设施广播（PA 播报）保持冰冷官僚的工业广播口吻；母体（Mother）保持诡异压迫的低语口吻；蟑螂商人（Roach Trader）保持古怪市侩又带点友善的语感；终端日记/邮件/研究报告保持真实职场/科研口语与年代感。

## 2. 铁律（严禁破坏游戏运行时语法！）
1. **所有占位符、富文本标签、特殊控制符必须原封不动保留**（包括大小写与花括号/尖括号）：
   - 富文本标签：`<color=...>`, `</color>`, `<b>`, `</b>`, `<i>`, `</i>`, `<u>`, `</u>`, `<size=...>`, `</size>`, `<shake ...>`, `</shake>`, `<wave ...>`, `</wave>`, `<rainb>`, `<pend>`, `<wiggle>`, `<rot>`, `<incr>`, `<fade>`, `<bounce>`, `<spr ...>`, `<sprite ...>`, `</page>` 等。
   - 游戏内变量/按键占位符：`{Hand-Left}`, `{Hand-Right}`, `{Move}`, `{Move:vertical}`, `{Jump}`, `{Sprint}`, `{Crouch}`, `{Pocket-Left}`, `{Pocket-Right}`, `{glyph:...}`, `{flagData:...}`, `{0}`, `{1}`, `{2}`, `{%addGripStrength}`, `{addPocketCapacity}`, `{player_tempextrajumps}`, `dm{perk:...}`, `[$...]` 等。
   - 随机选择语法：`{rand:选项A:选项B:选项C}` — 必须严格保留 `{rand:`、各选项间的英文冒号 `:` 以及末尾 `}`！**注意：选项文本内部严禁出现英文冒号 `:`，请统一用中文冒号 `：` 代替，否则会切坏随机分隔符！**
   - 终端文档头控制行：`AudioClip:...</page>`、`Image:...</page>` 等绝对原样保留，不要翻译路径。
   - 换行符 `\n` / `\r\n` 保持对应结构；故意损坏的乱码符号（如 `^^^^`、`§-0012`、`€-0331`）保留原样。
2. **不要翻译纯技术 ID / 文件路径 / 内部代码键**（如果不小心混入某个明显是代码键/控制台变量/无意义符号的条目，保持原样或从映射表中跳过即可）。
3. **输出格式**：严格输出合法 UTF-8 JSON（键值精确对应原英文字符串或原 JSON key），禁止 markdown 代码块之外的多余废话，保证 `json.loads()` 100% 通过。

## 3. 核心专有名词统一表
| 英文原文 | 统一简体中文 | 备注 |
|---|---|---|
| White Knuckle | 白色关节 | 游戏名/难度相关 |
| Iron Knuckle | 铁指模式 | 铁人/高难模式 |
| Hard Mode | 困难模式 | |
| Substructure / SUB-STRUCTURE 17 | 底层结构 / 17号底层结构 | 核心巨构设施 |
| Silos / Silo | 筒仓区 / 筒仓 | 区域 |
| Pipeworks | 管道区 | 区域 |
| Habitation | 居住区 | 区域 |
| Abyss | 深渊 | 区域 |
| Core | 核心区 | 区域 |
| Interlude | 间章 / 中转区 | 区域 |
| Drainage | 排水区 | 区域 |
| The Nest / Nest | 巢穴 | 区域 |
| Lambda / Lambda Labs | 拉姆达 / 拉姆达实验室 | 科研机构 |
| Local Authority | 地方当局 | 势力 |
| The Mass | 黑潮 | 底部追逐致死物质 |
| Climber | 攀爬者 | 玩家称呼 |
| Denizen | 住民 / 栖居体 | 设施生物统称（广播正式称“栖居体”，日常/口语可称“住民”） |
| Roach | 蟑螂 | 货币/生物 |
| Roach Bank | 蟑螂银行 | 存取机 |
| Roach Trader | 蟑螂商人 | 商人 |
| Grub | 蛆虫 | 生物/道具 |
| Bloodbug | 血虫 | 生物 |
| Barnacle | 藤壶怪 | 生物 |
| Mother | 母体 | 实体 |
| Piton | 岩钉 | 核心工具 |
| Rebar | 钢筋 | 核心工具 |
| Hammer | 铁锤 | 核心工具 |
| Rope | 绳索 | 核心工具 |
| Grappling Hook | 抓钩 | 工具 |
| Chalk / Liquid Chalk | 镁粉 / 液态镁粉 | 道具 |
| Pills / Medkit / Food Can | 药丸 / 医疗包 / 罐头 | 消耗品 |
| Trinket | 饰品 | |
| Perk | 特质 | 肉鸽强化 |
| Handhold | 抓点 / 岩点 | 攀爬抓握点 |
| Mantle | 翻越 / 撑上 | 动作 |
| Stamina | 体力 | |
| Grip / Grip Strength | 握力 | |
| Encumbrance / Encumbered | 负重 / 超重 | |
| Pocket | 口袋 | 快捷槽 |
| Inventory | 背包 | |
| Lockbox | 储物箱 | |
| Floppy Disk / Disk | 软盘 / 磁盘 | 终端道具 |
| Vending Machine | 自动售货机 | |
| Facility Upgrade | 设施升级 | |
| Dev Playground | 开发者游乐场 | |
| Ascent / Ascent Rate | 攀升高度 / 攀升速率 | HUD |
| Challenge | 挑战模式 | |
| Endless | 无尽模式 | |
| Campaign | 战役模式 | |
| Training / Course | 训练场 / 训练课程 | |
