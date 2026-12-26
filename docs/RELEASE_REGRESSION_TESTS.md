# Vimemo 回归清单

在独立测试库和模拟器执行，保留用户草稿与系统相册。每轮记录源码版本、系统、设备、测试结果和未覆盖项。涉及转换核心时必须用系统 PHLivePhoto 验证实际配对文件。

| 场景 | 预期 | 自动化入口 |
| --- | --- | --- |
| 多选草稿的拍摄时间、位置开关不同 | 默认沿用每项设置，显式统一保留或移除只作用于对应字段，检查实际 JPEG 的 GPS 和 EXIF | DraftStorageTests.testMixedBatchRetainsIndividualMetadataUnlessExplicitlyOverridden、ConversionTests.testMixedPrivacyIsReflectedInActualJPEGMetadata |
| 成品生成后写索引失败，重启、二次重启、删除 | 不记为成功，完整记录只恢复一次，无效恢复记录只保护对应目录 | DraftStorageTests.testFailedIndexWriteDoesNotReportSuccessAndRecoversOnce、testUnreadableRecoveryEntryProtectsOnlyItsOwnOutput |
| 关闭批量窗口，部分临时草稿仍在导出 | 只结束所选编辑，保留其他草稿，租用结束再回收 | DraftStorageTests.testEndBatchOnlyDiscardsSelectedTemporaryDrafts |
| 横滑预览、播放暂停、长按放大、关闭重入 | 末项可播放，播放互斥，预览构图与编辑一致，隐私默认沿用草稿 | StudioFlowTests.testBatchPreviewScrollAndPrivacyDefaults、testExportPreviewUsesEditsPlaysAndEnlarges |
| 长视频渐进缩放，往返拖动，手指停在边缘再移回 | 无约束时出点回原位，选区及拖柄均随实际手指启停滚动，单次移动最多发布一次视口 | TimelineTests、TimelineInteractionTests |
| 长视频找片段、滑动胶片、取消与确认 | 左滑向后定位，下拉慢移，双指以触点缩放，取消保留旧选区，确认保留时长和相对封面并聚焦，片尾不越界 | TimelineFinderTests、TimelineInteractionTests.testLongVideoFinderSwipesCancelsAndAppliesFocusedSelection |
| GIF 倍速、旋转、镜像、裁剪、滤镜、短片和各尺寸帧率 | 检查实际画面、尺寸、帧数、累计时长，取消清除未完成文件 | GIFExportTests、ConversionTests.testCancellationRemovesPartialOutput |
| 长 GIF 播放、隐藏、恢复及异步回调 | 读取和解码不占用主线程，预取受帧数及字节限制，取消后旧回调无效 | GIFPlaybackTests、StudioFlowTests.testGIFOptionsExportAndRestoreDraft |
| 实况照片与 MOV | 系统识别配对，画面、封面、声音、时长和元数据正确 | ConversionTests |

### 草稿安全、时间轴与性能专项

| 场景 | 预期 | 自动化入口 |
| --- | --- | --- |
| 索引损坏，复制也失败，模拟切后台后重启 | 不覆盖索引，原草稿和作品保留，提示备份失败 | DraftStorageTests.testUnreadableIndexAndFailedBackupNeverReplaceOriginal |
| 同窗口批量移除后再次沿用，切换格式 | JPEG 不恢复 GPS、日期，保留 GIF 选项，草稿重启一致 | ConversionTests.testSecondBatchUsesLastCommittedPrivacyAndFormatSettings |
| 关闭保存后双向切换时长策略，退出和重启 | 当前策略有效，旧片段仍可恢复，原索引不变 | DraftStorageTests.testSessionDurationSurvivesExitWithoutChangingSavedClips |
| 相册封面裁剪、读取中取消 | 拖动时选择源视频，松手恢复照片，取消不留新文件 | DurationAndCoverTests.testTrimmingShowsSourceAndRestoresAlbumCover、DraftStorageTests.testCancelledCoverImportLeavesNoFile |
| 短视频、稀疏帧源放到最大，再从概览进入精细视图 | 缩略图连续覆盖可视区域，超过新容差的帧重新获取，同精度命中不重复获取 | TimelineTests.testMaximumZoomCoversWholeStripForShortAndSparseSources、testZoomReplacesCoarseSampleOutsideTolerance |
| 反复保存、退出编辑、统计存储空间 | 相同内容不重复替换索引，退出只清理相关目录，跳过符号链接，分类字节数准确 | DraftStorageTests.testRepeatedSaveKeepsIndexAndOnlyCleansEditedProject、testStorageBreakdownCountsFilesOnceAndSkipsLinks |
| 高帧率进度通知 | 常规回调间隔至少 100 ms，片段首尾可立即上报 | ConversionTests.testProgressGateLimitsMainThreadUpdatesAndKeepsBoundaries |

真机另验旧版本升级、磁盘不足恢复、相册授权和后台中断、实际长视频与 1280 像素 30 fps GIF 的耗时、峰值内存和掉帧。模拟器测试不替代这些验收。

## 2026-12-22 至 23 日回归记录

基于 `9298af0` 的本次改动使用 Xcode 27.3、iOS 27.3 和 iPadOS 27.3 验证，构建版本 1.0.14（36）。本地日志在 `build/Review/`。

- `units.log` 记录 119 项通过，包括系统实况识别、实际 JPEG 元数据、索引失败恢复、两小时素材往返拖动、一次移动只发布一次视口、GIF 取消及解码缓存。另在 `recheck.log` 复测 GIF 播放 9 项通过。
- `ui.log` 的 iPhone 18 Pro 首轮 13 项中 11 项通过。短片缩放后屏外拖柄不再存在，改读起止时间标签。草稿开关改为按实际控件宽度点击，等待状态生效，下滑展开底栏后再返回工作台。`short.log` 和 `lifecycle.log` 分别记录两项复测通过。
- iPad Pro 13 英寸首轮并发启动因负载过高中断。串行运行的 `ipad-retry.log` 中批量预览、短片拖动通过，两个格式切换用例失败。`ipad-formats.log` 与附件确认整屏滑动后按钮被标题栏遮挡，改为在可见区内短距离滚动。`ipad-scroll.log` 记录两项复测通过。
- 单独的 StoreKitTest 购买、恢复、退款用例未通过。`storekit.log` 记录模拟器无法获取测试证书、交易验证失败，恢复阶段超时中断。未放宽应用验证逻辑，仍需有效 StoreKit 测试环境复验。
- 真机和模拟器 Release 构建通过。iPhone 15 Pro 已覆盖安装、启动并回读版本。未做真实低磁盘、后台中断、长视频性能基准或 TestFlight 内购验收。

## 2026-12-23 长视频定位回归

基于 `752d6bd`，使用 Xcode 27.3、iOS 和 iPadOS 27.3，日志位于 `build/Review/`。

- `finder2.log` 记录 51 项单元测试和 iPhone 18 Pro 7 项界面测试通过，包含两小时素材往返拖动、视口缩放、短片裁剪及封面选帧。
- 调整缩略图查找和非整数缩放的格宽后，`finder-final.log` 记录 43 项单元测试与 iPhone 定位流程复测通过，`finder-ipad.log` 记录 iPad Pro 13 英寸定位流程通过。180 秒合成素材点按 75% 位置后左滑、取消，再拖到 80% 位置确认，核对起点、时长和聚焦比例。
- 尚未在真机测量长视频拖动帧率及内存峰值。

## 2026-12-23 格式与帧率回归

基于 `f4e944e`，使用 Xcode 27.3、iOS 和 iPadOS 27.3，构建版本 1.0.14（36）。本轮日志位于 `build/Review/`。

- 首轮发现 30 帧素材升为 50 或 60 帧后，合成器可能跳过重复画面。改为按目标时间写入 MOV，测试以解码后的视频画面计数，排除无画面的控制样本。
- `formats-final.log` 记录 48 项单元测试与 4 项 iPhone 界面测试通过。涵盖 GIF 9 档帧率的实际帧数与累计时长、MOV 5 档的解码帧数和时间戳、系统实况配对、默认格式与草稿恢复。3 秒示例导出 480 像素、24 帧/秒 GIF 得到 360 × 480、72 帧，25 帧/秒 MOV 得到 75 帧。
- `format-ipad.log` 记录 iPad 上 GIF 选项及 MOV 快捷帧率两项通过。修正放大过渡的负尺寸后，`formats-preview.log` 记录 iPhone 放大预览和临时草稿导出两项通过，未再出现负尺寸警告。
- 真机与模拟器 Release 构建成功。手机锁定，未完成安装、启动或真机验收。此前本地构建目录中的历史日志已不可用。

## 2026-12-23 TestFlight 1.0.14（37）上传前检查

基于 `30c489c`，仅递增构建号并重新生成工程。Xcode 27.3、iPhone 18 Pro 模拟器 iOS 27.3，日志位于本机 `/tmp/Vimemo-TF37.hst6agSN/`。

- `regression.log` 首轮 128 项单元测试中 127 项通过，4 项界面测试通过，覆盖长视频定位、批量预览与隐私、GIF 和 MOV 导出。系统实况识别、导出取消、草稿恢复和 GIF 播放测试通过。
- 首轮商品加载失败测试读取到已解锁状态。此用例调用真实的当前权益查询，依赖未购买环境。新建独立模拟器后原样复测，`isolated.log` 记录 3 项购买权限测试通过。未修改交易验证或清理原模拟器。
- 排除已知模拟器证书问题导致超时的购买恢复退款集成用例。真实购买、恢复和退款、旧版升级、低磁盘、后台中断和长视频真机性能尚未验证。

## 2026-12-27 草稿安全、时间轴和性能修复回归

基于 `fd0b62e` 的本轮工作树，Xcode 27.3（27C47），应用 1.0.14（37）。日志及结果包保存在本机 `build/Review/`。

- `units.log` 记录 iOS 27.3 iPhone 18 Pro 首轮 138 项单元测试，137 项通过。新增 10 项全部通过，另覆盖系统 PHLivePhoto 识别、MOV、GIF、音频与导出取消。进度测试使用合成时钟，36,000 次输入中有 6,000 次常规更新通过限频，另验证结束值及下一片段首值。
- 首轮唯一失败的商品加载用例读取模拟器当前权益。数次模拟器测试启动未完成后，`priority-merged-2.log` 记录 iPhone 17 上原用例隔离通过。未改购买校验或测试断言。未执行 StoreKitTest 购买恢复退款集成用例。
- 同组 4 项界面测试中，保存草稿与临时导出生命周期、短片裁剪与封面触控、长视频定位取消及确认通过。批量预览首次等待首帧超过 10 秒，诊断日志显示约 16 秒后才出首帧。`batch-preview-isolated.log` 记录原用例复测通过，首轮超时仍保留。高负载下未运行其他 UI 和 iPad 扩展测试。
- `release-simulator.log`、`release-ios-automatic.log` 记录两种 Release 构建通过。真机首次构建未找到旧签名名称，改用现有 Apple Development 自动签名成功。iPhone 15 Pro 已安装并回读 com.vimemo.live 1.0.14（37），签名本地校验和嵌入描述文件设备匹配检查通过。两次启动均被 iOS 安全检查拒绝，详见 `device-launch-retry.log`。未改信任设置。真机操作、长视频性能和内存峰值、真实低磁盘及旧版升级未验收。

## 2026-12-27 TestFlight 1.0.14（38）上传前回归

基于 `15173ea`，仅将构建号从 37 升至 38。Xcode 27.3（27C47）、iOS 27.3、iPhone 17 模拟器，日志位于本机 `/tmp/Vimemo-TF38.phzZxzjE/regression.log`。

- 138 项单元测试全部通过；按既有模拟器证书超时记录排除 `PurchaseTests.testVerifiedPurchaseSurvivesRelaunchAndRefundRevokesAccess`。另有 5 项指定界面测试全部通过：批量预览隐私默认、编辑预览播放与放大、短片裁剪及封面触控、GIF 导出及草稿恢复、长视频定位取消与确认。
- 真实购买、恢复及退款未在本轮模拟器验证；仍需有效 StoreKit 测试环境。未进行真机交互、旧版升级、真实低磁盘及长视频性能验收。
