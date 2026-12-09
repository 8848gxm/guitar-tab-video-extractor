# Guitar Tab Video Extractor (`吉他谱视频提取器`) — Beta

> Native macOS Swift application that extracts scrolling guitar tablature from local videos, image sequences, or an authorized single video window, aligns and deduplicates frames, and exports clean PNG sheets, paginated PDF, and JSON — 100% locally with zero platform downloading or DRM bypass.

> **Status**: Public Beta — synthetic and local video extraction pipelines are working; automatic full-song stitching on live scrolling web video windows is under active iteration.

## Build & Run (macOS)

```bash
swift build
./build-and-install.sh
```

See [docs/新手操作教程.md](docs/新手操作教程.md) for the Chinese user walkthrough.

---

# 吉他谱视频提取器 V1.1.1

本地 macOS 应用：从本地视频、图片序列或获授权的单个视频窗口采集六线谱，按滚动方向对齐、去重并导出 PNG、分页 PDF 和 JSON。所有素材留在本机；不下载平台视频，不读取账号数据，也不绕过 DRM。

第一次使用请看 [新手操作教程](docs/新手操作教程.md)，里面逐步说明界面操作，并解释项目中的每个 Markdown 文档。

开发者和新 Codex 会话必须先读根目录 [AGENTS.md](AGENTS.md)，执行开发、测试、全项目复查、自主修复、回归和报告闭环。首版生成谱面目前**待用户亲自确认正确**；确认前继续核心修复与核验，不进入后续产品功能开发。持久验收状态见 [项目交接文档](docs/AI_PROJECT_HANDOFF.md)。

以后在 Codex 中以 `~/Projects/吉他谱视频提取器` 作为新会话工作目录。当前项目不是 Git 仓库；从父目录或子目录开始时，应显式要求读取根 AGENTS.md，不能假定它会自动加载。无需修改系统或全局 Codex 配置。

**当前状态：B（限已测合成/本地流程；真实 B 站整谱拼接未达标）**。当前安装 1.1.1 build 15。用户授权的 B 站窗口已真实采集并保存 1,098 帧，但生产算法仍未生成通过验收的完整连续谱。旧桌面“分段预览”是 67 条原始谱带，不能当连续曲谱；另有人工锚点实验复核候选，仍有 12 个低置信接缝，且未通过用户演奏确认。详见[真实采集报告](tests/reports/REAL_BILIBILI_CAPTURE_2026-10-26.md)及[谱面复核报告](tests/reports/REAL_BILIBILI_SCORE_RECHECK_2026-10-26.md)。窗口权限路径见[权限修复报告](tests/reports/V1.1.1_SCREEN_CAPTURE_PERMISSION_FIX.md)。

## 安装和启动

- 源码：`~/Projects/吉他谱视频提取器`
- 已安装 App：`~/Applications/吉他谱视频提取器.app`（1.1.1 build 15）
- 环境：macOS 15.6、Apple Silicon M1、Swift 6.1.2；最低系统版本 macOS 13。
- 使用系统框架 SwiftUI、AppKit、ScreenCaptureKit、AVFoundation、CoreGraphics、ImageIO、PDFKit，无第三方运行时依赖。应用图标源文件在 `Resources/app-icon-source.png`，安装图标为 `Resources/AppIcon.icns`。

从 Finder 或 Spotlight 打开已安装 App。开发更新须先按 [AGENTS.md](AGENTS.md) 验证候选构建，回归通过并备份正式 App 后再运行 `./build-and-install.sh`。此脚本会直接覆盖安装版，当前没有候选打包参数；不可把它当作无副作用的构建检查。签名需沿用脚本中的固定 Bundle ID 和 designated requirement，减少更新后的权限身份变化；脚本不自动切换前台。

## 从 B 站或其他窗口采集

1. 点击“从 B 站提取”。本机有 B 站 Mac 客户端时，应用会尝试在后台启动；否则在默认浏览器打开 B 站。自己搜索、打开并暂停视频。
2. 点击“系统选择窗口”，在 macOS 系统选择器中选中 B 站播放器窗口。回到应用后先核对“系统选中的窗口”名称，再继续。
3. 点击“预览选中窗口”，确认预览确实是目标播放器后，拖动鼠标框选谱面区域。选框按采集帧比例换算到像素，无需手算 Retina 坐标。
4. “刷新可选窗口”保留为旧的全局屏幕录制授权路径；若此按钮仍报告 TCC 未授权，请优先改用“系统选择窗口”。系统选择器路径只采集你选中的窗口，不依赖本应用的全局录屏预检。
5. 可填写视频起始时刻 `mm:ss` 或 `hh:mm:ss`。保持播放器 1× 连续播放；点击“开始采集”后播放。暂停播放器时也暂停采集，继续时同步恢复。
6. 点击“停止并保存”。帧与时间记录会保存在 `~/Documents/吉他谱视频提取器/采集项目/` 独立会话目录。之后可用“打开采集项目…”重分析，不必重新播放。
7. 检查结果区的长图、时间映射和警告，再导出 PNG/PDF/JSON。已有同名文件时会取消导出，不覆盖。

窗口录制时间**不是播放器的真实时间**。窗口输入的时间映射只是“用户给定起点 + 有效采集时长”的估算；播放器跳转、倍速或只暂停播放器不能自动识别。这些操作发生后，应另起采集并重新校准。黑屏或受保护视频无法还原，可使用合法持有的本地视频。

## 本地视频和图片

- “读取本地视频…”按约 0.24 秒抽一帧，最多 240 帧，宽高限制为 960×540。拼接 JSON 记录实际解码 PTS、谱面画布位置和视频文件帧引用；PTS 与请求采样网格可能相差约 0.1 秒。
- “导入画面帧…”支持已有图片或文件夹；可在文本框输入 `x,y,宽,高` 进行像素裁剪。
- 匹配不可靠、突然跳页或完全重复小节位置有歧义时，结果标为**未完成**，停止当前连续段；不会把后续帧强行拼入。原视频或窗口采集原始 PNG 保留供人工核对。窗口项目按磁盘逐帧分析，画布上限 5000 万像素。
- 导出 PDF 保持像素尺度分页；当前 PDF 不印时间标签。JSON 含是否完整、时间依据、源帧、区域和位置。

## 开发和验收

先执行基线检查、备份和候选构建，详细门槛以 [AGENTS.md](AGENTS.md) 为准：

```zsh
cd "~/Projects/吉他谱视频提取器"
swift build -c release
```

以下 `APP_PATH`、`RESULT_PATH`、`MOVIE_PATH` 须替换为已核对身份的候选 App、本轮唯一结果文件和实际素材的绝对路径。测试启动器可能结束返回的 App 进程，勿在用户正在采集的正式会话上运行。

```text
swift tests/scripts/run_app_test.swift APP_PATH --self-test RESULT_PATH
swift tests/scripts/run_app_test.swift APP_PATH --second-round-test RESULT_PATH
swift tests/scripts/run_app_test.swift APP_PATH --movie-test RESULT_PATH MOVIE_PATH
python3 tests/tools/verify_second_round.py
```

第二轮测试和视频测试会写固定目录 `tests/reports/second_round/`、`tests/reports/artifacts/`；运行前快照已有产物，仅改变结果 JSON 名称不足以保留历史。校验脚本只检查已有产物，须先用本轮候选重新执行横向、播放线、连续纵向、跳页和旧纵向共五段 movie-test，并核对校验二进制与本轮构建一致，不能拿旧文件当本轮通过。

AVFoundation 的 H.264 硬件编解码在受限环境可能失败；记录具体阻塞，不能当作内容验收成功。五段 MOV 位于 `tests/fixtures/generated/` 和 `tests/fixtures/second_round/`；跳页与旧缺纹理纵向样本预期安全停止，其余三段预期完整。此流程属于**真实本地解码 + 合成内容**验证，真实窗口、GUI、B 站谱面内容与用户演奏验收须另有证据。通过后备份、安装并检查安装版；每轮保存新的验收报告并更新交接文档。

## 当前边界

- CoreGraphics 全局预检在 build 13 的记录为 `false`；build 15 的系统单窗口选择器已通过真实 B 站采集验证。帧可保存和导出，但本次自动拼接失败；桌面预览是按时间排列的原始条带，不能当作完整曲谱。
- 仅支持有可辨识重叠的平移滚动；完全空白、超快滚动而无重叠、旋转/缩放/动态排版与大段遮挡会停止或需人工检查。
- 本地视频输入最多 240 帧且用内存数组；长窗口会话优先使用磁盘采集项目。临时颜色干扰清理只在不超过 1500 万像素的画布上执行；更大的画布仍受 5000 万像素总上限约束。
- 没有自动处理播放器 seek、变速或仅暂停播放器的可靠时间校准；真实 B 站滚动谱面完整性尚未通过测试。桌面测试素材只覆盖估算视频时间约 00:06–04:32，原始采集包含自动续播的下一首。

开发接手请先阅读 [AGENTS.md](AGENTS.md) 和 [AI_PROJECT_HANDOFF.md](docs/AI_PROJECT_HANDOFF.md)，再看本轮相关的最新测试报告和源码。

## 2026-10-27 首谱前置核验更新

已真实重新采集原B站窗口1203帧；新候选仅采用原曲1..950帧，排除自动续播。旧谱裁剪与底部控件漏掉节奏的问题已在新候选中处理；桌面独立文件夹`八月、某、月明かり-高清首谱复核-20261027`包含10页PDF、43718×165无损长图和来源JSON。它是离线显式锚点复核候选，**未通过用户演奏验收，正式App自动整谱仍失败**，不能当作产品算法已修复。最新状态以[本轮报告](tests/reports/SMART_SEGMENT_LOOP_PRACTICE_REPORT.md)与交接文档第13节为准；上方20261026采集/候选是历史记录。

智能分段、节拍器和循环练习仍未实现，必须先由用户明确确认具体首谱正确。未更新正式App、系统权限或已有数据。


## 2026-10-27 无人值守质量检查

本轮在隔离候选构建中修复Swift Package测试工具目标混入独立脚本导致的构建错误；源码PDF分页改为保留32像素上下文并注明重复。已通过隔离构建、原有自测、20场景、5视频及PDF页重叠核对；正式安装App **尚未更新**。扩展测试发现无重叠高亮和真实透明谱两个失败，首谱人工验收仍待确认。详见[本轮报告](tests/reports/OVERNIGHT_AUTOMATED_VALIDATION/FINAL_REPORT.md)。

## 2026-10-27 横向长谱隔离候选（尚未安装）

本轮源码新增单画布适高、横向导航与缩放；本地视频抽帧改为原分辨率、磁盘记录并支持中断继续；默认导出 PNG 和 JSON，PDF 可选。单帧、缺帧、红黄遮挡及方向不确定时应提示未完成。以上为隔离候选代码，**尚未安装到正式应用**。真实透明白谱自动对齐和高亮恢复仍未解决，不能保证真实歌曲完整；首谱仍需用户确认。详情见 `tests/reports/HORIZONTAL_LONG_TAB_VALIDATION/FINAL_REPORT.md`。

## 2026-10-27 核心修复测试版与白底副本（未安装到正式版）

本轮单独测试版位于 `tests/reports/20261027-active-core-research/candidate/吉他谱视频提取器-测试版.app`，Bundle ID 与正式版分开。默认原背景导出；如需白底，点击“白底黑谱副本…”，选择已导出的图片并以新文件名保存。转换可能保留背景或丢失细线，须对照原图；不会修改原图。此功能尚未完成 GUI 人工验收。首谱视觉反馈较好，但用户尚未确认完整演奏正确；真实自动拼接仍有关键缺陷，正式版未替换。详见 `tests/reports/20261027-active-core-research/FINAL_REPORT.md`。

## 2026-10-27 多帧候选测试版

独立测试版位于 `tests/reports/20261027-p0-breakthrough/candidate/吉他谱视频提取器-测试版.app`，正式应用未更换。对部分亮色谱面跨帧位移突变，软件可能展示保留原帧的待核对候选；它不保证歌曲完整或音符正确。真实 1–60 帧长序列仍存在阻断，使用前应对照原视频。详细证据见同目录 `FINAL_P0_BREAKTHROUGH_REPORT.md`。

## 长序列恢复测试版（2026-10-28）

独立测试版：`tests/reports/20261027-long-sequence/candidate/吉他谱视频提取器-长序列测试版.app`。新增“分段恢复…”及“打开恢复项目…”；片段边界可拖动核对并保存，已确认连续组可导出 PNG 与 JSON，未知正向缺口用粉色标记。原采集帧不覆盖。真实 1203 帧仍有 221 个片段、220 个待核对边界，不能视为完整曲谱；最终 App 的文件选择和完整 GUI 流程尚未验收。详见 `tests/reports/20261027-long-sequence/LONG_SEQUENCE_RECOVERY_REPORT.md`。

