import AppKit
import SwiftUI

enum WFColors {
    static let canvas = Color(nsColor: .windowBackgroundColor)
    static let content = Color(nsColor: .textBackgroundColor)
    static let secondarySurface = Color(nsColor: .controlBackgroundColor)
    static let text = Color(nsColor: .labelColor)
    static let secondaryText = Color(nsColor: .secondaryLabelColor)
    static let tertiaryText = Color(nsColor: .tertiaryLabelColor)
    /// 非本月日期（日历工作区与日期面板月历共用）：比 `tertiaryText` 浅一档，
    /// 亮色 ≈ #C0C4CB、暗色 ≈ #6B7078。自绘处（`AppKitMonthGridView`）手写了同样的值，
    /// 改色时两处一起改。
    static let nsOutOfMonthText = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.42, green: 0.44, blue: 0.48, alpha: 1)
            : NSColor(red: 0.753, green: 0.769, blue: 0.796, alpha: 1)
    }
    static let outOfMonthText = Color(nsColor: nsOutOfMonthText)
    static let border = Color(nsColor: .separatorColor).opacity(0.5)
    /// 滴答 2026-10 参考截图（Display P3 → sRGB）的全界面蓝：约 #6389F5。
    /// 之前是偏紫的 #5B5CEB；任务栏、日历、详情统一改成滴答蓝后，
    /// `priorityLow`（#5B8CFB）与强调色几乎同色，这是滴答本身的配色。
    /// 动态 NSColor 版本：AppKit 自绘（日期面板、日程行、确认条）直接复用，
    /// 不能再手写一份色值——旧版三处仍停留在紫蓝 #5B5CEB。
    static let nsAccent = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.561, green: 0.663, blue: 1, alpha: 1)
            : NSColor(red: 0.388, green: 0.537, blue: 0.961, alpha: 1)
    }
    static let accent = Color(nsColor: nsAccent)
    /// 强调色、危险色或深色底上的文字与图标。
    static let onAccent = Color.white
    /// Hover emphasis used for time fragments in Flutter's smart Quick Add.
    static let accentHover = themed(rgb(0x4D74E8), rgb(0xA2B7FF))
    static let selection = accent.opacity(0.10)
    /// 第二栏（导航）与第三栏（任务/笔记列表）的**非主题**选中行底色。滴答实测：
    /// 导航栏选中 `(241,241,241)`、任务行选中 `(242,242,242)`——同一档中性灰，取 `#F2F2F2`。
    ///
    /// 这两栏原来用 `selection`（accent 10% ≈ `(239,239,252)`），用户反馈"太显眼"，
    /// 要求照滴答改成灰。注意它比行分割线 `listRowSeparator`（`#F4F4F4`）只深 2 级
    /// ——滴答也是这样，靠"选中行不画分割线"才分得开（见 `ListRowDivider` 的调用点）。
    ///
    /// 其余地方（菜单、浮层候选、日历格）继续用 `selection`：那里是
    /// 中性表面上的强调色，不是列表选中。深色未实测，取 `menuSelected` 同族的灰。
    static let listSelection = themed(rgb(0xF2F2F2), rgb(0x363A42))
    /// 列表 / 看板 / 时间线统一的选中色解析：主题页面按主题取对应色相
    /// （见 `NativeBackgroundTheme.selectionFill`），非主题页面与弹层保持中性灰。
    static func listSelectionFill(theme: NativeBackgroundTheme, pageCanvasActive: Bool) -> Color {
        theme.isThemed && pageCanvasActive ? theme.selectionFill : listSelection
    }
    static let hover = Color.primary.opacity(0.04)
    /// 列表行"刚创建"的短暂标识底色（2 秒）。**不是选中色**：它只表示"这行是新的"，
    /// 不表示"这行正被打开"。取强调色最淡的一档，和中性灰的 `listSelection`
    /// 明显区分——否则新建行会被误读成已选中，而详情栏还停在上一条任务。
    static let listCreationHighlight = accentFaint
    /// 快速添加条未选中的底色（滴答/Flutter `tokens.canvas` = 0xFFF2F4F8）：
    /// 带一点蓝调的极浅灰，比中性的 hover 更接近滴答那条浅浅的输入位。
    /// 深色沿用 Flutter 暗色 canvas。主题页面的输入框底色见
    /// `NativeBackgroundTheme.inputFill`（每个主题一个色相）。
    static let quickAddIdleFill = themed(rgb(0xF2F4F8), rgb(0x1B1D22))
    /// 分段胶囊选中态滑块底色：浅色纯白微浮，深色提亮两档保证清晰层次。
    static let segmentedThumbFill = themed(rgb(0xFFFFFF), rgb(0x323640))
    /// 右栏配置卡片的底色（滴答 ≈ #F7F8FA，暗色 ≈ #2A2A2C）。
    static let panelFill = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.165, green: 0.165, blue: 0.173, alpha: 1)
            : NSColor(red: 0.969, green: 0.973, blue: 0.980, alpha: 1)
    })
    /// 看板页底板（四象限）：滴答参考图是灰底白卡，白卡才立得起来；
    /// 暗色比卡片再深一档。
    static let boardBackground = themed(rgb(0xF2F3F5), rgb(0x151619))
    /// Summary's primary action follows the blue action in the reference UI.
    static let summaryAction = themed(rgb(0x476CFF), rgb(0x6B8CFF))

    /// Flutter `WorkFollowTheme` 的浅/深两套值，按当前外观取其一。日历与四象限
    /// 的过期红、节假日绿、控件描边都要和原版逐值一致，语义色（systemRed 之类）
    /// 在两种外观下换的是另一组值，所以这几个角色照抄原版的两个取值。
    private static func themed(_ light: NSColor, _ dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
    private static func rgb(_ value: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(red: CGFloat((value >> 16) & 0xFF) / 255,
                green: CGFloat((value >> 8) & 0xFF) / 255,
                blue: CGFloat(value & 0xFF) / 255,
                alpha: alpha)
    }

    // MARK: 优先级旗子（2026-10-24 从滴答截图取色）
    //
    // 这四个是把任务列表、看板、详情、右键菜单、快速添加弹层统到一处之后的唯一色源。
    // 暗色只把亮度提一档，色相保持不变，避免夜里红旗变粉、蓝旗变紫。
    static let priorityHigh = themed(rgb(0xE04534), rgb(0xF1665A))
    static let priorityMedium = themed(rgb(0xFCB915), rgb(0xFFC94A))
    static let priorityLow = themed(rgb(0x5B8CFB), rgb(0x7BA3FC))
    static let priorityNone = themed(rgb(0xA0A0A0), rgb(0x8E8E93))

    /// 控件描边（工具条胶囊、象限卡、星期表头细线）。比 `border` 重一档。
    static let borderStrong = themed(rgb(0xD3D5DC), rgb(0x4A505B))
    /// 过期日期与高优先级。
    static let danger = themed(rgb(0xFF4D4F), rgb(0xFF6868))
    /// 中优先级。
    static let warning = themed(rgb(0xA15C08), rgb(0xF2B84B))
    /// 优先级旗（滴答实测色,2026-10 截图取色):高 #FF393C、中 #FF8D29、
    /// 低=accent(#6389F5,与 accent 浅色值一致故不另立)。旗子是图形不是
    /// 文字,用饱和图形色;danger/warning 是文字语义色,饱和度不同,不混用。
    static let flagHigh = themed(rgb(0xFF393C), rgb(0xFF5B5E))
    static let flagMedium = themed(rgb(0xFF8D29), rgb(0xFFA14D))
    /// 批量瓦片图标色（滴答实测,2026-10 截图取色):完成/复制文本蓝 #4672FB、
    /// 置顶黄 #FFCC00、关联主任务/转换笔记绿 #04CF9C、创建副本青 #08C4EF。
    /// 滴答每个动作一个色,扫一眼可分辨;删除用红。
    static let tileBlue = themed(rgb(0x4672FB), rgb(0x6B8CFF))
    static let tileYellow = themed(rgb(0xF5B800), rgb(0xFFCC2E))
    static let tileGreen = themed(rgb(0x04CF9C), rgb(0x2BDDB0))
    static let tileCyan = themed(rgb(0x08C4EF), rgb(0x35D2FF))
    /// 列表行之间的细分割线。滴答实测 `#F4F4F4`（浅色）；深色取菜单分组线
    /// `menuDivider` 的同族值（未实测，按同层级推断）。
    ///
    /// 它取代了原来两栏各写各的两种线：任务列用 `hover`（4% 墨 ≈ #F5F5F5，
    /// 与滴答实测值几乎相同），笔记列用系统 `Divider()`（深一档，明显更重）。
    static let listRowSeparator = themed(rgb(0xF4F4F4), rgb(0x3A3E47))
    /// 节假日名与完成态。
    static let success = themed(rgb(0x237A57), rgb(0x5BCE91))
    /// 法定休息日（「休」）与调休上班日（「班」）徽标的底色。
    ///
    /// 滴答 2026-10 截图实测（2× 图取色）：休 `(94,203,149)`、班 `(238,122,118)`。
    /// 两者与 `success` 不同值——`success` 是**文字**语义色（浅色下压到 `#237A57`
    /// 才够黑够读），徽标是**实心圆上的白字**，底色必须够浅才衬得出白字。
    /// 同一个绿在两种用法下取两个明度是对的，混用会把其中一个做坏。
    ///
    /// 深色未实测，暂沿用同一值：徽标是实心圆 + 白字，两档底色在深底上依然可辨，
    /// 不凭猜另立一对深色值。
    ///
    /// ⚠️ **屏上会略浅于滴答，这是色彩管理、不是取错了值。** 2026-10-03 实测：
    /// 我们渲染成休 `(123,201,153)`、班 `(223,128,122)`，而滴答是 `(94,203,149)` /
    /// `(238,122,118)`（两张截图同为 Display 配置，比较成立）。原因是 `themed(rgb:)`
    /// 走 sRGB、由系统转到显示器色彩空间，而滴答的值本身就落在显示器空间里。
    /// 用 ImageCms 验过：sRGB `(94,203,149)` → Display `(123,201,153)`，与我们实测
    /// **逐值一致**。想要屏上逐值相同，源值要写反解后的 sRGB `(9,206,144)` /
    /// `(255,114,114)`。
    /// **没有那样做**：全工程的颜色（`flagHigh`、`tile*`、`danger`…）都是「截图实测值
    /// 直接当源值」，只把徽标反解会让它成为全app 最饱和的一块，与自己的色板冲突。
    /// 要改成屏上逐值对齐，就该整层一起改，不是单独改这一对。
    static let restDay = themed(rgb(0x5ECB95), rgb(0x5ECB95))
    static let makeupWorkday = themed(rgb(0xEE7A76), rgb(0xEE7A76))
    /// 徽标上的字。两档底色都够深，白字对比安全（同 `tooltipText` 的做法：
    /// 这种"切在实心块里的洞"不按底色算明度）。
    static let onWorkdayBadge = themed(rgb(0xFFFFFF), rgb(0xFFFFFF))
    /// 强调色的浅底（周视图卡片投放高亮、正文选区）。
    static let accentSoft = themed(rgb(0xEDF2FF), rgb(0x253148))
    /// 强调色最浅的一档（Flutter `accentFaint`）：只用在"这一行可以点"的悬停底色上，
    /// 比 `accentSoft` 再淡一档——它底下通常是内容而不是选中态。
    static let accentFaint = themed(rgb(0xF7F9FF), rgb(0x202839))
    /// 已勾选检查项的填充。滴答的"已完成"标记是**浅灰**（2026-10-18 从滴答看板
    /// 已完成卡取样 #E6E6E6；卡片处于 dim 态，反推原色约 #D1D1D1）。此前用
    /// Flutter 的 `textSecondary`（#5D6B75）显得过深，用户反馈"和滴答不一样"。
    /// 深色保持中性强一档，勾在暗底上仍可读。
    /// 清单复选框：未勾选描边比填充深一档（滴答实测描边 ≈ #A3A3A3，
    /// 勾选填充 ≈ #E8E8E8），同一控件两种状态不共用一个颜色。
    static let documentChecklistBorder = themed(rgb(0xA3A3A3), rgb(0x6E7480))
    static let documentChecklistFill = themed(rgb(0xE8E8E8), rgb(0x4A505B))
    /// 填充上的勾（原版 `documentChecklistCheck`：对比安全色）。
    static let documentChecklistCheck = themed(rgb(0xFFFFFF), rgb(0xEDEFF2))
    /// 列表行的 hover 底。四象限任务行与侧栏清单行共用。
    static let listRowHover = themed(rgb(0xF5F7F8), rgb(0x272B32))
    /// 菜单行的 hover 底（Flutter `menuSelected`）。刻意是中性灰而不是强调色：
    /// 菜单是中性表面，行不该在指针移过时"跳"一下——原版为此专门留了这个 token。
    static let menuSelected = themed(rgb(0xF6F6F6), rgb(0x363A42))
    /// 菜单内部的分组细线（Flutter `menuDivider`）。比 `border` 更弱：细线是分隔，
    /// 不是给菜单镶边。
    static let menuDivider = themed(rgb(0xF2F3F3), rgb(0x3A3E47))
    /// 下拉字段的底：日期浮层里的月/日/年。参考图里它是**中性浅灰、无描边**的字段，
    /// 与 `content` 的白底靠明度分开，不靠描边——所以不能拿 `border` 去凑。
    static let fieldFill = themed(rgb(0xF2F2F2), rgb(0x3A3E47))
    /// 画布：四象限棋盘背后的底色（Flutter `matrixBackdrop` 浅色取 neutral50，
    /// 深色取 canvas）。
    static let matrixBackdrop = themed(rgb(0xF7F8FA), rgb(0x1B1D22))
    /// 日历里"不属于本月"的日期格（Flutter `WorkFollowTheme.canvas`）。它比
    /// 页面底色的浅灰再深一档，日号退到三级墨色——两件事一起才说明这不属于本
    /// 月，只退墨色会让它看起来像被禁用。
    static let calendarCanvas = themed(rgb(0xF2F4F8), rgb(0x1B1D22))
    /// 月网格细线的**预混合不透明色**。原用 separator.opacity(0.5)——半透明
    /// 意味着滚动时每条线都要与底色实时混合（每行 7 条 ×61 行 ≈ 420 个混合
    /// 层），是月网格滚动顿挫的主要合成成本。按 content 底色预先混好：
    /// 亮 = 50% separator on 白，暗 = 50% separator on textBackgroundColor。
    static let gridHairline = themed(rgb(0xEBEBED), rgb(0x333338))
    /// 完成任务的勾选框填充（Flutter `taskCompletedCheckbox`）。它是完成态四级
    /// 墨色里最浅的一档：勾是从 `content` 色切出来的，底越浅勾的对比也越弱，
    /// 两者必须同步移动。
    static let taskCompletedCheckbox = themed(rgb(0xE3E3E3), rgb(0x34383F))
    /// Completed rows leave the active workflow: independently toned roles,
    /// not an opacity applied to the entire interactive row.
    static let taskCompletedTitle = themed(rgb(0xA6A6A6), rgb(0xA0A0A0))
    static let taskCompletedPreview = themed(rgb(0xD0D0D0), rgb(0x858585))
    static let taskCompletedMetadata = themed(rgb(0xE0E0E0), rgb(0x707070))
    static let taskCompletedCount = themed(rgb(0xA6A6A6), rgb(0xA0A0A0))

    // MARK: 滴答灰阶（2026-10-29 从滴答浅色截图取样）
    //
    // 滴答不是“主色 + 一个次级灰”，而是三层灰：正文预览 #757575、
    // 元信息/计数 #A3A3A3、侧栏分组 #BABABA。此前预览和元信息都用
    // `secondaryText`，两层挤在一起，列表看起来比滴答“重”。
    /// 任务行正文预览。
    static let taskPreviewText = themed(rgb(0x757575), rgb(0xA8A8A8))
    /// 任务行元信息、日期（非今天）、分组计数、侧栏计数。
    static let taskMetaText = themed(rgb(0xA3A3A3), rgb(0x7C7C7C))
    /// 侧栏最弱一档：分组标题、空分组提示。
    static let faintText = themed(rgb(0xBABABA), rgb(0x6E6E6E))
    /// 编辑区正文墨色。滴答 2026-10-30 AX 实测任务详情：标题 PingFang Medium 19、
    /// 正文 PingFang Regular 14，墨色都是 #191919；系统 `labelColor` 在白底上
    /// 解析成 #262626（85% 黑），比滴答浅一档，编辑器里一行行看会很虚。
    static let documentText = themed(rgb(0x191919), rgb(0xEDEDED))
    /// 编辑区正文墨色的 `NSColor` 版本。
    ///
    /// `NSAttributedString` 的文字属性只认 `NSColor`：把 SwiftUI `Color` 塞进
    /// `.foregroundColor` 时能编过，但排版到 `_setColor:inGraphicsContext:` 时
    /// 会当成 `NSColor` 调消息，直接 SIGTRAP 崩掉。自绘富文本处一律用这个。
    static let nsDocumentText = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? rgb(0xEDEDED) : rgb(0x191919)
    }
    /// AI 回复正文里代码块底色、表格表头底色（同档中性填充）。
    /// 单文本视图方案拿不到圆角面板，靠 run 背景色把代码区从正文里衬出来；
    /// `NSAttributedString` 只认 `NSColor`，所以和 `nsDocumentText` 一样单独立一份。
    static let nsCodeFill = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? rgb(0x2B2F36) : rgb(0xF4F5F7)
    }

    // MARK: 锚定浮层（日历/四象限的编辑器与新建卡）

    /// 浮层底色（Flutter `WorkFollowTheme.overlay`）。它比 `content` 深一档：
    /// 弹在内容之上的面要能和底下那一层分开，所以不取系统内容色。
    static let overlay = themed(rgb(0xFFFFFF), rgb(0x2A2D34))
    /// 浮层描边（Flutter `WorkFollowTheme.border`）。
    static let overlayBorder = themed(rgb(0xE6E7EB), rgb(0x30343D))
    /// 浮层阴影（Flutter `WorkFollowTheme.shadow`：浅色 8% 墨、深色 53% 黑）。
    static let overlayShadow = themed(rgb(0x161B2B, alpha: 0x14 / 255.0),
                                      rgb(0x000000, alpha: 0x88 / 255.0))
    /// 悬停提示的底与字（原版 `TooltipThemeData`：底取 `feedbackSurface`、字取
    /// `feedbackText`）。与结果 HUD 同一族的"浮在最上面的深色面"，两种外观同值。
    static let tooltipSurface = themed(rgb(0x2C2C2E), rgb(0x2C2C2E))
    static let tooltipText = themed(rgb(0xFFFFFF, alpha: 0xF5 / 255.0),
                                    rgb(0xFFFFFF, alpha: 0xF5 / 255.0))

    /// 浮层里的三级墨色（Flutter `textPrimary` / `textSecondary` / `textTertiary`）。
    /// 新建卡上的日期、清单与提示语用它们，和弹层底色成对出现。
    static let overlayText = themed(rgb(0x20272C), rgb(0xF4F5F7))
    static let overlaySecondaryText = themed(rgb(0x5D6B75), rgb(0xB8BEC9))
    static let overlayTertiaryText = themed(rgb(0x7F8D92), rgb(0x858D9A))

    // MARK: 专注工作台（2026-11 从 FocusWorkspaceView 的 FocusTheme 收口）
    //
    // 专注页的节奏绿与 `success` 族不同源：`success` 是滴答实测的**文字**语义绿
    //（浅色压到 #237A57 才够读），这里的绿是专注面板自己的面板/图形色，明度
    // 高一档。两套并存是刻意的——互相"统一"会把其中一边做坏。
    /// 节奏达标、完成态的绿。
    static let focusGood = themed(rgb(0x15AF6D), rgb(0x4ADE80))
    /// 达标绿的柔色（浅底填充一档）。
    static let focusGoodSoft = themed(rgb(0x38CE8D), rgb(0x8BEFB3))
    /// 节奏越界提醒。浅色即 SwiftUI `.red` 的浅色取值——FocusTheme 按明暗
    /// 分支取色，浅色支不会在深色环境渲染，静态值视觉不变。
    static let focusWarn = themed(rgb(0xFF3B30), rgb(0xF87171))
    /// 随机头像底：浅色是专注页自带的奶油黄，深色沿用 12% 白。
    static let focusAvatarBackground = themed(rgb(0xFFF09E),
                                              NSColor.white.withAlphaComponent(0.12))
    /// 专注完成页的动作按钮：文字/描边/凸出底共用这一档青绿，凸出态的字走 `onAccent`。
    static let focusCompletionAccent = themed(rgb(0x00C99C), rgb(0x00C99C))

    // MARK: 摘要导出（2026-11 从 SummaryWorkspaceView / SummaryExportService 收口）
    //
    // 导出瓦片是"文件格式"的固定色板（PDF 红 / PNG 黄 / Markdown 墨 /
    // 纯文本绿 / 邮件蓝），不随外观切换；导出画布同理，永远画在白纸上用
    // 固定浅色墨。瓦片逐值平移成浮点表达式（PNG 的绿通道 178.5 正落在
    // 8-bit 取整边界，写 hex 会引入半级误差），注释是 8-bit 概括。
    /// 文件格式瓦片：PDF 与富文本同用一档红。
    static let summaryTilePDF = Color(red: 0.93, green: 0.26, blue: 0.24)        // #ED423D
    static let summaryTilePNG = Color(red: 0.98, green: 0.70, blue: 0.20)        // #FAB333
    static let summaryTileMarkdown = Color(red: 0.18, green: 0.20, blue: 0.26)   // #2E3342
    static let summaryTilePlainText = Color(red: 0.24, green: 0.74, blue: 0.48)  // #3DBD7A
    static let summaryTileMail = Color(red: 0.23, green: 0.51, blue: 0.96)       // #3B82F5
    /// 导出画布的固定墨色（AppKit）：正文、次级文字、强调与代码底。强调即
    /// `nsAccent` 的浅色值、次级即 `nsOutOfMonthText` 的深色值——导出不跟随
    /// 外观，所以取静态值而不是动态色。
    static let exportInkText = NSColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 1)
    static let exportInkSecondaryText = NSColor(red: 0.42, green: 0.44, blue: 0.48, alpha: 1)
    static let exportInkAccent = NSColor(red: 0.388, green: 0.537, blue: 0.961, alpha: 1)
    static let exportInkCodeBackground = NSColor(red: 0.95, green: 0.955, blue: 0.965, alpha: 1)

    // MARK: 反馈（2026-11 从 FeedbackHostView 收口）
    /// 撤销动作的琥珀色（撤销提示上的可点文字）。
    static let feedbackUndo = themed(rgb(0xFFA100), rgb(0xFFA100))
}
